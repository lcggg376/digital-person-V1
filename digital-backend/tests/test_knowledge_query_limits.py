import asyncio
import threading
from concurrent.futures import ThreadPoolExecutor
from uuid import uuid4

import httpx2 as httpx
import pytest

from app.demo import DemoError
from app.knowledge import answer
from app.main import create_app


def test_cancelled_running_query_keeps_slot_until_thread_finishes(monkeypatch):
    async def scenario():
        executor = ThreadPoolExecutor(max_workers=1)
        slots = threading.BoundedSemaphore(1)
        monkeypatch.setattr(answer, "_executor", executor)
        monkeypatch.setattr(answer, "_local_slots", slots)
        entered, release = threading.Event(), threading.Event()

        def slow():
            entered.set()
            assert release.wait(5)
            return "late"

        try:
            running = asyncio.create_task(answer._run_local(slow))
            assert await asyncio.to_thread(entered.wait, 2)
            running.cancel()
            with pytest.raises(asyncio.CancelledError):
                await running
            with pytest.raises(DemoError) as exc:
                await answer._run_local(lambda: "new")
            assert exc.value.code == "KNOWLEDGE_BUSY"
            assert exc.value.retryable
            release.set()
            await asyncio.to_thread(executor.submit(lambda: None).result, 2)
            assert await answer._run_local(lambda: "ready") == "ready"
        finally:
            release.set()
            executor.shutdown(wait=True, cancel_futures=True)

    asyncio.run(scenario())


def test_failed_query_releases_slot(monkeypatch):
    async def scenario():
        executor = ThreadPoolExecutor(max_workers=1)
        monkeypatch.setattr(answer, "_executor", executor)
        monkeypatch.setattr(answer, "_local_slots", threading.BoundedSemaphore(1))

        def fail():
            raise OSError("test")

        try:
            with pytest.raises(DemoError) as exc:
                await answer._run_local(fail)
            assert exc.value.code == "KNOWLEDGE_UNAVAILABLE"
            assert await answer._run_local(lambda: "ready") == "ready"
        finally:
            executor.shutdown(wait=True, cancel_futures=True)

    asyncio.run(scenario())


def test_timeout_keeps_slot_until_thread_finishes(monkeypatch):
    async def scenario():
        executor = ThreadPoolExecutor(max_workers=1)
        monkeypatch.setattr(answer, "_executor", executor)
        monkeypatch.setattr(answer, "_local_slots", threading.BoundedSemaphore(1))
        monkeypatch.setattr(answer, "_LOCAL_TIMEOUT_SECONDS", 0.1)
        entered, release = threading.Event(), threading.Event()

        def slow():
            entered.set()
            assert release.wait(5)

        try:
            task = asyncio.create_task(answer._run_local(slow))
            assert await asyncio.to_thread(entered.wait, 2)
            with pytest.raises(DemoError) as exc:
                await task
            assert exc.value.code == "KNOWLEDGE_TIMEOUT"
            with pytest.raises(DemoError) as busy:
                await answer._run_local(lambda: "new")
            assert busy.value.code == "KNOWLEDGE_BUSY"
            release.set()
            await asyncio.to_thread(executor.submit(lambda: None).result, 2)
            assert await answer._run_local(lambda: "ready") == "ready"
        finally:
            release.set()
            executor.shutdown(wait=True, cancel_futures=True)

    asyncio.run(scenario())


def test_ordinary_chat_remains_available_when_local_queue_is_full(monkeypatch):
    async def scenario():
        slots = threading.BoundedSemaphore(1)
        slots.acquire()
        monkeypatch.setattr(answer, "_local_slots", slots)
        app = create_app()

        async def chat(question, history):
            return "普通回答"

        app.state.text_model.chat = chat
        body = {
            "conversation_id": str(uuid4()),
            "turn_id": str(uuid4()),
            "user_text": "你好",
            "history": [],
        }
        try:
            async with httpx.AsyncClient(
                transport=httpx.ASGITransport(app=app), base_url="http://test"
            ) as client:
                result = await client.post("/api/v1/chat/respond", json=body)
            assert result.status_code == 200
            assert result.json()["assistant_text"] == "普通回答"
        finally:
            slots.release()

    asyncio.run(scenario())
