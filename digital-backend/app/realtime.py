"""Bounded protocol-v1 connection with a single writer and cancellable turns."""

import asyncio
import json
import re
import struct
from collections.abc import Awaitable, Callable
from contextlib import nullcontext, suppress
from dataclasses import dataclass
from functools import partial
from uuid import UUID, uuid4

from fastapi import APIRouter, WebSocket, WebSocketDisconnect
from fastapi.encoders import jsonable_encoder

from app.agent_harness.runtime import Turn, timeout_error
from app.companion_mood import TurnLease
from app.companion_turn import begin_expression, expressing, publish_turn
from app.demo import (
    ChatInput,
    DemoError,
    answer_turn,
    intent_answer_text,
    log_knowledge_delivery,
    parse_answer_scope,
    route_model,
    validate_answer_scope,
)
from app.intent_routing import decide
from app.knowledge.active_turns import ActiveTurn
from app.speech import render_speech

router = APIRouter()
HEADER = struct.Struct(">4s16sIII")
_LEARNING_REQUEST = re.compile(r"(?:小七[，,\s]*)?(?:请)?带我(?:学习|学)[^？?\n]{0,40}[。！!\s]*")
_LEARNING_EXIT = re.compile(r"(?:小七[，,\s]*)?(?:请)?(?:退出教学|回到自由问答)[。！!\s]*")


@dataclass(frozen=True)
class Outgoing:
    value: dict | bytes
    scope: ActiveTurn | None
    verify: Callable[[], Awaitable[None]] | None = None
    deadline: float | None = None
    receipt: asyncio.Future | None = None
    on_sent: Callable[[], Awaitable[None]] | None = None
    lease: TurnLease | None = None


def command_uuid(value):
    if not isinstance(value, str):
        raise ValueError("UUID fields must be strings")
    return UUID(value)


@dataclass(frozen=True)
class Dictation:
    record_id: UUID
    question_id: UUID
    revision: int

    @classmethod
    def parse(cls, data):
        if (
            not isinstance(data, dict)
            or set(data) != {"record_id", "question_id", "revision"}
            or type(data["revision"]) is not int
            or data["revision"] < 0
        ):
            raise ValueError()
        return cls(
            command_uuid(data["record_id"]), command_uuid(data["question_id"]), data["revision"]
        )

    async def validate(self, socket, scope):
        from app.learning.api import learning_service_for

        service = await learning_service_for(socket)
        record = await service.record(self.record_id)
        if not record["source_available"]:
            raise DemoError("SCOPE_INVALID", "原资料已失效，请重新选择", 409)
        documents = scope["documents"] if scope else []
        if len(documents) != 1 or any(
            str(documents[0].get(field)) != str(record.get(field))
            for field in ("document_id", "parse_version", "chapter_id")
        ):
            raise DemoError("SCOPE_INVALID", "当前资料与考核记录不一致", 409)
        state = record["state"]
        current = (state.get("assessment") or {}).get("current_question") or {}
        if (
            record.get("rules_version") != "2.8"
            or record.get("status") != "active"
            or record["revision"] != self.revision
            or state.get("phase") != "question"
            or str(current.get("id")) != str(self.question_id)
        ):
            raise DemoError("LEARNING_CONFLICT", "当前题目已更新，请重新打开题卡", 409, True)


