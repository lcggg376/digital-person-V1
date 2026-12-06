from concurrent.futures import ThreadPoolExecutor
from threading import Event
from uuid import UUID, uuid4

from fastapi.testclient import TestClient
from test_knowledge_reindex import vectors
from test_knowledge_repository import repository as existing_repository

from app.core.config import Settings
from app.knowledge.api import KnowledgeService
from app.knowledge.embedding import make_chunks
from app.knowledge.files import KnowledgeFiles
from app.knowledge.parsing import parse_document
from app.knowledge.repository import KnowledgeError
from app.main import create_app

repository = existing_repository


def admin_client(repository, directory):
    app = create_app(Settings())
    app.state.knowledge_service = KnowledgeService(repository, KnowledgeFiles(directory))
    app.state.admin_report_root = directory / "reports"
    origin = "http://127.0.0.1:8000"
    return TestClient(app, base_url=origin, headers={"Origin": origin})


def test_admin_ingestion_returns_existing_job_identity_and_persistent_receipt(repository, tmp_path):
    key = str(uuid4())
    payload = {"file": ("sample.md", b"# Sample\n\nText for indexing.", "text/markdown")}
    client = admin_client(repository, tmp_path)
    submission = client.post(
        "/api/v1/admin/jobs/ingestion", files=payload, headers={"Idempotency-Key": key}
    )
    assert submission.status_code == 202, submission.text
    submitted = submission.json()
    location = submission.headers["Location"]
    assert location == f"/api/v1/admin/jobs/{submitted['id']}"
    document = repository.get_document(UUID(submitted["target"]["document_id"]))
    assert str(document["job_id"]) == submitted["id"]

    reopened = admin_client(repository, tmp_path)
    assert reopened.get(location).json() == submitted
    replay = reopened.post(
        "/api/v1/admin/jobs/ingestion", files=payload, headers={"Idempotency-Key": key}
    )
    assert replay.status_code == 202, replay.text
    assert replay.json()["id"] == submitted["id"]
    conflict = reopened.post(
        "/api/v1/admin/jobs/ingestion",
        files={"file": ("sample.md", b"Different content", "text/markdown")},
        headers={"Idempotency-Key": key},
    )
    assert conflict.status_code == 409, conflict.text


def test_retry_receipt_survives_rollback_and_replays_attempt_after_second_failure(
    repository, tmp_path, monkeypatch
):
    from app.admin import job_store

    client = admin_client(repository, tmp_path)
    first = client.post(
        "/api/v1/admin/jobs/ingestion",
        files={"file": ("sample.md", b"Sample for the retry", "text/markdown")},
        headers={"Idempotency-Key": str(uuid4())},
    ).json()
    owner = uuid4()
    job = repository.claim(owner)
    repository.fail(job["id"], owner, "Indexing failed")
    endpoint = f"/api/v1/admin/jobs/{first['id']}/retry"
    headers = {"Idempotency-Key": str(uuid4())}

    def audit_unavailable(*args, **kwargs):
        raise KnowledgeError("AUDIT_UNAVAILABLE", "无法保存受理审计", 503, True)

    with monkeypatch.context() as patch:
        patch.setattr(job_store, "record_audit", audit_unavailable)
        assert client.post(endpoint, headers=headers).status_code == 503
    assert client.get("/api/v1/admin/jobs").json()["total"] == 1
    assert client.get(
        "/api/v1/admin/audit-events", params={"request_id": headers["Idempotency-Key"]}
    ).json() == {"items": [], "total": 0}

    accepted = client.post(endpoint, headers=headers)
    assert accepted.status_code == 202, accepted.text
    retry_id = accepted.json()["id"]
    owner = uuid4()
    retry_job = repository.claim(owner)
    assert str(retry_job["id"]) == retry_id
    repository.fail(retry_job["id"], owner, "Indexing still fails")

    reopened = admin_client(repository, tmp_path)
    replay = reopened.post(endpoint, headers=headers)
    assert replay.status_code == 202, replay.text
    assert replay.json()["id"] == retry_id
    assert replay.json()["status"] == "failed"
    assert reopened.get("/api/v1/admin/jobs").json()["total"] == 2


def test_interrupted_ingestion_can_retry_and_replay_after_deletion(repository, tmp_path):
    client = admin_client(repository, tmp_path)
    root = "/api/v1/admin/jobs"
    receipt = client.post(
        f"{root}/ingestion",
        files={"file": ("sample.md", b"Text for interrupted indexing.", "text/markdown")},
        headers={"Idempotency-Key": str(uuid4())},
    )
    assert receipt.status_code == 202, receipt.text
    location = receipt.headers["Location"]
    claim = repository.claim(uuid4())
    with repository.transaction() as connection:
        connection.execute(
            "UPDATE ingestion_jobs SET lease_until=clock_timestamp() WHERE id=%s", [claim["id"]]
        )
    repository.recover_expired()
    detail = client.get(location).json()
    assert detail["status"] == "failed" and detail["stage"] == "interrupted"
    assert detail["can_retry"] is True
    headers = {"Idempotency-Key": str(uuid4())}
    retry = client.post(f"{location}/retry", headers=headers)
    assert retry.status_code == 202, retry.text
    assert retry.json()["id"] != detail["id"]
    page = client.get(
        root, params={"page": 2, "per_page": 1, "sort": "created_at", "order": "ASC"}
    ).json()
    assert page["total"] == 2 and [row["id"] for row in page["items"]] == [retry.json()["id"]]

    repository.delete(UUID(detail["target"]["document_id"]))
    assert client.get(location).json()["can_retry"] is False
    replay = client.post(f"{location}/retry", headers=headers)
    assert replay.status_code == 202, replay.text
    assert replay.json()["id"] == retry.json()["id"]


