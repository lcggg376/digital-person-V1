"""Knowledge API. Blocking storage/file work runs in FastAPI's worker threads."""

import asyncio
import hashlib
import re
import threading
import time
from dataclasses import asdict
from pathlib import Path
from typing import Literal
from uuid import UUID

from fastapi import APIRouter, Depends, File, Form, Query, Request, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse
from pydantic import BaseModel, ConfigDict, Field, TypeAdapter, ValidationError, field_validator
from starlette.concurrency import run_in_threadpool
from starlette.formparsers import MultiPartException

from app.knowledge.answer import _run_local, _vectorize
from app.knowledge.contracts import LearningStatus
from app.knowledge.files import KnowledgeFiles
from app.knowledge.limits import LIBRARY_FILE_BYTES, LIMITS
from app.knowledge.organization_store import OrganizationStore
from app.knowledge.parsing import validate_docx
from app.knowledge.repository import (
    KnowledgeError,
    KnowledgeRepository,
    MetadataValidationError,
    clean_tags,
    project_connection,
)
from app.knowledge.retrieval import search_hybrid
from app.knowledge.sources import SourceAnchor, source_statuses

router = APIRouter(prefix="/api/v1/knowledge", tags=["knowledge"])
_service_lock = threading.Lock()
_tag_list = TypeAdapter(list[str])
FORMATS = {
    "pdf": "pdf",
    "docx": "docx",
    "md": "markdown",
    "markdown": "markdown",
    "html": "html",
    "htm": "html",
}


def _library_file_limit():
    return min(LIMITS.file_bytes, LIBRARY_FILE_BYTES)


class KnowledgeBodyLimit:
    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        path = scope.get("path", "").rstrip("/")
        is_admin_upload = path == "/api/v1/admin/jobs/ingestion"
        if scope["type"] != "http" or not (path.startswith("/api/v1/knowledge") or is_admin_upload):
            return await self.app(scope, receive, send)

        rejected = None
        rejection_sent = False

        async def no_store(message):
            nonlocal rejection_sent
            if rejected is not None:
                if not rejection_sent:
                    rejection_sent = True
                    response = JSONResponse(
                        {"error": rejected.payload()},
                        status_code=rejected.status,
                        headers={"cache-control": "no-store"},
                    )
                    await response(scope, receive, send)
                return
            if message["type"] == "http.response.start":
                message["headers"] = [
                    (k, v) for k, v in message.get("headers", []) if k.lower() != b"cache-control"
                ] + [(b"cache-control", b"no-store")]
            await send(message)

        is_upload = scope["method"] == "POST" and (
            path == "/api/v1/knowledge/documents" or is_admin_upload
        )
        if not is_upload:
            return await self.app(scope, receive, no_store)
        maximum = _library_file_limit() + 65536
        headers = dict(scope.get("headers", []))
        try:
            declared = int(headers.get(b"content-length", b"0"))
        except ValueError:
            declared = maximum + 1
        if declared > maximum:
            response = JSONResponse(
                {
                    "error": {
                        "code": "FILE_TOO_LARGE",
                        "message": "上传请求超过文件大小限制",
                        "retryable": False,
                    }
                },
                status_code=413,
            )
            return await response(scope, receive, no_store)
        total, deadline = 0, time.monotonic() + 120

        async def bounded_receive():
            nonlocal total, rejected
            try:
                message = await asyncio.wait_for(receive(), max(0.01, deadline - time.monotonic()))
            except TimeoutError as error:
                rejected = KnowledgeError("UPLOAD_TIMEOUT", "上传超时，请重新选择文件", 408, True)
                # Starlette closes all already-spooled files on this exception.
                raise MultiPartException(rejected.message) from error
            total += len(message.get("body", b""))
            if total > maximum:
                rejected = KnowledgeError("FILE_TOO_LARGE", "上传请求超过文件大小限制", 413)
                raise MultiPartException(rejected.message)
            return message

        await self.app(scope, bounded_receive, no_store)


