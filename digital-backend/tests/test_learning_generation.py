import asyncio
from contextlib import nullcontext
from types import SimpleNamespace
from uuid import uuid4

import pytest

from app.demo import DemoError
from app.learning import generation


def test_only_confirmed_organization_with_valid_in_scope_evidence_is_included(monkeypatch):
    chapter, in_scope, outside = uuid4(), uuid4(), uuid4()
    repository = SimpleNamespace(
        transaction=lambda: nullcontext(object()),
        _scope_bounds=lambda connection, scope: [(None, [{"id": in_scope}, {"id": outside}], 0, 1)],
    )

    def suggestion(title, status, available, block_id):
        return {
            "title": title,
            "kind": "point",
            "status": status,
            "chapter_ids": [chapter],
            "sources": [{"available": available, "supports_content": True, "block_id": block_id}],
        }

    suggestions = [
        suggestion("已确认", "accepted", True, in_scope),
        {**suggestion("未经核对", "accepted", True, in_scope), "verification_status": "unverified"},
        suggestion("待审核", "pending", True, in_scope),
        suggestion("已失效", "accepted", False, in_scope),
        suggestion("范围外", "accepted", True, outside),
    ]
    monkeypatch.setattr(
        generation,
        "OrganizationStore",
        lambda repository: SimpleNamespace(detail=lambda document_id: {"suggestions": suggestions}),
    )

    assert generation._organization(repository, uuid4(), chapter, {}) == [
        {"kind": "point", "title": "已确认"}
    ]


def _assessment_stage():
    return {"goal": "学习求和", "points": [{"id": "p1", "title": "求和"}], "readings": []}


def _questions(count):
    return {
        "questions": [
            {
                "text": f"问题{i}",
                "criterion": "计算总和",
                "basis": "general",
                "points": ["p1"],
                "evidence_id": "",
                "quote": "",
            }
            for i in range(count)
        ]
    }


def test_assessment_retries_invalid_result_and_returns_only_complete_questions(monkeypatch):
    async def run():
        outputs = iter([_questions(4), _questions(5)])
        calls = []

        async def retrieve(*args):
            return generation.Evidence()

        async def request(*args):
            calls.append(1)
            return next(outputs)

        monkeypatch.setattr(generation, "retrieval", retrieve)
        monkeypatch.setattr(generation, "request", request)
        questions = await generation.assessment(None, None, {}, _assessment_stage())
        assert len(calls) == 2
        assert [q["text"] for q in questions] == [f"问题{i}" for i in range(5)]

    asyncio.run(run())


def test_assessment_invalid_exhaustion_and_later_retry(monkeypatch):
    async def run():
        outputs = iter([_questions(4), _questions(4), _questions(5)])

        async def retrieve(*args):
            return generation.Evidence()

        async def request(*args):
            return next(outputs)

        monkeypatch.setattr(generation, "retrieval", retrieve)
        monkeypatch.setattr(generation, "request", request)
        with pytest.raises(DemoError) as failed:
            await generation.assessment(None, None, {}, _assessment_stage())
        assert failed.value.code == "LEARNING_INVALID_RESULT"
        assert len(await generation.assessment(None, None, {}, _assessment_stage())) == 5

    asyncio.run(run())


def test_assessment_does_not_retry_network_errors(monkeypatch):
    async def run():
        calls = 0

        async def retrieve(*args):
            return generation.Evidence()

        async def request(*args):
            nonlocal calls
            calls += 1
            raise DemoError("UPSTREAM_NETWORK", "无法连接", 502, True)

        monkeypatch.setattr(generation, "retrieval", retrieve)
        monkeypatch.setattr(generation, "request", request)
        with pytest.raises(DemoError) as failed:
            await generation.assessment(None, None, {}, _assessment_stage())
        assert failed.value.code == "UPSTREAM_NETWORK"
        assert calls == 1

    asyncio.run(run())


def test_assessment_cancellation_during_retry_and_bounded_timeout(monkeypatch):
    async def run():
        second_call = asyncio.Event()
        calls = 0

        async def retrieve(*args):
            return generation.Evidence()

        async def request(*args):
            nonlocal calls
            calls += 1
            if calls == 1:
                return _questions(4)
            second_call.set()
            await asyncio.Event().wait()

        monkeypatch.setattr(generation, "retrieval", retrieve)
        monkeypatch.setattr(generation, "request", request)
        task = asyncio.create_task(generation.assessment(None, None, {}, _assessment_stage()))
        await second_call.wait()
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        assert calls == 2
        monkeypatch.setattr(generation, "ASSESSMENT_TIMEOUT_SECONDS", 0.01)
        with pytest.raises(DemoError) as timeout:
            await generation.assessment(None, None, {}, _assessment_stage())
        assert timeout.value.code == "UPSTREAM_TIMEOUT"

    asyncio.run(run())
