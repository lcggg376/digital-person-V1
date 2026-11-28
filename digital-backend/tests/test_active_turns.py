import asyncio
import threading
from uuid import UUID, uuid4

import httpx2 as httpx
import pytest
from fastapi.testclient import TestClient
from test_realtime import command

from app.demo import DemoError
from app.knowledge.active_turns import ActiveTurns
from app.main import create_app
from app.realtime import HEADER


def test_invalidation_cancels_only_matching_scopes_and_rejects_publication():
    async def scenario():
        registry = ActiveTurns()
        document, other = uuid4(), uuid4()
        cancelled = asyncio.Event()

        async def pending():
            try:
                await asyncio.Future()
            finally:
                cancelled.set()

        task = asyncio.create_task(pending())
        await asyncio.sleep(0)
        token = registry.register({"documents": [{"document_id": str(document)}]}, task)
        unaffected = registry.register({"documents": [{"document_id": str(other)}]})
        async with registry.lock:
            registry.invalidate(document)
        await asyncio.wait_for(cancelled.wait(), 1)
        assert token.invalid and not unaffected.invalid
        with pytest.raises(DemoError, match="所选资料已删除"):
            async with registry.guard(token):
                pass
        async with registry.guard(unaffected):
            pass
        registry.unregister(token)
        registry.unregister(unaffected)

    asyncio.run(scenario())


@pytest.mark.parametrize("cleanup_pending", [False, True])
def test_deleting_scope_during_http_generation_rejects_late_result(monkeypatch, cleanup_pending):
    async def scenario():
        from app import demo

        document, version = uuid4(), uuid4()
        entered = asyncio.Event()
        cancelled = asyncio.Event()

        async def delayed_answer(*args, **kwargs):
            entered.set()
            try:
                await asyncio.Future()
            finally:
                cancelled.set()

        class Repository:
            def delete(self, identity):
                assert identity == document

        class Service:
            repository = Repository()

            def cleanup(self, identity):
                return {"id": str(identity), "cleanup_pending": cleanup_pending}

        monkeypatch.setattr(demo, "answer_turn", delayed_answer)
        app = create_app()
        app.state.knowledge_service = Service()
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            body = {
                "conversation_id": str(uuid4()),
                "turn_id": str(uuid4()),
                "user_text": "解释资料",
                "history": [],
                "scope": {
                    "documents": [{"document_id": str(document), "parse_version": str(version)}]
                },
            }
            pending = asyncio.create_task(client.post("/api/v1/chat/respond", json=body))
            await asyncio.wait_for(entered.wait(), 2)
            deleted = await client.delete(f"/api/v1/knowledge/documents/{document}")
            result = await asyncio.wait_for(pending, 2)
            assert deleted.status_code == 200
            assert deleted.json()["cleanup_pending"] is cleanup_pending
            assert cancelled.is_set()
            assert result.status_code == 409
            assert result.json()["error"]["code"] == "SCOPE_INVALID"
            assert "assistant_text" not in result.json()

    asyncio.run(scenario())


def test_failed_deletion_does_not_cancel_an_active_scoped_answer(monkeypatch):
    async def scenario():
        from app import demo

        document, version = uuid4(), uuid4()
        entered, release = asyncio.Event(), asyncio.Event()

        async def delayed_answer(*args, **kwargs):
            entered.set()
            await release.wait()
            return {"assistant_text": "有效回答", "citations": []}

        class Repository:
            def validate_scope(self, scope):
                return scope

            def delete(self, identity):
                raise DemoError("DELETE_FAILED", "删除失败", 503, True)

        class Service:
            repository = Repository()

            def cleanup(self, identity):
                raise AssertionError("cleanup cannot run after a failed deletion")

        monkeypatch.setattr(demo, "answer_turn", delayed_answer)
        app = create_app()
        app.state.knowledge_service = Service()
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            body = {
                "conversation_id": str(uuid4()),
                "turn_id": str(uuid4()),
                "user_text": "解释资料",
                "scope": {
                    "documents": [{"document_id": str(document), "parse_version": str(version)}]
                },
            }
            pending = asyncio.create_task(client.post("/api/v1/chat/respond", json=body))
            await asyncio.wait_for(entered.wait(), 2)
            try:
                deletion = await client.delete(f"/api/v1/knowledge/documents/{document}")
                assert deletion.status_code == 503
                assert not pending.done()
            finally:
                release.set()
            result = await asyncio.wait_for(pending, 2)
            assert result.status_code == 200
            assert result.json()["assistant_text"] == "有效回答"

    asyncio.run(scenario())


