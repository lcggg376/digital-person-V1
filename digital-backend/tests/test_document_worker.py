import hashlib
import sys
from uuid import uuid4

import pytest
from test_knowledge_repository import repository as repository

from app.knowledge.files import KnowledgeFiles
from app.knowledge.worker import DocumentWorker, run_limited


def test_worker_publishes_real_local_vectors_and_cleanup_survives_a_new_service(
    repository, tmp_path
):
    files = KnowledgeFiles(tmp_path)
    upload = files.upload_path()
    raw = "# 物理\n\n牛顿第二定律：加速度与合外力成正比，与质量成反比。".encode()
    upload.write_bytes(raw)
    document = repository.import_document(
        uuid4(),
        "力学.md",
        "markdown",
        len(raw),
        hashlib.sha256(raw).hexdigest(),
        commit_file=lambda identity: files.commit(upload, identity, "markdown"),
    )
    worker = DocumentWorker(repository, files)
    assert worker.run_once()
    assert repository.get_document(document["id"])["status"] == "ready"
    assert repository.content(document["id"])["items"][1]["text"].startswith("牛顿第二定律")
    repository.delete(document["id"])
    restarted = DocumentWorker(repository, files)
    restarted.run_once()
    assert repository.get_deletion(document["id"])["cleanup_pending"] is False
    assert not files.original(document["id"], "markdown").exists()
    assert not files.stage_root(document["id"]).exists()


def test_external_parser_deadline_is_terminated():
    with pytest.raises(ValueError, match="超时"):
        run_limited(
            [sys.executable, "-c", "import time; time.sleep(30)"],
            seconds=0.2,
            heartbeat=lambda: None,
        )
