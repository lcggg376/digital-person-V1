"""Sentence-timed speech for HTTP reads and the realtime conversation."""

import asyncio
import base64
import io
import re
import wave
from contextlib import suppress
from dataclasses import dataclass
from uuid import UUID

from fastapi import APIRouter, Request
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field, field_validator

from app.demo import MAX_OUTPUT_AUDIO, DemoError, validate_wav

MAX_SENTENCES = 64
RENDER_TIMEOUT = 60


class SpeechIdentity(BaseModel):
    conversation_id: UUID
    turn_id: UUID
    synthesis_id: UUID

    @property
    def key(self):
        return (self.conversation_id, self.turn_id, self.synthesis_id)


class SpeechInput(SpeechIdentity):
    text: str = Field(min_length=1, max_length=4000)

    @field_validator("text")
    @classmethod
    def nonblank(cls, value):
        if not value.strip():
            raise ValueError("文字不能为空")
        return value


def split_sentences(text):
    # Code spans are indivisible: punctuation inside them is not a sentence boundary.
    protected = list(re.finditer(r"```[\s\S]*?(?:```|$)|`[^`\n]*`", text))
    parts, start, offset = [], 0, 0
    while offset < len(text):
        span = next((m for m in protected if m.start() == offset), None)
        if span:
            offset = span.end()
            continue
        char = text[offset]
        boundary = char in "。！？!?"
        if char == ".":
            prefix = text[text.rfind("\n", 0, offset) + 1 : offset]
            boundary = (offset + 1 == len(text) or text[offset + 1].isspace()) and not re.fullmatch(
                r"\s*\d+", prefix
            )
        offset += 1
        if boundary:
            while offset < len(text) and text[offset] in "。！？!?\"'”’）)]":
                offset += 1
            while offset < len(text) and text[offset].isspace():
                offset += 1
            parts.append(text[start:offset])
            start = offset
    if start < len(text):
        parts.append(text[start:])
    if len(parts) > MAX_SENTENCES:
        raise DemoError("SPEECH_LIMIT", "朗读最多64句，请缩短回答后重试", 422)
    return parts


async def render_speech(mimo, text):
    parts = split_sentences(text)
    pcm, cues, frames, audio_format = bytearray(), [], 0, None
    try:
        async with asyncio.timeout(RENDER_TIMEOUT):
            for index, part in enumerate(parts):
                data = await mimo.synthesize(part)
                validate_wav(data, input_audio=False)
                with wave.open(io.BytesIO(data)) as audio:
                    current_format = (
                        audio.getnchannels(),
                        audio.getsampwidth(),
                        audio.getframerate(),
                    )
                    if audio_format is not None and current_format != audio_format:
                        raise DemoError("UPSTREAM_INVALID_AUDIO", "句段音频格式不一致，请重试朗读")
                    audio_format = current_format
                    start_ms = frames * 1000 / audio.getframerate()
                    frames += audio.getnframes()
                    pcm.extend(audio.readframes(audio.getnframes()))
                    if len(pcm) + 44 > MAX_OUTPUT_AUDIO:
                        raise DemoError("SPEECH_LIMIT", "朗读音频超过16 MiB，请缩短回答", 422)
                    cues.append(
                        {
                            "index": index,
                            "text": part,
                            "start_ms": start_ms,
                            "end_ms": frames * 1000 / audio.getframerate(),
                        }
                    )
    except TimeoutError as exc:
        raise DemoError("UPSTREAM_TIMEOUT", "语音合成超时，请主动重试朗读", 504, True) from exc
    output = io.BytesIO()
    with wave.open(output, "wb") as audio:
        audio.setparams((*audio_format, 0, "NONE", "not compressed"))
        audio.writeframes(pcm)
    return output.getvalue(), cues


router = APIRouter(prefix="/api/v1/speech")


@dataclass
class SpeechJob:
    key: tuple
    task: asyncio.Task
    cancelled: bool = False


def remember(state, key, status):
    state.speech_finished[key] = status
    state.speech_finished.move_to_end(key)
    if len(state.speech_finished) > 1024:
        state.speech_finished.popitem(last=False)


async def stop_job(job):
    job.cancelled = True
    if not job.task.done() and not job.task.cancelling():
        job.task.cancel()
    try:
        with suppress(DemoError):
            await asyncio.shield(job.task)
    except asyncio.CancelledError:
        if not job.task.done():
            raise


async def disconnected(request):
    while not await request.is_disconnected():
        await asyncio.sleep(0.1)


@router.post("/render")
async def render(body: SpeechInput, request: Request):
    state = request.app.state
    if body.key in state.speech_finished:
        status = state.speech_finished[body.key]
        raise DemoError(
            "SPEECH_CANCELLED" if status == "cancelled" else "SPEECH_FINISHED",
            "该合成任务已结束，请主动重新朗读",
            409,
        )
    if body.conversation_id in state.speech_jobs:
        raise DemoError("SPEECH_BUSY", "当前会话已有合成任务，请等待或取消", 409)
    job = SpeechJob(body.key, asyncio.create_task(render_speech(state.mimo, body.text)))
    state.speech_jobs[body.conversation_id] = job
    disconnect = asyncio.create_task(disconnected(request))
    terminal = "failed"
    try:
        finished, _ = await asyncio.wait(
            [job.task, disconnect], return_when=asyncio.FIRST_COMPLETED
        )
        if disconnect in finished:
            await stop_job(job)
        if job.cancelled:
            raise DemoError("SPEECH_CANCELLED", "本次语音合成已取消", 409)
        audio, cues = await job.task
        terminal = "completed"
        return JSONResponse(
            {
                **body.model_dump(mode="json", exclude={"text"}),
                "format": "wav",
                "audio_base64": base64.b64encode(audio).decode(),
                "cues": cues,
            },
            headers={"Cache-Control": "no-store"},
        )
    except asyncio.CancelledError:
        if job.cancelled:
            raise DemoError("SPEECH_CANCELLED", "本次语音合成已取消", 409) from None
        raise
    finally:
        disconnect.cancel()
        with suppress(asyncio.CancelledError):
            await disconnect
        if not job.task.done():
            await stop_job(job)
        remember(state, body.key, "cancelled" if job.cancelled else terminal)
        if state.speech_jobs.get(body.conversation_id) is job:
            del state.speech_jobs[body.conversation_id]


@router.post("/cancel")
async def cancel(body: SpeechIdentity, request: Request):
    state = request.app.state
    remember(state, body.key, "cancelled")
    job = state.speech_jobs.get(body.conversation_id)
    if job is not None and job.key == body.key:
        await stop_job(job)
        if state.speech_jobs.get(body.conversation_id) is job:
            del state.speech_jobs[body.conversation_id]
    return {**body.model_dump(mode="json"), "cancelled": True}