def test_cancel_while_scoped_result_waits_for_publication_lock(monkeypatch):
    async def scenario():
        from app import demo

        entered, release = asyncio.Event(), asyncio.Event()

        async def delayed_answer(*args, **kwargs):
            entered.set()
            await release.wait()
            return {"assistant_text": "旧回答", "citations": []}

        monkeypatch.setattr(demo, "answer_turn", delayed_answer)
        app = create_app()
        body = {
            "conversation_id": str(uuid4()),
            "turn_id": str(uuid4()),
            "user_text": "解释资料",
            "scope": {"documents": [{"document_id": str(uuid4()), "parse_version": str(uuid4())}]},
        }
        identity = {key: body[key] for key in ("conversation_id", "turn_id")}
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            pending = asyncio.create_task(client.post("/api/v1/chat/respond", json=body))
            await asyncio.wait_for(entered.wait(), 2)
            async with app.state.qa_registry.lock:
                release.set()
                current = app.state.http_turns[UUID(body["conversation_id"])]
                await asyncio.wait_for(asyncio.shield(current.task), 2)
                await asyncio.sleep(0)
                assert not pending.done()
                cancellation = asyncio.create_task(
                    client.post("/api/v1/chat/cancel", json=identity)
                )
                while not current.cancelled:
                    await asyncio.sleep(0)
            assert (await asyncio.wait_for(cancellation, 2)).status_code == 200
            result = await asyncio.wait_for(pending, 2)
            assert result.status_code == 409
            assert result.json()["error"]["code"] == "TURN_CANCELLED"

    asyncio.run(scenario())


def test_scoped_http_response_holds_deletion_until_body_is_sent():
    async def scenario():
        from app.demo import HttpTurn, ScopedChatResponse

        registry = ActiveTurns()
        document, conversation = uuid4(), uuid4()
        token = registry.register({"documents": [{"document_id": str(document)}]})
        current = HttpTurn(uuid4(), asyncio.create_task(asyncio.sleep(0)), scoped=True)
        active = {conversation: current}
        response = ScopedChatResponse(
            {"answer": "正文"}, registry, token, current, active, conversation
        )
        started, release, deleted = asyncio.Event(), asyncio.Event(), asyncio.Event()

        async def send(message):
            if message["type"] == "http.response.start":
                started.set()
                await release.wait()

        async def delete():
            async with registry.lock:
                registry.invalidate(document)
                deleted.set()

        sending = asyncio.create_task(response({"type": "http"}, None, send))
        await asyncio.wait_for(started.wait(), 2)
        deleting = asyncio.create_task(delete())
        await asyncio.sleep(0)
        assert not deleted.is_set()
        release.set()
        await asyncio.wait_for(sending, 2)
        await asyncio.wait_for(deleting, 2)
        assert deleted.is_set() and conversation not in active

    asyncio.run(scenario())


def test_scoped_http_response_rejects_deletion_before_actual_send():
    async def scenario():
        import json

        from app.demo import HttpTurn, ScopedChatResponse

        registry = ActiveTurns()
        document, conversation = uuid4(), uuid4()
        token = registry.register({"documents": [{"document_id": str(document)}]})
        current = HttpTurn(uuid4(), asyncio.create_task(asyncio.sleep(0)), scoped=True)
        active = {conversation: current}
        response = ScopedChatResponse(
            {"answer": "旧回答"}, registry, token, current, active, conversation
        )
        async with registry.lock:
            registry.invalidate(document)
        sent = []

        async def send(message):
            sent.append(message)

        await response({"type": "http"}, None, send)
        assert sent[0]["status"] == 409
        assert json.loads(sent[1]["body"])["error"]["code"] == "SCOPE_INVALID"
        assert conversation not in active

    asyncio.run(scenario())


