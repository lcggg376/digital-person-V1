"""Management projections and audited writes for the local companion."""

import json
from collections.abc import Callable
from contextlib import contextmanager
from datetime import UTC, datetime, timedelta
from typing import Annotated
from uuid import UUID, uuid4

from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response
from fastapi.encoders import jsonable_encoder
from fastapi.responses import JSONResponse
from psycopg import sql
from starlette.concurrency import run_in_threadpool

from app.admin.common import (
    AdminError,
    admin_repository,
    find_receipt,
    input_fingerprint,
    list_page,
    query_page,
    record_audit,
    request_key,
    save_receipt,
)
from app.admin.job_store import job_counts
from app.agent_harness.diagnostics import SUCCESS
from app.api.routes import runtime_health as legacy_health
from app.companion_mood import LOCAL_USER, ROLE
from app.knowledge.api import (
    Metadata,
    OrganizationRequest,
    OrganizationReview,
    commit_document_deletion,
    service,
)
from app.knowledge.learning_store import _PUBLIC_RECORD, LearningStore
from app.knowledge.organization_store import (
    _SUGGESTION_CHAPTERS,
    OrganizationStore,
    _public_suggestion,
)
from app.knowledge.reindex_api import reindex_statuses
from app.knowledge.repository import (
    _ACTIVE_CHUNK_COUNT,
    CLEANUP_WAITING_FOR_INGESTION,
    PROJECT_ROOT,
    KnowledgeError,
    MetadataValidationError,
)
from app.knowledge.user_memory import memory_schema
from app.learning.catalog import RATINGS, LearningCatalog, normalize_topic_name
from app.learning.catalog_api import NewTopic, TopicChange
from app.learning.opening import DAILY_MATERIAL
from app.learning.service import _source_status
from app.personality import UpdatePersonality, read_settings, save_settings

router = APIRouter()
Repository = Annotated[object, Depends(admin_repository)]


class Page:
    def __init__(self, request: Request):
        self.request = request
        self.ids = request.query_params.get("ids")

    def read(
        self,
        connection,
        query,
        values,
        *,
        sorts: tuple[str, ...],
        default_sort="id",
        descending=False,
        project: Callable = dict,
    ):
        page, limit, column, direction, identities = query_page(
            self.request,
            sort_fields={*sorts, "id"},
            default_sort=default_sort,
            descending=descending,
        )
        if isinstance(query, str):
            query = sql.SQL(query)
        source = sql.SQL("SELECT * FROM ({}) AS admin_rows").format(query)
        values = list(values)
        if identities:
            source += sql.SQL(" WHERE id::text = ANY(%s)")
            values.append(list(identities))
        total = connection.execute(
            sql.SQL("SELECT count(*) AS total FROM ({}) AS filtered").format(source), values
        ).fetchone()["total"]
        ordering = sql.SQL(" ORDER BY {} {} NULLS LAST, id ASC LIMIT %s OFFSET %s").format(
            sql.Identifier(column), sql.SQL(direction)
        )
        rows = connection.execute(
            source + ordering, [*values, limit, (page - 1) * limit]
        ).fetchall()
        return {"items": [project(row) for row in rows], "total": total}


Pagination = Annotated[Page, Depends(Page)]


def _select_filters(columns):
    conditions, values = [], []
    for column, value in columns.items():
        if value is not None:
            conditions.append(f" AND {column}=%s")
            values.append(value.strip() if isinstance(value, str) else value)
    return "".join(conditions), values


def _only_record(row, code, message):
    if row is None:
        raise AdminError(code, message, 404)
    return row


@contextmanager
def _audited(repository, action, object_type, object_id=None, *, request_id=None):
    def write(connection, *, identity=object_id, status="succeeded", fields=None, task_id=None):
        record_audit(
            connection,
            action=action,
            object_type=object_type,
            object_id=identity,
            request_id=request_id,
            task_id=task_id,
            status=status,
            fields=fields,
        )

    try:
        yield write
    except (AdminError, KnowledgeError) as error:
        try:
            with repository.transaction() as connection:
                write(connection, status="failed", fields={"code": error.code})
        except KnowledgeError:
            # The same unavailable store cannot retain a separate failure record.
            pass
        raise


_DOCUMENT_FIELDS = ("display_name", "subject", "course", "topic", "learning_status", "chunk_count")


