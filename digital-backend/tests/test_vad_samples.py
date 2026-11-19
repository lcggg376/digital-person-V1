"""Run actual Silero inference on fixed local fixtures, without a cloud provider."""

import io
import wave
from pathlib import Path

import numpy as np
import pytest

from app.demo import DemoError
from app.voice import VoiceInput

FIXTURE = Path(__file__).resolve().parents[2] / ".cache/demo-fixtures/zh.wav"


@pytest.fixture(scope="module")
def chinese():
    assert FIXTURE.is_file(), "Run scripts/prepare-probe-audio.ps1 first"
    with wave.open(str(FIXTURE), "rb") as wav:
        assert (wav.getnchannels(), wav.getsampwidth(), wav.getframerate()) == (1, 2, 16000)
        samples = np.frombuffer(wav.readframes(wav.getnframes()), dtype="<i2")
    nonzero = np.flatnonzero(np.abs(samples.astype(np.int32)) > 200)
    return samples[nonzero[0] : nonzero[-1] + 1].tobytes()


def detect(pcm, detector=None):
    detector = detector or VoiceInput()
    for offset in range(0, len(pcm) - 1023, 1024):
        event, audio = detector.push(pcm[offset : offset + 1024])
        if audio:
            return audio, offset / 32000
    return None, None


def test_silence_and_short_noise_never_submit_and_buffers_stay_bounded():
    rng = np.random.default_rng(20261118)
    click = rng.integers(-30000, 30000, 160, dtype=np.int16).astype("<i2").tobytes()
    for pcm in [bytes(320000), bytes(16000) + click + bytes(96000)]:
        detector = VoiceInput()
        assert detect(pcm, detector)[0] is None
        assert len(detector.pre) <= 10
        assert len(detector.frames) <= 35


def test_chinese_endpoints_after_silence_and_keeps_preroll(chinese):
    prefix = bytes(16000)
    audio, ended = detect(prefix + chinese + bytes(64000))
    assert audio is not None
    assert len(prefix + chinese) / 32000 <= ended < len(prefix + chinese) / 32000 + 1.1
    with wave.open(io.BytesIO(audio), "rb") as wav:
        assert (wav.getframerate(), wav.getnchannels(), wav.getsampwidth()) == (16000, 1, 2)
        samples = np.frombuffer(wav.readframes(wav.getnframes()), dtype="<i2")
    # The onset is retained with a quiet lead-in; no header-only/empty submission.
    first_voice = np.flatnonzero(np.abs(samples.astype(np.int32)) > 200)[0]
    assert first_voice < 0.4 * 16000
    assert np.max(np.abs(samples.astype(np.int32))) > 1000


def test_long_pause_ends_before_second_sentence_but_short_pause_does_not(chinese):
    long_audio, ended = detect(chinese + bytes(64000) + chinese + bytes(64000))
    assert long_audio is not None and ended < len(chinese) / 32000 + 2
    short_audio, ended = detect(chinese + bytes(6400) + chinese + bytes(64000))
    assert short_audio is not None and ended > len(chinese) * 2 / 32000


def test_overlong_chinese_is_rejected_and_connections_have_independent_state(chinese):
    with pytest.raises(DemoError) as raised:
        detect((chinese * 8)[: 32 * 32000])
    assert raised.value.code == "CAPTURE_TIMEOUT"
    first, second = VoiceInput(), VoiceInput()
    assert not np.shares_memory(first.state, second.state)
    assert not np.shares_memory(first.context, second.context)
    detect(chinese[:64000], first)
    assert detect(bytes(64000), second)[0] is None
    assert not second.active and second.voiced == 0