def test_deletion_during_voice_scope_validation_never_starts_capture(monkeypatch):
    from app import realtime

    document, version, conversation, turn = (str(uuid4()) for _ in range(4))
    entered, release = threading.Event(), threading.Event()
    started = []

    async def validate(_socket, scope, *, deadline=None):
        entered.set()
        await asyncio.to_thread(release.wait, 3)
        return object(), scope

    class Repository:
        def delete(self, identity):
            assert str(identity) == document

    class Service:
        repository = Repository()

        def cleanup(self, identity):
            return {"id": str(identity), "cleanup_pending": False}

    monkeypatch.setattr(realtime, "validate_answer_scope", validate)
    app = create_app()
    app.state.knowledge_service = Service()
    app.state.voice_factory = lambda: started.append(True)
    try:
        with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
            socket.send_json(command("session.init", conversation))
            session = socket.receive_json()["session_id"]
            socket.send_json(
                command(
                    "voice.start",
                    conversation,
                    session,
                    turn,
                    2,
                    scope={"documents": [{"document_id": document, "parse_version": version}]},
                )
            )
            assert entered.wait(2)
            assert client.delete(f"/api/v1/knowledge/documents/{document}").status_code == 200
            release.set()
            event = socket.receive_json()
            assert event["event"] == "turn.error"
            assert event["payload"]["code"] == "SCOPE_INVALID"
            assert not started
    finally:
        release.set()


def test_deletion_during_voice_generation_cancels_answer(monkeypatch):
    from app import realtime

    document, version, conversation, turn = (str(uuid4()) for _ in range(4))
    entered = threading.Event()
    cancelled = threading.Event()

    async def validate(_socket, scope, *, deadline=None):
        return object(), scope

    async def answer(*args, **kwargs):
        entered.set()
        try:
            await asyncio.Future()
        finally:
            cancelled.set()

    async def transcribe(_audio):
        return "资料说什么"

    class Endpoint:
        def push(self, _data):
            return "end", b"audio"

    class Repository:
        def delete(self, identity):
            assert str(identity) == document

    class Service:
        repository = Repository()

        def cleanup(self, identity):
            return {"id": str(identity), "cleanup_pending": False}

    monkeypatch.setattr(realtime, "validate_answer_scope", validate)
    monkeypatch.setattr(realtime, "answer_turn", answer)
    app = create_app()
    app.state.knowledge_service = Service()
    app.state.voice_factory = Endpoint
    app.state.mimo.transcribe = transcribe
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation))
        session = socket.receive_json()["session_id"]
        socket.send_json(
            command(
                "voice.start",
                conversation,
                session,
                turn,
                2,
                scope={"documents": [{"document_id": document, "parse_version": version}]},
            )
        )
        assert socket.receive_json()["event"] == "capture.resume"
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + b"\0" * 1024)
        assert [socket.receive_json()["event"] for _ in range(4)] == [
            "vad.speech_end",
            "turn.input_committed",
            "capture.pause",
            "asr.final",
        ]
        assert entered.wait(2)
        assert client.delete(f"/api/v1/knowledge/documents/{document}").status_code == 200
        event = socket.receive_json()
        assert event["event"] == "turn.error"
        assert event["payload"]["code"] == "SCOPE_INVALID"
        assert cancelled.wait(2)


