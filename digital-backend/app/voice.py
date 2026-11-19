"""Per-connection endpoint detector: bounded pre-roll and 30-second utterances."""

import io
import wave
from collections import deque
from pathlib import Path

import numpy as np
import onnxruntime as ort

from app.demo import DemoError

MODEL = Path(__file__).resolve().parents[1] / "runtime" / "silero_vad.onnx"


class VoiceInput:
    def __init__(self):
        if not MODEL.is_file():
            raise DemoError("VAD_MISSING", "请先运行 scripts/prepare-voice.ps1 下载 VAD", 503)
        self.model = ort.InferenceSession(str(MODEL), providers=["CPUExecutionProvider"])
        self.state = np.zeros((2, 1, 128), dtype=np.float32)
        self.context = np.zeros((1, 64), dtype=np.float32)
        self.pre = deque(maxlen=10)
        self.frames = []
        self.active = False
        self.voiced = self.silence = 0

    def push(self, data):
        samples = np.frombuffer(data, dtype="<i2").astype(np.float32).reshape(1, 512) / 32768
        result, self.state = self.model.run(
            None,
            {
                "input": np.concatenate((self.context, samples), axis=1),
                "state": self.state,
                "sr": np.array(16000, dtype=np.int64),
            },
        )
        self.context = samples[:, -64:]
        speech = float(result[0][0]) >= 0.5
        started = False
        if not self.active:
            self.pre.append(data)
            if not speech:
                return None, None
            self.active = started = True
            self.frames = list(self.pre)
        else:
            self.frames.append(data)
        self.voiced += int(speech)
        self.silence = 0 if speech else self.silence + 1
        if len(self.frames) * 512 > 480000:
            raise DemoError("CAPTURE_TIMEOUT", "本轮超过30秒，请重新说话", 422, True)
        if self.silence >= 25:
            if self.voiced < 8:
                self.frames.clear()
                self.pre.clear()
                self.active = False
                self.voiced = self.silence = 0
                return "noise", None
            output = io.BytesIO()
            with wave.open(output, "wb") as audio:
                audio.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
                audio.writeframes(b"".join(self.frames))
            return "end", output.getvalue()
        return "start" if started else None, None
