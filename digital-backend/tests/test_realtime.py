import base64
import json
from uuid import UUID, uuid4

import httpx2 as httpx
import pytest
from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect
from test_demo import wav_bytes

from app.core.config import Settings
from app.main import create_app
from app.realtime import HEADER


def command(event, conversation, session=None, turn=None, seq=1, **payload):
    return {
        "version": 1,
        "event": event,
        "session_id": session,
        "conversation_id": conversation,
        "turn_id": turn,
        "seq": seq,
        "command_id": str(uuid4()),
        "payload": payload,
    }


def test_handshake_rejects_bad_version_and_origin():
    with TestClient(create_app(Settings(_env_file=None))) as client:
        with client.websocket_connect("/api/v1/realtime") as socket:
            socket.send_json({"version": 2})
            assert socket.receive_json()["payload"]["code"] == "INVALID_PROTOCOL"
            socket.send_json(command("session.init", str(uuid4())))
            assert socket.receive_json()["event"] == "session.ready"
        with pytest.raises(WebSocketDisconnect):
            with client.websocket_connect(
                "/api/v1/realtime", headers={"Origin": "https://other.test"}
            ):
                pass


def test_realtime_three_turns_waits_for_real_playback_completion():
    audio = wav_bytes()
    called = []

    def upstream(request):
        model = json.loads(request.content)["model"]
        called.append(model)
        message = (
            {"audio": {"data": base64.b64encode(audio).decode()}}
            if model.endswith("tts")
            else {"content": "你好"}
        )
        return httpx.Response(200, json={"choices": [{"message": message}]})

    class Endpoint:
        def push(self, data):
            return "end", audio

    app = create_app(Settings(_env_file=None, mimo_api_key="test", deepseek_api_key="test"))
    app.state.mimo.transport = httpx.MockTransport(upstream)
    app.state.text_model.transport = httpx.MockTransport(upstream)
    app.state.voice_factory = Endpoint
    conversation, seq = str(uuid4()), 1
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation, seq=seq))
        session = socket.receive_json()["session_id"]
        for _ in range(3):
            turn = str(uuid4())
            seq += 1
            socket.send_json(command("voice.start", conversation, session, turn, seq))
            assert socket.receive_json()["event"] == "capture.resume"
            packet = HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + b"\0" * 1024
            socket.send_bytes(packet)
            assert [socket.receive_json()["event"] for _ in range(6)] == [
                "vad.speech_end",
                "turn.input_committed",
                "capture.pause",
                "asr.final",
                "llm.done",
                "tts.segment_start",
            ]
            returned = socket.receive_bytes()
            assert returned[32:] == audio
            assert HEADER.unpack(returned[:32])[1] == UUID(turn).bytes
            assert socket.receive_json()["event"] == "tts.segment_end"
            assert socket.receive_json()["event"] == "tts.done"
            # Provider has completed, but the server must still reject a new turn.
            seq += 1
            socket.send_json(command("voice.start", conversation, session, str(uuid4()), seq))
            assert socket.receive_json()["payload"]["code"] == "TURN_BUSY"
            seq += 1
            socket.send_json(command("playback.finished", conversation, session, turn, seq))
            assert socket.receive_json()["event"] == "turn.completed"
    assert len(called) == 9


def test_bad_binary_frame_releases_turn_and_does_not_call_models():
    class Silent:
        def push(self, data):
            return None, None

    app = create_app(Settings(_env_file=None))
    app.state.voice_factory = Silent
    conversation, turn = str(uuid4()), str(uuid4())
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation))
        session = socket.receive_json()["session_id"]
        socket.send_json(command("voice.start", conversation, session, turn, 2))
        assert socket.receive_json()["event"] == "capture.resume"
        socket.send_bytes(b"wrong size")
        assert socket.receive_json()["payload"]["code"] == "INVALID_PROTOCOL"
        socket.send_json(command("voice.start", conversation, session, str(uuid4()), 3))
        assert socket.receive_json()["event"] == "capture.resume"


def test_sentence_capability_returns_cues_but_waits_for_whole_playback():
    audio = wav_bytes()

    def upstream(request):
        body = json.loads(request.content)
        message = (
            {"audio": {"data": base64.b64encode(audio).decode()}}
            if body["model"].endswith("tts")
            else {"content": "你好。学习 Python！"}
        )
        return httpx.Response(200, json={"choices": [{"message": message}]})

    class Endpoint:
        def push(self, data):
            return "end", audio

    app = create_app(Settings(_env_file=None, mimo_api_key="test", deepseek_api_key="test"))
    app.state.mimo.transport = httpx.MockTransport(upstream)
    app.state.text_model.transport = httpx.MockTransport(upstream)
    app.state.voice_factory = Endpoint
    conversation, turn = str(uuid4()), str(uuid4())
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation, capabilities=["sentence_cues"]))
        ready = socket.receive_json()
        assert ready["payload"]["capabilities"] == ["sentence_cues"]
        session = ready["session_id"]
        socket.send_json(command("voice.start", conversation, session, turn, 2))
        assert socket.receive_json()["event"] == "capture.resume"
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + bytes(1024))
        for _ in range(5):
            socket.receive_json()
        segment = socket.receive_json()
        assert segment["event"] == "tts.segment_start"
        assert segment["payload"]["cues"] == [
            {"index": 0, "text": "你好。", "start_ms": 0, "end_ms": 100},
            {"index": 1, "text": "学习 Python！", "start_ms": 100, "end_ms": 200},
        ]
        socket.receive_bytes()
        assert socket.receive_json()["event"] == "tts.segment_end"
        assert socket.receive_json()["event"] == "tts.done"
        socket.send_json(command("voice.start", conversation, session, str(uuid4()), 3))
        assert socket.receive_json()["payload"]["code"] == "TURN_BUSY"
        socket.send_json(command("playback.finished", conversation, session, turn, 4))
        assert socket.receive_json()["event"] == "turn.completed"


@pytest.mark.parametrize("fault", ["sequence", "turn", "length"])
def test_realtime_rejects_corrupt_audio_and_recovers(fault):
    class Silent:
        def push(self, data):
            return None, None

    app = create_app(Settings(_env_file=None))
    app.state.voice_factory = Silent
    conversation, turn = str(uuid4()), uuid4()
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation))
        session = socket.receive_json()["session_id"]
        socket.send_json(command("voice.start", conversation, session, str(turn), 2))
        assert socket.receive_json()["event"] == "capture.resume"
        packet = HEADER.pack(
            b"DP01",
            (uuid4() if fault == "turn" else turn).bytes,
            0,
            1 if fault == "sequence" else 0,
            5 if fault == "length" else 1024,
        )
        socket.send_bytes(packet + bytes(1024))
        assert socket.receive_json()["payload"]["code"] == "INVALID_PROTOCOL"
        socket.send_json(command("voice.start", conversation, session, str(uuid4()), 3))
        assert socket.receive_json()["event"] == "capture.resume"