@pytest.mark.parametrize("stage", ["retrieval", "generation"])
def test_user_cancels_scoped_voice_while_answer_is_pending(monkeypatch, stage):
    from app import realtime

    document, version, conversation, turn = (str(uuid4()) for _ in range(4))
    entered, cancelled = threading.Event(), threading.Event()

    async def validate(_socket, scope, *, deadline=None):
        return object(), scope

    async def answer(*args, **kwargs):
        # Stage models two different points in the shared answer pipeline.
        assert stage in {"retrieval", "generation"}
        entered.set()
        try:
            await asyncio.Future()
        finally:
            cancelled.set()

    async def transcribe(_audio):
        return "资料说什么"

    class Endpoint:
        def push(self, _data):
            return "end", b"audio"

    monkeypatch.setattr(realtime, "validate_answer_scope", validate)
    monkeypatch.setattr(realtime, "answer_turn", answer)
    app = create_app()
    app.state.voice_factory = Endpoint
    app.state.mimo.transcribe = transcribe
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation))
        session = socket.receive_json()["session_id"]
        socket.send_json(
            command(
                "voice.start",
                conversation,
                session,
                turn,
                2,
                scope={"documents": [{"document_id": document, "parse_version": version}]},
            )
        )
        assert socket.receive_json()["event"] == "capture.resume"
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + b"\0" * 1024)
        assert [socket.receive_json()["event"] for _ in range(4)][-1] == "asr.final"
        assert entered.wait(2)
        socket.send_json(command("turn.cancel", conversation, session, turn, 3))
        assert socket.receive_json()["event"] == "turn.completed"
        assert cancelled.wait(2)
        new_turn = str(uuid4())
        socket.send_json(command("voice.start", conversation, session, new_turn, 4))
        next_event = socket.receive_json()
        assert next_event["event"] == "capture.resume"
        assert next_event["turn_id"] == new_turn


def test_other_client_deletes_source_after_answer_before_audio(monkeypatch):
    from app import realtime

    document, version, conversation, turn = (str(uuid4()) for _ in range(4))
    synthesizing, cancelled = threading.Event(), threading.Event()

    async def validate(_socket, scope, *, deadline=None):
        return object(), scope

    async def answer(*args, **kwargs):
        return {"assistant_text": "保留的答案", "speech_text": "保留的答案", "citations": []}

    async def transcribe(_audio):
        return "资料说什么"

    async def synthesize(_text):
        synthesizing.set()
        try:
            await asyncio.Future()
        finally:
            cancelled.set()

    class Endpoint:
        def push(self, _data):
            return "end", b"audio"

    class Repository:
        def delete(self, identity):
            assert str(identity) == document

    class Service:
        repository = Repository()

        def cleanup(self, identity):
            return {"id": str(identity), "cleanup_pending": False}

    monkeypatch.setattr(realtime, "validate_answer_scope", validate)
    monkeypatch.setattr(realtime, "answer_turn", answer)
    app = create_app()
    app.state.knowledge_service = Service()
    app.state.voice_factory = Endpoint
    app.state.mimo.transcribe = transcribe
    app.state.mimo.synthesize = synthesize
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation))
        session = socket.receive_json()["session_id"]
        socket.send_json(
            command(
                "voice.start",
                conversation,
                session,
                turn,
                2,
                scope={"documents": [{"document_id": document, "parse_version": version}]},
            )
        )
        assert socket.receive_json()["event"] == "capture.resume"
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + b"\0" * 1024)
        events = [socket.receive_json() for _ in range(5)]
        assert events[-1]["event"] == "llm.done"
        assert events[-1]["payload"]["text"] == "保留的答案"
        assert synthesizing.wait(2)
        assert client.delete(f"/api/v1/knowledge/documents/{document}").status_code == 200
        assert socket.receive_json()["payload"]["code"] == "SCOPE_INVALID"
        assert cancelled.wait(2)
        new_turn = str(uuid4())
        socket.send_json(command("voice.start", conversation, session, new_turn, 3))
        next_event = socket.receive_json()
        assert next_event["event"] == "capture.resume"
        assert next_event["turn_id"] == new_turn


def test_publication_guard_serializes_with_deletion():
    async def scenario():
        registry = ActiveTurns()
        identity = uuid4()
        token = registry.register({"documents": [{"document_id": str(identity)}]})
        deletion_entered = asyncio.Event()

        async def deletion():
            async with registry.lock:
                deletion_entered.set()
                registry.invalidate(identity)

        async with registry.guard(token):
            task = asyncio.create_task(deletion())
            await asyncio.sleep(0)
            assert not deletion_entered.is_set()
        await task
        assert deletion_entered.is_set()
        assert token.invalid

    asyncio.run(scenario())