@router.websocket("/api/v1/realtime")
async def realtime(socket: WebSocket):
    origin = socket.headers.get("origin")
    settings = socket.app.state.mimo.settings
    # The release BFF already validates the normalized origin before routing.
    if not settings.release_origin and origin and origin not in settings.cors_origins:
        await socket.close(code=1008)
        return
    await socket.accept()
    session = str(uuid4())
    conversation = turn = detector = worker = None
    phase = "idle"
    input_seq = output_seq = binary_seq = 0
    seen = set()
    output, incoming = asyncio.Queue(maxsize=8), asyncio.Queue(maxsize=64)
    context = None
    learning = None
    dictation = None
    scope_token = None
    registry = socket.app.state.qa_registry
    sentence_cues = False
    guided_learning = False
    assessment_dictation = False
    intent_routing = False
    intent_context = {}

    async def emit(event, payload=None, *, verify=None, deadline=None, on_sent=None, lease=None):
        nonlocal output_seq
        output_seq += 1
        receipt = (
            asyncio.get_running_loop().create_future()
            if verify is not None or on_sent is not None
            else None
        )
        await asyncio.wait_for(
            output.put(
                Outgoing(
                    {
                        "version": 1,
                        "event": event,
                        "session_id": session,
                        "conversation_id": str(conversation) if conversation else None,
                        "turn_id": str(turn) if turn else None,
                        "seq": output_seq,
                        "payload": payload or {},
                    },
                    scope_token,
                    verify,
                    deadline,
                    receipt,
                    on_sent,
                    lease,
                )
            ),
            5,
        )
        if receipt is not None:
            await receipt

    async def sender():
        async def send(value, *, scoped_answer=False, deadline=None, lease=None):
            if isinstance(value, bytes):
                if UUID(bytes=value[4:20]) == turn:
                    await asyncio.wait_for(socket.send_bytes(value), 5)
            elif value["turn_id"] in (None, str(turn)):
                limit = 5
                if deadline is not None:
                    limit = min(limit, deadline - asyncio.get_running_loop().time())
                if limit <= 0:
                    raise TimeoutError
                async with asyncio.timeout(limit):
                    await socket.send_json(value)
                    if lease is not None:
                        lease.start_delivery()
                if scoped_answer and value["event"] == "llm.done":
                    log_knowledge_delivery(value["turn_id"], "published")
                return True
            return False

        while True:
            outgoing = await output.get()
            value, receipt, lease = outgoing.value, outgoing.receipt, outgoing.lease
            if receipt is not None and receipt.cancelled():
                continue
            published = False
            scoped = outgoing.scope is not None and (
                not isinstance(value, dict) or value.get("event") != "turn.error"
            )
            guard = registry.guard(outgoing.scope) if scoped else nullcontext()
            try:
                async with guard:
                    if outgoing.verify is not None:
                        await outgoing.verify()
                    if receipt is not None and receipt.cancelled():
                        continue
                    if lease is not None:
                        lease.sending = True
                    published = await send(
                        value,
                        scoped_answer=scoped and outgoing.scope.learning_id is None,
                        deadline=outgoing.deadline,
                        lease=lease,
                    )
                if published and outgoing.on_sent is not None:
                    await outgoing.on_sent()
                if receipt is not None and not receipt.done():
                    if published:
                        receipt.set_result(None)
                    else:
                        receipt.set_exception(DemoError("TURN_CANCELLED", "本轮已取消", 409))
            except DemoError as error:
                if receipt is not None and not receipt.done():
                    receipt.set_exception(error)
            except TimeoutError:
                if receipt is None:
                    raise
                if not receipt.done():
                    receipt.set_exception(timeout_error())
            except OSError as error:
                raise WebSocketDisconnect() from error
            finally:
                if lease is not None:
                    lease.sending = False
                    if not published:
                        lease.release()

    async def receiver():
        while True:
            message = await socket.receive()
            if message["type"] == "websocket.disconnect":
                raise WebSocketDisconnect()
            await asyncio.wait_for(incoming.put(message), 5)

    async def cancel():
        nonlocal worker, detector, phase, scope_token
        if phase != "idle" and scope_token is not None and scope_token.learning_id is None:
            log_knowledge_delivery(
                turn, "SCOPE_INVALID" if scope_token.invalid else "TURN_CANCELLED"
            )
        if worker:
            worker.cancel()
            with suppress(asyncio.CancelledError):
                await worker
        worker = detector = None
        phase = "idle"
        while not output.empty():
            output.get_nowait()
        if scope_token is not None:
            registry.unregister(scope_token)
            scope_token = None

    async def scope_deleted(token):
        if scope_token is not token:
            return
        learning_deleted = token.learning_deleted
        await cancel()
        await emit(
            "turn.error",
            {
                "code": "LEARNING_NOT_FOUND" if learning_deleted else "SCOPE_INVALID",
                "message": "学习记录已删除" if learning_deleted else "所选资料已删除，请重新选择",
            },
        )

    async def answer(audio, captured, captured_learning, captured_dictation, captured_intent):
        nonlocal phase, scope_token
        captured_turn, captured_scope = captured.turn_id, captured.scope
        reply_history = captured.history
        harness = None
        lease = None
        source_mode = None
        try:
            text = await socket.app.state.mimo.transcribe(audio)
            if captured_dictation is not None:
                await emit(
                    "asr.final",
                    {"text": text},
                    verify=partial(captured_dictation.validate, socket, captured_scope),
                )
                await emit("turn.completed")
                phase = "idle"
                if scope_token is not None:
                    registry.unregister(scope_token)
                    scope_token = None
                return
            if intent_routing:
                decision = await decide(
                    socket,
                    text,
                    scope=captured_scope,
                    learning=captured_learning,
                    model=route_model(socket.app.state),
                    channel="voice",
                    **captured_intent,
                )
                learning_followup = (
                    decision["action"] == "teach.ask"
                    and decision["decision"] == "open_entry"
                    and captured_learning is not None
                )
                if (
                    decision.get("next")
                    or decision["decision"] != "reply" and not learning_followup
                ):
                    await emit("intent.result", {"text": text, **decision})
                    await emit("turn.completed")
                    if scope_token is not None:
                        registry.unregister(scope_token)
                        scope_token = None
                    phase = "idle"
                    return
                source_mode = decision["constraints"].get("source_mode")
                if source_mode == "general_only":
                    if captured_scope is not None or captured_learning is not None:
                        reply_history = []
                    captured_scope = captured_learning = None
                    if scope_token is not None:
                        registry.unregister(scope_token)
                        scope_token = None
            if captured_scope is not None and captured_learning is None:
                pairs = captured.harness_history or socket.app.state.delivered_proofs.recover(
                    captured.conversation_id, captured_scope, captured.history
                )
                harness = Turn.start(captured_turn, captured.conversation_id, pairs)
            if (
                not intent_routing and captured_learning is not None
                and _LEARNING_EXIT.fullmatch(text.strip())
            ):
                phase = "idle"
                await emit("learning.exit_requested", {"text": text})
                await emit("turn.completed")
                if scope_token is not None:
                    registry.unregister(scope_token)
                    scope_token = None
                return
            if (
                not intent_routing
                and captured_learning is None
                and guided_learning
                and _LEARNING_REQUEST.fullmatch(text.strip())
            ):
                phase = "idle"
                await emit("learning.requested", {"text": text})
                await emit("turn.completed")
                if scope_token is not None:
                    registry.unregister(scope_token)
                    scope_token = None
                return
            await emit("asr.final", {"text": text})
            verify = None
            scene = (
                "self_study" if captured_learning else "document_qa" if captured_scope else "chat"
            )
            expression, lease = await begin_expression(
                socket.app.state,
                captured_turn,
                text,
                scene,
                deadline=harness.deadline if harness is not None else None,
                learning=captured_learning is not None,
            )
            with expressing(expression):
                if captured_learning is None:
                    result = await answer_turn(
                        socket.app,
                        socket,
                        intent_answer_text(text, source_mode),
                        reply_history,
                        captured_scope,
                        captured.retrieval_mode,
                        harness=harness,
                        turn_id=captured_turn,
                        locked_mode=captured.mode_locked,
                    )
                    if harness is not None:
                        verify = partial(
                            validate_answer_scope, socket, captured_scope, deadline=harness.deadline
                        )
                else:
                    from app.learning.api import learning_service_for
                    from app.learning.service import StudyReply

                    service = await learning_service_for(socket)
                    learning_result = await service.react_to_text(
                        record_id=captured_learning["record_id"],
                        revision=captured_learning["revision"],
                        operation_id=captured_turn,
                        text=intent_answer_text(text, source_mode),
                        expected_scope=captured_scope,
                        conversation_id=captured.conversation_id,
                        harness_history=[pair.model_dump() for pair in captured.harness_history],
                    )
                    if isinstance(learning_result, StudyReply):
                        harness, verify = learning_result.turn, learning_result.verify
                        learning_result = learning_result.content
                    result = learning_result["message"]
            answer_text = result["speech_text"]
            payload = {"text": result["assistant_text"]}
            if source_mode == "general_only":
                payload["source_mode"] = source_mode
            if "recall_receipt" in result:
                payload["recall_receipt"] = result["recall_receipt"]
            if captured_scope is not None or captured_learning is not None:
                payload.update(result)
            if captured_learning is not None:
                payload["learning_record"] = jsonable_encoder(learning_result["record"])
                payload["user_text"] = text
                payload["turn_id"] = str(captured_turn)

            async def published():
                record_id = None
                if (
                    captured_learning is not None
                    and learning_result["record"].get("rules_version") == "2.8"
                ):
                    record_id = captured_learning["record_id"]
                await publish_turn(lease, socket.app.state, record_id=record_id, user_text=text)
                if captured_scope is not None and captured_learning is None:
                    socket.app.state.delivered_proofs.remember(
                        captured.conversation_id, captured_scope, text, result
                    )

            deadline = harness.deadline if harness else None
            async with asyncio.timeout_at(deadline):
                await emit(
                    "llm.done",
                    payload,
                    deadline=deadline,
                    verify=verify,
                    on_sent=published,
                    lease=lease,
                )
            if sentence_cues:
                audio, cues = await render_speech(socket.app.state.mimo, answer_text)
            else:
                audio = await socket.app.state.mimo.synthesize(answer_text)
                cues = None
            await emit(
                "tts.segment_start",
                {
                    "segment_id": 1,
                    "format": "wav",
                    "bytes": len(audio),
                    "text": answer_text,
                    **({"cues": cues} if cues is not None else {}),
                },
            )
            for index, start in enumerate(range(0, len(audio), 65536)):
                chunk = audio[start : start + 65536]
                packet = HEADER.pack(b"DP01", captured_turn.bytes, 1, index, len(chunk)) + chunk
                await asyncio.wait_for(output.put(Outgoing(packet, scope_token)), 5)
            await emit("tts.segment_end", {"segment_id": 1})
            phase = "playback"
            await emit("tts.done")
        except DemoError as exc:
            phase = "idle"
            if captured_scope is not None and captured_learning is None:
                log_knowledge_delivery(captured_turn, exc.code)
            await emit("turn.error", exc.payload())
        except (TimeoutError, OSError):
            phase = "idle"
            if captured_scope is not None and captured_learning is None:
                log_knowledge_delivery(captured_turn, "TRANSPORT_TIMEOUT")
            if harness is not None and harness.remaining() <= 0:
                await emit("turn.error", timeout_error().payload())
            else:
                await emit(
                    "turn.error", {"code": "TRANSPORT_TIMEOUT", "message": "传输超时，请重试"}
                )
        finally:
            if lease is not None:
                lease.release()

    sending, receiving = asyncio.create_task(sender()), asyncio.create_task(receiver())
    try:
        while True:
            next_message = asyncio.create_task(incoming.get())
            finished, _ = await asyncio.wait(
                [next_message, sending, receiving], return_when=asyncio.FIRST_COMPLETED
            )
            if sending in finished or receiving in finished:
                next_message.cancel()
                with suppress(asyncio.CancelledError):
                    await next_message
                break
            message = next_message.result()
            try:
                if message.get("bytes") is not None:
                    if phase != "capture":
                        continue
                    data = message["bytes"]
                    if len(data) != 1056:
                        raise ValueError()
                    magic, raw_turn, segment, seq, length = HEADER.unpack(data[:32])
                    if (
                        magic != b"DP01"
                        or UUID(bytes=raw_turn) != turn
                        or segment != 0
                        or seq != binary_seq
                        or length != 1024
                    ):
                        raise ValueError()
                    binary_seq += 1
                    event, audio = detector.push(data[32:])
                    if event == "start":
                        await emit("vad.speech_start")
                    elif event == "noise":
                        await emit("vad.speech_end", {"valid": False})
                    elif event == "end":
                        phase, detector = "processing", None
                        await emit("vad.speech_end", {"valid": True})
                        await emit("turn.input_committed")
                        await emit("capture.pause")
                        worker = asyncio.create_task(
                            answer(audio, context, learning, dictation, intent_context)
                        )
                        if scope_token is not None:
                            scope_token.task = worker
                    continue
                raw = message.get("text", "")
                if len(raw) > 100000:
                    raise ValueError()
                command = json.loads(raw)
                if (
                    not isinstance(command, dict)
                    or type(command.get("version")) is not int
                    or command["version"] != 1
                ):
                    raise ValueError()
                payload = command.get("payload", {})
                if not isinstance(payload, dict) or not isinstance(command.get("event"), str):
                    raise ValueError()
                seq = command["seq"]
                if type(seq) is not int or seq <= input_seq:
                    raise ValueError()
                input_seq = seq
                command_id = command_uuid(command["command_id"])
                if command_id in seen:
                    await emit("command.ack", {"command_id": str(command_id)})
                    continue
                if len(seen) >= 4096:
                    raise DemoError("SESSION_LIMIT", "请重新连接以继续", 422)
                seen.add(command_id)
                event = command["event"]
                if event == "session.init":
                    if conversation is not None:
                        raise ValueError()
                    capabilities = payload.get("capabilities", [])
                    if not isinstance(capabilities, list) or any(
                        not isinstance(value, str) for value in capabilities
                    ):
                        raise ValueError()
                    sentence_cues = "sentence_cues" in capabilities
                    guided_learning = "guided_learning" in capabilities
                    assessment_dictation = "assessment_dictation" in capabilities
                    intent_routing = "intent_routing" in capabilities
                    conversation = command_uuid(command["conversation_id"])
                    await emit(
                        "session.ready",
                        {
                            "sample_rate": 16000,
                            "frame_samples": 512,
                            "encoding": "pcm16le",
                            "tail_ms": 300,
                            "capabilities": [
                                value
                                for value in (
                                    "sentence_cues",
                                    "document_qa",
                                    "guided_learning",
                                    "assessment_dictation",
                                    "intent_routing",
                                )
                                if value in capabilities
                            ],
                        },
                    )
                    continue
                if (
                    command.get("session_id") != session
                    or command_uuid(command["conversation_id"]) != conversation
                ):
                    raise ValueError()
                requested_turn = command_uuid(command["turn_id"])
                if event == "voice.start":
                    if phase != "idle":
                        await emit("command.rejected", {"code": "TURN_BUSY"})
                        continue
                    # Initialization errors belong to this requested turn, not its predecessor.
                    turn = requested_turn
                    phase_hint = payload.get("learning_phase")
                    intent_context = {
                        "learning_phase": phase_hint
                        if isinstance(phase_hint, str) and len(phase_hint) <= 80 else None,
                        "pending_choice": payload.get("pending_choice") is True,
                        "paused_record_id": command_uuid(payload["paused_record_id"])
                        if intent_routing and payload.get("paused_record_id") is not None else None,
                    }
                    learning = payload.get("learning")
                    dictation = None
                    if payload.get("dictation") is not None:
                        if not assessment_dictation or learning is not None:
                            raise ValueError()
                        dictation = Dictation.parse(payload["dictation"])
                    if learning is not None:
                        if (
                            not isinstance(learning, dict)
                            or set(learning) != {"record_id", "revision"}
                            or type(learning["revision"]) is not int
                            or learning["revision"] < 0
                        ):
                            raise ValueError()
                        learning = {
                            "record_id": command_uuid(learning["record_id"]),
                            "revision": learning["revision"],
                        }
                    validated = ChatInput(
                        conversation_id=conversation,
                        turn_id=requested_turn,
                        user_text="语音输入",
                        history=payload.get("history", []),
                        scope=payload.get("scope"),
                        **{
                            key: payload[key]
                            for key in (
                                "retrieval_mode",
                                "retrieval_mode_explicit",
                                "harness_history",
                            )
                            if key in payload
                        },
                    )
                    if validated.scope is not None:
                        validated.scope = parse_answer_scope(validated.scope)
                        scope_token = registry.register(
                            validated.scope,
                            learning_id=(
                                dictation.record_id
                                if dictation is not None
                                else learning["record_id"]
                                if learning
                                else None
                            ),
                        )
                        captured_token = scope_token
                        scope_token.on_invalidate = lambda token=captured_token: (
                            asyncio.create_task(scope_deleted(token))
                        )
                        _, validated.scope = await validate_answer_scope(socket, validated.scope)
                        if scope_token is not captured_token or captured_token.invalid:
                            continue
                    if dictation is not None:
                        await dictation.validate(socket, validated.scope)
                    detector = socket.app.state.voice_factory()
                    context = validated
                    phase, binary_seq = "capture", 0
                    await emit("capture.resume")
                elif requested_turn != turn:
                    await emit("command.ack", {"ignored": True})
                elif event == "voice.stop":
                    if phase == "capture":
                        await cancel()
                        await emit("turn.completed")
                    await emit("command.ack", {"command_id": str(command_id)})
                elif event in ("turn.cancel", "playback.stopped", "playback.finished"):
                    if event == "playback.finished" and phase != "playback":
                        raise ValueError()
                    await cancel()
                    await emit("turn.completed")
                else:
                    raise ValueError()
            except DemoError as exc:
                await cancel()
                await emit("turn.error", exc.payload())
            except (ValueError, TypeError, KeyError):
                await cancel()
                await emit("turn.error", {"code": "INVALID_PROTOCOL", "message": "实时协议无效"})
    except (WebSocketDisconnect, RuntimeError, TimeoutError):
        pass
    finally:
        await cancel()
        for task in (sending, receiving):
            task.cancel()
            with suppress(asyncio.CancelledError, WebSocketDisconnect, RuntimeError, TimeoutError):
                await task