@router.get("/documents")
def documents(
    repository: Repository,
    page: Pagination,
    subject: str | None = None,
    course: str | None = None,
    topic: str | None = None,
    status: str | None = None,
    learning_status: str | None = None,
    q: Annotated[str | None, Query(max_length=255)] = None,
):
    filters, values = _select_filters(
        {"d.subject": subject, "d.course": course, "d.topic": topic,
         "d.status": status, "d.learning_status": learning_status}
    )
    if q and q.strip():
        filters += " AND strpos(lower(d.display_name), lower(%s)) > 0"
        values.append(q.strip())
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        result = page.read(
            connection,
            f"""SELECT d.*, j.id AS job_id, j.stage, {_ACTIVE_CHUNK_COUNT} FROM documents d
               LEFT JOIN ingestion_jobs j ON j.document_id=d.id AND j.generation=d.generation
               WHERE d.deleted_at IS NULL"""
            + filters,
            values,
            sorts=(*_DOCUMENT_FIELDS, "status", "created_at", "updated_at", "original_name"),
            default_sort="created_at",
            descending=True,
            project=repository.public,
        )
    statuses = reindex_statuses(repository, [item["id"] for item in result["items"]])
    for item in result["items"]:
        item["reindex_status"] = statuses.get(item["id"])
    return result


@router.get("/documents/{identity}")
def document(identity: UUID, repository: Repository):
    row = repository.get_document(identity)
    return {**row, "reindex_status": reindex_statuses(repository, [identity]).get(identity)}


@router.get("/documents/{identity}/content")
def content(
    identity: UUID,
    repository: Repository,
    offset: Annotated[int, Query(ge=0)] = 0,
    limit: Annotated[int, Query(ge=1, le=100)] = 20,
    block_id: Annotated[UUID | None, Query(alias="blockId")] = None,
    parse_version: Annotated[UUID | None, Query(alias="parseVersion")] = None,
):
    return repository.content(
        identity, offset=offset, limit=limit, block_id=block_id, parse_version=parse_version
    )


@router.get("/documents/{identity}/chapters")
def chapters(identity: UUID, repository: Repository):
    return repository.chapters(identity)


@router.patch("/documents/{identity}")
def update_document(identity: UUID, values: Metadata, repository: Repository):
    changes = values.model_dump(exclude_unset=True)
    with _audited(repository, "document.update", "documents", identity) as audit:

        def record(connection, previous, updated):
            fields = {key: {"before": previous[key], "after": updated[key]} for key in changes}
            audit(connection, fields=fields)

        try:
            return repository.update_metadata(identity, changes, record_change=record)
        except MetadataValidationError as error:
            if error.field is None:
                raise
            raise AdminError(
                error.code,
                error.message,
                error.status,
                field_errors={error.field: error.message},
            ) from error


_CLEANUP_STATUS = """CASE WHEN NOT cleanup_pending THEN 'completed'
    WHEN cleanup_error IS NULL OR cleanup_error=%s THEN 'pending'
    ELSE 'failed' END"""
_CLEANUP_COLUMNS = f"""SELECT id,id AS document_id,display_name,deleted_at,cleanup_pending,
    cleanup_error,{_CLEANUP_STATUS} AS status FROM documents"""


def _cleanup_result(result):
    status = "completed"
    if result["cleanup_pending"]:
        status = (
            "pending"
            if result["cleanup_error"] in (None, CLEANUP_WAITING_FOR_INGESTION)
            else "failed"
        )
    return {**result, "document_id": result["id"], "status": status}


def _stored_cleanup(connection, identity):
    row = connection.execute(
        _CLEANUP_COLUMNS + " WHERE id=%s", [CLEANUP_WAITING_FOR_INGESTION, identity]
    ).fetchone()
    _only_record(row, "DOCUMENT_NOT_FOUND", "资料不存在或已删除")
    if row["deleted_at"] is None:
        raise AdminError("NOT_DELETED", "资料尚未删除", 409)
    return row


@router.delete("/documents/{identity}")
async def remove_document(identity: UUID, request: Request, repository: Repository):
    with _audited(repository, "document.delete", "documents", identity) as audit:
        result = await commit_document_deletion(
            identity, request.app.state.qa_registry, repository, record_change=audit
        )
    try:
        result = await run_in_threadpool(service(request).cleanup, identity)
    except KnowledgeError:
        # Deletion is already committed. The worker can resume the independently tracked cleanup.
        pass
    return _cleanup_result(result)


@router.get("/deletion-cleanups")
def deletion_cleanups(repository: Repository, page: Pagination, status: str | None = None):
    where = " WHERE status=%s" if status is not None else ""
    query = f"SELECT * FROM ({_CLEANUP_COLUMNS} WHERE deleted_at IS NOT NULL) AS cleanups" + where
    values = [CLEANUP_WAITING_FOR_INGESTION]
    if status is not None:
        values.append(status)
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        return page.read(
            connection,
            query,
            values,
            sorts=("deleted_at", "display_name", "status"),
            default_sort="deleted_at",
            descending=True,
        )


