from datetime import UTC, datetime
from types import SimpleNamespace
from unittest.mock import AsyncMock
from uuid import uuid4

import pytest
from fastapi.testclient import TestClient

from app.api.routes import runtime_health
from app.core.config import Settings
from app.knowledge.repository import KnowledgeError, KnowledgeRepository, project_connection
from app.main import create_app

RUNTIME_HEALTH = "/api/v1/runtime-health"


def _forbid_migration():
    raise AssertionError("Runtime diagnostics must not migrate the knowledge schema")


def _services(response):
    assert response.status_code == 200
    assert response.headers["cache-control"] == "no-store"
    report = response.json()
    assert datetime.fromisoformat(report["checked_at"]).utcoffset() == UTC.utcoffset(None)
    assert [item["id"] for item in report["services"]] == [
        "api",
        "knowledge_database",
        "model_configuration",
    ]
    assert all(item["label"] and item["detail"] for item in report["services"])
    return {item["id"]: item for item in report["services"]}


@pytest.mark.parametrize("initialized", [True, False])
def test_runtime_health_queries_local_database_without_migration(monkeypatch, initialized):
    repository = KnowledgeRepository(project_connection(), schema="knowledge_test_" + uuid4().hex)
    if initialized:
        repository.migrate()
    try:
        monkeypatch.setattr(repository, "migrate", _forbid_migration)
        app = create_app(
            Settings(
                _env_file=None,
                mimo_api_key="private-test-key",
                mimo_base_url="https://private-test.example/v1",
                mimo_chat_model="private-test-model",
            )
        )
        app.state.mimo.call = AsyncMock(side_effect=AssertionError("Unexpected upstream call"))
        if initialized:
            app.state.knowledge_service = SimpleNamespace(repository=repository)
        else:
            monkeypatch.setattr(runtime_health, "KnowledgeRepository", lambda _: repository)
        with TestClient(app) as client:
            response = client.get(RUNTIME_HEALTH)
        services = _services(response)
        assert services["api"]["status"] == "ok"
        assert services["knowledge_database"]["status"] == ("ok" if initialized else "warning")
        assert services["model_configuration"]["status"] == "ok"
        assert "未测试连通性" in services["model_configuration"]["detail"]
        assert "private-test" not in response.text
        app.state.mimo.call.assert_not_called()
        if not initialized:
            assert app.state.knowledge_service is None
            with repository.transaction() as connection:
                table = connection.execute(
                    "SELECT to_regclass(%s) AS table_name",
                    [f"{repository.schema}.knowledge_schema"],
                ).fetchone()
            assert table["table_name"] is None
    finally:
        if initialized:
            repository.drop_test_schema()


def test_runtime_health_reports_unavailable_database_and_missing_model_configuration(monkeypatch):
    def database_unavailable():
        raise KnowledgeError("KNOWLEDGE_STORAGE", "internal secret database address", 503)

    monkeypatch.setattr(runtime_health, "project_connection", database_unavailable)
    app = create_app(Settings(_env_file=None, mimo_api_key=" "))
    app.state.mimo.call = AsyncMock(side_effect=AssertionError("Unexpected upstream call"))
    with TestClient(app) as client:
        response = client.get(RUNTIME_HEALTH)
    services = _services(response)
    assert services["api"]["status"] == "ok"
    assert services["knowledge_database"]["status"] == "unavailable"
    assert services["model_configuration"]["status"] == "warning"
    assert "internal secret" not in response.text
    app.state.mimo.call.assert_not_called()
