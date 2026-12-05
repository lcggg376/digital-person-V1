import asyncio
from datetime import UTC, datetime, timedelta
from threading import Event
from uuid import uuid4

import pytest
from fastapi.testclient import TestClient
from psycopg import sql
from test_knowledge_repository import repository as repository

from app.companion_mood import CompanionTurns, Mood, MoodAnchor, MoodDelta, PostgresMoodStore
from app.core.config import Settings
from app.main import create_app


class MoodStorage:
    def __init__(self):
        self.anchor = None
        self.receipts = {}

    def read(self, identity, turn_id):
        return self.anchor, self.receipts.get((identity, turn_id))

    def deliver(self, identity, turn_id, mood, changed_at):
        self.receipts[(identity, turn_id)] = mood
        if changed_at is not None:
            self.anchor = MoodAnchor(mood, changed_at)


def test_mood_decays_across_midnight_without_reanchoring_neutral_turns():
    initial = datetime(2026, 12, 4, 23, tzinfo=UTC)
    anchor = MoodAnchor(Mood(8, 9), initial)
    assert anchor.at(initial + timedelta(hours=2)) == Mood(4, 7)
    assert anchor.at(initial + timedelta(hours=4)) == Mood(2, 6)


def test_idle_mood_reads_current_decay_without_changing_the_anchor():
    changed_at = datetime(2026, 12, 4, 23, tzinfo=UTC)
    now = changed_at + timedelta(hours=2)
    store = MoodStorage()
    store.anchor = MoodAnchor(Mood(-8, 9), changed_at)
    app = create_app(Settings(_env_file=None))
    with TestClient(app) as client:
        response = client.get("/api/v1/companion/mood")
        assert response.json() == {"comfort": 0.0, "energy": 0.5}
        assert response.headers["cache-control"] == "no-store"
        app.state.companion_turns = CompanionTurns(store, None, clock=lambda: now)
        assert client.get("/api/v1/companion/mood").json() == {"comfort": -0.4, "energy": 0.7}
    assert store.anchor == MoodAnchor(Mood(-8, 9), changed_at)
    assert not store.receipts


def test_idle_mood_waits_for_delivered_commit_but_not_active_generation():
    async def run():
        loop = asyncio.get_running_loop()
        committing, finish_commit = asyncio.Event(), Event()
        now = datetime(2026, 12, 5, tzinfo=UTC)

        class Store(MoodStorage):
            def deliver(self, identity, turn_id, mood, changed_at):
                loop.call_soon_threadsafe(committing.set)
                assert finish_commit.wait(2)
                super().deliver(identity, turn_id, mood, changed_at)

        async def classify(text, timeout):
            return MoodDelta(0, 2)

        store = Store()
        store.anchor = MoodAnchor(Mood(3, 5), now)
        turns = CompanionTurns(store, classify, clock=lambda: now)
        lease = await turns.begin(uuid4(), "太棒了！")
        assert await asyncio.wait_for(turns.current(), 1) == Mood(3, 5)
        lease.start_delivery()
        try:
            await asyncio.wait_for(committing.wait(), 1)
            read = asyncio.create_task(turns.current())
            await asyncio.sleep(0)
            assert not read.done()
        finally:
            finish_commit.set()
        assert await asyncio.wait_for(read, 1) == Mood(3, 7)

    asyncio.run(run())


def test_adjustment_limits_are_independent_of_decay_and_each_other():
    assert Mood(0, 5).apply(MoodDelta(7, -6)) == Mood(3, 2)
    assert Mood(0, 5).apply(MoodDelta(7, -6, strong=True)) == Mood(7, 0)
    assert Mood(8, 9).apply(MoodDelta(5, 5, strong=True)) == Mood(10, 10)
    assert Mood(7, 2).tone == "说得放松一些，节奏放缓，适合时可以轻轻带一句玩笑。"


