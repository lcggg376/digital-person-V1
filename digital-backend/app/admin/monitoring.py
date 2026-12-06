"""Read operational snapshots and run a bounded local health probe."""

from datetime import UTC, datetime, timedelta, timezone
from time import perf_counter

from fastapi import APIRouter, Request, Response
from psycopg import sql
from starlette.concurrency import run_in_threadpool

from app.admin.common import admin_repository, record_audit
from app.admin.job_store import _jobs_view as _managed_jobs_view
from app.admin.resources import mood, runtime_health
from app.agent_harness.diagnostics import SUCCESS, safe_label
from app.api.routes.runtime_health import _has_diagnostics, _repository
from app.demo import DemoError
from app.knowledge.answer import _run_local, _vectorize
from app.knowledge.repository import KnowledgeError

router = APIRouter(prefix="/monitoring", tags=["admin monitoring"])
_SHANGHAI = timezone(timedelta(hours=8))

_INGESTION_VIEW = """
    WITH jobs AS (
        SELECT id, CASE status WHEN 'ready' THEN 'succeeded' WHEN 'interrupted' THEN 'failed'
                                               ELSE status END AS status,
               coalesce(finished_at, stage_started_at, started_at, created_at) AS updated_at,
               jsonb_build_object('code', coalesce(diagnostic_code, status)) AS error
        FROM ingestion_jobs
    )
"""


def _table_exists(connection, name):
    return connection.execute("SELECT to_regclass(%s) IS NOT NULL AS present", [name]).fetchone()[
        "present"
    ]


def _jobs_view(connection, repository):
    if _table_exists(connection, "admin_jobs"):
        return _managed_jobs_view(repository)
    return sql.SQL(_INGESTION_VIEW)


def _daily_usage(connection, through):
    midnight = through.astimezone(_SHANGHAI).replace(hour=0, minute=0, second=0, microsecond=0)
    start = midnight - timedelta(days=6)
    days = {
        (start.date() + timedelta(days=offset)): {
            "day": (start.date() + timedelta(days=offset)).isoformat(),
            "units": 0,
            "turns": 0,
            "p50_ms": None,
            "p95_ms": None,
            "input_tokens": 0,
            "output_tokens": 0,
            "model_calls": 0,
            "usage_calls": 0,
        }
        for offset in range(7)
    }
    if _table_exists(connection, "learning_records"):
        for row in connection.execute(
            """SELECT (created_at AT TIME ZONE 'Asia/Shanghai')::date AS day,
                count(DISTINCT document_id) AS units FROM learning_records
                WHERE created_at BETWEEN %s AND %s AND status <> 'deleted'
                      AND workflow = 'whole_document' GROUP BY day""",
            [start, through],
        ).fetchall():
            days[row["day"]]["units"] = row["units"]

    usage = []
    if _has_diagnostics(connection):
        for row in connection.execute(
            """SELECT (started_at AT TIME ZONE 'Asia/Shanghai')::date AS day,
                count(*) AS turns, sum(input_tokens)::bigint AS input_tokens,
                sum(output_tokens)::bigint AS output_tokens,
                sum(model_calls)::bigint AS model_calls,
                sum(usage_calls)::bigint AS usage_calls,
                percentile_disc(0.50) WITHIN GROUP (ORDER BY elapsed_ms)
                    FILTER (WHERE status = ANY(%s)) AS p50_ms,
                percentile_disc(0.95) WITHIN GROUP (ORDER BY elapsed_ms)
                    FILTER (WHERE status = ANY(%s)) AS p95_ms
                FROM runtime_turn_diagnostics WHERE started_at BETWEEN %s AND %s GROUP BY day""",
            [list(SUCCESS), list(SUCCESS), start, through],
        ).fetchall():
            day = row.pop("day")
            days[day].update(row)
        usage = connection.execute(
            """SELECT step->>'name' AS model,
                sum((step->>'input_tokens')::bigint)::bigint AS input_tokens,
                sum((step->>'output_tokens')::bigint)::bigint AS output_tokens
                FROM runtime_turn_diagnostics, jsonb_array_elements(steps) AS event(step)
                WHERE started_at BETWEEN %s AND %s AND step->>'stage' IN ('model', 'verify')
                     AND step ? 'input_tokens' AND step ? 'output_tokens' GROUP BY model""",
            [start, through],
        ).fetchall()
    return list(days.values()), usage


