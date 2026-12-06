from typing import Annotated, Literal
from uuid import uuid4

from fastapi import APIRouter, Depends, Request
from fastapi.responses import JSONResponse
from pydantic import BaseModel, ConfigDict, Field
from starlette.concurrency import run_in_threadpool

from app.admin.common import (
    AdminError,
    admin_repository,
    find_receipt,
    input_fingerprint,
    record_audit,
    request_key,
    save_receipt,
)
from app.agent_harness.runtime import _INSTRUCTIONS as STUDY_CONTRACT
from app.companion_mood import LOCAL_USER
from app.demo import CHAT_CONTRACT
from app.knowledge.user_memory import MemoryStore
from app.personality import (
    STORAGE_ERRORS,
    PersonalityConflict,
    Scene,
    _request_store,
    read_settings,
)

router = APIRouter(tags=["admin"])
Repository = Annotated[object, Depends(admin_repository)]


class ResetConfirmation(BaseModel):
    model_config = ConfigDict(extra="forbid")
    confirmed: Literal[True]


class PersonalityReset(ResetConfirmation):
    version: int = Field(ge=1)


@router.get("/personality-preview/current")
async def personality_preview(request: Request):
    snapshot = await run_in_threadpool(read_settings, request)
    if isinstance(snapshot, JSONResponse):
        return snapshot
    mood = await request.app.state.companion_turns.current()
    return {
        "id": "current", "version": snapshot.version,
        "chat": snapshot.prompt(Scene.CHAT, CHAT_CONTRACT, tone=mood.tone),
        "teaching": snapshot.prompt(Scene.SELF_STUDY, STUDY_CONTRACT, tone=mood.tone),
    }


@router.post("/personality/current/reset")
def reset_personality(values: PersonalityReset, request: Request, repository: Repository):
    attempt = uuid4()

    def record(status, version):
        with repository.transaction() as connection:
            record_audit(connection, action="personality.reset", object_type="personality",
                         object_id="current", status=status, request_id=attempt,
                         fields={"version": version})

    record("unknown", values.version)
    try:
        result = _request_store(request).reset(values.version)
    except PersonalityConflict as error:
        record("failed", values.version)
        raise AdminError("PERSONALITY_CONFLICT", "设定已在别处更新，请重新读取", 409) from error
    except STORAGE_ERRORS as error:
        raise AdminError(
            "PERSONALITY_UNAVAILABLE", "暂时无法重置人格，请核对当前版本", 503
        ) from error
    record("succeeded", result.version)
    return {"id": "current", **result.model_dump()}


@router.post("/memories/reset")
def reset_memories(values: ResetConfirmation, request: Request, repository: Repository):
    action = "memory.reset"
    key, fingerprint = request_key(request), input_fingerprint(values.model_dump())
    with repository.transaction() as connection:
        receipt = find_receipt(connection, action=action, key=key, fingerprint=fingerprint)
        if receipt is not None:
            return receipt
        removed = MemoryStore(repository).reset(connection, LOCAL_USER)
        result = {"id": "current", "removed": removed}
        save_receipt(connection, action=action, key=key, fingerprint=fingerprint, response=result)
        record_audit(connection, action=action, object_type="memory", object_id="current",
                     status="succeeded", request_id=key, fields={"changed": removed})
        return result
