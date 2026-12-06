"""Read issued assessments and curate a material's active learning plan."""

import asyncio
from uuid import UUID, uuid4

from fastapi import APIRouter, Request
from psycopg.types.json import Jsonb
from pydantic import BaseModel, ConfigDict, Field, model_validator
from starlette.concurrency import run_in_threadpool

from app.admin.common import (
    AdminError,
    find_receipt,
    input_fingerprint,
    record_audit,
    request_key,
    save_receipt,
)
from app.admin.resources import Pagination, Repository
from app.demo import DemoError
from app.knowledge.learning_store import LearningStore
from app.knowledge.repository import KnowledgeError
from app.learning import whole_document
from app.learning.api import learning_service_for
from app.learning.service import _source_status
from app.personality import request_personality

router = APIRouter(tags=["admin"])

# Guided quizzes publish by cursor. Whole-document 1.0 exposes the entire quiz,
# whereas 2.8 publishes one chosen card and retains previously attempted cards.
_QUESTIONS = """
    SELECT concat(r.id, ':', coalesce(exam.stage_id, ''), ':', q.card->>'id') AS id,
        r.id AS record_id, r.document_id,
        COALESCE(d.display_name, r.document_name) AS document_name,
        r.parse_version, r.workflow, r.rules_version, r.updated_at,
        COALESCE(d.deleted_at IS NULL AND d.status='ready'
            AND d.active_parse_version=r.parse_version, FALSE) AS source_available,
        exam.stage_title, q.number AS question_number,
        q.card->>'id' AS question_id, q.card->>'text' AS text, q.card->>'type' AS question_type,
        q.card->>'topic' AS topic, q.card->>'criterion' AS criterion,
        q.card->'sources' AS question_sources, q.card->'source' AS question_source,
        answer.result, CASE WHEN answer.pending->>'question_id'=q.card->>'id'
            THEN answer.pending->>'answer' END AS pending_answer,
        CASE WHEN answer.result->>'rating'='未作答' OR answer.result->>'status'='skipped'
            THEN 'skipped' WHEN answer.result IS NOT NULL THEN 'graded'
            WHEN answer.pending->>'question_id'=q.card->>'id' THEN 'pending_review'
            ELSE 'unanswered' END AS status
    FROM learning_records r LEFT JOIN documents d ON d.id=r.document_id
    CROSS JOIN LATERAL (
        SELECT r.state->'assessment', NULL::text, NULL::text
        UNION ALL
        SELECT stage->'assessment', stage->>'id', stage->>'title'
        FROM jsonb_array_elements(COALESCE(r.state->'stages', '[]')) AS stage
    ) AS exam(assessment,stage_id,stage_title)
    CROSS JOIN LATERAL jsonb_array_elements(exam.assessment->'questions')
        WITH ORDINALITY AS q(card,number)
    CROSS JOIN LATERAL (
        SELECT exam.assessment->'results'->(q.card->>'id'), exam.assessment->'pending_answer'
    ) AS answer(result,pending)
    WHERE r.status<>'deleted' AND q.card->>'id' IS NOT NULL AND (
        answer.result IS NOT NULL OR answer.pending->>'question_id'=q.card->>'id'
        OR (r.workflow='whole_document' AND r.rules_version='1')
        OR exam.assessment->>'current_question_id'=q.card->>'id'
        OR (r.workflow='guided' AND q.number<=COALESCE((exam.assessment->>'position')::int, -1)+1)
    )
"""
_QUESTION_LIST_FIELDS = {
    "id",
    "record_id",
    "document_id",
    "document_name",
    "workflow",
    "rules_version",
    "stage_title",
    "question_id",
    "question_number",
    "text",
    "question_type",
    "topic",
    "status",
    "updated_at",
}


