import hashlib
import json
from threading import Lock
from uuid import uuid4

from fastapi import APIRouter, Request
from fastapi.encoders import jsonable_encoder
from psycopg import sql
from psycopg.types.json import Jsonb

from app.demo import DemoError
from app.knowledge.api import service

router = APIRouter(tags=["admin"])
_migration_lock = Lock()
_AUDIT_FIELDS = {
    "before",
    "after",
    "code",
    "status",
    "source",
    "display_name",
    "subject",
    "course",
    "topic",
    "title",
    "name",
    "active",
    "enabled",
    "phase",
    "stage",
    "cleanup_status",
    "version",
    "model_mode",
    "modules",
    "document_ids",
    "attempt",
    "generation",
    "revision",
    "changed",
}


class AdminError(DemoError):
    def __init__(self, code, message, status=400, *, field_errors=None, retryable=None):
        super().__init__(code, message, status, status >= 500 if retryable is None else retryable)
        self.field_errors = field_errors

    def payload(self):
        result = super().payload()
        if self.field_errors:
            result["field_errors"] = self.field_errors
        return result


def migrate_common(repository):
    with repository.transaction() as connection:
        connection.execute(
            "SELECT pg_advisory_xact_lock(hashtextextended(%s, 0))",
            [f"{repository.schema}.admin"],
        )
        connection.execute("""
            CREATE TABLE IF NOT EXISTS admin_schema (
                version integer PRIMARY KEY
            );
            INSERT INTO admin_schema(version)
                SELECT 1 WHERE NOT EXISTS (SELECT 1 FROM admin_schema);
            """)
        if connection.execute("SELECT version FROM admin_schema").fetchone()["version"] != 1:
            raise AdminError("ADMIN_SCHEMA_VERSION", "管理数据库版本不兼容，原记录已保留", 503)
        connection.execute("""
            CREATE TABLE IF NOT EXISTS admin_receipts (
                action text NOT NULL,
                request_key text NOT NULL,
                fingerprint text NOT NULL,
                response jsonb NOT NULL,
                created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
                PRIMARY KEY (action, request_key)
            );
            CREATE TABLE IF NOT EXISTS admin_audit_events (
                id uuid PRIMARY KEY,
                action text NOT NULL,
                object_type text NOT NULL,
                object_id text,
                task_id text,
                request_id text,
                status text NOT NULL,
                fields jsonb NOT NULL,
                created_at timestamptz NOT NULL DEFAULT clock_timestamp()
            );
            CREATE INDEX IF NOT EXISTS admin_audit_object
                ON admin_audit_events(object_type, object_id, created_at DESC);
            CREATE INDEX IF NOT EXISTS admin_audit_task
                ON admin_audit_events(task_id, created_at DESC);
            CREATE INDEX IF NOT EXISTS admin_audit_recent
                ON admin_audit_events(created_at DESC, id);
            """)


def admin_repository(request: Request):
    repository = service(request).repository
    with _migration_lock:
        if getattr(request.app.state, "admin_migrated_repository", None) is not repository:
            migrate_common(repository)
            request.app.state.admin_migrated_repository = repository
    return repository


def request_key(request):
    values = request.headers.getlist("idempotency-key")
    if (
        len(values) != 1
        or not 1 <= len(values[0]) <= 128
        or any(not 33 <= ord(character) <= 126 for character in values[0])
    ):
        raise AdminError("INVALID_IDEMPOTENCY_KEY", "请求标识缺失或格式无效", 422)
    return values[0]


