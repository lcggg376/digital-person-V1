from collections import OrderedDict
from functools import partial
from secrets import token_bytes

from fastapi import FastAPI
from fastapi.exception_handlers import http_exception_handler
from fastapi.exceptions import RequestValidationError
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
from starlette.exceptions import HTTPException

from app.admin import common as admin_common
from app.admin import jobs as admin_jobs
from app.admin import learning as admin_learning
from app.admin import monitoring as admin_monitoring
from app.admin import people as admin_people
from app.admin import resources as admin_resources
from app.admin import search as admin_search
from app.admin.deployment import ADMIN_API, LocalAdminBoundary, ReleaseFiles, is_admin_api
from app.agent_harness.history import DeliveredProofs
from app.agent_harness.provider import DeepSeekAgent
from app.api.router import api_router
from app.companion_mood import CompanionTurns, PostgresMoodStore, classify_mood
from app.companion_mood import router as mood_router
from app.companion_turn import router as memory_router
from app.core.config import Settings
from app.demo import DeepSeekText, DemoError, MiMo
from app.demo import router as demo_router
from app.knowledge.active_turns import ActiveTurns
from app.knowledge.api import KnowledgeBodyLimit
from app.knowledge.api import router as knowledge_router
from app.knowledge.reindex_api import router as reindex_router
from app.knowledge.repository import KnowledgeError, KnowledgeRepository, project_connection
from app.learning.api import router as learning_router
from app.learning.catalog_api import router as learning_catalog_router
from app.personality import router as personality_router
from app.realtime import router as realtime_router
from app.speech import router as speech_router
from app.voice import VoiceInput

_ADMIN_FORM_FIELDS = {
    "display_name", "subject", "course", "topic", "title", "name", "active", "enabled",
    "revision", "version", "modules", "model_mode", "document_ids", "file", "decision",
    "kind", "content", "style", "addressing", "persona", "teaching", "document_id",
    "category", "body", "scenes", "banned_phrases", "chapter_id", "action",
    "personal_note", "evidence_ids",
    "classification.subject", "classification.course", "classification.topic",
    "relation.type", "relation.from", "relation.to",
}


def _admin_validation_fields(issues):
    field_errors = {}
    for issue in issues:
        location = issue["loc"]
        if len(location) < 2 or location[0] != "body":
            continue
        field = ".".join(part for part in location[1:] if isinstance(part, str))
        if field not in _ADMIN_FORM_FIELDS:
            continue
        maximum = issue.get("ctx", {}).get("max_length")
        if issue["type"] == "string_too_long" and isinstance(maximum, int):
            message = f"最多填写 {maximum} 个字符"
        else:
            message = "请检查该字段的格式或长度"
        field_errors.setdefault(field, message)
    return field_errors


def create_app(settings: Settings | None = None) -> FastAPI:
    repository = None
    if settings is None:
        try:
            repository = KnowledgeRepository(project_connection())
        except KnowledgeError:
            pass
    settings = settings if settings is not None else Settings()
    application = FastAPI(title=settings.app_name, version="0.1.0")
    application.state.settings = settings
    application.state.mimo = MiMo(settings)
    application.state.text_model = DeepSeekText(settings)
    mood_store = PostgresMoodStore(repository) if repository is not None else None
    application.state.companion_turns = CompanionTurns(
        mood_store, partial(classify_mood, application.state.text_model)
    )
    application.state.user_memory = None
    if repository is not None:
        from app.knowledge.user_memory import MemoryStore

        application.state.user_memory = MemoryStore(repository)
    application.state.harness_provider = DeepSeekAgent(settings)
    application.state.harness_key = token_bytes(32)
    application.state.delivered_proofs = DeliveredProofs(application.state.harness_key)
    application.state.http_turns = {}
    application.state.cancelled_http_turns = OrderedDict()
    application.state.learning_admissions = {}
    application.state.speech_jobs = {}
    application.state.speech_finished = OrderedDict()
    application.state.voice_factory = VoiceInput
    application.state.knowledge_service = None
    application.state.qa_registry = ActiveTurns()
    application.add_middleware(KnowledgeBodyLimit)

    @application.exception_handler(DemoError)
    async def demo_error(request, error):
        return JSONResponse({"error": error.payload()}, status_code=error.status)

    @application.exception_handler(RequestValidationError)
    async def validation_error(request, error):
        details = {"code": "INVALID_REQUEST", "message": "输入格式或长度无效", "retryable": False}
        if is_admin_api(request.url.path):
            field_errors = _admin_validation_fields(error.errors())
            if field_errors:
                details["field_errors"] = field_errors
        return JSONResponse({"error": details}, status_code=422)

    @application.exception_handler(HTTPException)
    async def missing_admin_route(request, error):
        if not is_admin_api(request.url.path) or error.status_code not in {404, 405}:
            return await http_exception_handler(request, error)
        missing = error.status_code == 404
        return JSONResponse(
            {
                "error": {
                    "code": "NOT_FOUND" if missing else "METHOD_NOT_ALLOWED",
                    "message": "未找到管理资源" if missing else "该资源不支持此操作",
                    "retryable": False,
                }
            },
            status_code=error.status_code,
            headers=error.headers,
        )

    application.add_middleware(
        LocalAdminBoundary,
        release=bool(settings.release_origin),
        origin=settings.release_origin or settings.admin_api_origin,
        development_origins=settings.cors_origins,
    )
    if settings.cors_origins and not settings.release_origin:
        application.add_middleware(
            CORSMiddleware,
            allow_origins=settings.cors_origins,
            allow_methods=["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"],
            allow_headers=["Authorization", "Content-Type", "Idempotency-Key", "X-Admin-Request"],
            expose_headers=["Location"],
        )

    application.include_router(api_router)
    application.include_router(demo_router)
    application.include_router(realtime_router)
    application.include_router(speech_router)
    application.include_router(knowledge_router)
    application.include_router(reindex_router)
    application.include_router(learning_router)
    application.include_router(learning_catalog_router)
    application.include_router(personality_router)
    application.include_router(mood_router)
    application.include_router(memory_router)
    application.include_router(admin_common.router, prefix=ADMIN_API)
    application.include_router(admin_jobs.router, prefix=ADMIN_API)
    application.include_router(admin_resources.router, prefix=ADMIN_API)
    application.include_router(admin_people.router, prefix=ADMIN_API)
    application.include_router(admin_learning.router, prefix=ADMIN_API)
    application.include_router(admin_monitoring.router, prefix=ADMIN_API)
    application.include_router(admin_search.router, prefix=ADMIN_API)
    if settings.release_origin:
        application.mount("/admin", ReleaseFiles(settings.admin_build), name="admin")
        application.mount("/", ReleaseFiles(settings.learning_build), name="learning")
    return application


app = create_app()
