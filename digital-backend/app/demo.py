"""MiMo HTTP boundary shared by the demo and realtime orchestration."""

import asyncio
import base64
import binascii
import io
import wave
from contextlib import suppress
from dataclasses import dataclass
from typing import Literal
from uuid import UUID

import httpx2 as httpx
from fastapi import APIRouter, File, Request, UploadFile
from fastapi.responses import Response
from pydantic import BaseModel, Field, field_validator, model_validator

from app.core.config import Settings

MAX_INPUT_AUDIO = 1024 * 1024
MAX_OUTPUT_AUDIO = 16 * 1024 * 1024
PERSONA = (
    "你叫小七，是一位活泼而知性的中文学习伴侣，交流亲切，讲解耐心清晰。"
    "根据当前对话回答追问，不机械追加问候，不编造记忆。"
    "优先遵守用户本轮要求的深度和长度。只要求简短回应时用1至3句回应，"
    "不要主动展开代码、列多个例子、安排教学或追加问题；用户要求详细解释、举例或分步骤时再充分讲清，"
    "不要为了朗读而省略用户要求的内容。复杂内容可分阶段说明，并邀请用户继续追问。"
    "回答控制在4000字以内，接近容量时明确说明本次范围并引导继续，不假装已经讲完。"
)


class DemoError(Exception):
    def __init__(self, code: str, message: str, status: int = 502, retryable: bool = False):
        self.code, self.message, self.status, self.retryable = code, message, status, retryable

    def payload(self):
        return {"code": self.code, "message": self.message, "retryable": self.retryable}


class Message(BaseModel):
    role: Literal["user", "assistant"]
    content: str = Field(min_length=1, max_length=4000)


class TextInput(BaseModel):
    text: str = Field(min_length=1, max_length=4000)

    @field_validator("text")
    @classmethod
    def nonblank(cls, value):
        if not value.strip():
            raise ValueError("文字不能为空")
        return value.strip()


class ChatCancellation(BaseModel):
    conversation_id: UUID
    turn_id: UUID


@dataclass
class HttpTurn:
    turn_id: UUID
    task: asyncio.Task
    cancelled: bool = False


class ChatInput(BaseModel):
    conversation_id: UUID
    turn_id: UUID
    user_text: str = Field(min_length=1, max_length=4000)
    history: list[Message] = Field(default_factory=list, max_length=20)

    @model_validator(mode="after")
    def valid_context(self):
        if not self.user_text.strip() or sum(len(m.content) for m in self.history) > 16000:
            raise ValueError("问题为空或上下文超过限制")
        return self


def validate_wav(data: bytes, *, input_audio: bool = True):
    limit = MAX_INPUT_AUDIO if input_audio else MAX_OUTPUT_AUDIO
    try:
        if not data or len(data) > limit:
            raise ValueError()
        with wave.open(io.BytesIO(data)) as audio:
            channels, width, rate, frames, compression, _ = audio.getparams()
            if compression != "NONE" or width != 2 or channels not in (1, 2) or rate <= 0:
                raise ValueError()
            if frames <= 0 or len(audio.readframes(frames)) != frames * channels * width:
                raise ValueError()
            if input_audio and (channels != 1 or rate != 16000 or frames > 480000):
                raise ValueError()
    except (wave.Error, EOFError, ValueError) as exc:
        raise DemoError(
            "INVALID_AUDIO", "需要有效的 PCM16 单声道 16kHz WAV，最长30秒", 422
        ) from exc


