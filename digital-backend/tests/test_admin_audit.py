from types import SimpleNamespace
from uuid import uuid4

import pytest
from fastapi.testclient import TestClient

from app.admin.common import find_receipt, input_fingerprint, record_audit, save_receipt
from app.core.config import Settings
from app.knowledge.repository import KnowledgeRepository, project_connection
from app.main import create_app


@pytest.fixture
def app_and_repository():
    repository = KnowledgeRepository(project_connection(), schema="knowledge_test_" + uuid4().hex)
    repository.migrate()
    try:
        app = create_app(Settings(_env_file=None))
        app.state.knowledge_service = SimpleNamespace(repository=repository)
        yield TestClient(app, base_url="http://127.0.0.1:8000"), repository
    finally:
        repository.drop_test_schema()


def test_admin_audit_acceptance_and_receipt_are_atomic_and_queryable(app_and_repository):
    client, repository = app_and_repository
    events = "/api/v1/admin/audit-events"
    assert client.get(events).json() == {"items": [], "total": 0}
    action = "retry_ingestion"
    identity, job = uuid4(), uuid4()
    receipt = dict(action=action, key="same-request", fingerprint=input_fingerprint([str(job)]))

    def accept(connection):
        record_audit(
            connection,
            action=action,
            object_type="documents",
            object_id=identity,
            task_id=job,
            status="accepted",
        )
        save_receipt(connection, **receipt, response={"id": str(job)})

    with pytest.raises(RuntimeError), repository.transaction() as connection:
        assert find_receipt(connection, **receipt) is None
        accept(connection)
        raise RuntimeError("simulated before commit")
    assert client.get(events).json()["total"] == 0
    with repository.transaction() as connection:
        assert find_receipt(connection, **receipt) is None
        accept(connection)
    with repository.transaction() as connection:
        assert find_receipt(connection, **receipt) == {"id": str(job)}
    data = client.get(events, params={"task_id": str(job)}).json()
    assert data["total"] == 1
    (event,) = data["items"]
    assert event["object_id"] == str(identity)
    assert event["status"] == "accepted"
    assert client.get(f"{events}/{event['id']}").json() == event


def test_audit_type_filter_groups_legacy_and_current_documents(app_and_repository):
    client, repository = app_and_repository
    events = "/api/v1/admin/audit-events"
    assert client.get(events).status_code == 200
    document = uuid4()
    with repository.transaction() as connection:
        older = record_audit(connection, action="ingestion.submit", object_type="document",
                             object_id=document, status="accepted")
        record_audit(connection, action="document.update", object_type="documents",
                     object_id=document, status="succeeded")
        record_audit(connection, action="evaluation.submit", object_type="job", status="accepted")

    for object_type in ("document", "documents"):
        page = client.get(events, params={
            "object_type": object_type, "page": 2, "per_page": 1,
            "sort": "created_at", "order": "DESC",
        }).json()
        assert page["total"] == 2
        (item,) = page["items"]
        assert item["id"] == str(older)
        assert item["object_type"] == "documents"
        assert client.get(f"{events}/{older}").json() == item