class KnowledgeService:
    def __init__(self, repository, files):
        self.repository, self.files = repository, files

    def accept(
        self,
        stream,
        name,
        mime,
        request_id,
        *,
        import_document=None,
        file_limit=None,
        metadata=None,
    ):
        if not name or len(name) > 255 or "/" in name or "\\" in name or ":" in name:
            raise KnowledgeError("INVALID_FILE", "文件名称无效，请使用本地文件名", 400)
        format = FORMATS.get(Path(name).suffix.lower().lstrip("."))
        if not format:
            raise KnowledgeError("INVALID_FILE", "仅支持 PDF、DOCX、Markdown 和 HTML", 400)
        allowed = {"application/octet-stream", ""} | {
            "pdf": {"application/pdf"},
            "docx": {
                "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
                "application/zip",
            },
            "markdown": {"text/markdown", "text/plain"},
            "html": {"text/html", "text/plain"},
        }[format]
        if (mime or "").split(";")[0].lower() not in allowed:
            raise KnowledgeError("INVALID_FILE", "声明类型与文件扩展名不一致", 400)
        temporary = self.files.upload_path()
        digest, size = hashlib.sha256(), 0
        file_limit = LIMITS.file_bytes if file_limit is None else file_limit
        try:
            with temporary.open("xb") as target:
                while chunk := stream.read(256 * 1024):
                    size += len(chunk)
                    if size > file_limit:
                        raise KnowledgeError("FILE_TOO_LARGE", "文件超过单份上传大小限制", 413)
                    digest.update(chunk)
                    target.write(chunk)
            with temporary.open("rb") as source:
                prefix = source.read(8192)
            if not size:
                raise KnowledgeError("INVALID_FILE", "文件为空", 400)
            if format == "pdf" and not prefix.startswith(b"%PDF-"):
                raise KnowledgeError("INVALID_FILE", "文件不是有效 PDF", 400)
            if format == "docx":
                try:
                    validate_docx(temporary)
                except ValueError as error:
                    raise KnowledgeError("INVALID_FILE", str(error), 400) from error
            if format in ("markdown", "html"):
                try:
                    text = temporary.read_text(encoding="utf-8-sig")
                except UnicodeError as error:
                    raise KnowledgeError(
                        "INVALID_FILE", "文本编码无效，请另存为 UTF-8", 400
                    ) from error
                if (
                    not text.strip()
                    or "\x00" in text
                    or re.search(r"[\x01-\x08\x0b\x0c\x0e-\x1f]", text)
                ):
                    raise KnowledgeError("INVALID_FILE", "文本为空或包含二进制数据", 400)
                if format == "html" and not re.search(
                    r"<(?:html|body|p|div|h[1-6]|table|ul|ol|section|article|pre)\b", text, re.I
                ):
                    raise KnowledgeError("INVALID_FILE", "文件不是可识别的 HTML 正文", 400)
            return (import_document or self.repository.import_document)(
                request_id,
                name,
                format,
                size,
                digest.hexdigest(),
                commit_file=lambda identity: self.files.commit(temporary, identity, format),
                **(metadata or {}),
            )
        except OSError as error:
            raise KnowledgeError(
                "FILE_STORAGE", "文件保存未成功，请检查磁盘空间后重试", 503, True
            ) from error
        finally:
            temporary.unlink(missing_ok=True)

    def cleanup(self, identity, *, record_change=None):
        def remove_files():
            self.files.remove_document(identity)

        if record_change is None:
            return self.repository.cleanup(identity, remove_files)
        return self.repository.cleanup(identity, remove_files, record_change=record_change)


def service(request: Request) -> KnowledgeService:
    with _service_lock:
        current = getattr(request.app.state, "knowledge_service", None)
        if current is None:
            repository = KnowledgeRepository(project_connection())
            repository.migrate()
            current = KnowledgeService(repository, KnowledgeFiles())
            request.app.state.knowledge_service = current
        return current


@router.get("/capabilities")
def capabilities(request: Request):
    status = {"database": False, "worker": False}
    try:
        current = service(request)
        status = {"database": True, "worker": current.repository.worker_status()["available"]}
    except KnowledgeError as error:
        status["message"] = error.message
    return {
        "formats": ["pdf", "docx", "markdown", "html"],
        "extensions": list(FORMATS),
        "limits": {**asdict(LIMITS), "file_bytes": _library_file_limit()},
        "status": status,
        "limitations": [
            "仅提取可读取文字，不支持扫描 OCR、图片理解或复杂公式识别",
            "HTML/Markdown 不执行代码、不加载外部资源",
            "资料可使用表示正文与向量均已准备，可选择用于资料问答",
        ],
    }