def _question(row, *, detail=False):
    visible = {key: row[key] for key in _QUESTION_LIST_FIELDS}
    if not detail:
        return visible
    visible["answer"] = row["pending_answer"]
    if row["status"] == "graded":
        result = row["result"]
        visible.update(
            {
                key: result[key]
                for key in (
                    "answer",
                    "rating",
                    "feedback",
                    "reason",
                    "review_advice",
                    "reference_answer",
                    "material_explanation",
                    "source_explanation",
                    "graded_at",
                )
                if key in result
            }
        )
        if "reference_answer" not in visible and row["criterion"]:
            visible["reference_answer"] = row["criterion"]
        visible["sources"] = result.get("sources", row["question_sources"]) or []
        if not visible["sources"] and (source := result.get("source") or row["question_source"]):
            visible["sources"] = [source]
        _source_status(visible, row)
    return visible


@router.get("/questions")
def questions(
    repository: Repository,
    page: Pagination,
    document_id: UUID | None = None,
    parse_version: UUID | None = None,
    status: str | None = None,
    include_answers: bool = False,
):
    query = "SELECT * FROM (" + _QUESTIONS + ") AS issued WHERE TRUE"
    values = []
    if document_id is not None:
        query += " AND document_id=%s"
        values.append(document_id)
    if parse_version is not None:
        query += " AND parse_version=%s"
        values.append(parse_version)
    if status is not None:
        query += " AND status=%s"
        values.append(status)
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        return page.read(
            connection,
            query,
            values,
            sorts=("document_name", "question_type", "question_number", "status", "updated_at"),
            default_sort="updated_at",
            descending=True,
            project=lambda row: _question(row, detail=include_answers),
        )


@router.get("/questions/{identity}")
def question_detail(identity: str, repository: Repository):
    with repository.transaction() as connection:
        row = connection.execute(
            "SELECT * FROM (" + _QUESTIONS + ") AS issued WHERE id=%s", [identity]
        ).fetchone()
    if row is None:
        raise AdminError("NOT_FOUND", "未找到该已出题目", 404)
    return _question(row, detail=True)