@router.get("/deletion-cleanups/{identity}")
def deletion_cleanup(identity: UUID, repository: Repository):
    with repository.transaction() as connection:
        return _stored_cleanup(connection, identity)


@router.post("/deletion-cleanups/{identity}/retry")
def retry_cleanup(identity: UUID, request: Request, repository: Repository):
    with _audited(repository, "document.cleanup", "deletion-cleanups", identity) as audit:

        def record(connection, result):
            status = _cleanup_result(result)["status"]
            audit(
                connection,
                status={"completed": "succeeded", "pending": "accepted"}.get(status, "failed"),
            )

        result = service(request).cleanup(identity, record_change=record)
    return _cleanup_result(result)


@router.get("/learning-topics")
def learning_topics(
    repository: Repository,
    page: Pagination,
    document_id: UUID | None = None,
    enabled: bool | None = None,
):
    filters, args = _select_filters({"t.document_id": document_id, "t.enabled": enabled})
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        return page.read(
            connection,
            """SELECT t.id,t.document_id,t.name,t.enabled
               FROM learning_topics t JOIN documents d ON d.id=t.document_id
               WHERE d.deleted_at IS NULL"""
            + filters,
            args,
            sorts=("name", "enabled", "document_id"),
        )


@router.get("/learning-topics/{identity}")
def learning_topic(identity: UUID, repository: Repository):
    with repository.transaction() as connection:
        row = connection.execute(
            """SELECT t.* FROM learning_topics t JOIN documents d ON d.id=t.document_id
               WHERE t.id=%s AND d.deleted_at IS NULL""",
            [identity],
        ).fetchone()
    return _only_record(row, "LEARNING_TOPIC_NOT_FOUND", "资料主题不存在")


@router.post("/learning-topics", status_code=201)
def create_learning_topic(values: NewTopic, request: Request, repository: Repository):
    key = request_key(request)
    action = "learning-topic.create"
    with _audited(repository, action, "learning-topics", request_id=key) as audit:
        try:
            name = normalize_topic_name(values.name)
        except KnowledgeError as error:
            raise AdminError(
                error.code, error.message, 422, field_errors={"name": error.message}
            ) from error
        fingerprint = input_fingerprint({"document_id": str(values.document_id), "name": name})
        with repository.transaction() as connection:
            existing = find_receipt(connection, action=action, key=key, fingerprint=fingerprint)
            if existing is not None:
                return existing
            topic = LearningCatalog(repository).create_topic(
                values.document_id, name, connection=connection
            )
            response = jsonable_encoder(topic)
            save_receipt(
                connection, action=action, key=key, fingerprint=fingerprint, response=response
            )
            audit(connection, identity=topic["id"], status="accepted")
            return response


@router.patch("/learning-topics/{identity}")
def change_learning_topic(identity: UUID, values: TopicChange, repository: Repository):
    with _audited(repository, "learning-topic.update", "learning-topics", identity) as audit:

        def record(connection, updated):
            audit(connection, fields={"changed": list(values.model_fields_set)})

        return LearningCatalog(repository).change_topic(
            identity, values.name, values.enabled, record_change=record
        )


class OrganizationStart(OrganizationRequest):
    document_id: UUID


def _job_projection(record, raw):
    return {**record, "document_id": raw["document_id"], "parse_version": raw["parse_version"]}


def _document_for(repository, table, identity, *, code, message):
    query = sql.SQL("SELECT document_id,parse_version FROM {} WHERE id=%s").format(
        sql.Identifier(table)
    )
    with repository.transaction() as connection:
        row = connection.execute(query, [identity]).fetchone()
    return _only_record(row, code, message)


@router.get("/organization-jobs")
def organization_jobs(
    repository: Repository,
    page: Pagination,
    document_id: UUID | None = None,
    status: str | None = None,
):
    filters, values = _select_filters({"j.document_id": document_id, "j.status": status})
    store = OrganizationStore(repository)
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        store._expire(connection)
        return page.read(
            connection,
            """SELECT j.id,j.document_id,j.parse_version,j.chapter_id,j.status,j.message,
                      j.created_at,j.total_batches,j.verified_count,j.candidate_count,
                      d.display_name AS document_name
               FROM organization_jobs j JOIN documents d ON d.id=j.document_id
               WHERE TRUE"""
            + filters,
            values,
            sorts=("created_at", "status", "document_name", "document_id"),
            default_sort="created_at",
            descending=True,
        )


