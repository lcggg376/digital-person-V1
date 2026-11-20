import asyncio
import base64
import io
import json
import wave
from uuid import uuid4

import httpx2 as httpx
import pytest
from test_demo import client_with, wav_bytes

from app.core.config import Settings
from app.main import create_app


def render_body(text="你好。今天学习 Python！", **overrides):
    return {
        "conversation_id": str(uuid4()),
        "turn_id": str(uuid4()),
        "synthesis_id": str(uuid4()),
        "text": text,
        **overrides,
    }


def audio_response(audio=None):
    return httpx.Response(
        200,
        json={
            "choices": [
                {"message": {"audio": {"data": base64.b64encode(audio or wav_bytes()).decode()}}}
            ]
        },
    )


def test_render_returns_real_sentence_boundaries_and_preserves_original_text():
    spoken = []

    def upstream(request):
        spoken.append(json.loads(request.content)["messages"][0]["content"])
        return audio_response()

    body = render_body("你好。 今天学习 Python！")
    with client_with(upstream) as client:
        response = client.post("/api/v1/speech/render", json=body)
        assert response.status_code == 200
        result = response.json()
        assert {k: result[k] for k in ("conversation_id", "turn_id", "synthesis_id")} == {
            k: body[k] for k in ("conversation_id", "turn_id", "synthesis_id")
        }
        assert result["cues"] == [
            {"index": 0, "text": "你好。 ", "start_ms": 0, "end_ms": 100},
            {"index": 1, "text": "今天学习 Python！", "start_ms": 100, "end_ms": 200},
        ]
        assert spoken == ["你好。 ", "今天学习 Python！"]
        assert result["format"] == "wav"
        with wave.open(io.BytesIO(base64.b64decode(result["audio_base64"]))) as audio:
            assert audio.getnframes() == 3200
        assert response.headers["cache-control"] == "no-store"


def test_cancel_waits_for_speech_cleanup_and_cannot_cancel_successor():
    async def scenario():
        entered, cancelled, cleanup = asyncio.Event(), asyncio.Event(), asyncio.Event()

        async def upstream(request):
            text = json.loads(request.content)["messages"][0]["content"]
            if text == "第一句。":
                entered.set()
                try:
                    await asyncio.Event().wait()
                finally:
                    cancelled.set()
                    await cleanup.wait()
            return audio_response()

        app = create_app(Settings(_env_file=None, mimo_api_key="test"))
        app.state.mimo.transport = httpx.MockTransport(upstream)
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            body = render_body("第一句。第二句。")
            identity = {k: v for k, v in body.items() if k != "text"}
            pending = asyncio.create_task(client.post("/api/v1/speech/render", json=body))
            await asyncio.wait_for(entered.wait(), 1)
            cancellation = asyncio.create_task(client.post("/api/v1/speech/cancel", json=identity))
            try:
                await asyncio.wait_for(cancelled.wait(), 1)
                assert not cancellation.done()
                busy = await client.post(
                    "/api/v1/speech/render",
                    json=render_body(conversation_id=body["conversation_id"]),
                )
                assert busy.status_code == 409
            finally:
                cleanup.set()
            assert (await cancellation).json() == {**identity, "cancelled": True}
            assert (await pending).json()["error"]["code"] == "SPEECH_CANCELLED"
            assert (await client.post("/api/v1/speech/cancel", json=identity)).status_code == 200
            assert (await client.post("/api/v1/speech/render", json=body)).status_code == 409
            new = render_body(conversation_id=body["conversation_id"])
            assert (await client.post("/api/v1/speech/render", json=new)).status_code == 200

    asyncio.run(scenario())


def test_cancel_before_render_and_repeated_success_do_not_repeat_provider_calls():
    calls = []

    def upstream(request):
        calls.append(request)
        return audio_response()

    with client_with(upstream) as client:
        body = render_body("一句。")
        identity = {k: v for k, v in body.items() if k != "text"}
        assert client.post("/api/v1/speech/cancel", json=identity).status_code == 200
        assert client.post("/api/v1/speech/render", json=body).status_code == 409
        assert not calls
        fresh = render_body("一句。")
        assert client.post("/api/v1/speech/render", json=fresh).status_code == 200
        assert client.post("/api/v1/speech/render", json=fresh).status_code == 409
        assert len(calls) == 1


@pytest.mark.parametrize(
    "text, expected",
    [
        (
            "  版本 3.14 可用。\n1. 第一步。\n尾句",
            ["  版本 3.14 可用。\n", "1. 第一步。\n", "尾句"],
        ),
        ('使用 `print("Hi!")`。继续？', ['使用 `print("Hi!")`。', "继续？"]),
        (
            '示例：\n```python\nprint("Hi!")\n```\n请运行。',
            ['示例：\n```python\nprint("Hi!")\n```\n请运行。'],
        ),
        ("他说“你好！” 然后离开。", ["他说“你好！” ", "然后离开。"]),
        ("Plain English. Next question?", ["Plain English. ", "Next question?"]),
    ],
)
def test_render_keeps_decimals_lists_code_and_whitespace(text, expected):
    with client_with(lambda r: audio_response()) as client:
        response = client.post("/api/v1/speech/render", json=render_body(text))
        assert response.status_code == 200
        parts = [cue["text"] for cue in response.json()["cues"]]
        assert parts == expected
        assert "".join(parts) == text


@pytest.mark.parametrize("text", [" ", "字" * 4001, "一句。" * 65])
def test_render_rejects_capacity_before_provider(text):
    def unexpected(request):
        pytest.fail("invalid input must not reach provider")

    with client_with(unexpected) as client:
        assert client.post("/api/v1/speech/render", json=render_body(text)).status_code == 422