class PlanBase(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    parse_version: UUID
    record_id: UUID | None
    revision: int | None = Field(ge=0)

    @model_validator(mode="after")
    def match_revision(self):
        if (self.record_id is None) != (self.revision is None):
            raise ValueError("记录标识与版本必须同时提供")
        return self


class PlanDraft(PlanBase):
    goal: str = Field(min_length=1, max_length=1500)


class Reading(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    title: str = Field(min_length=1, max_length=100)
    text: str = Field(min_length=1, max_length=600)
    goal: str = Field(default="", max_length=240)
    check: str = Field(default="", max_length=200)


class PlanSave(PlanDraft):
    draft_id: str | None = Field(default=None, max_length=128)
    readings: list[Reading] = Field(min_length=1, max_length=6)


_DRAFT = "learning-plan.generate"
_SAVE = "learning-plan.save"


def _read_plan(connection, identity, *, lock=False):
    material = connection.execute(
        """SELECT id,display_name AS document_name,active_parse_version AS parse_version
           FROM documents WHERE id=%s AND status='ready' AND deleted_at IS NULL
           AND active_parse_version IS NOT NULL"""
        + (" FOR UPDATE" if lock else ""),
        [identity],
    ).fetchone()
    if material is None:
        raise AdminError("NOT_FOUND", "学习单元不存在或资料已失效", 404)
    record = connection.execute(
        """SELECT id AS record_id, revision, state, rules_version, updated_at
           FROM learning_records WHERE document_id=%s AND parse_version=%s
           AND workflow='whole_document' AND chapter_id IS NULL AND status IN ('active','finished')
           ORDER BY (rules_version='2.8') DESC, updated_at DESC, id LIMIT 1"""
        + (" FOR UPDATE" if lock else ""),
        [identity, material["parse_version"]],
    ).fetchone()
    return material, record


def _plan_view(material, record):
    state = record["state"] if record else {}
    plan = state.get("plan")
    return {
        **material,
        "record_id": record["record_id"] if record else None,
        "revision": record["revision"] if record else None,
        "updated_at": record["updated_at"] if record else None,
        "source": state.get("admin_plan_source", "agent") if plan else None,
        "plan": plan,
    }


def _check_plan_base(view, values):
    if any(view[key] != getattr(values, key) for key in ("parse_version", "record_id", "revision")):
        raise AdminError("LEARNING_CONFLICT", "学习计划或学习进度已更新，请重新读取后再编辑", 409)


def _audit_plan(connection, action, identity, key, *, status="succeeded", **fields):
    record_audit(
        connection,
        action=action,
        object_type="learning-plans",
        object_id=identity,
        request_id=key,
        status=status,
        fields=fields,
    )


def _audit_failure(repository, action, identity, key, error):
    try:
        with repository.transaction() as connection:
            _audit_plan(connection, action, identity, key, status="failed", code=error.code)
    except KnowledgeError:
        pass


@router.get("/learning-plans/{identity}")
def read_plan(identity: UUID, repository: Repository):
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        return _plan_view(*_read_plan(connection, identity))


def _draft_context(repository, identity, values, key, fingerprint):
    with repository.transaction() as connection:
        if previous := find_receipt(connection, action=_DRAFT, key=key, fingerprint=fingerprint):
            return previous, None
        material, record = _read_plan(connection, identity)
        _check_plan_base(_plan_view(material, record), values)
        return None, record["state"].get("summary") if record else None


def _finish_draft(repository, identity, values, key, fingerprint, plan, summary):
    with repository.transaction() as connection:
        if previous := find_receipt(connection, action=_DRAFT, key=key, fingerprint=fingerprint):
            return previous
        material, record = _read_plan(connection, identity, lock=True)
        _check_plan_base(_plan_view(material, record), values)
        draft = {
            **_plan_view(material, record),
            "id": key,
            "document_id": identity,
            "plan": plan,
            "summary": summary,
        }
        save_receipt(connection, action=_DRAFT, key=key, fingerprint=fingerprint, response=draft)
        _audit_plan(connection, _DRAFT, identity, key, revision=values.revision, source="agent")
        return draft


@router.post("/learning-plans/{identity}/draft")
async def draft_plan(identity: UUID, values: PlanDraft, request: Request, repository: Repository):
    key = request_key(request)
    fingerprint = input_fingerprint({"document_id": identity, **values.model_dump()})
    try:
        previous, summary = await run_in_threadpool(
            _draft_context, repository, identity, values, key, fingerprint
        )
        if previous:
            return previous
        service = await learning_service_for(request)
        grader = service.whole_document_session.grader
        personality = await run_in_threadpool(request_personality, request)
        scope = {"documents": [{"document_id": identity, "parse_version": values.parse_version}]}
        try:
            async with asyncio.timeout(120):
                batches, coverage = await run_in_threadpool(
                    whole_document.read_material, repository, scope
                )
                summary = summary or await whole_document.summarize(
                    grader,
                    batches,
                    coverage,
                    overview=True,
                    personality=personality,
                )
                plan, _ = await whole_document.plan(
                    grader,
                    batches,
                    coverage,
                    values.goal,
                    flexible=True,
                    summary=summary["text"],
                    personality=personality,
                )
        except TimeoutError as error:
            raise AdminError("UPSTREAM_TIMEOUT", "生成学习计划草案超时，请重试", 504) from error
        return await run_in_threadpool(
            _finish_draft,
            repository,
            identity,
            values,
            key,
            fingerprint,
            {**plan, "goal": values.goal},
            summary,
        )
    except (DemoError, KnowledgeError) as error:
        await run_in_threadpool(_audit_failure, repository, _DRAFT, identity, key, error)
        raise


def _prepare_saved_plan(connection, identity, view, record, values):
    if values.draft_id:
        receipt = connection.execute(
            "SELECT response FROM admin_receipts WHERE action=%s AND request_key=%s",
            [_DRAFT, values.draft_id],
        ).fetchone()
        draft = receipt["response"] if receipt else None
        if (
            not draft
            or draft.get("document_id") != str(identity)
            or (draft.get("parse_version"), draft.get("record_id"), draft.get("revision"))
            != (
                str(values.parse_version),
                str(values.record_id) if values.record_id else None,
                values.revision,
            )
        ):
            raise AdminError("LEARNING_CONFLICT", "草案已失效，请重新生成", 409)
        initial, summary = draft["plan"], draft["summary"]
    elif view["plan"] and record:
        initial, summary = view["plan"], record["state"].get("summary")
    else:
        raise AdminError("INVALID_REQUEST", "请先生成草案，再确认保存学习计划", 422)
    edited = [item.model_dump() for item in values.readings]
    original = [
        Reading.model_validate({k: v for k, v in row.items() if k != "source"}).model_dump()
        for row in initial["readings"]
    ]
    unchanged = values.goal == initial.get("goal", "") and edited == original
    # Preserve cited positions for unchanged tasks. Edited tasks are personal instructions.
    readings = [
        next(
            (
                source
                for source, fields in zip(initial["readings"], original, strict=True)
                if fields == item
            ),
            item,
        )
        for item in edited
    ]
    source = ("agent" if values.draft_id else view["source"]) if unchanged else "manual"
    plan = {**initial, "goal": values.goal, "readings": readings}
    return plan, summary, source


@router.put("/learning-plans/{identity}")
def save_plan(identity: UUID, values: PlanSave, request: Request, repository: Repository):
    key = request_key(request)
    fingerprint = input_fingerprint({"document_id": identity, **values.model_dump()})
    try:
        with repository.transaction() as connection:
            if previous := find_receipt(connection, action=_SAVE, key=key, fingerprint=fingerprint):
                return previous
            material, current = _read_plan(connection, identity, lock=True)
            view = _plan_view(material, current)
            _check_plan_base(view, values)
            plan, summary, source = _prepare_saved_plan(connection, identity, view, current, values)
            store = LearningStore(repository)
            store.validate_anchors(
                [row["source"] for row in plan["readings"] if row.get("source")],
                connection=connection,
            )
            state = {
                **(current["state"] if current else {}),
                "plan": plan,
                "admin_plan_source": source,
            }
            if summary and not state.get("summary"):
                state["summary"] = summary
            if state.get("phase") in {None, "summary", "plan"} and state.get("summary"):
                state["phase"] = "study"
            if current:
                record = connection.execute(
                    """UPDATE learning_records SET state=%s,revision=revision+1,
                       updated_at=clock_timestamp() WHERE id=%s AND revision=%s
                       RETURNING id AS record_id,revision,state,updated_at""",
                    [Jsonb(state), values.record_id, values.revision],
                ).fetchone()
            else:
                record = connection.execute(
                    """INSERT INTO learning_records (id,document_id,parse_version,document_name,
                       status,state,workflow,rules_version)
                       VALUES (%s,%s,%s,%s,'active',%s,'whole_document','2.8')
                       RETURNING id AS record_id,revision,state,updated_at""",
                    [
                        uuid4(),
                        identity,
                        values.parse_version,
                        material["document_name"],
                        Jsonb(state),
                    ],
                ).fetchone()
            if record is None:
                raise AdminError("LEARNING_CONFLICT", "学习计划已更新，请重新读取后再编辑", 409)
            result = _plan_view(material, record)
            save_receipt(
                connection, action=_SAVE, key=key, fingerprint=fingerprint, response=result
            )
            _audit_plan(
                connection,
                _SAVE,
                identity,
                key,
                source=source,
                before={"revision": values.revision},
                after={"revision": record["revision"]},
            )
            return result
    except (AdminError, KnowledgeError) as error:
        _audit_failure(repository, _SAVE, identity, key, error)
        raise
