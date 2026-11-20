"""固定音频的真实 WS 单轮探针；不采集麦克风，不冒充播放器完成。"""

import argparse
import asyncio
import io
import json
import struct
import time
import wave
from pathlib import Path
from uuid import uuid4

from websockets.asyncio.client import connect

ROOT = Path(__file__).resolve().parents[1]
HEADER = struct.Struct(">4s16sIII")


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sentence-cues", action="store_true")
    args = parser.parse_args()
    output_dir = ROOT / (
        ".cache/v1-core-interaction" if args.sentence_cues else ".cache/demo-evidence"
    )
    output_dir.mkdir(parents=True, exist_ok=True)
    with wave.open(str(ROOT / ".cache/demo-fixtures/zh.wav")) as wav:
        pcm = wav.readframes(wav.getnframes()) + bytes(32000)
    pcm += bytes((-len(pcm)) % 1024)
    conversation, turn = uuid4(), uuid4()
    session, seq = None, 0
    evidence = {"source": "固定中文WAV；没有实体麦克风或实际播放", "events": []}
    started = time.monotonic()
    audio = bytearray()
    expected_chunk = 0
    async with connect("ws://127.0.0.1:8000/api/v1/realtime", max_size=17000000) as ws:

        async def command(event, target=turn, payload=None):
            nonlocal seq
            seq += 1
            await ws.send(
                json.dumps(
                    {
                        "version": 1,
                        "event": event,
                        "session_id": session,
                        "conversation_id": str(conversation),
                        "turn_id": str(target),
                        "seq": seq,
                        "command_id": str(uuid4()),
                        "payload": payload or {},
                    }
                )
            )

        await command(
            "session.init",
            payload={"capabilities": ["sentence_cues"]} if args.sentence_cues else {},
        )
        ready = json.loads(await ws.recv())
        assert ready["event"] == "session.ready"
        if args.sentence_cues:
            assert "sentence_cues" in ready["payload"].get("capabilities", [])
            evidence["capabilities"] = ready["payload"]["capabilities"]
        session = ready["session_id"]
        await command("voice.start")
        assert json.loads(await ws.recv())["event"] == "capture.resume"

        async def send_audio():
            for index, start in enumerate(range(0, len(pcm), 1024)):
                chunk = pcm[start : start + 1024]
                await ws.send(HEADER.pack(b"DP01", turn.bytes, 0, index, 1024) + chunk)
                await asyncio.sleep(0.032)

        sending = asyncio.create_task(send_audio())
        try:
            async with asyncio.timeout(200):
                while True:
                    message = await ws.recv()
                    if isinstance(message, bytes):
                        magic, raw_turn, segment, index, length = HEADER.unpack(
                            message[:32]
                        )
                        assert (
                            magic == b"DP01" and raw_turn == turn.bytes and segment == 1
                        )
                        assert len(message[32:]) == length
                        assert index == expected_chunk
                        expected_chunk += 1
                        audio.extend(message[32:])
                        continue
                    event = json.loads(message)
                    item = {
                        "event": event["event"],
                        "seconds": round(time.monotonic() - started, 3),
                        "payload": event["payload"],
                    }
                    evidence["events"].append(item)
                    print(json.dumps(item, ensure_ascii=False), flush=True)
                    if event["event"] == "turn.error":
                        break
                    if event["event"] == "tts.segment_start" and args.sentence_cues:
                        evidence["cues"] = event["payload"]["cues"]
                        assert evidence["cues"]
                    if event["event"] == "tts.done":
                        with wave.open(io.BytesIO(audio)) as wav:
                            evidence["audio_seconds"] = (
                                wav.getnframes() / wav.getframerate()
                            )
                        (output_dir / "mimo-realtime.wav").write_bytes(audio)
                        # 合成完成后仍应禁止新轮；未实际播放，不发送 playback.finished。
                        await command("voice.start", uuid4())
                    elif event["event"] == "command.rejected":
                        assert event["payload"]["code"] == "TURN_BUSY"
                        await command("playback.stopped")
                    elif event["event"] == "turn.completed":
                        evidence["passed"] = bool(audio)
                        break
        finally:
            sending.cancel()
            await asyncio.gather(sending, return_exceptions=True)
            (output_dir / "mimo-realtime.json").write_text(
                json.dumps(evidence, ensure_ascii=False, indent=2), encoding="utf-8"
            )


if __name__ == "__main__":
    asyncio.run(main())
