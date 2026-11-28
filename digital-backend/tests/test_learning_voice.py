from datetime import UTC, datetime
from uuid import UUID, uuid4

from fastapi.testclient import TestClient
from test_demo import wav_bytes
from test_realtime import command

from app.core.config import Settings
from app.main import create_app
from app.realtime import HEADER


def test_voice_dispatches_learning_action_and_speaks_its_returned_text(monkeypatch):
    from app.learning import api

    audio = wav_bytes()
    calls = []
    record_id = uuid4()

    class Service:
        async def react_to_text(
            self,
            record_id,
            revision,
            operation_id,
            text,
            *,
            expected_scope,
            conversation_id,
            harness_history,
        ):
            calls.append(
                (
                    record_id,
                    revision,
                    operation_id,
                    text,
                    expected_scope,
                    conversation_id,
                    harness_history,
                )
            )
            return {
                "record": {
                    "id": record_id,
                    "revision": revision + 1,
                    "updated_at": datetime(2026, 11, 23, tzinfo=UTC),
                },
                "message": {
                    "assistant_text": "公式 $a+b=c$",
                    "speech_text": "公式请看屏幕。",
                    "citations": [],
                },
            }

    class Endpoint:
        def push(self, data):
            return "end", audio

    async def service_for(socket):
        return Service()

    async def transcribe(data):
        return "第2阶段我学完了"

    async def validate_scope(socket, scope):
        return None, scope

    spoken = []

    async def synthesize(text):
        spoken.append(text)
        return audio

    monkeypatch.setattr(api, "learning_service_for", service_for)
    monkeypatch.setattr("app.realtime.validate_answer_scope", validate_scope)
    app = create_app(Settings(_env_file=None))
    app.state.voice_factory = Endpoint
    monkeypatch.setattr(app.state.mimo, "transcribe", transcribe)
    monkeypatch.setattr(app.state.mimo, "synthesize", synthesize)

    @app.post("/test/invalidate-learning")
    async def invalidate_learning():
        async with app.state.qa_registry.lock:
            app.state.qa_registry.invalidate_learning(record_id)
        return {"ok": True}

    conversation, turn = str(uuid4()), str(uuid4())
    scope = {"documents": [{"document_id": str(uuid4()), "parse_version": str(uuid4())}]}
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(
            command("session.init", conversation, capabilities=["sentence_cues", "guided_learning"])
        )
        ready = socket.receive_json()
        assert "guided_learning" in ready["payload"]["capabilities"]
        socket.send_json(
            command(
                "voice.start",
                conversation,
                ready["session_id"],
                turn,
                2,
                learning={"record_id": str(record_id), "revision": 3},
                scope=scope,
            )
        )
        assert socket.receive_json()["event"] == "capture.resume"
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + bytes(1024))
        assert [socket.receive_json()["event"] for _ in range(4)] == [
            "vad.speech_end",
            "turn.input_committed",
            "capture.pause",
            "asr.final",
        ]
        result = socket.receive_json()
        assert result["event"] == "llm.done"
        assert result["payload"]["text"] == "公式 $a+b=c$"
        assert result["payload"]["user_text"] == "第2阶段我学完了"
        assert result["payload"]["turn_id"] == turn
        assert result["payload"]["learning_record"]["revision"] == 4
        assert result["payload"]["learning_record"]["id"] == str(record_id)
        assert result["payload"]["learning_record"]["updated_at"] == "2026-11-23T00:00:00+00:00"
        assert socket.receive_json()["payload"]["text"] == "公式请看屏幕。"
        socket.receive_bytes()
        socket.receive_json()
        socket.receive_json()
        assert client.post("/test/invalidate-learning").status_code == 200
        error = socket.receive_json()
        assert error["event"] == "turn.error"
        assert error["payload"]["code"] == "LEARNING_NOT_FOUND"
    normalized_scope = {"documents": [{**scope["documents"][0], "chapter_id": None}]}
    assert calls == [
        (record_id, 3, UUID(turn), "第2阶段我学完了", normalized_scope, UUID(conversation), [])
    ]
    assert spoken == ["公式请看屏幕。"]


def test_explicit_voice_instruction_opens_learning_without_normal_chat(monkeypatch):
    audio = wav_bytes()

    class Endpoint:
        def push(self, data):
            return "end", audio

    async def transcribe(data):
        return "带我学这一章"

    async def unexpected_chat(*args):
        raise AssertionError("explicit instruction must not call ordinary chat")

    app = create_app(Settings(_env_file=None))
    app.state.voice_factory = Endpoint
    monkeypatch.setattr(app.state.mimo, "transcribe", transcribe)
    monkeypatch.setattr(app.state.text_model, "chat", unexpected_chat)
    conversation, turn = str(uuid4()), str(uuid4())
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation, capabilities=["guided_learning"]))
        session = socket.receive_json()["session_id"]
        socket.send_json(command("voice.start", conversation, session, turn, 2))
        assert socket.receive_json()["event"] == "capture.resume"
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + bytes(1024))
        assert [socket.receive_json()["event"] for _ in range(5)] == [
            "vad.speech_end",
            "turn.input_committed",
            "capture.pause",
            "learning.requested",
            "turn.completed",
        ]


def test_voice_exit_leaves_learning_without_generating_a_reply(monkeypatch):
    audio = wav_bytes()

    class Endpoint:
        def push(self, data):
            return "end", audio

    async def transcribe(data):
        return "回到自由问答"

    async def validate_scope(socket, scope):
        return None, scope

    app = create_app(Settings(_env_file=None))
    app.state.voice_factory = Endpoint
    monkeypatch.setattr(app.state.mimo, "transcribe", transcribe)
    monkeypatch.setattr("app.realtime.validate_answer_scope", validate_scope)
    conversation, turn = str(uuid4()), str(uuid4())
    scope = {"documents": [{"document_id": str(uuid4()), "parse_version": str(uuid4())}]}
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation, capabilities=["guided_learning"]))
        session = socket.receive_json()["session_id"]
        socket.send_json(
            command(
                "voice.start",
                conversation,
                session,
                turn,
                2,
                scope=scope,
                learning={"record_id": str(uuid4()), "revision": 0},
            )
        )
        assert socket.receive_json()["event"] == "capture.resume"
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + bytes(1024))
        assert [socket.receive_json()["event"] for _ in range(5)] == [
            "vad.speech_end",
            "turn.input_committed",
            "capture.pause",
            "learning.exit_requested",
            "turn.completed",
        ]
        assert not app.state.qa_registry._turns
