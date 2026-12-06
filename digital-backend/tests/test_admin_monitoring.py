from datetime import UTC, datetime
from types import SimpleNamespace
from uuid import uuid4

from fastapi.testclient import TestClient
from test_knowledge_repository import repository as repository_fixture

from app.admin import monitoring
from app.agent_harness import diagnostics
from app.companion_mood import LOCAL_USER, ROLE, Mood, PostgresMoodStore
from app.core.config import Settings
from app.knowledge.api import KnowledgeService
from app.knowledge.files import KnowledgeFiles
from app.main import create_app

repository = repository_fixture
ADMIN = "/api/v1/admin/monitoring"
ORIGIN = "http://127.0.0.1:8000"


def test_monitoring_reads_measured_values_and_audits_deep_probe(repository, tmp_path, monkeypatch):
    now = datetime.now(UTC)
    repository.worker_heartbeat(uuid4())
    repository.import_document(uuid4(), "测试.md", "markdown", 12, "a" * 64)
    turn = SimpleNamespace(turn_id=uuid4(), conversation_id=uuid4(), learning_id=None)
    diagnostics._insert(
        repository,
        turn,
        now,
        "answered",
        0.12,
        [
            diagnostics.step(
                "model",
                0.08,
                "ok",
                name="fixture-model",
                usage=diagnostics.token_usage(1000, 2000),
            )
        ],
    )
    failed = SimpleNamespace(turn_id=uuid4(), conversation_id=uuid4(), learning_id=None)
    diagnostics._insert(repository, failed, now, "MODEL_UNAVAILABLE", 0.04, [])
    app = create_app(
        Settings(
            _env_file=None,
            admin_monitoring_token_rates={
                "fixture-model": {"input_cny_per_million": 2, "output_cny_per_million": 6},
            },
        )
    )
    app.state.knowledge_service = KnowledgeService(repository, KnowledgeFiles(tmp_path))
    store = PostgresMoodStore(repository)
    identity = (LOCAL_USER, ROLE)
    store.read(identity, turn.turn_id)
    store.deliver(identity, turn.turn_id, Mood(4, 7), now)
    app.state.companion_turns.store = store
    monkeypatch.setattr(monitoring, "_vectorize", lambda _text: [0.0] * 512)

    with TestClient(app, base_url=ORIGIN, headers={"Origin": ORIGIN}) as client:
        dash = client.get(f"{ADMIN}/dashboard")
        assert dash.is_success, dash.text
        snapshot = dash.json()
        assert len(snapshot["series"]) == 7
        assert sum(day["turns"] for day in snapshot["series"]) == 2
        assert [day["p95_ms"] for day in snapshot["series"] if day["p95_ms"]] == [120]
        assert snapshot["cost"]["input_tokens"] == 1000
        assert snapshot["cost"]["estimated_cny"] == 0.014
        assert snapshot["mood"]["events"][0]["delivered_at"]
        assert snapshot["knowledge"] == [{"status": "queued", "count": 1}]
        assert snapshot["tasks"] == [{"status": "queued", "count": 1}]

        health = client.get(f"{ADMIN}/health")
        assert health.is_success, health.text
        assert health.json()["errors"][0]["code"] == "MODEL_UNAVAILABLE"

        denied = client.post(f"{ADMIN}/health/probe")
        assert denied.status_code == 403
        probe = client.post(f"{ADMIN}/health/probe", headers={"X-Admin-Request": "1"})
        assert probe.is_success, probe.text
        checks = {item["id"]: item for item in probe.json()["checks"]}
        assert checks["database"]["status"] == "ok"
        assert checks["worker"]["status"] == "ok"
        assert checks["index"]["status"] == "warning"
        assert "512" in checks["embedding"]["detail"]
        audit = client.get(f"/api/v1/admin/audit-events/{probe.json()['id']}").json()
        assert audit["action"] == "health.probe"
