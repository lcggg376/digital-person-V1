from uuid import UUID, uuid4

from fastapi.testclient import TestClient
from test_demo import wav_bytes
from test_realtime import command

from app.core.config import Settings
from app.demo import ChatInput
from app.main import create_app
from app.realtime import HEADER


def test_retrieval_mode_defaults_to_hybrid_for_old_clients():
    request = ChatInput(conversation_id=uuid4(), turn_id=uuid4(), user_text="你好")
    assert request.retrieval_mode == "hybrid"


def test_voice_rejects_invalid_retrieval_mode():
    app = create_app(Settings(_env_file=None))
    conversation, turn = str(uuid4()), str(uuid4())
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation))
        ready = socket.receive_json()
        socket.send_json(
            command(
                "voice.start", conversation, ready["session_id"], turn, 2, retrieval_mode="unknown"
            )
        )
        assert socket.receive_json()["payload"]["code"] == "INVALID_PROTOCOL"


def test_scoped_http_uses_shared_answer_and_preserves_citations(monkeypatch):
    app = create_app(Settings(_env_file=None))

    class Repository:
        def validate_scope(self, scope):
            return {"valid": True}

    repository = Repository()
    app.state.knowledge_service = type("Service", (), {"repository": repository})()
    document, version = str(uuid4()), str(uuid4())
    scope = {"documents": [{"document_id": document, "parse_version": version}]}
    received = []

    async def answer(mimo, repo, question, history, requested_scope, retrieval_mode, *, turn_id):
        received.append((repo, question, requested_scope, retrieval_mode, turn_id))
        return {
            "assistant_text": "结论（《讲义》第 1 页第 1 段）",
            "speech_text": "结论",
            "citations": [{"document_id": document}],
            "segments": [],
        }

    monkeypatch.setattr("app.knowledge.answer.answer", answer)
    body = {
        "conversation_id": str(uuid4()),
        "turn_id": str(uuid4()),
        "user_text": "请解释",
        "history": [],
        "scope": scope,
        "retrieval_mode": "keyword",
    }
    with TestClient(app) as client:
        response = client.post("/api/v1/chat/respond", json=body)
        assert response.status_code == 200
        assert response.json()["speech_text"] == "结论"
        assert response.json()["citations"] == [{"document_id": document}]
        assert received[0][0] is repository
        assert received[0][2]["documents"][0]["document_id"] == document
        assert received[0][3] == "keyword"
        assert received[0][4] == UUID(body["turn_id"])
        body["retrieval_mode"] = "unknown"
        assert client.post("/api/v1/chat/respond", json=body).status_code == 422
        body["retrieval_mode"] = "hybrid"
        body["scope"] = {"documents": []}
        invalid = client.post("/api/v1/chat/respond", json=body)
        assert invalid.status_code == 422
        assert len(received) == 1


def test_voice_and_text_share_scope_and_speech_omits_citation(monkeypatch):
    app = create_app(Settings(_env_file=None))

    class Repository:
        def validate_scope(self, scope):
            return {"valid": True}

    class Endpoint:
        def push(self, data):
            return "end", b"audio"

    repository = Repository()
    app.state.knowledge_service = type("Service", (), {"repository": repository})()
    app.state.voice_factory = Endpoint
    audio = wav_bytes()
    spoken, calls = [], []

    async def transcribe(value):
        return "请解释"

    async def synthesize(text):
        spoken.append(text)
        return audio

    async def answer(mimo, repo, question, history, scope, retrieval_mode, *, turn_id):
        calls.append((question, scope, retrieval_mode, turn_id))
        return {
            "assistant_text": "结论（《讲义》第 1 页第 1 段）",
            "speech_text": "结论",
            "citations": [{"document_id": scope["documents"][0]["document_id"]}],
            "segments": [],
        }

    app.state.mimo.transcribe = transcribe
    app.state.mimo.synthesize = synthesize
    monkeypatch.setattr("app.knowledge.answer.answer", answer)
    document, version, conversation, turn = (str(uuid4()) for _ in range(4))
    scope = {"documents": [{"document_id": document, "parse_version": version}]}
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation, capabilities=["document_qa"]))
        ready = socket.receive_json()
        assert "document_qa" in ready["payload"]["capabilities"]
        socket.send_json(
            command(
                "voice.start",
                conversation,
                ready["session_id"],
                turn,
                2,
                scope=scope,
                retrieval_mode="vector",
            )
        )
        assert socket.receive_json()["event"] == "capture.resume"
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + b"\0" * 1024)
        events = [socket.receive_json() for _ in range(6)]
        result = next(event for event in events if event["event"] == "llm.done")["payload"]
        assert result["citations"][0]["document_id"] == document
        assert result["text"].startswith("结论（")
        assert spoken == ["结论"]
        assert calls[0][0] == "请解释"
        assert calls[0][1]["documents"][0]["document_id"] == document
        assert calls[0][2] == "vector"
        assert calls[0][3] == UUID(turn)