@router.post("/documents", status_code=201)
async def upload(
    requestId: UUID = Form(...),
    file: UploadFile = File(...),
    tags: str = Form("[]"),
    learning_status: LearningStatus = Form("not_started"),
    current=Depends(service),
):
    try:
        return await run_in_threadpool(
            current.accept,
            file.file,
            file.filename,
            file.content_type,
            requestId,
            metadata=upload_metadata(tags, learning_status),
            file_limit=_library_file_limit(),
        )
    finally:
        await file.close()


def upload_metadata(tags, learning_status):
    try:
        tag_values = _tag_list.validate_json(tags)
    except ValidationError as error:
        raise MetadataValidationError("标签格式无效", "tags") from error
    return {"tags": clean_tags(tag_values), "learning_status": learning_status}


@router.get("/imports/{request_id}")
def import_result(request_id: UUID, current=Depends(service)):
    return current.repository.get_import(request_id)


@router.get("/documents")
def documents(
    subject: str | None = None,
    course: str | None = None,
    topic: str | None = None,
    q: str | None = Query(None, max_length=255),
    learning_status: LearningStatus | None = None,
    offset: int = Query(0, ge=0),
    limit: int = Query(20, ge=1, le=100),
    current=Depends(service),
):
    from app.knowledge.reindex_api import reindex_statuses

    current.repository.recover_expired()
    result = current.repository.list_documents(
        subject=subject, course=course, topic=topic, q=q, learning_status=learning_status,
        offset=offset, limit=limit,
    )
    statuses = reindex_statuses(current.repository, [item["id"] for item in result["items"]])
    for item in result["items"]:
        item["reindex_status"] = statuses.get(item["id"])
    return result


@router.get("/documents/{identity}")
def document(identity: UUID, current=Depends(service)):
    from app.knowledge.reindex_api import reindex_statuses

    current.repository.recover_expired()
    result = current.repository.get_document(identity)
    statuses = reindex_statuses(current.repository, [identity])
    return {**result, "reindex_status": statuses.get(identity)}


@router.get("/documents/{identity}/content")
def content(
    identity: UUID,
    offset: int = Query(0, ge=0),
    limit: int = Query(20, ge=1, le=100),
    blockId: UUID | None = None,
    parseVersion: UUID | None = None,
    current=Depends(service),
):
    return current.repository.content(
        identity, offset=offset, limit=limit, block_id=blockId, parse_version=parseVersion
    )


@router.get("/documents/{identity}/reader", response_class=HTMLResponse)
def original_reader(identity: UUID, current=Depends(service)):
    from html import escape

    from app.knowledge.original_document import original_path, reader_document
    from app.knowledge.reader_page import READER_HEADERS

    try:
        document = current.repository.get_document(identity)
        path = original_path(document, current.files)
        return HTMLResponse(
            reader_document(document, path, f"/api/v1/knowledge/documents/{identity}/original"),
            headers=READER_HEADERS,
        )
    except KnowledgeError as error:
        return HTMLResponse(
            '<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">'
            '<meta name="viewport" content="width=device-width,initial-scale=1">'
            '<title>原文暂时无法打开</title></head>'
            '<body style="font:18px/1.8 sans-serif;padding:32px;max-width:720px;margin:auto">'
            '<h1>原文暂时无法打开</h1>'
            f'<p>{escape(error.message)}</p><p>可以返回资料库检查文件，或刷新后重试。</p>'
            '<a href="">刷新重试</a></body></html>',
            status_code=error.status, headers=READER_HEADERS,
        )


@router.get("/documents/{identity}/original", response_class=FileResponse)
def original_pdf(identity: UUID, current=Depends(service)):
    from app.knowledge.original_document import original_path

    document = current.repository.get_document(identity)
    if document["format"] != "pdf":
        raise KnowledgeError("ORIGINAL_FORMAT", "请通过原文阅读器打开此格式", 415)
    return FileResponse(
        original_path(document, current.files), media_type="application/pdf",
        filename=document["original_name"], content_disposition_type="inline",
        headers={
            "Cache-Control": "no-store",
            "X-Content-Type-Options": "nosniff",
            "Cross-Origin-Embedder-Policy": "credentialless",
        },
    )


