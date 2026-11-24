from fastapi import APIRouter

from app.api.routes import health, runtime_health

api_router = APIRouter()
api_router.include_router(health.router)
api_router.include_router(runtime_health.router)