@router.post("/organization-jobs", status_code=202)
def start_organization(values: OrganizationStart, repository: Repository):
    with _audited(
        repository,
        "organization.start",
        "organization-jobs",
        values.request_id,
        request_id=values.request_id,
    ) as audit:

        def record(connection, job):
            audit(connection, status="accepted", task_id=job["id"])

        data = OrganizationStore(repository).enqueue(
            values.document_id, values.chapter_id, values.request_id, record_change=record
        )
    return _job_projection(
        data,
        {
            "document_id": values.document_id,
            "parse_version": data.get("parse_version")
            or _document_for(
                repository,
                "organization_jobs",
                data["id"],
                code="ORGANIZATION_JOB_NOT_FOUND",
                message="整理任务不存在",
            )["parse_version"],
        },
    )


def _organization_job_source(repository, identity):
    return _document_for(
        repository,
        "organization_jobs",
        identity,
        code="ORGANIZATION_JOB_NOT_FOUND",
        message="整理任务不存在",
    )


@router.get("/organization-jobs/{identity}")
def organization_job(identity: UUID, repository: Repository):
    source = _organization_job_source(repository, identity)
    data = OrganizationStore(repository).job_status(source["document_id"], identity)
    return _job_projection(data, source)


@router.post("/organization-jobs/{identity}/stop")
def stop_organization(identity: UUID, repository: Repository):
    with _audited(repository, "organization.stop", "organization-jobs", identity) as audit:
        source = _organization_job_source(repository, identity)

        def record(connection, job):
            audit(connection, task_id=job["id"])

        data = OrganizationStore(repository).stop_job(
            source["document_id"], identity, record_change=record
        )
    return _job_projection(data, source)


_SUGGESTIONS = f"""SELECT s.*, f.title as from_title, t.title AS to_title, {_SUGGESTION_CHAPTERS},
    d.display_name AS document_name, d.deleted_at, d.active_parse_version,
    ARRAY(SELECT b.id::text FROM jsonb_array_elements(s.sources) a
          JOIN document_blocks b ON b.id=(a->>'block_id')::uuid
          WHERE b.document_id=s.document_id AND b.parse_version=d.active_parse_version
    ) AS active_blocks
    FROM organization_suggestions s JOIN documents d ON d.id=s.document_id
    LEFT JOIN organization_suggestions f ON f.id=(s.relation->>'from')::uuid
    LEFT JOIN organization_suggestions t ON t.id=(s.relation->>'to')::uuid
    WHERE (s.status<>'pending' OR EXISTS (
        SELECT 1 FROM organization_scope_suggestions p WHERE p.suggestion_id=s.id
    ))"""


def _suggestion_projection(row):
    result = _public_suggestion(row, row, set(row["active_blocks"]))
    return {
        **result,
        "document_id": row["document_id"],
        "document_name": row["document_name"],
        "parse_version": row["parse_version"],
        "created_at": row["created_at"],
    }


def _read_suggestion(connection, identity):
    row = connection.execute(_SUGGESTIONS + " AND s.id=%s", [identity]).fetchone()
    return _suggestion_projection(_only_record(row, "SUGGESTION_NOT_FOUND", "整理建议不存在"))


@router.get("/organization-suggestions")
def organization_suggestions(
    repository: Repository,
    page: Pagination,
    document_id: UUID | None = None,
    status: str | None = None,
    kind: str | None = None,
):
    filters, values = _select_filters(
        {
            "s.document_id": document_id,
            "s.status": status,
            "s.kind": kind,
        }
    )
    if status is None and page.ids is None:
        filters += " AND s.status IN ('pending','accepted')"
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        return page.read(
            connection,
            _SUGGESTIONS + filters,
            values,
            sorts=("created_at", "title", "kind", "status", "document_id"),
            default_sort="created_at",
            descending=True,
            project=_suggestion_projection,
        )


@router.get("/organization-suggestions/{identity}")
def organization_suggestion(identity: UUID, repository: Repository):
    with repository.transaction() as connection:
        return _read_suggestion(connection, identity)


@router.patch("/organization-suggestions/{identity}")
def review_organization(identity: UUID, values: OrganizationReview, repository: Repository):
    with _audited(repository, "organization.review", "organization-suggestions", identity) as audit:
        source = _document_for(
            repository,
            "organization_suggestions",
            identity,
            code="SUGGESTION_NOT_FOUND",
            message="整理建议不存在",
        )

        def record(connection, result):
            audit(
                connection,
                fields={
                    "status": result["status"],
                    "changed": sorted(values.model_fields_set - {"action"}),
                },
            )

        return OrganizationStore(repository).review(
            source["document_id"],
            identity,
            values.model_dump(mode="json", exclude_unset=True, by_alias=True),
            record_change=record,
            project_result=lambda connection: _read_suggestion(connection, identity),
        )


_RESULT_FIELDS = (
    "answer",
    "rating",
    "feedback",
    "reason",
    "review_advice",
    "reference_answer",
    "sources",
    "source",
    "source_explanation",
    "material_explanation",
    "basis",
    "graded_at",
    "topic_id",
    "feedback_id",
)


