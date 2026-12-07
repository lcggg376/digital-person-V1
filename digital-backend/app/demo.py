"""Text and voice model transports shared by HTTP and realtime conversations."""

import asyncio
import base64
import binascii
import io
import json
import logging
import wave
from contextlib import nullcontext, suppress
from dataclasses import dataclass
from inspect import isawaitable
from typing import Literal
from uuid import UUID

import httpx2 as httpx
from fastapi import APIRouter, File, Request, UploadFile
from fastapi.responses import JSONResponse, Response
from pydantic import BaseModel, Field, field_validator, model_validator

from app.agent_harness.history import HistoryPair
from app.companion_turn import (
    begin_expression,
    current_expression,
    expressing,
    memory_reply,
    publish_turn,
)
from app.core.config import Settings
from app.intent_routing import IntentInput, decide

MAX_INPUT_AUDIO = 1024 * 1024
MAX_OUTPUT_AUDIO = 16 * 1024 * 1024
CHAT_CONTRACT = (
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
    scoped: bool = False


class ScopedResponse(JSONResponse):
    def __init__(
        self,
        content,
        lock,
        publisher,
        *,
        deadline=None,
        complete=None,
    ):
        super().__init__(content)
        self.lock, self.publisher, self.deadline = lock, publisher, deadline
        self.complete = complete

    async def __call__(self, scope, receive, send):
        delivery = "delivery_failed"
        started = False

        async def track(message):
            nonlocal started
            started = True
            await send(message)

        try:
            async with asyncio.timeout_at(self.deadline), self.lock or nullcontext():
                try:
                    await self.publisher()
                except DemoError as error:
                    delivery = error.code
                    async with asyncio.timeout(5):
                        await _chat_error_response(error)(scope, receive, track)
                else:
                    async with asyncio.timeout(5):
                        await super().__call__(scope, receive, track)
                    delivery = "published"
        except TimeoutError:
            if started or self.deadline is None:
                raise
            from app.agent_harness.runtime import timeout_error

            error = timeout_error()
            delivery = error.code
            await _chat_error_response(error)(scope, receive, send)
        finally:
            if self.complete is not None:
                completed = self.complete(delivery)
                if isawaitable(completed):
                    await completed


class ScopedChatResponse(ScopedResponse):
    def __init__(
        self,
        content,
        registry,
        token,
        current,
        active,
        conversation_id,
        *,
        revalidate=None,
        deadline=None,
        on_published=None,
        on_finished=None,
    ):
        async def verify():
            if revalidate is not None and not token.invalid and not current.cancelled:
                await revalidate()
            if token.invalid:
                raise DemoError("SCOPE_INVALID", "所选资料已删除，请重新选择", 409)
            if current.cancelled:
                raise DemoError("TURN_CANCELLED", "本次文字请求已取消", 409)

        async def complete(delivery):
            try:
                if delivery == "published" and on_published is not None:
                    await on_published()
            finally:
                if on_finished is not None:
                    on_finished()
                log_knowledge_delivery(current.turn_id, delivery)
                registry.unregister(token)
                if active.get(conversation_id) is current:
                    del active[conversation_id]

        super().__init__(content, registry.lock, verify, deadline=deadline, complete=complete)


def _chat_error_response(error):
    return JSONResponse({"error": error.payload()}, status_code=error.status)


def log_knowledge_delivery(turn_id, status):
    logging.getLogger("uvicorn.error.knowledge").info(
        "knowledge_delivery turn_id=%s state=%s", turn_id, status
    )


class ChatInput(BaseModel):
    conversation_id: UUID
    turn_id: UUID
    user_text: str = Field(min_length=1, max_length=4000)
    history: list[Message] = Field(default_factory=list, max_length=20)
    scope: dict | None = None
    source_mode: Literal["material_only", "general_only"] | None = None
    retrieval_mode: Literal["vector", "keyword", "hybrid"] = "hybrid"
    retrieval_mode_explicit: bool | None = None
    harness_history: list[HistoryPair] = Field(default_factory=list, max_length=3)

    @property
    def mode_locked(self):
        if self.retrieval_mode_explicit is not None:
            return self.retrieval_mode_explicit or self.retrieval_mode != "hybrid"
        return "retrieval_mode" in self.model_fields_set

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


class _ChatCompletions:
    def __init__(self, settings, transport, provider, key_name, secret, url):
        self.settings, self.transport = settings, transport
        self.provider, self.key_name = provider, key_name
        self.secret, self.url = secret, url

    async def call(self, body):
        key = self.secret.get_secret_value().strip()
        if not key:
            raise DemoError("CONFIG_MISSING", f"请在服务端 .env 填写 {self.key_name}", 503)
        try:
            async with (
                asyncio.timeout(60),
                httpx.AsyncClient(timeout=60, transport=self.transport) as client,
            ):
                async with client.stream(
                    "POST",
                    self.url.rstrip("/") + "/chat/completions",
                    headers={"Authorization": f"Bearer {key}"},
                    json={**body, "stream": False},
                ) as response:
                    if response.status_code == 429:
                        raise DemoError(
                            "RATE_LIMITED", f"{self.provider} 额度不足或请求受限", 429, True
                        )
                    if response.status_code in (401, 403):
                        raise DemoError("UPSTREAM_AUTH", f"{self.provider} Key 无效或无模型权限")
                    if response.status_code >= 400:
                        raise DemoError(
                            "UPSTREAM_ERROR", f"{self.provider} 请求失败", retryable=True
                        )
                    result = bytearray()
                    async for chunk in response.aiter_bytes():
                        result.extend(chunk)
                        if len(result) > 24 * 1024 * 1024:
                            raise DemoError("UPSTREAM_INVALID", f"{self.provider} 返回内容过大")
                    return json.loads(result)
        except (httpx.TimeoutException, TimeoutError) as exc:
            raise DemoError(
                "UPSTREAM_TIMEOUT", f"{self.provider} 请求超时，请手动重试", 504, True
            ) from exc
        except httpx.HTTPError as exc:
            raise DemoError(
                "UPSTREAM_NETWORK", f"无法连接 {self.provider}，请检查网络", 502, True
            ) from exc
        except (ValueError, TypeError) as exc:
            raise DemoError("UPSTREAM_INVALID", f"{self.provider} 返回格式无效") from exc

    @staticmethod
    def message(result):
        try:
            message = result["choices"][0]["message"]
            if not isinstance(message, dict):
                raise TypeError()
            return message
        except (KeyError, IndexError, TypeError) as exc:
            raise DemoError("UPSTREAM_INVALID", "模型返回格式无效") from exc


class DeepSeekText(_ChatCompletions):
    def __init__(self, settings: Settings, transport=None):
        super().__init__(
            settings,
            transport,
            "DeepSeek",
            "DIGITAL_DEEPSEEK_API_KEY",
            settings.deepseek_api_key,
            settings.deepseek_base_url,
        )

    async def chat(self, question: str, history: list[Message]):
        from app.companion_turn import expression_for

        expression = current_expression() or expression_for("chat")
        contract = CHAT_CONTRACT
        if not history:
            contract += (
                "这是本次会话的首次有效交流，自然简短地回应后直接回答问题，不另写固定欢迎词。"
            )
        messages = [{"role": "system", "content": expression.prompt(contract)}]
        messages.extend(m.model_dump() for m in history)
        messages.append({"role": "user", "content": question})
        for _ in range(2):
            result = await self.call(
                {
                    "model": self.settings.deepseek_model,
                    "messages": messages,
                    "max_tokens": 4096,
                    "thinking": {"type": "disabled"},
                }
            )
            text = self.message(result).get("content")
            finish = result["choices"][0].get("finish_reason")
            if finish not in (None, "stop") or isinstance(text, str) and len(text) > 4000:
                raise DemoError(
                    "ANSWER_INCOMPLETE", "回答未完整完成，请缩小问题范围或分步提问", 502, True
                )
            if not isinstance(text, str) or not text.strip():
                raise DemoError("UPSTREAM_INVALID", "DeepSeek 回答为空")
            if not expression.blocked(text):
                return text
            messages[0]["content"] += expression.rewrite(text)
        raise DemoError("EXPRESSION_BLOCKED", "小七暂时无法组织这条回复，请换个问法", 502, True)

    async def complete_intent(self, prompt, payload):
        response = await self.call({
            "model": self.settings.deepseek_model,
            "messages": [
                {"role": "system", "content": prompt},
                {"role": "user", "content": json.dumps(payload, ensure_ascii=False)},
            ],
            "response_format": {"type": "json_object"},
            "max_tokens": 300,
            "thinking": {"type": "disabled"},
        })
        return json.loads(self.message(response).get("content") or "{}")


class MiMo(_ChatCompletions):
    def __init__(self, settings: Settings, transport=None):
        super().__init__(
            settings,
            transport,
            "MiMo",
            "DIGITAL_MIMO_API_KEY",
            settings.mimo_api_key,
            settings.mimo_base_url,
        )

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


def route_model(state):
    if state.settings.intent_model_enabled:
        return state.text_model.complete_intent
    return None


def intent_answer_text(text, source_mode):
    if source_mode == "material_only":
        return f"{text}\n（仅依据资料回答，不补充一般知识。）"
    return text


def parse_answer_scope(scope):
    from pydantic import ValidationError

    from app.knowledge.api import Scope

    try:
        scope = Scope.model_validate(scope).model_dump(mode="json")
    except ValidationError as error:
        raise DemoError("SCOPE_INVALID", "资料范围无效，请重新选择", 422) from error
    return scope


async def validate_answer_scope(request, scope, *, deadline=None):
    from app.knowledge.answer import _run_local
    from app.knowledge.api import service

    try:
        async with asyncio.timeout_at(deadline):
            scope = parse_answer_scope(scope)
            current = await _run_local(service, request)
            await _run_local(current.repository.validate_scope, scope)
    except TimeoutError:
        from app.agent_harness.runtime import timeout_error

        raise timeout_error() from None
    return current.repository, scope


async def answer_turn(
    app,
    request,
    question,
    history,
    scope,
    retrieval_mode="hybrid",
    *,
    harness,
    turn_id=None,
    locked_mode=False,
):
    expression = current_expression()
    if scope is None:
        if turn_id is not None and (
            recall := await memory_reply(app.state, turn_id, question, expression)
        ):
            return recall
        text = await app.state.text_model.chat(question, history)
        if expression is not None and expression.blocked(text):
            raise DemoError("EXPRESSION_BLOCKED", "小七暂时无法组织这条回复，请换个问法", 502, True)
        return {"assistant_text": text, "speech_text": text}
    from app.agent_harness.runtime import answer

    current_repository, scope = await validate_answer_scope(
        request, scope, deadline=harness.deadline
    )
    if recall := await memory_reply(app.state, harness.turn_id, question, expression, scoped=True):
        return recall
    return await answer(
        app.state.harness_provider,
        app.state.harness_key,
        current_repository,
        question.strip(),
        scope,
        harness,
        mode=retrieval_mode,
        locked=locked_mode,
    )


@router.get("/health")
def health(request: Request):
    return {
        "status": "ok",
        "deepseek_configured": bool(
            request.app.state.settings.deepseek_api_key.get_secret_value().strip()
        ),
        "mimo_configured": bool(
            request.app.state.mimo.settings.mimo_api_key.get_secret_value().strip()
        ),
    }


@router.post("/chat/intent")
async def route_chat(body: IntentInput, request: Request):
    if not body.user_text.strip():
        raise DemoError("INVALID_REQUEST", "文字不能为空", 422)
    return await decide(
        request,
        body.user_text,
        scope=parse_answer_scope(body.scope) if body.scope is not None else None,
        learning=body.learning.model_dump() if body.learning is not None else None,
        paused_record_id=body.paused_record_id,
        learning_phase=body.learning_phase,
        pending_choice=body.pending_choice,
        model=route_model(request.app.state),
    )


@router.post("/chat/respond")
async def respond(body: ChatInput, request: Request):
    from app.agent_harness.runtime import Turn

    active = request.app.state.http_turns
    if (body.conversation_id, body.turn_id) in request.app.state.cancelled_http_turns:
        raise DemoError("TURN_CANCELLED", "本次文字请求已取消", 409)
    # Runtime IDs are unguessable UUIDs; no conversation text is stored server-side.
    if body.conversation_id in active:
        raise DemoError("TURN_BUSY", "当前会话已有请求，请等待或取消", 409)
    scope = (
        parse_answer_scope(body.scope)
        if body.scope is not None and body.source_mode != "general_only"
        else None
    )
    if body.source_mode == "material_only" and scope is None:
        raise DemoError("SCOPE_REQUIRED", "请先选择回答要依据的资料", 422)
    reply_history = body.history
    if body.source_mode == "general_only" and body.scope is not None:
        reply_history = []
    registry = request.app.state.qa_registry
    harness = None
    proofs = request.app.state.delivered_proofs
    if scope is not None:
        history = body.harness_history or proofs.recover(body.conversation_id, scope, body.history)
        harness = Turn.start(body.turn_id, body.conversation_id, history)
    token = registry.register(scope) if scope is not None else None
    lease = None

    async def produce():
        nonlocal lease
        expression, lease = await begin_expression(
            request.app.state,
            body.turn_id,
            body.user_text,
            "document_qa" if scope is not None else "chat",
            deadline=harness.deadline if harness is not None else None,
        )
        with expressing(expression):
            return await answer_turn(
                request.app,
                request,
                intent_answer_text(body.user_text, body.source_mode),
                reply_history,
                scope,
                body.retrieval_mode,
                harness=harness,
                turn_id=body.turn_id,
                locked_mode=body.mode_locked,
            )

    current = HttpTurn(
        body.turn_id,
        asyncio.create_task(produce()),
        scoped=token is not None,
    )
    if token is not None:
        token.task = current.task
    active[body.conversation_id] = current
    response_owns_cleanup = False
    try:
        result = await current.task
        if current.cancelled:
            raise DemoError("TURN_CANCELLED", "本次文字请求已取消", 409)
        response = {
            "conversation_id": str(body.conversation_id),
            "turn_id": str(body.turn_id),
            "assistant_text": result["assistant_text"],
            **({"recall_receipt": result["recall_receipt"]} if "recall_receipt" in result else {}),
        }

        async def published():
            await publish_turn(lease, request.app.state)
            if token is not None:
                proofs.remember(body.conversation_id, scope, body.user_text, result)

        if token is not None:
            response.update(result)
            deadline = harness.deadline

            async def revalidate():
                await validate_answer_scope(request, scope, deadline=deadline)

            scoped_response = ScopedChatResponse(
                response,
                registry,
                token,
                current,
                active,
                body.conversation_id,
                revalidate=revalidate,
                deadline=deadline,
                on_published=published,
                on_finished=lease.release,
            )
            response_owns_cleanup = True
            return scoped_response

        async def verify_plain():
            if current.cancelled:
                raise DemoError("TURN_CANCELLED", "本次文字请求已取消", 409)

        async def complete_plain(delivery):
            try:
                if delivery == "published":
                    await published()
            finally:
                lease.release()
                if active.get(body.conversation_id) is current:
                    del active[body.conversation_id]

        response_owns_cleanup = True
        return ScopedResponse(response, None, verify_plain, complete=complete_plain)
    except asyncio.CancelledError:
        if token is not None and token.invalid:
            log_knowledge_delivery(body.turn_id, "SCOPE_INVALID")
            raise DemoError("SCOPE_INVALID", "所选资料已删除，请重新选择", 409) from None
        if current.cancelled:
            if token is not None:
                log_knowledge_delivery(body.turn_id, "TURN_CANCELLED")
            raise DemoError("TURN_CANCELLED", "本次文字请求已取消", 409) from None
        raise
    except DemoError as error:
        if token is not None:
            log_knowledge_delivery(body.turn_id, error.code)
        raise
    finally:
        if lease is not None and not response_owns_cleanup:
            lease.release()
        if token is not None and not response_owns_cleanup:
            registry.unregister(token)
        if not response_owns_cleanup and active.get(body.conversation_id) is current:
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
        if current.scoped:
            async with request.app.state.qa_registry.lock:
                pass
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
