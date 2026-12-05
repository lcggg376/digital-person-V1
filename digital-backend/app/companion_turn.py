"""Context shared by new Xiaoqi replies, without changing the teaching data contracts."""

import asyncio
import logging
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass
from datetime import UTC, datetime
from uuid import UUID

from fastapi import APIRouter, Request, Response
from starlette.concurrency import run_in_threadpool

from app.companion_mood import LOCAL_USER
from app.personality import PersonalitySnapshot, Scene, load_personality

LOGGER = logging.getLogger("uvicorn.error.companion")
_expression = ContextVar("companion_expression", default=None)
router = APIRouter(prefix="/api/v1/memory", tags=["memory"])


@dataclass
class Expression:
    personality: PersonalitySnapshot
    scene: Scene
    tone: str = ""
    deadline: float | None = None

    def prompt(self, task):
        return self.personality.prompt(self.scene, task, tone=self.tone)

    def blocked(self, body):
        return self.personality.blocked(body)

    def rewrite(self, body):
        return self.personality.rewrite_instruction(body)


def current_expression():
    return _expression.get()


def expression_for(scene, state=None, *, tone=""):
    return Expression(
        load_personality(store=getattr(state, "personality_store", None)), Scene(scene), tone
    )


@contextmanager
def expressing(expression):
    token = _expression.set(expression)
    try:
        yield
    finally:
        _expression.reset(token)


async def begin_expression(state, turn_id, text, scene, *, deadline=None, learning=False):
    from app.demo import DemoError

    if learning:
        from app.agent_harness.runtime import TURN_SECONDS

        deadline = asyncio.get_running_loop().time() + TURN_SECONDS
    snapshot = asyncio.create_task(asyncio.to_thread(expression_for, scene, state))
    lease = None
    try:
        lease = await state.companion_turns.begin(turn_id, text, deadline=deadline)
        expression = await snapshot
    except TimeoutError:
        raise DemoError("COMPANION_BUSY", "小七正在处理上一条消息，请稍后再试", 409, True) from None
    except BaseException:
        if lease is not None:
            lease.release()
        raise
    finally:
        if not snapshot.done():
            snapshot.cancel()
    expression.tone = lease.mood.tone
    expression.deadline = deadline
    return expression, lease


async def memory_reply(state, turn_id, question, expression, *, scoped=False):
    store = getattr(state, "user_memory", None)
    if store is None:
        return None
    from app.knowledge.user_memory import recall_requested

    if not recall_requested(question, scoped=scoped):
        return None
    try:
        recall = await asyncio.to_thread(store.explicit, LOCAL_USER, question)
    except Exception:
        LOGGER.warning("companion_memory status=lookup_unavailable")
        return None
    if recall is None:
        return None
    text = recall.text
    receipt = None
    if expression is not None and expression.blocked(text):
        text = "请补充线索，我再帮你回想。"
    elif recall.ids:
        try:
            receipt = await asyncio.to_thread(
                store.stage_explicit, LOCAL_USER, turn_id, recall.ids[0]
            )
        except Exception:
            LOGGER.warning("companion_memory status=receipt_unavailable")
        if receipt is None:
            text = "小七暂时无法核对这条记忆，请稍后再试。"
    return {
        "assistant_text": text,
        "speech_text": text,
        "citations": [],
        "segments": [{"text": text, "citations": [], "kind": "general"}],
        "answer_status": "answered" if receipt else "clarification",
        **({"recall_receipt": str(receipt)} if receipt else {}),
    }


async def publish_turn(lease, state, *, record_id=None, user_text=None):
    lease.start_delivery()
    if record_id is None or not user_text:
        await lease.delivered()
        return
    delivered_at = datetime.now(UTC)
    await asyncio.gather(
        lease.delivered(),
        _remember_delivery(state, lease.turn_id, record_id, user_text, delivered_at),
    )


async def _remember_delivery(state, turn_id, record_id, user_text, delivered_at):
    store = getattr(state, "user_memory", None)
    if store is None:
        return
    try:
        await asyncio.to_thread(
            store.capture, LOCAL_USER, record_id, turn_id, user_text, delivered_at=delivered_at
        )
    except Exception:
        LOGGER.warning("companion_memory turn_id=%s status=delivery_unavailable", turn_id)


@router.post("/recalls/{receipt}/confirm", status_code=204)
async def confirm_recall(receipt: UUID, request: Request):
    store = request.app.state.user_memory
    if store is not None:
        await run_in_threadpool(store.confirm_explicit, LOCAL_USER, receipt)
    return Response(status_code=204)