def test_rejected_job_submission_records_only_the_failure(repository, tmp_path):
    client = admin_client(repository, tmp_path)
    client.app.state.settings = Settings(_env_file=None, deepseek_api_key="")
    admin = "/api/v1/admin"
    document = uuid4()
    cases = [
        ("rebuild", {"document_ids": [str(document)]}, 409, "REBUILD_DOCUMENT_NOT_READY"),
        ("evaluation", {"modules": ["agent"], "model_mode": "real"}, 422,
         "EVALUATION_CONFIG_MISSING"),
    ]
    for action, body, status, code in cases:
        key = str(uuid4())
        response = client.post(
            f"{admin}/jobs/{action}", json=body, headers={"Idempotency-Key": key}
        )
        assert response.status_code == status, response.text
        audits = client.get(f"{admin}/audit-events", params={"request_id": key}).json()
        (audit,) = audits["items"]
        assert audit["action"] == f"{action}.submit"
        assert audit["status"] == "failed" and audit["task_id"] is None
        assert audit["fields"] == {**body, "code": code}
        with repository.transaction() as connection:
            assert not connection.execute(
                "SELECT 1 FROM admin_receipts WHERE request_key=%s", [key]
            ).fetchone()
    assert client.get(f"{admin}/jobs").json() == {"items": [], "total": 0}


def test_batch_rebuild_preserves_anchors_and_distinguishes_retryable_failures(
    repository, tmp_path
):
    from app.admin.job_store import JobStore
    from app.admin.job_worker import AdminJobWorker

    original = tmp_path / "original.md"
    original.write_text("# Sample\n\nIndex this paragraph.", encoding="utf-8")
    documents = []
    for index in range(3):
        document = repository.import_document(
            uuid4(), f"sample-{index}.md", "markdown", original.stat().st_size, "a" * 64
        )
        owner = uuid4()
        ingestion = repository.claim(owner)
        parsed = parse_document(original, "markdown", document["id"], uuid4())
        chunks = make_chunks(parsed.blocks)
        repository.publish(
            ingestion["id"], owner, parsed, chunks, vectors([row.text for row in chunks])
        )
        documents.append(document["id"])

    client = admin_client(repository, tmp_path)
    response = client.post(
        "/api/v1/admin/jobs/rebuild",
        headers={"Idempotency-Key": str(uuid4())},
        json={"document_ids": [str(identity) for identity in documents]},
    )
    assert response.status_code == 202, response.text
    location = response.headers["Location"]
    existing = [repository.content(identity)["items"] for identity in documents[:2]]
    repository.delete(documents[2])

    loads, calls = [], []

    class Embedder:
        def __init__(self):
            loads.append(1)

        def embed(self, texts):
            calls.append(texts)
            result = vectors(texts)
            return result * 0 if len(calls) == 2 else result

    worker = AdminJobWorker(JobStore(repository), Settings(), embedding_factory=Embedder)
    assert worker.run_once()
    job = client.get(location).json()
    assert job["status"] == "partially_succeeded"
    assert job["progress"] == {"total": 3, "succeeded": 1, "failed": 2}
    items = client.get(location + "/items").json()["items"]
    assert [item["status"] for item in items] == ["succeeded", "failed", "failed"]
    assert [item["retryable"] for item in items] == [False, True, False]
    second_page = client.get(location + "/items", params={"page": 2, "per_page": 1}).json()
    assert second_page == {"items": [items[1]], "total": 3}
    assert [repository.content(identity)["items"] for identity in documents[:2]] == existing
    assert loads == [1]


def test_expired_evaluation_cannot_publish_over_successor(repository, tmp_path, monkeypatch):
    from app.admin.job_store import JobStore
    from app.admin.job_worker import AdminJobWorker

    client = admin_client(repository, tmp_path)
    response = client.post(
        "/api/v1/admin/jobs/evaluation",
        headers={"Idempotency-Key": str(uuid4())},
        json={"modules": ["agent"], "model_mode": "controlled"},
    )
    assert response.status_code == 202, response.text
    identity = response.json()["id"]
    report_url = f"/api/v1/admin/evaluation-reports/{identity}"
    first = JobStore(repository)
    second = JobStore(repository)
    staged = Event()
    release = Event()
    original_finish = first.finish

    def late_finish(job, **kwargs):
        staged.set()
        assert release.wait(10)
        return original_finish(job, **kwargs)

    def evaluator(label):
        return lambda module, mode, workspace: {"cases": [{"id": label, "passed": True}]}

    monkeypatch.setattr(first, "finish", late_finish)
    report_root = tmp_path / "reports"
    stale = AdminJobWorker(first, Settings(), evaluator("old"), report_root=report_root)
    successor = AdminJobWorker(second, Settings(), evaluator("new"), report_root=report_root)
    with ThreadPoolExecutor(max_workers=1) as pool:
        old_execution = pool.submit(stale.run_once)
        try:
            assert staged.wait(10)
            assert client.get(report_url).status_code == 404
            with repository.transaction() as connection:
                connection.execute(
                    """UPDATE admin_jobs SET lease_until = clock_timestamp() - interval '1 second'
                       WHERE id = %s""",
                    [UUID(identity)],
                )
            assert successor.run_once()
        finally:
            release.set()
        assert old_execution.result(timeout=10)
    assert client.get(response.headers["Location"]).json()["status"] == "succeeded"
    report = client.get(report_url)
    assert report.status_code == 200, report.text
    assert report.json()["modules"][0]["cases"] == [{"id": "new", "passed": True}]
