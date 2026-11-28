"""Read-only diagnostics for the local backend and its configuration."""

from datetime import UTC, datetime, timedelta
from typing import Literal
from uuid import UUID

from fastapi import APIRouter, HTTPException, Request, Response
from pydantic import BaseModel

from app.agent_harness.diagnostics import SUCCESS
from app.knowledge.repository import KnowledgeError, KnowledgeRepository, project_connection

router = APIRouter(tags=["health"])


class ServiceCheck(BaseModel):
    id: str
    label: str
    status: Literal["ok", "warning", "unavailable"]
    detail: str


class RuntimeHealthReport(BaseModel):
    checked_at: datetime
    services: list[ServiceCheck]


def _repository(request):
    current = request.app.state.knowledge_service
    return current.repository if current is not None else KnowledgeRepository(project_connection())


def _has_diagnostics(connection):
    return connection.execute(
        "SELECT to_regclass('runtime_turn_diagnostics') IS NOT NULL AS available"
    ).fetchone()["available"]


def _knowledge_database(request: Request) -> ServiceCheck:
    try:
        repository = _repository(request)
        with repository.transaction() as connection:
            connection.execute("SET TRANSACTION READ ONLY")
            row = connection.execute(
                "SELECT to_regclass(%s) IS NOT NULL AS initialized",
                [f"{repository.schema}.knowledge_schema"],
            ).fetchone()
    except (KnowledgeError, TypeError):
        status, detail = "unavailable", "无法连接本机资料库。"
    else:
        if row["initialized"]:
            status, detail = "ok", "本机 PostgreSQL 已连接，资料库已初始化。"
        else:
            status, detail = "warning", "本机 PostgreSQL 已连接，资料库尚未初始化。"
    return ServiceCheck(id="knowledge_database", label="本机资料库", status=status, detail=detail)


def _model_configuration(identity: str, label: str, *values: str) -> ServiceCheck:
    configured = all(value.strip() for value in values)
    return ServiceCheck(
        id=identity,
        label=label,
        status="ok" if configured else "warning",
        detail="已检测到本机配置，未测试连通性。"
        if configured
        else f"请检查{label}的密钥、地址和模型。",
    )


@router.get("/api/v1/runtime-health")
def runtime_health(request: Request, response: Response) -> RuntimeHealthReport:
    response.headers["cache-control"] = "no-store"
    settings = request.app.state.settings
    services = [
        ServiceCheck(id="api", label="本机后端", status="ok", detail="本机后端已响应体检请求。"),
        _knowledge_database(request),
        _model_configuration(
            "model_configuration",
            "DeepSeek 问答与教学",
            settings.deepseek_api_key.get_secret_value(),
            settings.deepseek_base_url,
            settings.deepseek_model,
        ),
        _model_configuration(
            "voice_configuration",
            "MiMo 语音",
            settings.mimo_api_key.get_secret_value(),
            settings.mimo_base_url,
            settings.mimo_asr_model,
            settings.mimo_tts_model,
        ),
    ]
    return RuntimeHealthReport(checked_at=datetime.now(UTC), services=services)


@router.get("/api/v1/runtime-health/turns")
def runtime_turns(
    request: Request,
    response: Response,
    mode: Literal["material", "study"] | None = None,
    outcome: Literal["completed", "failed", "cancelled"] | None = None,
):
    response.headers["cache-control"] = "no-store"
    through = datetime.now(UTC)
    start = through - timedelta(days=7)
    with _repository(request).transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
        if not _has_diagnostics(connection):
            return {"from": start, "through": through, "summary": {"turn_count": 0}, "items": []}
        records = """
            WITH window_rows AS (
                SELECT *,
                    CASE WHEN status = ANY(%s) THEN 'completed'
                         WHEN status = 'cancelled' THEN 'cancelled'
                         ELSE 'failed' END AS outcome
                FROM runtime_turn_diagnostics
                WHERE started_at BETWEEN %s AND %s AND mode = coalesce(%s,mode)
            ), selected AS (
                SELECT * FROM window_rows WHERE outcome = coalesce(%s,outcome)
            )
        """
        arguments = [list(SUCCESS), start, through, mode, outcome]
        summary = connection.execute(
            records
            + """
            SELECT count(*) AS turn_count,
                count(*) FILTER (WHERE outcome='completed') AS completed_count,
                count(*) FILTER (WHERE outcome='failed') AS failed_count,
                count(*) FILTER (WHERE outcome='cancelled') AS cancelled_count,
                round(avg(elapsed_ms) FILTER (WHERE outcome='completed'))::integer AS avg_ms,
                percentile_disc(0.95) WITHIN GROUP (ORDER BY elapsed_ms)
                    FILTER (WHERE outcome='completed') AS p95_ms,
                sum(tool_calls)::integer AS tool_calls,
                sum(tool_finished)::integer AS tool_finished,
                sum(tool_failures)::integer AS tool_failures,
                sum(model_calls)::integer AS model_calls,
                sum(usage_calls)::integer AS usage_calls,
                sum(input_tokens)::bigint AS input_tokens,
                sum(output_tokens)::bigint AS output_tokens
            FROM selected
            """,
            arguments,
        ).fetchone()
        items = connection.execute(
            records
            + """
            SELECT turn_id, operation_id, conversation_id, mode, started_at,
                status, outcome, elapsed_ms, tool_calls, tool_finished, tool_failures,
                model_calls, usage_calls, input_tokens, output_tokens
            FROM selected ORDER BY started_at DESC, turn_id LIMIT 50
            """,
            arguments,
        ).fetchall()
        models = connection.execute(
            records
            + """
            SELECT step->>'name' AS model, count(*) AS model_calls,
                count(*) FILTER (
                    WHERE step ? 'input_tokens' AND step ? 'output_tokens'
                ) AS usage_calls,
                sum((step->>'input_tokens')::bigint)::bigint AS input_tokens,
                sum((step->>'output_tokens')::bigint)::bigint AS output_tokens
            FROM selected, jsonb_array_elements(steps) AS event(step)
            WHERE step->>'stage' IN ('model', 'verify')
            GROUP BY step->>'name' ORDER BY model_calls DESC, model
            """,
            arguments,
        ).fetchall()
    return {"from": start, "through": through, "summary": summary, "items": items, "models": models}


@router.get("/api/v1/runtime-health/turns/{turn_id}")
def runtime_turn(request: Request, response: Response, turn_id: UUID):
    response.headers["cache-control"] = "no-store"
    with _repository(request).transaction() as connection:
        connection.execute("SET TRANSACTION READ ONLY")
        row = (
            connection.execute(
                "SELECT * FROM runtime_turn_diagnostics WHERE turn_id=%s", [turn_id]
            ).fetchone()
            if _has_diagnostics(connection)
            else None
        )
    if row is None:
        raise HTTPException(
            status_code=404, detail="本轮没有服务端诊断记录", headers={"cache-control": "no-store"}
        )
    return row