def input_fingerprint(payload):
    canonical = json.dumps(jsonable_encoder(payload), sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def find_receipt(connection, *, action, key, fingerprint):
    lock_key = json.dumps([action, key], separators=(",", ":"))
    connection.execute("SELECT pg_advisory_xact_lock(hashtextextended(%s, 0))", [lock_key])
    row = connection.execute(
        "SELECT fingerprint,response FROM admin_receipts WHERE action=%s AND request_key=%s",
        [action, key],
    ).fetchone()
    if row is None:
        return None
    if row["fingerprint"] != fingerprint:
        raise AdminError("IDEMPOTENCY_CONFLICT", "该请求标识已用于不同的输入", 409)
    return row["response"]


def save_receipt(connection, *, action, key, fingerprint, response):
    connection.execute(
        "INSERT INTO admin_receipts(action,request_key,fingerprint,response) VALUES(%s,%s,%s,%s)",
        [action, key, fingerprint, Jsonb(jsonable_encoder(response))],
    )


def _safe_audit_fields(fields):
    return {
        key: _safe_audit_fields(value) if isinstance(value, dict) else jsonable_encoder(value)
        for key, value in fields.items()
        if key in _AUDIT_FIELDS
    }


def record_audit(
    connection,
    *,
    action,
    object_type,
    object_id=None,
    status,
    request_id=None,
    task_id=None,
    fields=None,
):
    identifier = uuid4()
    connection.execute(
        """INSERT INTO admin_audit_events
           (id,action,object_type,object_id,task_id,request_id,status,fields)
           VALUES(%s,%s,%s,%s,%s,%s,%s,%s)""",
        [
            identifier,
            action,
            object_type,
            str(object_id) if object_id is not None else None,
            str(task_id) if task_id is not None else None,
            str(request_id) if request_id is not None else None,
            status,
            Jsonb(_safe_audit_fields(fields or {})),
        ],
    )
    return identifier


def query_page(request, *, sort_fields, default_sort="id", descending=False):
    params = request.query_params
    try:
        page = int(params.get("page", "1"))
        limit = int(params.get("per_page", "25"))
        if page < 1 or not 1 <= limit <= 100 or page > 10_000_000:
            raise ValueError
    except ValueError as error:
        raise AdminError("INVALID_PAGINATION", "页码或每页条数无效", 422) from error
    sort = params.get("sort", default_sort)
    order = params.get("order", "DESC" if descending else "ASC").upper()
    if sort not in sort_fields or order not in {"ASC", "DESC"}:
        raise AdminError("INVALID_SORT", "不支持此排序条件", 422)
    ids = tuple(value for value in params.get("ids", "").split(",") if value)
    if len(ids) > 100:
        raise AdminError("INVALID_IDS", "每次最多读取 100 个标识", 422)
    return page, limit, sort, order, ids


def list_page(request, records, *, sort_fields, default_sort="id", descending=False):
    page, limit, sort, order, ids = query_page(
        request, sort_fields=sort_fields, default_sort=default_sort, descending=descending
    )
    records = [record for record in records if not ids or str(record["id"]) in ids]
    records.sort(key=lambda record: str(record["id"]))
    records.sort(
        key=lambda record: (record.get(sort) is not None, record.get(sort)),
        reverse=order == "DESC",
    )
    start = (page - 1) * limit
    return {"items": records[start : start + limit], "total": len(records)}


def _audit_entry(row):
    # Older releases used both singular and plural names for the same object.
    return {**row, "object_type": "documents"} if row["object_type"] == "document" else row


@router.get("/audit-events")
def audit_events(request: Request):
    fields = {"id", "action", "object_type", "object_id", "task_id", "status", "created_at"}
    page, limit, sort, order, ids = query_page(
        request, sort_fields=fields, default_sort="created_at", descending=True
    )
    clauses, values = [], []
    for name in ("action", "object_type", "object_id", "task_id", "status", "request_id"):
        value = request.query_params.get(name)
        if name == "object_type" and value in {"document", "documents"}:
            clauses.append(sql.SQL("object_type IN ('document', 'documents')"))
        elif value is not None:
            clauses.append(sql.SQL("{}=%s").format(sql.Identifier(name)))
            values.append(value)
    if ids:
        clauses.append(sql.SQL("id::text=ANY(%s)"))
        values.append(list(ids))
    where = sql.SQL(" WHERE ") + sql.SQL(" AND ").join(clauses) if clauses else sql.SQL("")
    with admin_repository(request).transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        count = connection.execute(
            sql.SQL("SELECT count(*) AS total FROM admin_audit_events") + where, values
        ).fetchone()["total"]
        records = connection.execute(
            sql.SQL("SELECT * FROM admin_audit_events")
            + where
            + sql.SQL(" ORDER BY {} {}, id ASC LIMIT %s OFFSET %s").format(
                sql.SQL("CASE object_type WHEN 'document' THEN 'documents' ELSE object_type END")
                if sort == "object_type" else sql.Identifier(sort),
                sql.SQL(order),
            ),
            [*values, limit, (page - 1) * limit],
        ).fetchall()
    return {"items": [_audit_entry(row) for row in records], "total": count}


@router.get("/audit-events/{event_id}")
def audit_event(event_id: str, request: Request):
    with admin_repository(request).transaction() as connection:
        result = connection.execute(
            "SELECT * FROM admin_audit_events WHERE id::text=%s", [event_id]
        ).fetchone()
    if result is None:
        raise AdminError("NOT_FOUND", "未找到该审计记录", 404)
    return _audit_entry(result)
