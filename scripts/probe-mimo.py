"""显式执行真实 MiMo 探针；失败不重试，证据只写项目缓存。"""

import io
import json
import time
import wave
from datetime import datetime
from pathlib import Path
from uuid import uuid4

import httpx2 as httpx

ROOT = Path(__file__).resolve().parents[1]
EVIDENCE = ROOT / ".cache/demo-evidence"
BASE = "http://127.0.0.1:8000/api/v1"


def main():
    EVIDENCE.mkdir(parents=True, exist_ok=True)
    results = {"date": datetime.now().astimezone().isoformat(), "probes": {}}
    with httpx.Client(timeout=70) as client:
        health = client.get(BASE + "/health")
        health.raise_for_status()
        if not health.json()["mimo_configured"]:
            raise SystemExit("服务端未读取 Key，请重启 API")
        audio = (ROOT / ".cache/demo-fixtures/zh.wav").read_bytes()
        probes = [
            (
                "chat",
                "/chat/respond",
                {
                    "json": {
                        "conversation_id": str(uuid4()),
                        "turn_id": str(uuid4()),
                        "user_text": "你好，请用一句话介绍你的名字。",
                        "history": [],
                    }
                },
            ),
            (
                "asr",
                "/speech/transcribe",
                {
                    "files": {
                        "file": ("zh.wav", audio, "audio/wav"),
                    }
                },
            ),
            (
                "tts",
                "/speech/synthesize",
                {
                    "json": {
                        "text": "你好，我是小七。很高兴陪你一起学习。",
                    }
                },
            ),
        ]
        for name, endpoint, kwargs in probes:
            start = time.monotonic()
            try:
                response = client.post(BASE + endpoint, **kwargs)
                result = {
                    "status": response.status_code,
                    "seconds": round(time.monotonic() - start, 3),
                }
                if name == "tts" and response.is_success:
                    output = EVIDENCE / "mimo-speech.wav"
                    output.write_bytes(response.content)
                    with wave.open(io.BytesIO(response.content)) as wav:
                        result.update(
                            rate=wav.getframerate(),
                            channels=wav.getnchannels(),
                            duration=wav.getnframes() / wav.getframerate(),
                            bytes=len(response.content),
                            file=output.name,
                        )
                else:
                    # Local API returns sanitized errors, never raw provider responses.
                    result["response"] = response.json()
            except httpx.HTTPError as exc:
                result = {
                    "error_type": type(exc).__name__,
                    "seconds": round(time.monotonic() - start, 3),
                }
            results["probes"][name] = result
            (EVIDENCE / "mimo-probes.json").write_text(
                json.dumps(results, ensure_ascii=False, indent=2), encoding="utf-8"
            )
            print(name, json.dumps(result, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