def _saved_assessment(assessment):
    if not assessment:
        return None
    results = assessment.get("results", {})
    questions = []
    graded = {}
    for question in assessment.get("questions", []):
        key = question["id"]
        result = results.get(key)
        if not result or result.get("rating") == "未作答":
            continue
        questions.append(
            {
                name: question[name]
                for name in ("id", "text", "type", "topic", "topic_id", "basis")
                if name in question
            }
        )
        feedback = {name: result[name] for name in _RESULT_FIELDS if name in result}
        if "reference_answer" not in feedback and question.get("criterion"):
            feedback["reference_answer"] = question["criterion"]
        if "sources" not in feedback and question.get("sources"):
            feedback["sources"] = question["sources"]
        if "source" not in feedback and question.get("source"):
            feedback["source"] = question["source"]
        graded[key] = feedback
    return {"questions": questions, "results": graded, "graded_count": len(graded)}


def _learning_summary(row):
    state = row["state"]
    projected = {
        name: state[name] for name in ("phase", "summary", "plan", "review") if name in state
    }
    if assessment := _saved_assessment(state.get("assessment")):
        projected["assessment"] = assessment
    if stages := state.get("stages"):
        summaries = []
        for stage in stages:
            visible = {
                name: stage[name]
                for name in (
                    "id",
                    "title",
                    "goal",
                    "stage_rating",
                    "point_ratings",
                    "intro",
                    "review",
                )
                if name in stage
            }
            if assessment := _saved_assessment(stage.get("assessment")):
                visible["assessment"] = assessment
            summaries.append(visible)
        projected["stages"] = summaries
    _source_status(projected, row)
    return projected


def _learning_record(row, *, detail=False):
    visible = {
        key: row[key]
        for key in (
            "id",
            "document_id",
            "document_name",
            "chapter_id",
            "chapter_name",
            "parse_version",
            "workflow",
            "rules_version",
            "status",
            "source_available",
            "created_at",
            "updated_at",
        )
    }
    state = row["state"]
    visible["phase"] = state.get("phase")
    if detail:
        visible["state"] = _learning_summary(row)
    return visible


@router.get("/learning-records")
def learning_records(
    repository: Repository,
    page: Pagination,
    document_id: UUID | None = None,
    workflow: str | None = None,
    rules_version: str | None = None,
    status: str | None = None,
):
    filters, args = _select_filters(
        {
            "r.document_id": document_id,
            "r.workflow": workflow,
            "r.rules_version": rules_version,
            "r.status": status,
        }
    )
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        return page.read(
            connection,
            _PUBLIC_RECORD + " WHERE r.status<>'deleted'" + filters,
            args,
            sorts=(
                "document_name",
                "document_id",
                "created_at",
                "updated_at",
                "workflow",
                "status",
            ),
            default_sort="updated_at",
            descending=True,
            project=_learning_record,
        )


@router.get("/learning-records/{identity}")
def learning_record(identity: UUID, repository: Repository):
    return _learning_record(LearningStore(repository).get(identity), detail=True)


_PROGRESS = """SELECT d.id,d.id AS document_id,d.display_name AS document_name,
    d.active_parse_version AS parse_version,r.id AS record_id,r.status AS record_status,
    r.rules_version,r.workflow,r.state,r.updated_at AS last_learning_at,m.mark
    FROM documents d
    LEFT JOIN LATERAL (
        SELECT r.id,r.status,r.state,r.rules_version,r.workflow,r.updated_at
        FROM learning_records r WHERE r.document_id=d.id AND r.parse_version=d.active_parse_version
            AND r.status IN ('active','finished')
        ORDER BY (r.workflow='whole_document' AND r.rules_version='2.8') DESC,r.updated_at DESC,r.id
        LIMIT 1
    ) r ON TRUE
    LEFT JOIN learning_mastery m ON m.document_id=d.id
    WHERE d.deleted_at IS NULL AND d.status='ready' AND d.active_parse_version IS NOT NULL"""


def _progress_projection(row):
    state = row.pop("state") or {}
    units = (state, *state.get("stages", []))
    distribution = dict.fromkeys(RATINGS, 0)
    for unit in units:
        for result in (unit.get("assessment") or {}).get("results", {}).values():
            rating = result.get("rating")
            if rating in distribution:
                distribution[rating] += 1
    graded = sum(distribution.values())
    if row["record_status"] == "finished" or (row["rules_version"] == "2.8" and graded == 5):
        phase = "completed"
    elif any(unit.get("assessment") for unit in units):
        phase = "assessment"
    else:
        phase = "study" if row["record_id"] else "not_started"
    return {
        **row,
        "phase": phase,
        "graded_count": graded,
        "distribution": distribution,
        "review": state.get("review"),
    }


