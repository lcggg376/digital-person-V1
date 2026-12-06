"""Per-document index rebuild receipts for the learning library."""

from uuid import UUID

from fastapi import APIRouter, Depends
from pydantic import BaseModel, ConfigDict

from app.admin.job_store import JobStore
from app.admin.jobs import jobs
from app.knowledge.api import service

router = APIRouter(prefix="/api/v1/knowledge", tags=["knowledge"])


class ReindexSubmission(BaseModel):
    model_config = ConfigDict(extra="forbid")
    request_id: UUID


def reindex_statuses(repository, document_ids):
    return {
        identity: job["status"]
        for identity, job in JobStore(repository).rebuild_jobs(document_ids).items()
    }


@router.get("/documents/{identity}/reindex")
def reindex_result(identity: UUID, current=Depends(service)):
    return {"job": JobStore(current.repository).rebuild_jobs([identity]).get(identity)}


@router.post("/documents/{identity}/reindex", status_code=202)
def reindex_document(identity: UUID, values: ReindexSubmission, store=Depends(jobs)):
    submitted = store.submit_rebuild(f"library:{values.request_id}", [identity], reuse_pending=True)
    job = store.rebuild_jobs([identity], job_id=submitted["id"]).get(identity)
    return {"job": job or {field: submitted[field] for field in ("id", "status", "stage", "error")}}
