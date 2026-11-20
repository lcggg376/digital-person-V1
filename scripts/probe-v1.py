"""显式真实 MiMo 联调；仅本地 API，非实体录音/浏览器播放验收。"""

import argparse
import base64
import io
import json
import time
import wave
from datetime import datetime, timedelta, timezone
from pathlib import Path
from uuid import uuid4

import httpx2 as httpx

ROOT = Path(__file__).resolve().parents[1]
OUTPUT = ROOT / ".cache/v1-core-interaction"
BASE = "http://127.0.0.1:8000/api/v1"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=["chat", "speech"], required=True)
    args = parser.parse_args()
    OUTPUT.mkdir(parents=True, exist_ok=True)
    evidence = {
        "date": datetime.now(timezone(timedelta(hours=8))).isoformat(),
        "source": "真实 MiMo、本地 HTTP；无实体麦克风或浏览器播放",
        "mode": args.mode,
        "results": [],
    }
    destination = OUTPUT / f"mimo-{args.mode}.json"

    def record(value):
        evidence["results"].append(value)
        destination.write_text(
            json.dumps(evidence, ensure_ascii=False, indent=2), encoding="utf-8"
        )
        print(json.dumps(value, ensure_ascii=False), flush=True)

    with httpx.Client(timeout=70) as client:
        health = client.get(BASE + "/health")
        health.raise_for_status()
        if not health.json()["mimo_configured"]:
            raise SystemExit("服务端未配置 MiMo，不能执行真实联调")
        conversation = str(uuid4())
        if args.mode == "chat":
            history = []
            questions = [
                "我叫小林，今天想学Python的for循环，请简短回应。",
                "请给我一个输出1到3的for循环例子，保持简短。",
                "请详细解释刚才例子中的range为什么这样填写，最多200字。",
                "把刚才例子改为输出2到4，只给代码和一句解释。",
                "请回忆我的名字、学习主题，以及刚才最后一个例子的输出。不要重新问候。",
            ]
            for number, question in enumerate(questions, 1):
                start = time.monotonic()
                response = client.post(
                    BASE + "/chat/respond",
                    json={
                        "conversation_id": conversation,
                        "turn_id": str(uuid4()),
                        "user_text": question,
                        "history": history,
                    },
                )
                result = response.json()
                record(
                    {
                        "round": number,
                        "question": question,
                        "status": response.status_code,
                        "seconds": round(time.monotonic() - start, 3),
                        "response": result,
                    }
                )
                if not response.is_success:
                    raise SystemExit("真实问答失败；未自动重试，详见证据")
                history.extend(
                    [
                        {"role": "user", "content": question},
                        {"role": "assistant", "content": result["assistant_text"]},
                    ]
                )
            response = client.post(
                BASE + "/chat/respond",
                json={
                    "conversation_id": str(uuid4()),
                    "turn_id": str(uuid4()),
                    "user_text": "你知道我的名字和刚才练习的输出吗？不知道请直说。",
                    "history": [],
                },
            )
            record(
                {
                    "case": "isolated_conversation",
                    "status": response.status_code,
                    "response": response.json(),
                }
            )
        else:
            samples = [
                ("short", "你好，我是小七。"),
                (
                    "medium",
                    "先看循环的范围。range中的结束值不包含在结果中。然后逐次输出每个数字。",
                ),
                (
                    "multi",
                    "今天我们学习循环。首先确定开始值。接着选择结束值。注意结束值不包含在范围内。最后逐次执行循环体。你可以运行例子观察结果。",
                ),
            ]
            for name, text in samples:
                start = time.monotonic()
                response = client.post(
                    BASE + "/speech/render",
                    json={
                        "conversation_id": conversation,
                        "turn_id": str(uuid4()),
                        "synthesis_id": str(uuid4()),
                        "text": text,
                    },
                )
                result = response.json()
                entry = {
                    "sample": name,
                    "text": text,
                    "status": response.status_code,
                    "seconds": round(time.monotonic() - start, 3),
                }
                if response.is_success:
                    data = base64.b64decode(result.pop("audio_base64"), validate=True)
                    filename = f"mimo-{name}.wav"
                    (OUTPUT / filename).write_bytes(data)
                    with wave.open(io.BytesIO(data)) as audio:
                        entry.update(
                            rate=audio.getframerate(),
                            channels=audio.getnchannels(),
                            duration=audio.getnframes() / audio.getframerate(),
                        )
                    entry.update(bytes=len(data), file=filename, cues=result["cues"])
                else:
                    entry["response"] = result
                record(entry)
                if not response.is_success:
                    raise SystemExit("真实合成失败；未自动重试，详见证据")


if __name__ == "__main__":
    main()