@router.get("/learning-progress")
def learning_progress(
    repository: Repository,
    page: Pagination,
    document_id: UUID | None = None,
    mark: str | None = None,
):
    filters, values = _select_filters({"d.id": document_id, "m.mark": mark})
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        return page.read(
            connection,
            _PROGRESS + filters,
            values,
            sorts=("document_name", "last_learning_at", "mark"),
            default_sort="document_name",
            project=_progress_projection,
        )


@router.get("/learning-progress/{identity}")
def progress_detail(identity: UUID, repository: Repository):
    with repository.transaction() as connection:
        row = connection.execute(_PROGRESS + " AND d.id=%s", [identity]).fetchone()
    return _progress_projection(_only_record(row, "PROGRESS_NOT_FOUND", "资料进度不存在"))


@router.get("/personality/current")
def personality(request: Request):
    result = read_settings(request)
    return result if isinstance(result, JSONResponse) else {"id": "current", **result.model_dump()}


@router.put("/personality/current")
def update_personality(values: UpdatePersonality, request: Request, repository: Repository):
    attempt_id = uuid4()
    with repository.transaction() as connection:
        record_audit(
            connection,
            action="personality.update",
            object_type="personality",
            object_id="current",
            status="unknown",
            request_id=attempt_id,
            fields={"version": values.version},
        )
    result = save_settings(values, request)
    failed = isinstance(result, JSONResponse)
    if failed and result.status_code == 503:
        # A storage error can occur before or after SQLite commits.
        return result
    with repository.transaction() as connection:
        record_audit(
            connection,
            action="personality.update",
            object_type="personality",
            object_id="current",
            status="failed" if failed else "succeeded",
            request_id=attempt_id,
            fields={"version": values.version if failed else result.version},
        )
    return result if failed else {"id": "current", **result.model_dump()}


@router.get("/mood/current")
async def mood(request: Request, response: Response):
    turns = request.app.state.companion_turns
    snapshot = await turns.current()
    history = getattr(turns.store, "history", None)
    events = await run_in_threadpool(history, (LOCAL_USER, ROLE)) if history else []
    response.headers["Cache-Control"] = "no-store"
    return {
        "id": "current", "comfort": snapshot.comfort / 10,
        "energy": snapshot.energy / 10, "events": events,
    }


def _assets():
    root = PROJECT_ROOT / "digital-client" / "assets" / "avatar"
    records = []
    for kind, glob in (
        ("model", "*.model3.json"),
        ("motion", "Animation/**/*.motion3.json"),
        ("expression", "Exp3/**/*.exp3.json"),
    ):
        for path in root.glob(glob):
            if path.is_file() and path.resolve().is_relative_to(root.resolve()):
                relative = path.relative_to(root).as_posix()
                records.append(
                    {
                        "id": relative.replace("/", ":"),
                        "kind": kind,
                        "name": path.name,
                        "path": relative,
                    }
                )
    records.extend(
        {"id": f"daily-material-{index}", "kind": "daily_material", "name": material}
        for index, material in enumerate(DAILY_MATERIAL, start=1)
    )
    return records


@router.get("/companion-assets")
def companion_assets(request: Request, kind: str | None = None):
    return list_page(
        request,
        [asset for asset in _assets() if kind is None or asset["kind"] == kind],
        sort_fields={"id", "kind", "name"},
    )


@router.get("/companion-assets/{identity}")
def companion_asset(identity: str):
    row = next((asset for asset in _assets() if asset["id"] == identity), None)
    return _only_record(row, "COMPANION_ASSET_NOT_FOUND", "角色素材不存在")


def _memory_items(repository):
    return sql.SQL("""SELECT m.id,m.record_id,m.source_id,m.kind,m.body,m.summarized,m.scope,
        m.superseded,m.recorded_at,r.document_id,
        COALESCE(r.status<>'deleted',FALSE) AS source_available
        FROM {}.memory_items m LEFT JOIN learning_records r ON r.id=m.record_id
        WHERE m.user_id=%s""").format(sql.Identifier(memory_schema(repository)))


@router.get("/memories")
def memories(
    repository: Repository,
    page: Pagination,
    record_id: UUID | None = None,
    kind: str | None = None,
):
    filters, values = _select_filters({"m.record_id": record_id, "m.kind": kind})
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        return page.read(
            connection,
            _memory_items(repository) + sql.SQL(filters),
            [LOCAL_USER, *values],
            sorts=("kind", "record_id", "recorded_at", "scope"),
            default_sort="recorded_at",
            descending=True,
        )


