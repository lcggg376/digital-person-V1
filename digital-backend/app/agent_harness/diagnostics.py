"""Persist only operational metadata from the local material agent."""

import asyncio
import logging
import re
from contextvars import ContextVar
from datetime import UTC, datetime
from uuid import uuid4

from psycopg.types.json import Jsonb

LOGGER = logging.getLogger("uvicorn.error.agent_harness")
SUCCESS = ("answered", "partial", "clarification", "insufficient_evidence")
_LABEL = re.compile(r"[A-Za-z0-9_./:\-]{1,128}")
_pending = set()
model_usage: ContextVar[dict | None] = ContextVar("agent_model_usage", default=None)


def safe_label(value):
    return value if isinstance(value, str) and _LABEL.fullmatch(value) else "-"


def token_usage(input_tokens, output_tokens):
    if all(
        type(count) is int and 0 <= count <= 2**31 - 1 for count in (input_tokens, output_tokens)
    ):
        return {"input_tokens": input_tokens, "output_tokens": output_tokens}
    return {}


def step(stage, elapsed, status, *, name="-", disposition=None, usage=None):
    return {
        "event_id": str(uuid4()),
        "stage": stage,
        "name": safe_label(name),
        "status": safe_label(status),
        "elapsed_ms": max(0, round(elapsed * 1000)),
        **({"disposition": disposition} if disposition else {}),
        **(usage or {}),
    }


def _insert(repository, turn, started_at, status, elapsed, steps):
    from app.knowledge.repository import KnowledgeError

    tools = [row for row in steps if row.get("disposition") == "executed"]
    finished = [row for row in tools if row["status"] != "cancelled"]
    models = [row for row in steps if row["stage"] in {"model", "verify"}]
    collected = [row for row in models if "input_tokens" in row and "output_tokens" in row]
    try:
        with repository.transaction() as connection:
            connection.execute("SET LOCAL statement_timeout = '2s'")
            connection.execute(
                """
                INSERT INTO runtime_turn_diagnostics (
                    turn_id, operation_id, conversation_id, mode, started_at, status,
                    elapsed_ms, steps, tool_calls, tool_finished, tool_failures,
                    model_calls, usage_calls, input_tokens, output_tokens
                ) VALUES (
                    %s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s
                )
                ON CONFLICT (turn_id) DO UPDATE SET
                    operation_id=EXCLUDED.operation_id, conversation_id=EXCLUDED.conversation_id,
                    mode=EXCLUDED.mode, started_at=EXCLUDED.started_at, status=EXCLUDED.status,
                    elapsed_ms=EXCLUDED.elapsed_ms, steps=EXCLUDED.steps,
                    tool_calls=EXCLUDED.tool_calls, tool_finished=EXCLUDED.tool_finished,
                    tool_failures=EXCLUDED.tool_failures, model_calls=EXCLUDED.model_calls,
                    usage_calls=EXCLUDED.usage_calls, input_tokens=EXCLUDED.input_tokens,
                    output_tokens=EXCLUDED.output_tokens
                WHERE runtime_turn_diagnostics.started_at <= EXCLUDED.started_at
                """,
                (
                    turn.turn_id,
                    turn.turn_id if turn.learning_id else None,
                    turn.conversation_id,
                    "study" if turn.learning_id else "material",
                    started_at,
                    safe_label(status),
                    max(0, round(elapsed * 1000)),
                    Jsonb(steps),
                    len(tools),
                    len(finished),
                    sum(row["status"] not in {"ok", "empty", "EVIDENCE_LIMIT"} for row in finished),
                    len(models),
                    len(collected),
                    sum(row["input_tokens"] for row in collected),
                    sum(row["output_tokens"] for row in collected),
                ),
            )
    except KnowledgeError as error:
        LOGGER.warning(
            "agent diagnostics storage unavailable (%s)",
            getattr(error.__cause__, "sqlstate", None) or "no_sqlstate",
        )


def submit(repository, turn, started_at: datetime, status, elapsed, steps):
    """Keep the write off the answer path, with bounded outstanding work."""
    from app.knowledge.repository import KnowledgeRepository

    if not isinstance(repository, KnowledgeRepository):
        return
    if len(_pending) >= 32:
        LOGGER.warning("agent diagnostics queue full")
        return
    task = asyncio.create_task(
        asyncio.to_thread(_insert, repository, turn, started_at, status, elapsed, tuple(steps))
    )
    _pending.add(task)
    task.add_done_callback(_pending.discard)


def now():
    return datetime.now(UTC)