def test_later_turn_sees_only_delivered_state_and_repeat_cannot_update_it():
    async def run():
        store = MoodStorage()

        async def classify(text, timeout):
            return MoodDelta(3, 0) if text == "好开心" else MoodDelta(0, 0)

        turns = CompanionTurns(store, classify)
        first_id = uuid4()
        first = await turns.begin(first_id, "好开心")
        later = asyncio.create_task(turns.begin(uuid4(), "请解释公式"))
        await asyncio.sleep(0)
        assert not later.done()
        assert store.receipts == {}
        await first.delivered()
        second = await later
        assert second.mood == Mood(3, 5)
        second.release()
        replay = await turns.begin(first_id, "好开心")
        await replay.delivered()
        assert store.anchor.mood == Mood(3, 5)
        assert len(store.receipts) == 1

    asyncio.run(run())


def test_slow_or_cancelled_turn_does_not_change_other_conversations():
    async def run():
        store = MoodStorage()
        attempted = asyncio.Event()

        async def classify(text, timeout):
            attempted.set()
            await asyncio.sleep(10)
            return MoodDelta(3, 3)

        turns = CompanionTurns(store, classify, classification_seconds=0.1)
        first = await turns.begin(uuid4(), "太好了！")
        assert attempted.is_set()
        assert first.mood == Mood(0, 5)
        waiting = asyncio.create_task(turns.begin(uuid4(), "另一会话"))
        await asyncio.sleep(0)
        waiting.cancel()
        await asyncio.gather(waiting, return_exceptions=True)
        first.release()
        later = await turns.begin(uuid4(), "继续")
        await later.delivered()
        assert store.anchor is None
        assert len(store.receipts) == 1

    asyncio.run(run())


def test_queue_timeout_and_late_classification_cannot_update_state(monkeypatch):
    monkeypatch.setattr("app.companion_mood.QUEUE_SECONDS", 0.02)

    async def run():
        store = MoodStorage()
        late = asyncio.Event()

        async def classify(text, timeout):
            try:
                await asyncio.sleep(10)
            except asyncio.CancelledError:
                await late.wait()
                return MoodDelta(9, 5, strong=True)

        turns = CompanionTurns(store, classify, classification_seconds=0.1)
        first = await turns.begin(uuid4(), "我好开心")
        with pytest.raises(TimeoutError):
            await turns.begin(uuid4(), "等待上一轮")
        await first.delivered()
        late.set()
        await asyncio.sleep(0)
        assert first.mood == Mood()
        assert store.anchor is None

    asyncio.run(run())


def test_postgres_holds_anchor_across_store_instances_and_deduplicates_delivery(repository):
    identity = ("test-user", "xiaoqi")
    first, second = uuid4(), uuid4()
    t0 = datetime(2026, 12, 4, 23, tzinfo=UTC)
    t1 = t0 + timedelta(hours=2)
    store = PostgresMoodStore(repository)
    try:
        assert store.read(identity) == (None, None)
        with repository.transaction() as connection:
            assert (
                connection.execute(
                    "SELECT to_regnamespace(%s) AS schema", (store.schema,)
                ).fetchone()["schema"]
                is None
            )
        assert store.read(identity, first) == (None, None)
        store.deliver(identity, first, Mood(8, 9), t0)
        reopened = PostgresMoodStore(repository)
        assert reopened.read(identity) == (MoodAnchor(Mood(8, 9), t0), None)
        assert reopened.read(identity, first) == (MoodAnchor(Mood(8, 9), t0), Mood(8, 9))
        reopened.deliver(identity, first, Mood(-9, 1), t1)
        reopened.deliver(identity, second, Mood(4, 7), None)
        assert store.read(identity, second) == (MoodAnchor(Mood(8, 9), t0), Mood(4, 7))
        assert store.read(("test-user", "other-role"), first) == (None, None)
    finally:
        with repository.transaction() as connection:
            connection.execute(
                sql.SQL("DROP SCHEMA IF EXISTS {} CASCADE").format(sql.Identifier(store.schema))
            )
