import time
from uuid import uuid4

import numpy as np
import pytest

from app.knowledge.embedding import LocalEmbedding, make_chunks
from app.knowledge.parsing import parse_document
from app.knowledge.repository import KnowledgeError, KnowledgeRepository, project_connection


@pytest.fixture
def repository():
    repo = KnowledgeRepository(project_connection(), schema="knowledge_test_" + uuid4().hex)
    repo.migrate()
    yield repo
    repo.drop_test_schema()


def test_import_is_durable_idempotent_and_classification_does_not_change_identity(repository):
    key = uuid4()
    first = repository.import_document(key, "lesson.md", "markdown", 12, "a" * 64)
    same = repository.import_document(key, "lesson.md", "markdown", 12, "a" * 64)
    assert first["id"] == same["id"]
    assert first["job_id"] == same["job_id"]
    with pytest.raises(KnowledgeError, match="不同内容"):
        repository.import_document(key, "other.md", "markdown", 12, "b" * 64)
    another = repository.import_document(uuid4(), "lesson.md", "markdown", 12, "a" * 64)
    assert another["id"] != first["id"]
    repository.update_metadata(
        first["id"], {"display_name": "生物课程", "subject": "生物", "course": "细胞", "topic": ""}
    )
    assert repository.list_documents(subject="生物")["items"][0]["id"] == first["id"]
    assert repository.list_documents(subject="物理")["total"] == 0
    assert repository.list_documents(subject="生物", course="细胞", topic="")["total"] == 1
    assert repository.list_documents(subject="生物", course="其他")["total"] == 0
    assert repository.list_documents(limit=1, offset=1)["total"] == 2
    assert len(repository.list_documents(limit=1, offset=1)["items"]) == 1
    assert repository.list_documents(subject="")["items"][0]["id"] == another["id"]
    reopened = KnowledgeRepository(project_connection(), schema=repository.schema)
    assert reopened.get_document(first["id"])["display_name"] == "生物课程"
    assert reopened.get_import(key)["id"] == first["id"]
    with pytest.raises(KnowledgeError):
        repository.update_metadata(first["id"], {"display_name": " "})
    assert reopened.get_document(first["id"])["display_name"] == "生物课程"


def test_only_one_worker_can_claim_and_expired_attempt_requires_explicit_retry(repository):
    document = repository.import_document(uuid4(), "lesson.md", "markdown", 10, "c" * 64)
    owner = uuid4()
    job = repository.claim(owner, lease_seconds=1)
    assert job["document_id"] == document["id"]
    assert (job["id"], job["attempt"], job["status"], job["stage"]) == (
        document["job_id"],
        1,
        "running",
        "parsing",
    )
    assert repository.claim(uuid4()) is None
    assert repository.get_document(document["id"])["status"] == "running"
    time.sleep(1.1)
    repository.recover_expired()
    failed = repository.get_document(document["id"])
    assert failed["status"] == "failed"
    assert "中断" in failed["error"]
    assert failed["job_id"] == job["id"]
    with pytest.raises(KnowledgeError):
        repository.heartbeat(job["id"], owner)
    first_retry = repository.retry(document["id"])
    second_retry = repository.retry(document["id"])
    assert first_retry["job_id"] == second_retry["job_id"]
    assert first_retry["generation"] == 2
    retried_job = repository.claim(uuid4())
    assert (retried_job["id"], retried_job["generation"], retried_job["attempt"]) == (
        first_retry["job_id"],
        2,
        2,
    )


def test_atomic_vector_publication_source_lookup_and_deletion_never_resurrect(repository, tmp_path):
    path = tmp_path / "lesson.md"
    path.write_text(
        "# 光合作用\n\n植物利用光能制造有机物。\n\n细胞膜控制物质进出细胞。", encoding="utf-8"
    )
    document = repository.import_document(
        uuid4(), path.name, "markdown", path.stat().st_size, "d" * 64
    )
    owner = uuid4()
    job = repository.claim(owner)
    result = parse_document(path, "markdown", document["id"], uuid4())
    chunks = make_chunks(result.blocks)
    model = LocalEmbedding()
    vectors = model.embed([chunk.text for chunk in chunks])
    with pytest.raises(KnowledgeError, match="向量"):
        repository.publish(job["id"], owner, result, chunks, np.zeros_like(vectors))
    assert repository.get_document(document["id"])["status"] == "running"
    with pytest.raises(KnowledgeError, match="未准备"):
        repository.content(document["id"])
    repository.publish(job["id"], owner, result, chunks, vectors)
    body = repository.content(document["id"])
    assert body["total"] == 3
    block_id = body["items"][1]["id"]
    repository.update_metadata(document["id"], {"display_name": "已改名"})
    assert (
        repository.content(document["id"], block_id=block_id)["items"][0]["text"]
        == "植物利用光能制造有机物。"
    )
    query = model.embed(["植物如何将太阳能转为养分？"], query=True)[0]
    matches = repository.search(query, [document["id"]])
    assert matches[0]["block_id"] == block_id
    assert repository.search(query, []) == []
    assert repository.delete(document["id"])["cleanup_pending"] is True
    assert repository.list_documents()["total"] == 0
    assert repository.search(query, [document["id"]]) == []
    for action in [
        lambda: repository.content(document["id"]),
        lambda: repository.retry(document["id"]),
        lambda: repository.publish(job["id"], owner, result, chunks, vectors),
    ]:
        with pytest.raises(KnowledgeError):
            action()

    def blocked_cleanup():
        raise PermissionError("file is open")

    assert repository.cleanup(document["id"], blocked_cleanup)["cleanup_pending"] is True
    assert repository.deletions()["total"] == 1
    assert repository.cleanup(document["id"], lambda: None)["cleanup_pending"] is False
    assert repository.deletions()["total"] == 0
    assert repository.get_deletion(document["id"])["cleanup_pending"] is False