@pytest.mark.parametrize("fault", ["format", "corrupt", "provider"])
def test_partial_sentence_failure_does_not_publish_partial_audio(fault):
    calls = 0

    def upstream(request):
        nonlocal calls
        calls += 1
        if calls == 1:
            return audio_response()
        if fault == "provider":
            return httpx.Response(429)
        if fault == "corrupt":
            return audio_response(b"not wav")
        data = io.BytesIO()
        with wave.open(data, "wb") as audio:
            audio.setparams((2, 2, 24000, 0, "NONE", "not compressed"))
            audio.writeframes(bytes(9600))
        return audio_response(data.getvalue())

    with client_with(upstream) as client:
        result = client.post("/api/v1/speech/render", json=render_body("第一句。第二句。第三句。"))
        assert result.status_code in (429, 502)
        assert "audio_base64" not in result.json()
        assert calls == 2


def test_total_render_deadline_cleans_up_and_allows_new_request(monkeypatch):
    # Time is an external boundary; keep the real HTTP/renderer path.
    monkeypatch.setattr("app.speech.RENDER_TIMEOUT", 0.02)

    async def scenario():
        cancelled = asyncio.Event()

        async def upstream(request):
            text = json.loads(request.content)["messages"][0]["content"]
            if text == "慢请求。":
                try:
                    await asyncio.Event().wait()
                finally:
                    cancelled.set()
            return audio_response()

        app = create_app(Settings(_env_file=None, mimo_api_key="test"))
        app.state.mimo.transport = httpx.MockTransport(upstream)
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            first = render_body("慢请求。")
            result = await client.post("/api/v1/speech/render", json=first)
            assert result.status_code == 504
            assert cancelled.is_set()
            fresh = render_body(conversation_id=first["conversation_id"])
            assert (await client.post("/api/v1/speech/render", json=fresh)).status_code == 200

    asyncio.run(scenario())


def test_http_disconnect_cancels_speech_and_releases_conversation():
    async def scenario():
        entered, dropped, cleaned = asyncio.Event(), asyncio.Event(), asyncio.Event()

        async def upstream(request):
            text = json.loads(request.content)["messages"][0]["content"]
            if text == "断线请求。":
                entered.set()
                try:
                    await asyncio.Event().wait()
                finally:
                    cleaned.set()
            return audio_response()

        app = create_app(Settings(_env_file=None, mimo_api_key="test"))
        app.state.mimo.transport = httpx.MockTransport(upstream)
        body = render_body("断线请求。")
        data = json.dumps(body).encode()
        sent_body = False

        async def receive():
            nonlocal sent_body
            if not sent_body:
                sent_body = True
                return {"type": "http.request", "body": data, "more_body": False}
            await dropped.wait()
            return {"type": "http.disconnect"}

        responses = []

        async def send(message):
            responses.append(message)

        scope = {
            "type": "http",
            "asgi": {"version": "3.0"},
            "http_version": "1.1",
            "method": "POST",
            "scheme": "http",
            "path": "/api/v1/speech/render",
            "raw_path": b"/api/v1/speech/render",
            "query_string": b"",
            "root_path": "",
            "headers": [(b"content-type", b"application/json")],
            "server": ("test", 80),
            "client": ("test", 123),
        }
        pending = asyncio.create_task(app(scope, receive, send))
        await asyncio.wait_for(entered.wait(), 1)
        dropped.set()
        await asyncio.wait_for(pending, 1)
        assert cleaned.is_set()
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            fresh = render_body(conversation_id=body["conversation_id"])
            assert (await client.post("/api/v1/speech/render", json=fresh)).status_code == 200

    asyncio.run(scenario())


def test_merged_audio_capacity_stops_before_following_sentences():
    data = io.BytesIO()
    with wave.open(data, "wb") as audio:
        audio.setparams((1, 2, 24000, 0, "NONE", "not compressed"))
        audio.writeframes(bytes(9 * 1024 * 1024))
    large_audio = data.getvalue()
    calls = []

    def upstream(request):
        calls.append(request)
        return audio_response(large_audio)

    with client_with(upstream) as client:
        result = client.post("/api/v1/speech/render", json=render_body("第一句。第二句。第三句。"))
        assert result.status_code == 422
        assert result.json()["error"]["code"] == "SPEECH_LIMIT"
        assert "audio_base64" not in result.json()
        assert len(calls) == 2


def test_delayed_cancel_cannot_stop_new_synthesis_in_same_turn():
    async def scenario():
        entered, release = asyncio.Event(), asyncio.Event()

        async def upstream(request):
            text = json.loads(request.content)["messages"][0]["content"]
            if text == "新合成。":
                entered.set()
                await release.wait()
            return audio_response()

        app = create_app(Settings(_env_file=None, mimo_api_key="test"))
        app.state.mimo.transport = httpx.MockTransport(upstream)
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            first = render_body("旧合成。")
            assert (await client.post("/api/v1/speech/render", json=first)).status_code == 200
            second = {**first, "synthesis_id": str(uuid4()), "text": "新合成。"}
            pending = asyncio.create_task(client.post("/api/v1/speech/render", json=second))
            await asyncio.wait_for(entered.wait(), 1)
            try:
                old_identity = {k: v for k, v in first.items() if k != "text"}
                assert (
                    await client.post("/api/v1/speech/cancel", json=old_identity)
                ).status_code == 200
                duplicate = await client.post("/api/v1/speech/render", json=second)
                assert duplicate.status_code == 409
            finally:
                release.set()
            assert (await pending).status_code == 200

    asyncio.run(scenario())