def _cost_summary(series, usage, rates):
    model_calls = sum(row["model_calls"] for row in series)
    usage_calls = sum(row["usage_calls"] for row in series)
    missing = sorted({safe_label(row["model"]) for row in usage if row["model"] not in rates})
    estimate = None
    if usage and model_calls == usage_calls and not missing:
        estimate = round(
            sum(
                row["input_tokens"] * rates[row["model"]].input_cny_per_million
                + row["output_tokens"] * rates[row["model"]].output_cny_per_million
                for row in usage
            )
            / 1_000_000,
            7,
        )
    return {
        "input_tokens": sum(row["input_tokens"] for row in series),
        "output_tokens": sum(row["output_tokens"] for row in series),
        "model_calls": model_calls,
        "usage_calls": usage_calls,
        "estimated_cny": estimate,
        "missing_rates": missing,
        "rates_configured": bool(rates),
    }


def _dashboard_data(request, through):
    repository = _repository(request)
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        series, usage = _daily_usage(connection, through)
        knowledge = connection.execute("""
            SELECT status, count(*) AS count FROM documents
            WHERE deleted_at IS NULL GROUP BY status ORDER BY status
        """).fetchall()
        tasks = connection.execute(
            _jobs_view(connection, repository)
            + sql.SQL("""
            SELECT status, count(*) AS count FROM jobs WHERE status IN ('queued', 'running')
            OR updated_at >= %s GROUP BY status ORDER BY status
        """),
            [through - timedelta(days=7)],
        ).fetchall()
    rates = request.app.state.settings.admin_monitoring_token_rates
    return {
        "series": series,
        "knowledge": knowledge,
        "tasks": tasks,
        "cost": _cost_summary(series, usage, rates),
    }


@router.get("/dashboard")
async def dashboard(request: Request, response: Response):
    response.headers["Cache-Control"] = "no-store"
    through = datetime.now(UTC)
    snapshot = await run_in_threadpool(_dashboard_data, request, through)
    snapshot["worker_available"] = (await run_in_threadpool(_repository(request).worker_status))[
        "available"
    ]
    try:
        snapshot["mood"] = await mood(request, response)
    except KnowledgeError:
        snapshot["mood"] = None
    return {"id": "dashboard", "checked_at": through, **snapshot}


def _recent_errors(repository):
    since = datetime.now(UTC) - timedelta(days=7)
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION READ ONLY")
        events = connection.execute(
            _jobs_view(connection, repository)
            + sql.SQL("""
            SELECT id, updated_at AS at, status, error->>'code' AS code, 'job' AS resource
            FROM jobs WHERE status IN ('failed', 'partially_succeeded') AND updated_at >= %s
            ORDER BY updated_at DESC, id LIMIT 12
        """),
            [since],
        ).fetchall()
        if _has_diagnostics(connection):
            events += connection.execute(
                """
                SELECT turn_id AS id, started_at AS at, status, status AS code, 'turn' AS resource
                FROM runtime_turn_diagnostics WHERE NOT status = ANY(%s) AND started_at >= %s
                ORDER BY started_at DESC, turn_id LIMIT 12
            """,
                [[*SUCCESS, "cancelled"], since],
            ).fetchall()
    events = sorted(events, key=lambda item: item["at"], reverse=True)[:12]
    return [{**row, "code": safe_label(row["code"]) if row["code"] else None} for row in events]


