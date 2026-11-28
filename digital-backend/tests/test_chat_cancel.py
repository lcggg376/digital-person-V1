import asyncio
import json
from uuid import uuid4

import httpx2 as httpx
from fastapi.testclient import TestClient
from test_demo import question

from app.core.config import Settings
from app.main import create_app


def test_cancel_waits_for_cleanup_and_releases_only_its_own_turn():
    async def scenario():
        app = create_app(Settings(_env_file=None, deepseek_api_key="test-only"))
        first_entered, first_cancelled, release_cleanup = (
            asyncio.Event(),
            asyncio.Event(),
            asyncio.Event(),
        )
        second_entered, release_second = asyncio.Event(), asyncio.Event()
        calls = []

        async def upstream(request):
            text = json.loads(request.content)["messages"][-1]["content"]
            calls.append(text)
            if text == "first":
                first_entered.set()
                try:
                    await asyncio.Event().wait()
                finally:
                    first_cancelled.set()
                    await release_cleanup.wait()
            if text == "second":
                second_entered.set()
                await release_second.wait()
            return httpx.Response(200, json={"choices": [{"message": {"content": "reply"}}]})

        app.state.text_model.transport = httpx.MockTransport(upstream)
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            first = question(user_text="first")
            identity = {key: first[key] for key in ("conversation_id", "turn_id")}
            pending = asyncio.create_task(client.post("/api/v1/chat/respond", json=first))
            await first_entered.wait()
            cancellation = asyncio.create_task(client.post("/api/v1/chat/cancel", json=identity))
            try:
                await asyncio.wait_for(first_cancelled.wait(), 1)
                assert not cancellation.done()
                release_cleanup.set()
                result = await cancellation
                assert result.status_code == 200
                assert result.json() == {**identity, "cancelled": True}
                assert (await pending).json()["error"]["code"] == "TURN_CANCELLED"
                second = question(conversation_id=first["conversation_id"], user_text="second")
                pending_second = asyncio.create_task(
                    client.post("/api/v1/chat/respond", json=second)
                )
                await second_entered.wait()
                # A delayed duplicate cancel for the first turn must not cancel its successor.
                repeated = await client.post("/api/v1/chat/cancel", json=identity)
                assert repeated.json() == {**identity, "cancelled": True}
                release_second.set()
                assert (await pending_second).status_code == 200
                assert calls == ["first", "second"]
            finally:
                release_cleanup.set()
                release_second.set()
                if not pending.done():
                    pending.cancel()
                    try:
                        await pending
                    except asyncio.CancelledError:
                        pass

    asyncio.run(scenario())


def test_cancel_before_respond_prevents_late_upstream_call():
    calls = []
    app = create_app(Settings(_env_file=None, deepseek_api_key="test-only"))

    def upstream(request):
        calls.append(request)
        return httpx.Response(200, json={"choices": [{"message": {"content": "reply"}}]})

    app.state.text_model.transport = httpx.MockTransport(upstream)
    body = question()
    identity = {key: body[key] for key in ("conversation_id", "turn_id")}
    with TestClient(app) as client:
        assert client.post("/api/v1/chat/cancel", json=identity).status_code == 200
        response = client.post("/api/v1/chat/respond", json=body)
        assert response.status_code == 409
        assert response.json()["error"]["code"] == "TURN_CANCELLED"
        assert not calls
        assert (
            client.post("/api/v1/chat/respond", json={**body, "turn_id": str(uuid4())}).status_code
            == 200
        )


def test_cancel_markers_retain_only_the_most_recent_1024_turns():
    app = create_app(Settings(_env_file=None, deepseek_api_key="test-only"))
    app.state.text_model.transport = httpx.MockTransport(
        lambda request: httpx.Response(200, json={"choices": [{"message": {"content": "reply"}}]})
    )
    first = question()
    with TestClient(app) as client:
        body = first
        for _ in range(1025):
            identity = {key: body[key] for key in ("conversation_id", "turn_id")}
            assert client.post("/api/v1/chat/cancel", json=identity).status_code == 200
            last = body
            body = question()
        # The retained window blocks a late request; an evicted marker no longer does.
        assert client.post("/api/v1/chat/respond", json=last).status_code == 409
        assert client.post("/api/v1/chat/respond", json=first).status_code == 200
