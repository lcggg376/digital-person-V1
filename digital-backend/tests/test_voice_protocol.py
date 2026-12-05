import asyncio
import base64
import json
from uuid import UUID, uuid4

import httpx2 as httpx
import pytest
from fastapi.testclient import TestClient
from test_companion_mood import MoodStorage
from test_demo import wav_bytes
from test_realtime import command

from app.companion_mood import CompanionTurns, Mood, MoodDelta
from app.core.config import Settings
from app.main import create_app
from app.realtime import HEADER


def test_cancel_pending_asr_allows_a_new_turn_without_old_results():
    calls = []

    async def slow(request):
        calls.append(request)
        await asyncio.sleep(60)
        return httpx.Response(200, json={"choices": [{"message": {"content": "旧回答"}}]})

    class Endpoint:
        def push(self, data):
            return "end", wav_bytes()

    app = create_app(Settings(_env_file=None, mimo_api_key="test", deepseek_api_key="test"))
    app.state.mimo.transport = httpx.MockTransport(slow)
    app.state.voice_factory = Endpoint
    conversation, turn = str(uuid4()), str(uuid4())
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation))
        session = socket.receive_json()["session_id"]
        start = command("voice.start", conversation, session, turn, 2)
        socket.send_json(start)
        assert socket.receive_json()["event"] == "capture.resume"
        socket.send_json({**start, "seq": 3})
        assert socket.receive_json()["event"] == "command.ack"
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + bytes(1024))
        for event in ["vad.speech_end", "turn.input_committed", "capture.pause"]:
            assert socket.receive_json()["event"] == event
        socket.send_json(command("turn.cancel", conversation, session, turn, 4))
        assert socket.receive_json()["event"] == "turn.completed"
        socket.send_json(command("voice.start", conversation, session, str(uuid4()), 5))
        assert socket.receive_json()["event"] == "capture.resume"
    assert len(calls) <= 1


def test_real_vad_does_not_submit_silence():
    app = create_app(Settings(_env_file=None))
    conversation, turn = str(uuid4()), str(uuid4())
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation))
        session = socket.receive_json()["session_id"]
        socket.send_json(command("voice.start", conversation, session, turn, 2))
        assert socket.receive_json()["event"] == "capture.resume"
        for index in range(40):
            socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, index, 1024) + bytes(1024))
        socket.send_json(command("voice.stop", conversation, session, turn, 3))
        assert socket.receive_json()["event"] == "turn.completed"
        assert socket.receive_json()["event"] == "command.ack"


def test_tts_failure_keeps_answer_and_speech_retry_does_not_call_llm():
    models = []
    audio = wav_bytes()

    def upstream(request):
        model = json.loads(request.content)["model"]
        models.append(model)
        if model.endswith("tts"):
            if models.count(model) == 1:
                return httpx.Response(429)
            message = {"audio": {"data": base64.b64encode(audio).decode()}}
        else:
            message = {"content": "小林你好"}
        return httpx.Response(200, json={"choices": [{"message": message}]})

    class Endpoint:
        def push(self, data):
            return "end", audio

    app = create_app(Settings(_env_file=None, mimo_api_key="test", deepseek_api_key="test"))
    storage = MoodStorage()

    async def classify(text, timeout):
        return MoodDelta(3, 2)

    app.state.companion_turns = CompanionTurns(storage, classify)
    app.state.mimo.transport = httpx.MockTransport(upstream)
    app.state.text_model.transport = httpx.MockTransport(upstream)
    app.state.voice_factory = Endpoint
    conversation, turn = str(uuid4()), str(uuid4())
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation))
        session = socket.receive_json()["session_id"]
        socket.send_json(command("voice.start", conversation, session, turn, 2))
        assert socket.receive_json()["event"] == "capture.resume"
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + bytes(1024))
        events = [socket.receive_json() for _ in range(5)]
        assert events[-1]["event"] == "llm.done"
        assert events[-1]["payload"]["text"] == "小林你好"
        assert client.get("/api/v1/companion/mood").json() == {"comfort": 0.3, "energy": 0.7}
        assert socket.receive_json()["payload"]["code"] == "RATE_LIMITED"
        assert storage.anchor.mood == Mood(3, 7)
        assert len(storage.receipts) == 1
        result = client.post("/api/v1/speech/synthesize", json={"text": "小林你好"})
        assert result.status_code == 200 and result.content == audio
        assert len(storage.receipts) == 1
    assert len(models) == 4
    assert models[0].endswith("asr") and models[2:] == ["mimo-v2.5-tts"] * 2


