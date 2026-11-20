"""Bounded protocol-v1 connection with a single writer and cancellable turns."""

import asyncio
import json
import struct
from contextlib import suppress
from uuid import UUID, uuid4

from fastapi import APIRouter, WebSocket, WebSocketDisconnect

from app.demo import ChatInput, DemoError
from app.speech import render_speech

router = APIRouter()
HEADER = struct.Struct(">4s16sIII")


def command_uuid(value):
    if not isinstance(value, str):
        raise ValueError("UUID fields must be strings")
    return UUID(value)


@router.websocket("/api/v1/realtime")
async def realtime(socket: WebSocket):
    origin = socket.headers.get("origin")
    if origin and origin not in socket.app.state.mimo.settings.cors_origins:
        await socket.close(code=1008)
        return
    await socket.accept()
    session = str(uuid4())
    conversation = turn = detector = worker = None
    phase = "idle"
    input_seq = output_seq = binary_seq = 0
    seen = set()
    output, incoming = asyncio.Queue(maxsize=8), asyncio.Queue(maxsize=64)
    context = []
    sentence_cues = False

    async def emit(event, payload=None):
        nonlocal output_seq
        output_seq += 1
        await asyncio.wait_for(
            output.put(
                {
                    "version": 1,
                    "event": event,
                    "session_id": session,
                    "conversation_id": str(conversation) if conversation else None,
                    "turn_id": str(turn) if turn else None,
                    "seq": output_seq,
                    "payload": payload or {},
                }
            ),
            5,
        )

    async def sender():
        while True:
            value = await output.get()
            if isinstance(value, bytes):
                if UUID(bytes=value[4:20]) == turn:
                    await asyncio.wait_for(socket.send_bytes(value), 5)
            elif value["turn_id"] in (None, str(turn)):
                await asyncio.wait_for(socket.send_json(value), 5)

    async def receiver():
        while True:
            message = await socket.receive()
            if message["type"] == "websocket.disconnect":
                raise WebSocketDisconnect()
            await asyncio.wait_for(incoming.put(message), 5)

    async def cancel():
        nonlocal worker, detector, phase
        if worker:
            worker.cancel()
            with suppress(asyncio.CancelledError):
                await worker
        worker = detector = None
        phase = "idle"
        while not output.empty():
            output.get_nowait()

    async def answer(audio, captured_turn, history):
        nonlocal phase
        try:
            text = await socket.app.state.mimo.transcribe(audio)
            await emit("asr.final", {"text": text})
            answer_text = await socket.app.state.mimo.chat(text, history)
            await emit("llm.done", {"text": answer_text})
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
                await asyncio.wait_for(output.put(packet), 5)
            await emit("tts.segment_end", {"segment_id": 1})
            phase = "playback"
            await emit("tts.done")
        except DemoError as exc:
            phase = "idle"
            await emit("turn.error", exc.payload())
        except (TimeoutError, OSError):
            phase = "idle"
            await emit("turn.error", {"code": "TRANSPORT_TIMEOUT", "message": "传输超时，请重试"})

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
                        worker = asyncio.create_task(answer(audio, turn, context))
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
                    conversation = command_uuid(command["conversation_id"])
                    await emit(
                        "session.ready",
                        {
                            "sample_rate": 16000,
                            "frame_samples": 512,
                            "encoding": "pcm16le",
                            "tail_ms": 300,
                            "capabilities": ["sentence_cues"] if sentence_cues else [],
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
                    validated = ChatInput(
                        conversation_id=conversation,
                        turn_id=requested_turn,
                        user_text="语音输入",
                        history=payload.get("history", []),
                    )
                    detector = socket.app.state.voice_factory()
                    context = validated.history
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