@router.get("/memories/{identity}")
def memory(identity: UUID, repository: Repository):
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        row = connection.execute(
            _memory_items(repository) + sql.SQL(" AND m.id=%s"), [LOCAL_USER, identity]
        ).fetchone()
        item = _only_record(row, "MEMORY_NOT_FOUND", "长期记忆不存在")
        deliveries = connection.execute(
            sql.SQL("""SELECT delivery_id AS id, delivered_at FROM {}.memory_deliveries
                WHERE user_id=%s AND memory_id=%s ORDER BY delivered_at DESC, delivery_id LIMIT 100
                """).format(sql.Identifier(memory_schema(repository))),
            [LOCAL_USER, identity],
        ).fetchall()
    return {**item, "deliveries": deliveries}


def _memory_jobs(repository):
    return sql.SQL("""SELECT m.record_id AS id,m.record_id,m.completed_at,
        m.status,m.attempts,m.ready_at,
        r.document_id,COALESCE(r.status<>'deleted',FALSE) AS source_available
        FROM {}.memory_jobs m LEFT JOIN learning_records r ON r.id=m.record_id
        WHERE m.user_id=%s""").format(sql.Identifier(memory_schema(repository)))


@router.get("/memory-jobs")
def memory_jobs(
    repository: Repository,
    page: Pagination,
    record_id: UUID | None = None,
    status: str | None = None,
):
    filters, values = _select_filters({"m.record_id": record_id, "m.status": status})
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        return page.read(
            connection,
            _memory_jobs(repository) + sql.SQL(filters),
            [LOCAL_USER, *values],
            sorts=("record_id", "status", "completed_at", "attempts"),
            default_sort="completed_at",
            descending=True,
        )


@router.get("/memory-jobs/{identity}")
def memory_job(identity: UUID, repository: Repository):
    with repository.transaction() as connection:
        row = connection.execute(
            _memory_jobs(repository) + sql.SQL(" AND m.record_id=%s"), [LOCAL_USER, identity]
        ).fetchone()
    return _only_record(row, "MEMORY_JOB_NOT_FOUND", "记忆提炼任务不存在")


@router.get("/runtime-health/current")
def runtime_health(request: Request, response: Response):
    report = legacy_health.runtime_health(request, response).model_dump()
    worker = {
        "id": "worker",
        "label": "资料处理 Worker",
        "status": "unavailable",
        "detail": "暂时无法读取 Worker 心跳。",
    }
    latest_call = None
    try:
        repository = legacy_health._repository(request)
        heartbeat = repository.worker_status()
        worker.update(
            status="ok" if heartbeat["available"] else "warning",
            detail="近期收到 Worker 心跳。" if heartbeat["available"] else "未收到 Worker 心跳。",
        )
        with repository.transaction() as connection:
            connection.execute("SET TRANSACTION READ ONLY")
            if legacy_health._has_diagnostics(connection):
                latest_call = connection.execute("""SELECT turn_id,started_at,status FROM
                    runtime_turn_diagnostics WHERE model_calls>0
                    AND started_at >= clock_timestamp() - interval '7 days'
                    ORDER BY started_at DESC,turn_id LIMIT 1""").fetchone()
    except KnowledgeError:
        pass
    settings = request.app.state.settings
    return {
        "id": "current",
        **report,
        "services": [*report["services"], worker],
        "models": {
            "text": settings.deepseek_model,
            "asr": settings.mimo_asr_model,
            "tts": settings.mimo_tts_model,
        },
        "latest_call": latest_call,
    }


_TURNS = """SELECT turn_id AS id,turn_id,operation_id,conversation_id,mode,started_at,status,
    CASE WHEN status=ANY(%s) THEN 'completed' WHEN status='cancelled' THEN 'cancelled'
        ELSE 'failed' END AS outcome,
    elapsed_ms,tool_calls,tool_finished,tool_failures,model_calls,usage_calls,input_tokens,output_tokens
    FROM runtime_turn_diagnostics WHERE started_at BETWEEN %s AND %s"""


@router.get("/runtime-turns")
def runtime_turns(
    request: Request,
    response: Response,
    page: Pagination,
    mode: str | None = None,
    outcome: str | None = None,
):
    response.headers["cache-control"] = "no-store"
    filter_query, filter_values = _select_filters({"mode": mode, "outcome": outcome})
    now = datetime.now(UTC)
    with legacy_health._repository(request).transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        if not legacy_health._has_diagnostics(connection):
            return {"items": [], "total": 0}
        return page.read(
            connection,
            "SELECT * FROM (" + _TURNS + ") AS turns WHERE TRUE" + filter_query,
            [list(SUCCESS), now - timedelta(days=7), now, *filter_values],
            sorts=("started_at", "status", "mode", "outcome", "elapsed_ms"),
            default_sort="started_at",
            descending=True,
        )