def test_websocket_enqueued_body_does_not_commit_when_asgi_send_fails():
    async def scenario():
        app = create_app(Settings(_env_file=None))
        store = MoodStorage()

        async def classify(text, timeout):
            return MoodDelta(3, 2)

        async def transcribe(audio):
            return "太棒了，我做出来了！"

        async def reply(question, history):
            return "做出来了就好。"

        class Endpoint:
            def push(self, data):
                return "end", wav_bytes()

        app.state.companion_turns = CompanionTurns(store, classify)
        app.state.mimo.transcribe = transcribe
        app.state.text_model.chat = reply
        app.state.voice_factory = Endpoint
        incoming, outgoing = asyncio.Queue(), asyncio.Queue()
        at_send, fail_send = asyncio.Event(), asyncio.Event()
        scope = {
            "type": "websocket",
            "path": "/api/v1/realtime",
            "headers": [],
            "query_string": b"",
            "scheme": "ws",
            "root_path": "",
        }

        async def send(message):
            if message.get("text") and json.loads(message["text"])["event"] == "llm.done":
                at_send.set()
                await fail_send.wait()
                raise OSError("connection closed before body delivery")
            await outgoing.put(message)

        await incoming.put({"type": "websocket.connect"})
        task = asyncio.create_task(app(scope, incoming.get, send))
        conversation, turn = str(uuid4()), str(uuid4())
        assert (await outgoing.get())["type"] == "websocket.accept"
        await incoming.put(
            {"type": "websocket.receive", "text": json.dumps(command("session.init", conversation))}
        )
        session = json.loads((await outgoing.get())["text"])["session_id"]
        await incoming.put(
            {
                "type": "websocket.receive",
                "text": json.dumps(command("voice.start", conversation, session, turn, 2)),
            }
        )
        assert json.loads((await outgoing.get())["text"])["event"] == "capture.resume"
        packet = HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + bytes(1024)
        await incoming.put({"type": "websocket.receive", "bytes": packet})
        await asyncio.wait_for(at_send.wait(), 3)
        assert store.receipts == {}
        assert app.state.companion_turns.lock.locked()
        assert await app.state.companion_turns.current() == Mood()
        fail_send.set()
        await asyncio.wait_for(task, 3)
        assert store.anchor is None and store.receipts == {}
        assert not app.state.companion_turns.lock.locked()

    asyncio.run(scenario())


@pytest.mark.parametrize("disconnect", [True, False])
def test_slow_transport_is_bounded_and_disconnect_cleans_up(disconnect):
    async def scenario():
        app = create_app(Settings(_env_file=None, mimo_api_key="test", deepseek_api_key="test"))
        calls = []
        audio = wav_bytes()
        # Large valid WAV forces the single sender and output queue to back up.
        import io
        import wave

        large = io.BytesIO()
        with wave.open(large, "wb") as wav:
            wav.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
            wav.writeframes(bytes(2 * 1024 * 1024))

        def upstream(request):
            model = json.loads(request.content)["model"]
            calls.append(model)
            message = (
                {"audio": {"data": base64.b64encode(large.getvalue()).decode()}}
                if model.endswith("tts")
                else {"content": "你好"}
            )
            return httpx.Response(200, json={"choices": [{"message": message}]})

        class Endpoint:
            def push(self, data):
                return "end", audio

        app.state.mimo.transport = httpx.MockTransport(upstream)
        app.state.text_model.transport = httpx.MockTransport(upstream)
        app.state.voice_factory = Endpoint
        incoming, outgoing = asyncio.Queue(), asyncio.Queue(maxsize=1)
        scope = {
            "type": "websocket",
            "path": "/api/v1/realtime",
            "headers": [],
            "query_string": b"",
            "scheme": "ws",
            "client": ("127.0.0.1", 1),
            "server": ("127.0.0.1", 8000),
            "root_path": "",
        }
        task = asyncio.create_task(app(scope, incoming.get, outgoing.put))
        await incoming.put({"type": "websocket.connect"})
        assert (await outgoing.get())["type"] == "websocket.accept"
        conversation, turn = str(uuid4()), str(uuid4())

        async def send_command(event, session=None, seq=1):
            await incoming.put(
                {
                    "type": "websocket.receive",
                    "text": json.dumps(command(event, conversation, session, turn, seq)),
                }
            )

        await send_command("session.init")
        ready = json.loads((await outgoing.get())["text"])
        await send_command("voice.start", ready["session_id"], 2)
        assert json.loads((await outgoing.get())["text"])["event"] == "capture.resume"
        await incoming.put(
            {
                "type": "websocket.receive",
                "bytes": HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + bytes(1024),
            }
        )
        for _ in range(5):
            await asyncio.wait_for(outgoing.get(), 2)
        # Stop reading at llm.done. ASGI send now stalls with a one-item capacity.
        await asyncio.sleep(0.05)
        if disconnect:
            await incoming.put({"type": "websocket.disconnect", "code": 1000})
        await asyncio.wait_for(task, 2 if disconnect else 7)
        assert len(calls) == 3
        assert outgoing.qsize() == 1

    asyncio.run(scenario())
