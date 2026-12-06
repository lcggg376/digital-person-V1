"""Management job routes. All long-running work is handled by the Worker."""

import json
import logging
from contextlib import contextmanager
from datetime import UTC, datetime
from functools import partial
from threading import Lock
from typing import Literal
from uuid import NAMESPACE_URL, UUID, uuid4, uuid5

from fastapi import APIRouter, Depends, File, Form, Query, Request, Response, UploadFile
from pydantic import BaseModel, ConfigDict, Field
from starlette.concurrency import run_in_threadpool

from app.admin.common import (
    AdminError,
    admin_repository,
    list_page,
    query_page,
    record_audit,
    request_key,
)
from app.admin.job_store import (
    EVALUATION_SUBMIT,
    INGEST_RETRY,
    INGEST_SUBMIT,
    MEMORY_RETRY,
    REBUILD_SUBMIT,
    JobStore,
    migrate_jobs,
)
from app.admin.job_worker import REPORT_ROOT
from app.knowledge.api import _library_file_limit, service, upload_metadata
from app.knowledge.contracts import LearningStatus
from app.knowledge.repository import PROJECT_ROOT, KnowledgeError

router = APIRouter(tags=["admin jobs"])
_migration_lock = Lock()
_log = logging.getLogger(__name__)
_JOB_SORT = {"id", "type", "status", "stage", "created_at", "updated_at"}
_LEGACY_REPORTS = {
    "knowledge_pipeline": ("knowledge-evaluation/*.json",),
    "agent": ("agent-harness-v3-1/*.json",),
    "learning": ("learning-v2-8/generate.json", "learning-v2-8/calibrate.json"),
    "voice": ("demo-evidence/mimo-realtime.json", "v1-core-interaction/mimo-realtime.json"),
    "personality": ("companion-personality/*/real-model.json",),
}

EvaluationModule = Literal["knowledge_pipeline", "agent", "learning", "voice", "personality"]
JobType = Literal[
    "knowledge_ingestion", "knowledge_rebuild", "overall_evaluation",
    "knowledge_organization", "memory_extraction", "deletion_cleanup",
]
JobStatus = Literal["queued", "running", "succeeded", "partially_succeeded", "failed", "cancelled"]


class RebuildSubmission(BaseModel):
    model_config = ConfigDict(extra="forbid")
    document_ids: list[UUID] = Field(min_length=1)


class EvaluationSubmission(BaseModel):
    model_config = ConfigDict(extra="forbid")
    modules: list[EvaluationModule] = Field(min_length=1, max_length=5)
    model_mode: Literal["controlled", "real"]


def jobs(request: Request, repository=Depends(admin_repository)):
    with _migration_lock:
        if getattr(request.app.state, "admin_job_repository", None) is not repository:
            migrate_jobs(repository)
            request.app.state.admin_job_repository = repository
    return JobStore(repository)


def accepted(response, job):
    response.headers["Location"] = f"/api/v1/admin/jobs/{job['id']}"
    return job


@contextmanager
def audit_rejection(store, action, key, *, object_type="job", job_id=None, fields=None):
    try:
        yield
    except (AdminError, KnowledgeError) as error:
        # The business transaction has rolled back. An infrastructure failure can
        # leave the outcome unknown, so only explicit business rejections are recorded.
        if 400 <= error.status < 500:
            try:
                with store.repository.transaction() as connection:
                    record_audit(
                        connection,
                        action=action,
                        object_type=object_type,
                        object_id=job_id,
                        task_id=job_id,
                        request_id=key,
                        status="failed",
                        fields={**(fields or {}), "code": error.code},
                    )
            except KnowledgeError as audit_error:
                _log.warning("无法记录被拒绝的管理任务提交 %s（%s）", action, audit_error.code)
        raise


@router.get("/jobs")
def job_list(
    request: Request,
    job_type: JobType | None = Query(None, alias="type"),
    status: JobStatus | None = None,
    stage: str | None = None,
    recent_failure: bool = False,
    store=Depends(jobs),
):
    page, per_page, sort, order, ids = query_page(
        request, sort_fields=_JOB_SORT, default_sort="created_at", descending=True
    )
    try:
        identities = [UUID(value) for value in ids]
    except ValueError as error:
        raise AdminError("INVALID_IDS", "任务标识无效", 422) from error
    return store.list(
        page=page,
        per_page=per_page,
        sort=sort,
        order=order,
        ids=identities or None,
        job_type=job_type,
        status=status,
        stage=stage,
        recent_failure=recent_failure,
    )


@router.get("/jobs/{job_id}")
def job_detail(job_id: UUID, store=Depends(jobs)):
    return store.get(job_id)


@router.get("/jobs/{job_id}/items")
def job_items(
    job_id: UUID,
    page: int = Query(1, ge=1),
    per_page: int = Query(20, ge=1, le=100),
    store=Depends(jobs),
):
    return store.items(job_id, page=page, per_page=per_page)