class ScopeDocument(BaseModel):
    model_config = ConfigDict(extra="forbid")
    document_id: UUID
    parse_version: UUID
    chapter_id: UUID | None = None


class Scope(BaseModel):
    model_config = ConfigDict(extra="forbid")
    documents: list[ScopeDocument] = Field(min_length=1, max_length=1000)


class SourceStatusQuery(BaseModel):
    model_config = ConfigDict(extra="forbid")
    document_ids: list[UUID] = Field(min_length=1, max_length=1000)


class ExactSourceStatusQuery(BaseModel):
    model_config = ConfigDict(extra="forbid")
    sources: list[SourceAnchor] = Field(min_length=1, max_length=1000)


@router.post("/sources/status")
def source_status(query: SourceStatusQuery | ExactSourceStatusQuery, current=Depends(service)):
    with current.repository.transaction() as connection:
        if isinstance(query, ExactSourceStatusQuery):
            sources = (item.model_dump() for item in query.sources)
            return {"items": source_statuses(connection, sources)}
        rows = connection.execute(
            """SELECT d.id,d.display_name,d.deleted_at,
            EXISTS (SELECT 1 FROM documents other
                    WHERE other.id <> d.id AND other.deleted_at IS NULL
                    AND other.display_name = d.display_name) AS name_collision
            FROM documents d WHERE d.id = ANY(%s)""",
            [query.document_ids],
        ).fetchall()
    by_id = {row["id"]: row for row in rows}
    items = []
    for identity in query.document_ids:
        row = by_id.get(identity)
        status = "missing" if row is None else "deleted" if row["deleted_at"] else "available"
        items.append(
            {
                "document_id": identity,
                "status": status,
                "display_name": row["display_name"] if row else None,
                "name_collision": bool(row["name_collision"]) if status == "available" else False,
            }
        )
    return {"items": items}


@router.post("/scopes/validate")
def validate_scope(scope: Scope, current=Depends(service)):
    return current.repository.validate_scope(scope.model_dump())


