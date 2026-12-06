"""Inspect actual index matches and their current source status."""

from fastapi import APIRouter, Depends

from app.admin.common import admin_repository
from app.knowledge.answer import _run_local
from app.knowledge.api import SearchDebugQuery, _search_chunks

router = APIRouter(tags=["admin search"])


@router.post("/search/debug")
async def debug_search(values: SearchDebugQuery, repository=Depends(admin_repository)):
    return await _run_local(
        _search_chunks,
        repository,
        values.query,
        values.scope.model_dump() if values.scope else None,
        local_timeout=20,
        verify_citations=True,
    )