@router.post("/jobs/ingestion", status_code=202)
async def ingest(
    request: Request,
    response: Response,
    file: UploadFile = File(...),
    tags: str = Form("[]"),
    learning_status: LearningStatus = Form("not_started"),
    current=Depends(service),
    store=Depends(jobs),
):
    try:
        key = request_key(request)

        def receive_file():
            with audit_rejection(store, INGEST_SUBMIT, key, object_type="documents"):
                return current.accept(
                    file.file,
                    file.filename,
                    file.content_type,
                    uuid4(),
                    import_document=partial(store.ingest, key),
                    file_limit=_library_file_limit(),
                    metadata=upload_metadata(tags, learning_status),
                )

        job = await run_in_threadpool(receive_file)
    finally:
        await file.close()
    return accepted(response, job)


@router.post("/jobs/{job_id}/retry", status_code=202)
def retry(job_id: UUID, request: Request, response: Response, store=Depends(jobs)):
    key = request_key(request)
    with audit_rejection(store, INGEST_RETRY, key, job_id=job_id):
        job = store.retry(key, job_id)
    return accepted(response, job)


@router.post("/jobs/{job_id}/retry-memory", status_code=202)
def retry_memory(job_id: UUID, request: Request, response: Response, store=Depends(jobs)):
    key = request_key(request)
    with audit_rejection(store, MEMORY_RETRY, key, job_id=job_id):
        job = store.retry_memory(key, job_id)
    return accepted(response, job)


@router.post("/jobs/rebuild", status_code=202)
def rebuild(values: RebuildSubmission, request: Request, response: Response, store=Depends(jobs)):
    key = request_key(request)
    with audit_rejection(store, REBUILD_SUBMIT, key, fields={"document_ids": values.document_ids}):
        job = store.submit_rebuild(key, values.document_ids)
    return accepted(response, job)


def check_evaluation_configuration(settings, modules, mode):
    if mode == "controlled":
        return
    text_missing = not all(
        value.strip()
        for value in (
            settings.deepseek_api_key.get_secret_value(),
            settings.deepseek_base_url,
            settings.deepseek_model,
        )
    )
    speech_missing = not all(
        value.strip()
        for value in (
            settings.mimo_api_key.get_secret_value(),
            settings.mimo_base_url,
            settings.mimo_asr_model,
            settings.mimo_tts_model,
            settings.mimo_tts_voice,
        )
    )
    missing = []
    if text_missing:
        missing.append(f"DeepSeek（{', '.join(modules)}）")
    if speech_missing and "voice" in modules:
        missing.append("MiMo（voice）")
    if missing:
        raise KnowledgeError(
            "EVALUATION_CONFIG_MISSING", f"缺少真实评测模型配置：{'、'.join(missing)}", 422
        )


@router.post("/jobs/evaluation", status_code=202)
def evaluate(
    values: EvaluationSubmission, request: Request, response: Response, store=Depends(jobs)
):
    modules = list(dict.fromkeys(values.modules))
    mode = values.model_mode
    key = request_key(request)
    with audit_rejection(
        store, EVALUATION_SUBMIT, key, fields={"modules": modules, "model_mode": mode}
    ):
        job = store.submit_evaluation(
            key,
            modules,
            mode,
            check_config=partial(
                check_evaluation_configuration, request.app.state.settings, modules, mode
            ),
        )
    return accepted(response, job)


def legacy_reports():
    cache = PROJECT_ROOT / ".cache"
    for module, patterns in _LEGACY_REPORTS.items():
        for pattern in patterns:
            for path in cache.glob(pattern):
                try:
                    if path.resolve(strict=True) != path.absolute() or not path.is_file():
                        continue
                    created_at = datetime.fromtimestamp(path.stat().st_mtime, UTC)
                except OSError:
                    continue
                stable_name = path.relative_to(cache).as_posix()
                report_id = uuid5(NAMESPACE_URL, f"xiaoqi:legacy-evaluation:{stable_name}")
                yield (
                    path,
                    {
                        "id": report_id,
                        "job_id": None,
                        "name": path.stem,
                        "source": "legacy",
                        "module": module,
                        "created_at": created_at,
                    },
                )


def read_report(path):
    try:
        result = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(result, dict):
            return result
    except (OSError, ValueError):
        pass
    raise AdminError("EVALUATION_REPORT_UNAVAILABLE", "评测报告暂时无法读取", 503)


@router.get("/evaluation-reports")
def evaluation_reports(request: Request, store=Depends(jobs)):
    records = [{**row, "source": "task", "name": "整体评测"} for row in store.report_references()]
    records.extend(record for _, record in legacy_reports())
    job_id = request.query_params.get("job_id")
    if job_id:
        records = [row for row in records if str(row["job_id"]) == job_id]
    return list_page(
        request,
        records,
        sort_fields={"id", "created_at", "source", "name", "job_id"},
        default_sort="created_at",
        descending=True,
    )


@router.get("/evaluation-reports/{report_id}")
def evaluation_report(report_id: UUID, request: Request, store=Depends(jobs)):
    reference = store.report_references(report_id)
    if reference:
        report_root = getattr(request.app.state, "admin_report_root", REPORT_ROOT)
        path = (
            report_root / str(reference["job_id"]) / str(reference["attempt_token"]) / "report.json"
        )
        report = read_report(path)
        return {
            **report,
            "id": report_id,
            "job_id": reference["job_id"],
            "created_at": reference["created_at"],
            "source": "task",
            "name": "整体评测",
        }
    for path, record in legacy_reports():
        if record["id"] == report_id:
            return {**record, "report": read_report(path)}
    raise AdminError("EVALUATION_REPORT_NOT_FOUND", "找不到评测报告", 404)