class MiMo:
    def __init__(self, settings: Settings, transport=None):
        self.settings, self.transport = settings, transport

    async def call(self, body):
        key = self.settings.mimo_api_key.get_secret_value().strip()
        if not key:
            raise DemoError("CONFIG_MISSING", "请在服务端 .env 填写 DIGITAL_MIMO_API_KEY", 503)
        try:
            async with (
                asyncio.timeout(60),
                httpx.AsyncClient(timeout=60, transport=self.transport) as client,
            ):
                async with client.stream(
                    "POST",
                    self.settings.mimo_base_url.rstrip("/") + "/chat/completions",
                    headers={"Authorization": f"Bearer {key}"},
                    json={**body, "stream": False},
                ) as response:
                    if response.status_code == 429:
                        raise DemoError("RATE_LIMITED", "MiMo 额度不足或请求受限", 429, True)
                    if response.status_code in (401, 403):
                        raise DemoError("UPSTREAM_AUTH", "MiMo Key 无效或无模型权限")
                    if response.status_code >= 400:
                        raise DemoError("UPSTREAM_ERROR", "MiMo 请求失败", retryable=True)
                    result = bytearray()
                    async for chunk in response.aiter_bytes():
                        result.extend(chunk)
                        if len(result) > 24 * 1024 * 1024:
                            raise DemoError("UPSTREAM_INVALID", "MiMo 返回内容过大")
                    import json

                    return json.loads(result)
        except (httpx.TimeoutException, TimeoutError) as exc:
            raise DemoError("UPSTREAM_TIMEOUT", "MiMo 请求超时，请手动重试", 504, True) from exc
        except httpx.HTTPError as exc:
            raise DemoError("UPSTREAM_NETWORK", "无法连接 MiMo，请检查网络", 502, True) from exc
        except (ValueError, TypeError) as exc:
            raise DemoError("UPSTREAM_INVALID", "MiMo 返回格式无效") from exc

    @staticmethod
    def message(result):
        try:
            message = result["choices"][0]["message"]
            if not isinstance(message, dict):
                raise TypeError()
            return message
        except (KeyError, IndexError, TypeError) as exc:
            raise DemoError("UPSTREAM_INVALID", "MiMo 返回格式无效") from exc

    async def chat(self, question: str, history: list[Message]):
        persona = PERSONA
        if not history:
            persona += (
                "这是本次会话的首次有效交流，自然简短地回应后直接回答问题，不另写固定欢迎词。"
            )
        result = await self.call(
            {
                "model": self.settings.mimo_chat_model,
                "messages": [{"role": "system", "content": persona}]
                + [m.model_dump() for m in history]
                + [{"role": "user", "content": question}],
                "max_completion_tokens": 4096,
            }
        )
        text = self.message(result).get("content")
        finish = result["choices"][0].get("finish_reason")
        if finish not in (None, "stop") or isinstance(text, str) and len(text) > 4000:
            raise DemoError(
                "ANSWER_INCOMPLETE", "回答未完整完成，请缩小问题范围或分步提问", 502, True
            )
        if not isinstance(text, str) or not text.strip():
            raise DemoError("UPSTREAM_INVALID", "MiMo 回答为空")
        return text

    async def transcribe(self, audio: bytes):
        validate_wav(audio)
        result = await self.call(
            {
                "model": self.settings.mimo_asr_model,
                "messages": [
                    {
                        "role": "user",
                        "content": [
                            {
                                "type": "input_audio",
                                "input_audio": {
                                    "data": "data:audio/wav;base64,"
                                    + base64.b64encode(audio).decode(),
                                },
                            }
                        ],
                    }
                ],
                "asr_options": {"language": "zh"},
            }
        )
        text = self.message(result).get("content")
        if not isinstance(text, str) or not text.strip() or len(text) > 4000:
            raise DemoError("EMPTY_TRANSCRIPT", "未识别到有效文字，请重新说话", 422, True)
        return text.strip()

    async def synthesize(self, text: str):
        result = await self.call(
            {
                "model": self.settings.mimo_tts_model,
                "messages": [{"role": "assistant", "content": text}],
                "audio": {"format": "wav", "voice": self.settings.mimo_tts_voice},
            }
        )
        try:
            audio = base64.b64decode(self.message(result)["audio"]["data"], validate=True)
            validate_wav(audio, input_audio=False)
            return audio
        except (KeyError, TypeError, binascii.Error, DemoError) as exc:
            raise DemoError("UPSTREAM_INVALID_AUDIO", "MiMo 未返回有效 WAV 音频") from exc


router = APIRouter(prefix="/api/v1")


@router.get("/health")
def health(request: Request):
    return {
        "status": "ok",
        "mimo_configured": bool(
            request.app.state.mimo.settings.mimo_api_key.get_secret_value().strip()
        ),
    }


@router.post("/chat/respond")
async def respond(body: ChatInput, request: Request):
    active = request.app.state.http_turns
    if (body.conversation_id, body.turn_id) in request.app.state.cancelled_http_turns:
        raise DemoError("TURN_CANCELLED", "本次文字请求已取消", 409)
    # Runtime IDs are unguessable UUIDs; no conversation text is stored server-side.
    if body.conversation_id in active:
        raise DemoError("TURN_BUSY", "当前会话已有请求，请等待或取消", 409)
    current = HttpTurn(
        body.turn_id,
        asyncio.create_task(request.app.state.mimo.chat(body.user_text, body.history)),
    )
    active[body.conversation_id] = current
    try:
        answer = await current.task
        if current.cancelled:
            raise DemoError("TURN_CANCELLED", "本次文字请求已取消", 409)
        return {
            "conversation_id": str(body.conversation_id),
            "turn_id": str(body.turn_id),
            "assistant_text": answer,
        }
    except asyncio.CancelledError:
        if current.cancelled:
            raise DemoError("TURN_CANCELLED", "本次文字请求已取消", 409) from None
        raise
    finally:
        if active.get(body.conversation_id) is current:
            del active[body.conversation_id]


@router.post("/chat/cancel")
async def cancel_chat(body: ChatCancellation, request: Request):
    active = request.app.state.http_turns
    cancelled = request.app.state.cancelled_http_turns
    identity = (body.conversation_id, body.turn_id)
    cancelled[identity] = None
    cancelled.move_to_end(identity)
    if len(cancelled) > 1024:
        cancelled.popitem(last=False)
    current = active.get(body.conversation_id)
    if current is not None and current.turn_id == body.turn_id:
        current.cancelled = True
        if not current.task.cancelling():
            current.task.cancel()
        try:
            with suppress(DemoError):
                await asyncio.shield(current.task)
        except asyncio.CancelledError:
            if not current.task.done():
                raise
        if active.get(body.conversation_id) is current:
            del active[body.conversation_id]
    return {
        "conversation_id": str(body.conversation_id),
        "turn_id": str(body.turn_id),
        "cancelled": True,
    }


@router.post("/speech/transcribe")
async def transcribe(request: Request, file: UploadFile = File(...)):
    data = await file.read(MAX_INPUT_AUDIO + 1)
    await file.close()
    return {"text": await request.app.state.mimo.transcribe(data)}


@router.post("/speech/synthesize")
async def synthesize(body: TextInput, request: Request):
    audio = await request.app.state.mimo.synthesize(body.text)
    return Response(audio, media_type="audio/wav", headers={"Cache-Control": "no-store"})
