"""Measure fixed synthetic text and ASR turns using the configured DeepSeek model."""

import asyncio
import json
import logging
import math
import sys
from concurrent.futures import ThreadPoolExecutor
from functools import partial
from pathlib import Path
from threading import Event
from uuid import UUID, uuid4

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "digital-backend"))

from fastapi.testclient import TestClient  # noqa: E402

from app.companion_mood import CompanionTurns, Mood, classify_mood  # noqa: E402
from app.core.config import Settings  # noqa: E402
from app.demo import DemoError  # noqa: E402
from app.main import create_app  # noqa: E402
from app.realtime import HEADER  # noqa: E402

CASES = (
    ("neutral", "请用一句话解释一下相对引用。"),
    ("ambiguous", "也许是我理解错了，帮我看一下。"),
    ("tired", "我今天学得有点累，只想听一句解释。"),
    ("joy", "太开心了！我终于把整个练习做出来了！"),
    ("quoted", "请解释例句中‘我太开心了’这句话的含义。"),
)


class ProbeMoodStore:
    def read(self, identity, turn_id):
        return None, None

    def deliver(self, identity, turn_id, mood, changed_at):
        pass


class ProbeVoice:
    def push(self, data):
        return "end", b"test transcript only"


class TurnMetrics(logging.Handler):
    def __init__(self):
        super().__init__()
        self.results = {}

    def emit(self, record):
        if record.msg.startswith("companion_turn "):
            fields = dict(field.split("=", 1) for field in record.getMessage().split()[1:])
            self.results[fields["turn_id"]] = fields


def send_text(client, text, conversation, turn):
    reply = client.post(
        "/api/v1/chat/respond",
        json={
            "conversation_id": conversation,
            "turn_id": turn,
            "user_text": text,
        },
    )
    if not reply.is_success:
        raise ValueError(reply.json()["error"]["code"])


def send_voice(client, conversation, turn):
    with client.websocket_connect("/api/v1/realtime") as socket:

        def command(event, sequence, session=None, identity=None):
            socket.send_json(
                {
                    "version": 1,
                    "event": event,
                    "command_id": str(uuid4()),
                    "seq": sequence,
                    "session_id": session,
                    "conversation_id": conversation,
                    "turn_id": identity,
                    "payload": {},
                }
            )

        command("session.init", 1)
        session = socket.receive_json()["session_id"]
        command("voice.start", 2, session, turn)
        socket.receive_json()  # capture.resume
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + bytes(1024))
        while True:
            message = socket.receive_json()
            if message["event"] == "turn.error":
                raise ValueError(message["payload"]["code"])
            if message["event"] == "llm.done":
                break
        # A scripted TTS failure exercises the real post-body path without a voice-provider call.
        socket.receive_json()


def percentiles(rows, column):
    values = sorted(int(row[column]) for row in rows)
    if not values:
        return None
    return {
        "p50": values[math.ceil(len(values) * 0.50) - 1],
        "p95": values[math.ceil(len(values) * 0.95) - 1],
    }


def main():
    settings = Settings()
    if not settings.deepseek_api_key.get_secret_value().strip():
        raise SystemExit("DIGITAL_DEEPSEEK_API_KEY 未配置")
    app = create_app(settings)
    provider = app.state.text_model
    app.state.voice_factory = ProbeVoice
    metrics = TurnMetrics()
    logger = logging.getLogger("uvicorn.error.companion")
    logger.addHandler(metrics)
    logger.setLevel(logging.INFO)
    transcript = ""

    async def transcribe(audio):
        return transcript

    async def synthesize(text):
        raise DemoError("PROBE_TTS", "合成在本次正文探针中跳过")

    app.state.mimo.transcribe = transcribe
    app.state.mimo.synthesize = synthesize
    rows = []
    with TestClient(app) as client:
        for label, transcript in CASES:
            for channel in ("text", "voice"):
                for enabled in (False, True):
                    app.state.companion_turns = CompanionTurns(
                        ProbeMoodStore() if enabled else None, partial(classify_mood, provider)
                    )
                    conversation, turn = str(uuid4()), str(uuid4())
                    metadata = {"case": label, "channel": channel, "mood_enabled": enabled}
                    try:
                        if channel == "text":
                            send_text(client, transcript, conversation, turn)
                        else:
                            send_voice(client, conversation, turn)
                    except ValueError as error:
                        rows.append({**metadata, "error": str(error)})
                    else:
                        rows.append({**metadata, **metrics.results.get(turn, {})})
        first_classification = Event()

        async def classify_pair(text, budget):
            first_classification.set()
            return await classify_mood(provider, text, budget)

        app.state.companion_turns = CompanionTurns(ProbeMoodStore(), classify_pair)
        transcript = "请帮我判断这里该用相对引用还是固定引用。"
        text_turn, voice_turn = str(uuid4()), str(uuid4())
        with ThreadPoolExecutor(max_workers=1) as callers:
            first = callers.submit(send_text, client, CASES[3][1], str(uuid4()), text_turn)
            if not first_classification.wait(5):
                raise SystemExit("并发探针未收到首轮判定")
            send_voice(client, str(uuid4()), voice_turn)
            first.result(timeout=30)
        print(
            json.dumps(
                {"same_user_pair": [metrics.results[key] for key in (text_turn, voice_turn)]}
            )
        )
    for channel in ("text", "voice"):
        for enabled in (False, True):
            group = [r for r in rows if r["channel"] == channel and r["mood_enabled"] == enabled]
            sent = [r for r in group if r.get("status") == "published"]
            print(
                json.dumps(
                    {
                        "channel": channel,
                        "mood_enabled": enabled,
                        "attempts": len(group),
                        "published": len(sent),
                        "elapsed_ms": percentiles(sent, "elapsed_ms"),
                        "queue_ms": percentiles(sent, "queue_ms"),
                        "mood_ms": percentiles(sent, "mood_ms"),
                        "fallback": sum(
                            r.get("mood") in {"timeout", "unavailable", "no_budget"} for r in sent
                        )
                        if enabled
                        else 0,
                        "cancelled": sum(r.get("status") == "not_delivered" for r in group),
                        "errors": [r["error"] for r in group if "error" in r],
                    },
                    ensure_ascii=False,
                )
            )

    async def decide():
        for label, text in CASES:
            try:
                async with asyncio.timeout(12):
                    result = await classify_mood(provider, text, 12)
                print(label, result, Mood().apply(result))
            except DemoError as error:
                print(label, error.code)
            except (ValueError, TimeoutError, KeyError, AttributeError, TypeError):
                print(label, "分类结果未通过格式或时限校验")

    asyncio.run(decide())
    return int(any(r.get("status") != "published" for r in rows))


if __name__ == "__main__":
    raise SystemExit(main())
