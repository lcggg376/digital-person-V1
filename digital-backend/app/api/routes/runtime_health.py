"""Read-only diagnostics for the local backend and its configuration."""

from datetime import UTC, datetime
from typing import Literal

from fastapi import APIRouter, Request, Response
from pydantic import BaseModel

from app.knowledge.repository import KnowledgeError, KnowledgeRepository, project_connection

router = APIRouter(tags=["health"])


class ServiceCheck(BaseModel):
    id: str
    label: str
    status: Literal["ok", "warning", "unavailable"]
    detail: str


class RuntimeHealthReport(BaseModel):
    checked_at: datetime
    services: list[ServiceCheck]


def _knowledge_database(request: Request) -> ServiceCheck:
    try:
        current = request.app.state.knowledge_service
        repository = (
            current.repository if current is not None else KnowledgeRepository(project_connection())
        )
        with repository.transaction() as connection:
            connection.execute("SET TRANSACTION READ ONLY")
            row = connection.execute(
                "SELECT to_regclass(%s) IS NOT NULL AS initialized",
                [f"{repository.schema}.knowledge_schema"],
            ).fetchone()
    except (KnowledgeError, TypeError):
        status, detail = "unavailable", "无法连接本机资料库。"
    else:
        if row["initialized"]:
            status, detail = "ok", "本机 PostgreSQL 已连接，资料库已初始化。"
        else:
            status, detail = "warning", "本机 PostgreSQL 已连接，资料库尚未初始化。"
    return ServiceCheck(id="knowledge_database", label="本机资料库", status=status, detail=detail)


def _model_configuration(request: Request) -> ServiceCheck:
    settings = request.app.state.mimo.settings
    configured = all(
        (
            settings.mimo_api_key.get_secret_value().strip(),
            settings.mimo_base_url.strip(),
            settings.mimo_chat_model.strip(),
        )
    )
    return ServiceCheck(
        id="model_configuration",
        label="MiMo 模型配置",
        status="ok" if configured else "warning",
        detail="已检测到本机模型配置，未测试连通性。" if configured else "缺少 MiMo 模型调用配置。",
    )


@router.get("/api/v1/runtime-health")
def runtime_health(request: Request, response: Response) -> RuntimeHealthReport:
    response.headers["cache-control"] = "no-store"
    services = [
        ServiceCheck(id="api", label="本机后端", status="ok", detail="本机后端已响应体检请求。"),
        _knowledge_database(request),
        _model_configuration(request),
    ]
    return RuntimeHealthReport(checked_at=datetime.now(UTC), services=services)