@router.get("/health")
def health(request: Request, response: Response):
    snapshot = runtime_health(request, response)
    statuses = {item["status"] for item in snapshot["services"]}
    overall = next(
        level for level in ("unavailable", "warning", "ok") if level == "ok" or level in statuses
    )
    try:
        errors = _recent_errors(_repository(request))
    except KnowledgeError:
        errors = None
    return {**snapshot, "id": "health", "overall": overall, "errors": errors}


def _probe_index(repository):
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION READ ONLY")
        coverage = connection.execute("""
            SELECT count(*) AS ready, count(*) FILTER (WHERE NOT EXISTS (
                SELECT 1 FROM document_chunks c WHERE c.document_id=d.id
                AND c.parse_version=d.active_parse_version
            )) AS missing FROM documents d WHERE d.deleted_at IS NULL AND d.status='ready'
        """).fetchone()
    if coverage["missing"]:
        return "warning", f"就绪资料中有 {coverage['missing']} 份缺少当前索引片段。"
    if not coverage["ready"]:
        return "warning", "暂无就绪资料可供检索演练。"
    return "ok", f"{coverage['ready']} 份就绪资料均有当前索引片段。"


def _probe_database(repository):
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION READ ONLY")
        row = connection.execute(
            "SELECT '[0,1]'::vector <=> '[1,0]'::vector AS distance"
        ).fetchone()
    if row["distance"] != 1:
        return "warning", "向量运算结果异常。"
    return "ok", "PostgreSQL 已响应，向量距离运算正常。"


def _probe_search(repository):
    vector = _vectorize("本机资料库体检")
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION READ ONLY")
        sample = connection.execute("""
            SELECT id FROM documents WHERE deleted_at IS NULL AND status='ready'
            AND active_parse_version IS NOT NULL ORDER BY updated_at DESC,id LIMIT 1
        """).fetchone()
    if sample is None:
        return "warning", f"已生成 {len(vector)} 维查询向量，暂无就绪资料可测试检索。"
    matches = repository.search(vector, [sample["id"]], limit=1)
    if not matches:
        return "warning", "已生成查询向量，测试资料没有可匹配的当前版本索引。"
    return "ok", f"已生成 {len(vector)} 维查询向量并从现有索引命中片段。"


@router.post("/health/probe")
async def deep_probe(request: Request, response: Response):
    response.headers["Cache-Control"] = "no-store"
    repository = await run_in_threadpool(admin_repository, request)
    checks = []

    async def check(identity, label, invoke):
        started = perf_counter()
        try:
            status, detail = await invoke()
        except (KnowledgeError, DemoError) as error:
            status, detail = "unavailable", error.message
        checks.append(
            {
                "id": identity,
                "label": label,
                "status": status,
                "detail": detail,
                "elapsed_ms": round((perf_counter() - started) * 1000),
            }
        )

    async def worker():
        heartbeat = await run_in_threadpool(repository.worker_status)
        return (
            ("ok", "近期收到资料处理服务心跳。")
            if heartbeat["available"]
            else ("warning", "未收到资料处理服务心跳。")
        )

    await check(
        "database", "数据库与向量扩展", lambda: run_in_threadpool(_probe_database, repository)
    )
    await check("worker", "资料处理心跳", worker)
    await check("index", "当前索引覆盖", lambda: run_in_threadpool(_probe_index, repository))
    await check(
        "embedding",
        "本机向量推理与检索",
        lambda: _run_local(_probe_search, repository, local_timeout=20),
    )
    result = "succeeded" if all(row["status"] == "ok" for row in checks) else "failed"

    def audit():
        with repository.transaction() as connection:
            return record_audit(
                connection,
                action="health.probe",
                object_type="health",
                object_id="current",
                status=result,
                fields={"status": result},
            )

    audit_id = await run_in_threadpool(audit)
    return {"id": audit_id, "checked_at": datetime.now(UTC), "status": result, "checks": checks}
