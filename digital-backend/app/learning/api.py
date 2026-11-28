"""HTTP entry points for learning records and user-driven actions."""

from typing import Literal
from uuid import UUID

from fastapi import APIRouter, Query, Request, Response
from fastapi.encoders import jsonable_encoder
from pydantic import BaseModel, ConfigDict, Field
from starlette.concurrency import run_in_threadpool

from app.agent_harness.history import HistoryPair
from app.demo import ScopedResponse, log_knowledge_delivery
from app.knowledge.api import Scope
from app.knowledge.api import service as knowledge_service
from app.knowledge.learning_store import LearningStore
from app.learning.deepseek import DeepSeekGrader
from app.learning.service import LearningService, StudyReply

router = APIRouter(prefix="/api/v1/learning", tags=["learning"])

Action = Literal[
    "start",
    "enter-stage",
    "ask",
    "text",
    "assessment",
    "answer",
    "skip",
    "review",
    "stage-self-rating",
    "point-self-rating",
    "end",
    "summarize",
    "remove-stages",
    "propose-stage-edit",
    "confirm-stage-edit",
    "document-summary",
    "document-plan",
    "document-assessment",
    "document-answer",
    "document-ask",
    "document-select",
    "document-continue",
    "document-retry",
    "document-results",
]


class Input(BaseModel):
    model_config = ConfigDict(extra="forbid")


class PrepareInput(Input):
    scope: Scope
    conversation_id: UUID | None = None
    replan: bool = False


class PlanInput(Input):
    scope: Scope
    baseline: str = Field(default="", max_length=1500)
    draft_id: UUID | None = None
    instruction: str | None = Field(default=None, min_length=1, max_length=1500)
    request_id: UUID | None = None


class WholeDocumentInput(Input):
    scope: Scope
    rules_version: Literal["1", "2.8"] = "1"
    round_id: UUID | None = Field(
        default=None, deprecated=True, description="旧客户端兼容字段，已忽略"
    )


class Confirmation(Input):
    draft_id: UUID
    remove_stage_ids: list[UUID] = Field(default_factory=list, max_length=6)


class LearningAction(Input):
    action: Action
    revision: int = Field(ge=0)
    operation_id: UUID
    stage_id: UUID | None = None
    question_id: UUID | None = None
    retry_pending: bool | None = None
    question_type: Literal["概念", "业务运用", "取舍权衡", "成本风险"] | None = None
    point_id: UUID | None = None
    draft_id: UUID | None = None
    text: str | None = Field(default=None, min_length=1, max_length=4000)
    conversation_id: UUID | None = None
    harness_history: list[HistoryPair] = Field(default_factory=list, max_length=3)
    rating: str | None = Field(default=None, max_length=20)
    remove_stage_ids: list[UUID] = Field(default_factory=list, max_length=6)


class Cancellation(Input):
    operation_id: UUID


async def learning_service_for(request):
    state = request.app.state
    if getattr(state, "learning_service", None) is None:
        current = await run_in_threadpool(knowledge_service, request)
        if getattr(state, "learning_service", None) is None:
            state.learning_service = LearningService(
                LearningStore(current.repository),
                state.text_model,
                state.qa_registry,
                grader=DeepSeekGrader(state.settings),
                harness_state=state,
            )
    return state.learning_service


@router.post("/prepare")
async def prepare(values: PrepareInput, request: Request):
    service = await learning_service_for(request)
    return await service.prepare(values.scope.model_dump(mode="json"))


@router.post("/plan")
async def plan(values: PlanInput, request: Request):
    service = await learning_service_for(request)
    return await service.plan(
        values.scope.model_dump(mode="json"),
        values.baseline,
        values.draft_id,
        values.instruction,
        values.request_id,
    )


@router.post("/plans/cancel", status_code=204)
async def cancel_plan(values: Cancellation, request: Request):
    service = await learning_service_for(request)
    await service.cancel_plan(values.operation_id)
    return Response(status_code=204)


@router.post("/confirm")
async def confirm(values: Confirmation, request: Request):
    service = await learning_service_for(request)
    return await service.confirm(
        values.draft_id, {str(identity) for identity in values.remove_stage_ids}
    )


@router.get("/records")
async def records(
    request: Request,
    document_id: UUID | None = None,
    chapter_id: UUID | None = None,
    offset: int = Query(default=0, ge=0),
    limit: int = Query(default=20, ge=1, le=100),
    workflow: Literal["guided", "whole_document"] = "guided",
    rules_version: Literal["1", "2.8"] | None = None,
    recent: bool = False,
):
    service = await learning_service_for(request)
    values = {
        "document_id": document_id,
        "offset": offset,
        "limit": limit,
        "workflow": workflow,
        "rules_version": rules_version,
        "recent": recent,
    }
    if chapter_id is not None or "chapter_id" in request.query_params:
        values["chapter_id"] = chapter_id
    return await service.records(**values)


@router.post("/whole-documents")
async def open_whole_document(values: WholeDocumentInput, request: Request):
    service = await learning_service_for(request)
    return await service.open_whole_document(
        values.scope.model_dump(mode="json"),
        rules_version=values.rules_version,
    )


@router.get("/records/{record_id}")
async def record(record_id: UUID, request: Request, history: bool = False):
    service = await learning_service_for(request)
    return await service.record(record_id, history=history)


@router.post("/records/{record_id}/actions")
async def actions(record_id: UUID, values: LearningAction, request: Request):
    service = await learning_service_for(request)
    payload = values.model_dump(mode="json", exclude={"action", "revision", "operation_id"})
    result = await service.act(
        record_id, values.revision, values.operation_id, values.action, **payload
    )
    if isinstance(result, StudyReply):
        return ScopedResponse(
            jsonable_encoder(result.content),
            service.registry.lock,
            result.verify,
            deadline=result.turn.deadline,
            complete=lambda state: log_knowledge_delivery(result.turn.turn_id, state),
        )
    return result


@router.post("/records/{record_id}/cancel", status_code=204)
async def cancel(record_id: UUID, values: Cancellation, request: Request):
    service = await learning_service_for(request)
    await service.cancel(record_id, values.operation_id)
    return Response(status_code=204)


@router.delete("/records/{record_id}", status_code=204)
async def delete(record_id: UUID, request: Request):
    service = await learning_service_for(request)
    await service.delete(record_id)
    return Response(status_code=204)