@router.get("/runtime-turns/{identity}")
def runtime_turn(identity: UUID, request: Request, response: Response):
    try:
        row = legacy_health.runtime_turn(request, response, identity)
    except HTTPException as error:
        raise AdminError("RUNTIME_TURN_NOT_FOUND", error.detail, error.status_code) from error
    status = row["status"]
    outcome = (
        "completed" if status in SUCCESS else "cancelled" if status == "cancelled" else "failed"
    )
    return {**row, "id": row["turn_id"], "outcome": outcome}


_BACKUPS = PROJECT_ROOT / ".data" / "backups"


def _read_backups():
    records = []
    try:
        if not _BACKUPS.exists():
            return records
        for directory in _BACKUPS.iterdir():
            if not directory.is_dir() or not directory.resolve().is_relative_to(_BACKUPS.resolve()):
                continue
            manifest_path = directory / "manifest.json"
            if not manifest_path.is_file() or not manifest_path.resolve().is_relative_to(
                directory.resolve()
            ):
                continue
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            schemas = manifest.get("schemas", [manifest["schema"]])
            files = manifest["files"]
            records.append(
                {
                    "id": directory.name,
                    "created_at": manifest["created_at"],
                    "version": manifest["version"],
                    "schemas": schemas,
                    "file_count": len(files),
                    "coverage": {
                        "database": "database.dump" in files,
                        "originals": sum(name.startswith("originals/") for name in files),
                        "memory": any(name.startswith("user_memory") for name in schemas),
                        "mood": any(name.startswith("companion_state") for name in schemas),
                        "conversations": False,
                        "personality": False,
                    },
                }
            )
    except (OSError, ValueError, KeyError, AttributeError, TypeError) as error:
        raise AdminError("BACKUPS_UNAVAILABLE", "暂时无法读取备份清单", 503) from error
    return records


@router.get("/backups")
def backups(request: Request):
    return list_page(
        request,
        _read_backups(),
        sort_fields={"created_at", "id", "file_count"},
        default_sort="created_at",
        descending=True,
    )


@router.get("/backups/{identity}")
def backup(identity: str):
    row = next((item for item in _read_backups() if item["id"] == identity), None)
    return _only_record(row, "BACKUP_NOT_FOUND", "备份记录不存在")


def _dashboard_summary(repository, query, values):
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION READ ONLY")
        return connection.execute(query, values).fetchone()


@router.get("/dashboard/current")
def dashboard(request: Request, response: Response):
    health = runtime_health(request, response)
    sections = []

    def add(resource, filters, label, count):
        sections.append(
            {
                "id": len(sections),
                "resource": resource,
                "filter": filters,
                "label": label,
                "count": count,
                "status": "unavailable" if count is None else "available",
            }
        )

    try:
        counts = job_counts(admin_repository(request))
    except (KnowledgeError, AdminError):
        counts = {}
    for label, status in (
        ("排队任务", "queued"),
        ("进行中任务", "running"),
        ("近期失败", "failed"),
    ):
        add(
            "jobs",
            {"recent_failure": True} if status == "failed" else {"status": status},
            label,
            counts.get(status),
        )

    try:
        repository = legacy_health._repository(request)
    except KnowledgeError:
        repository = None
    for resource, label, predicate, table, filters, values in (
        (
            "organization-jobs",
            "排队知识整理",
            "status='queued'",
            sql.Identifier("organization_jobs"),
            {"status": "queued"},
            [],
        ),
        (
            "organization-jobs",
            "知识整理失败",
            "status='failed'",
            sql.Identifier("organization_jobs"),
            {"status": "failed"},
            [],
        ),
        (
            "deletion-cleanups",
            "待重新清理",
            f"deleted_at IS NOT NULL AND {_CLEANUP_STATUS}='failed'",
            sql.Identifier("documents"),
            {"status": "failed"},
            [CLEANUP_WAITING_FOR_INGESTION],
        ),
        (
            "memory-jobs",
            "记忆提炼失败",
            "status='failed' AND user_id=%s",
            sql.Identifier(memory_schema(repository), "memory_jobs") if repository else None,
            {"status": "failed"},
            [LOCAL_USER],
        ),
    ):
        try:
            row = (
                _dashboard_summary(
                    repository,
                    sql.SQL("SELECT count(*) AS count FROM {} WHERE {}").format(
                        table, sql.SQL(predicate)
                    ),
                    values,
                )
                if repository
                else None
            )
        except KnowledgeError:
            row = None
        add(resource, filters, label, row["count"] if row else None)

    return {
        "id": "current",
        "sections": sections,
        "services": health["services"],
        "checked_at": health["checked_at"],
    }
