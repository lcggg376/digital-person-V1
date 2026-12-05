from collections import OrderedDict
from functools import partial
from secrets import token_bytes

from fastapi import FastAPI
from fastapi.exceptions import RequestValidationError
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse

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
from app.knowledge.repository import KnowledgeError, KnowledgeRepository, project_connection
from app.learning.api import router as learning_router
from app.learning.catalog_api import router as learning_catalog_router
from app.personality import router as personality_router
from app.realtime import router as realtime_router
from app.speech import router as speech_router
from app.voice import VoiceInput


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
        return JSONResponse(
            {
                "error": {
                    "code": "INVALID_REQUEST",
                    "message": "输入格式或长度无效",
                    "retryable": False,
                }
            },
            status_code=422,
        )

    if settings.cors_origins:
        application.add_middleware(
            CORSMiddleware,
            allow_origins=settings.cors_origins,
            allow_methods=["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"],
            allow_headers=["Authorization", "Content-Type"],
        )

    application.include_router(api_router)
    application.include_router(demo_router)
    application.include_router(realtime_router)
    application.include_router(speech_router)
    application.include_router(knowledge_router)
    application.include_router(learning_router)
    application.include_router(learning_catalog_router)
    application.include_router(personality_router)
    application.include_router(mood_router)
    application.include_router(memory_router)
    return application


app = create_app()