class SearchQuery(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    query: str = Field(min_length=1, max_length=512)

    @field_validator("query")
    @classmethod
    def validate_query(cls, value: str) -> str:
        if "\x00" in value:
            raise ValueError("Invalid query")
        value.encode("utf-8")
        return value


class OriginalTextSearch(SearchQuery):
    scope: Scope


class SearchDebugQuery(SearchQuery):
    scope: Scope | None = None


def _search_original_text(repository, query, scope):
    repository.validate_scope(scope)
    vector = _vectorize(query)
    rows = search_hybrid(repository, query, vector, scope, similarity_floor=0.65)
    fields = ("document_id", "parse_version", "block_id", "locator", "display_name", "start_offset")
    items, seen = [], set()
    for row in rows:
        identity = row["document_id"], row["parse_version"], row["block_id"]
        if identity in seen:
            continue
        seen.add(identity)
        quote = row["text"][:650]
        items.append(
            {
                **{key: row[key] for key in fields},
                "end_offset": row["start_offset"] + len(quote),
                "quote": quote,
            }
        )
        if len(items) == 12:
            break
    return {"items": items}


@router.post("/search")
async def search_original_text(query: OriginalTextSearch, current=Depends(service)):
    return await _run_local(
        _search_original_text,
        current.repository,
        query.query,
        query.scope.model_dump(),
        local_timeout=20,
    )


def _search_chunks(repository, query, scope, *, verify_citations=False):
    if scope is None:
        scope = repository.ready_scope()
    if not scope["documents"]:
        return {"items": []}
    return {
        "items": search_hybrid(
            repository, query, _vectorize(query), scope, similarity_floor=0.65,
            return_chunks=True, verify_citations=verify_citations,
        )
    }


@router.post("/search/debug")
async def search_debug(query: SearchDebugQuery, current=Depends(service)):
    return await _run_local(
        _search_chunks,
        current.repository,
        query.query,
        query.scope.model_dump() if query.scope else None,
        local_timeout=20,
    )


@router.get("/documents/{identity}/chapters")
def chapters(identity: UUID, current=Depends(service)):
    return current.repository.chapters(identity)


class Metadata(BaseModel):
    model_config = ConfigDict(extra="forbid")
    display_name: str | None = None
    subject: str | None = None
    course: str | None = None
    topic: str | None = None
    tags: list[str] | None = None
    learning_status: LearningStatus | None = None


@router.patch("/documents/{identity}")
def metadata(identity: UUID, values: Metadata, current=Depends(service)):
    return current.repository.update_metadata(identity, values.model_dump(exclude_unset=True))


@router.get("/documents/{identity}/ingestion-jobs")
def ingestion_jobs(
    identity: UUID,
    offset: int = Query(0, ge=0),
    limit: int = Query(20, ge=1, le=100),
    current=Depends(service),
):
    current.repository.recover_expired()
    return current.repository.ingestion_jobs(identity, offset=offset, limit=limit)


@router.post("/documents/{identity}/retry")
def retry(identity: UUID, current=Depends(service)):
    return current.repository.retry(identity)


@router.delete("/documents/{identity}")
async def delete(identity: UUID, request: Request, current=Depends(service)):
    await commit_document_deletion(identity, request.app.state.qa_registry, current.repository)
    return await run_in_threadpool(current.cleanup, identity)


async def commit_document_deletion(identity, registry, repository, *, record_change=None):
    arguments = {} if record_change is None else {"record_change": record_change}
    async with registry.lock:
        deletion = asyncio.create_task(
            run_in_threadpool(repository.delete, identity, **arguments)
        )
        try:
            result = await asyncio.shield(deletion)
        except asyncio.CancelledError:
            # The thread can still commit after a client disconnect. Observe its
            # outcome before releasing the publication lock.
            await deletion
            registry.invalidate(identity)
            raise
        registry.invalidate(identity)
    return result


@router.get("/deletions")
def deletions(
    offset: int = Query(0, ge=0), limit: int = Query(20, ge=1, le=100), current=Depends(service)
):
    return current.repository.deletions(offset=offset, limit=limit)


@router.get("/documents/{identity}/deletion")
def deletion(identity: UUID, current=Depends(service)):
    return current.repository.get_deletion(identity)


@router.post("/documents/{identity}/cleanup")
def cleanup(identity: UUID, current=Depends(service)):
    return current.cleanup(identity)


class OrganizationRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")
    request_id: UUID
    chapter_id: UUID | None = None


class OrganizationClassification(BaseModel):
    model_config = ConfigDict(extra="forbid")
    subject: str = Field(default="", max_length=100)
    course: str = Field(default="", max_length=100)
    topic: str = Field(default="", max_length=100)


class OrganizationRelation(BaseModel):
    model_config = ConfigDict(extra="forbid", populate_by_name=True)
    type: Literal["prerequisite", "contains", "related"]
    from_id: UUID = Field(alias="from")
    to: UUID


class OrganizationReview(BaseModel):
    model_config = ConfigDict(extra="forbid")
    action: Literal["accept", "edit", "reject"]
    title: str = Field(default="", max_length=240)
    body: str = Field(default="", max_length=12000)
    classification: OrganizationClassification | None = None
    relation: OrganizationRelation | None = None
    personal_note: str = Field(default="", max_length=12000)
    evidence_ids: list[UUID] = Field(default_factory=list, max_length=5000)


@router.get("/organization")
def organization_documents(current=Depends(service)):
    return OrganizationStore(current.repository).list_documents()


@router.get("/organization/{identity}")
def organization_detail(identity: UUID, current=Depends(service)):
    return OrganizationStore(current.repository).detail(identity)


@router.post("/organization/{identity}/jobs", status_code=202)
def start_organization(identity: UUID, values: OrganizationRequest, current=Depends(service)):
    return OrganizationStore(current.repository).enqueue(
        identity, values.chapter_id, values.request_id
    )


@router.get("/organization/{identity}/jobs/{job_id}")
def organization_job(identity: UUID, job_id: UUID, current=Depends(service)):
    return OrganizationStore(current.repository).job_status(identity, job_id)


@router.post("/organization/{identity}/jobs/{job_id}/stop")
def stop_organization_job(identity: UUID, job_id: UUID, current=Depends(service)):
    return OrganizationStore(current.repository).stop_job(identity, job_id)


@router.patch("/organization/{identity}/suggestions/{suggestion_id}")
def review_organization(
    identity: UUID, suggestion_id: UUID, values: OrganizationReview, current=Depends(service)
):
    return OrganizationStore(current.repository).review(
        identity, suggestion_id, values.model_dump(mode="json", exclude_unset=True, by_alias=True)
    )
