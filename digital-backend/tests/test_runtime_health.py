from datetime import UTC, datetime, timedelta
from types import SimpleNamespace
from unittest.mock import AsyncMock
from uuid import uuid4

import pytest
from fastapi.testclient import TestClient

from app.agent_harness import diagnostics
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
        "voice_configuration",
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
                deepseek_model="private-test-model",
                deepseek_api_key="private-test-llm-key",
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
        assert services["voice_configuration"]["status"] == "ok"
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
    assert services["voice_configuration"]["status"] == "warning"
    assert "internal secret" not in response.text
    app.state.mimo.call.assert_not_called()


def test_diagnostics_reports_empty_history_before_schema_initialization(monkeypatch):
    repository = KnowledgeRepository(project_connection(), schema="knowledge_test_" + uuid4().hex)
    monkeypatch.setattr(repository, "migrate", _forbid_migration)
    app = create_app(Settings(_env_file=None, mimo_api_key=" "))
    app.state.knowledge_service = SimpleNamespace(repository=repository)
    with TestClient(app) as client:
        report = client.get(f"{RUNTIME_HEALTH}/turns")
        detail = client.get(f"{RUNTIME_HEALTH}/turns/{uuid4()}")
    assert report.status_code == 200
    assert report.json()["summary"] == {"turn_count": 0}
    assert report.json()["items"] == []
    assert detail.status_code == 404


def test_agent_diagnostics_counts_real_attempts_and_nullable_usage(monkeypatch):
    repository = KnowledgeRepository(project_connection(), schema="knowledge_test_" + uuid4().hex)
    repository.migrate()
    try:
        monkeypatch.setattr(repository, "migrate", _forbid_migration)
        app = create_app(Settings(_env_file=None, mimo_api_key=" "))
        app.state.knowledge_service = SimpleNamespace(repository=repository)
        app.state.mimo.call = AsyncMock(side_effect=AssertionError("Unexpected upstream call"))
        now = datetime.now(UTC)
        turn = SimpleNamespace(turn_id=uuid4(), conversation_id=uuid4(), learning_id=None)
        steps = [
            diagnostics.step("model", 0.011, "ok", usage=diagnostics.token_usage(21, 9)),
            diagnostics.step("tool", 0.02, "empty", name="search_material", disposition="executed"),
            diagnostics.step("tool", 0.02, "empty", name="search_material", disposition="cached"),
            diagnostics.step(
                "tool",
                0.031,
                "TOOL_TIMEOUT",
                name="read_source",
                disposition="executed",
            ),
            diagnostics.step("tool", 0.03, "cancelled", name="read_source", disposition="executed"),
            diagnostics.step("tool", 0, "INVALID_ARGUMENT", disposition="rejected"),
            diagnostics.step("tool", 0, "TOOL_LIMIT", disposition="limited"),
            diagnostics.step("verify", 0.06, "ok"),
        ]
        diagnostics._insert(repository, turn, now, "partial", 0.29, steps)
        error = SimpleNamespace(turn_id=uuid4(), conversation_id=uuid4(), learning_id=uuid4())
        diagnostics._insert(repository, error, now, "TURN_TIMEOUT", 3, [])
        earlier = SimpleNamespace(turn_id=uuid4(), conversation_id=None, learning_id=None)
        diagnostics._insert(repository, earlier, now - timedelta(days=8), "answered", 1, [])

        with TestClient(app) as client:
            response = client.get(f"{RUNTIME_HEALTH}/turns")
            assert response.status_code == 200
            assert response.headers["cache-control"] == "no-store"
            report = response.json()
            assert report["summary"] == {
                "turn_count": 2,
                "completed_count": 1,
                "failed_count": 1,
                "cancelled_count": 0,
                "avg_ms": 290,
                "p95_ms": 290,
                "tool_calls": 3,
                "tool_finished": 2,
                "tool_failures": 1,
                "model_calls": 2,
                "usage_calls": 1,
                "input_tokens": 21,
                "output_tokens": 9,
            }
            assert len(report["items"]) == 2
            assert report["models"] == [
                {
                    "model": "-",
                    "model_calls": 2,
                    "usage_calls": 1,
                    "input_tokens": 21,
                    "output_tokens": 9,
                }
            ]
            result = client.get(
                f"{RUNTIME_HEALTH}/turns", params={"mode": "study", "outcome": "failed"}
            )
            assert result.status_code == 200
            assert [row["turn_id"] for row in result.json()["items"]] == [str(error.turn_id)]
            detail = client.get(f"{RUNTIME_HEALTH}/turns/{turn.turn_id}")
            assert detail.status_code == 200
            assert detail.json()["steps"] == steps
            assert len({row["event_id"] for row in steps}) == len(steps)
            assert "input_tokens" not in steps[-1]
            assert client.get(f"{RUNTIME_HEALTH}/turns/{uuid4()}").status_code == 404
        app.state.mimo.call.assert_not_called()
    finally:
        repository.drop_test_schema()
