import hashlib
import sys
from uuid import uuid4

import pytest
from test_knowledge_repository import repository as repository

from app.knowledge.files import KnowledgeFiles
from app.knowledge.repository import KnowledgeError
from app.knowledge.worker import DocumentWorker, ProcessingFailure, run_limited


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
    job = repository.ingestion_jobs(document["id"])["items"][0]
    assert job["diagnostic_code"] == "completed"
    assert set(job["stage_ms"]) == {"parsing", "embedding", "publishing"}
    assert job["block_count"] == 2 and job["chunk_count"] >= 1
    assert job["warning_count"] == 0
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


def test_processing_timeout_is_attributed_and_retry_has_a_separate_generation(
    repository, tmp_path, monkeypatch
):
    import app.knowledge.worker as worker_module

    document = repository.import_document(uuid4(), "example.md", "markdown", 4, "b" * 64)
    files = KnowledgeFiles(tmp_path)

    def timeout(*args, **kwargs):
        raise worker_module.ProcessingTimeout()

    monkeypatch.setattr(worker_module, "run_limited", timeout)
    worker = DocumentWorker(repository, files)
    assert worker.run_once()
    assert repository.get_document(document["id"])["status"] == "failed"
    assert "解析" in repository.get_document(document["id"])["error"]
    repository.retry(document["id"])
    current, previous = repository.ingestion_jobs(document["id"])["items"]
    assert (current["generation"], current["status"], current["stage_ms"]) == (2, "queued", {})
    assert previous["generation"] == 1
    assert previous["diagnostic_code"] == "timeout"
    assert set(previous["stage_ms"]) == {"parsing"}


@pytest.mark.parametrize(
    ("failed_phase", "label"), [("embedding", "向量化"), ("publishing", "发布索引")]
)
def test_failed_stage_keeps_diagnostics_but_publishes_no_content(
    repository, tmp_path, monkeypatch, failed_phase, label
):
    files = KnowledgeFiles(tmp_path)
    upload = files.upload_path()
    raw = b"# Summary\n\nEach sample is counted once.\n\n![omitted](image.png)"
    upload.write_bytes(raw)
    document = repository.import_document(
        uuid4(),
        "sample.md",
        "markdown",
        len(raw),
        hashlib.sha256(raw).hexdigest(),
        commit_file=lambda identity: files.commit(upload, identity, "markdown"),
    )
    worker = DocumentWorker(repository, files)
    run_stage = worker._run_stage

    def fail_selected_stage(job_id, stage, seconds, request_path):
        if failed_phase == stage:
            raise ProcessingFailure("本机向量组件不可用")
        return run_stage(job_id, stage, seconds, request_path)

    def fail_publish(*args):
        raise RuntimeError("unexpected internal failure")

    monkeypatch.setattr(worker, "_run_stage", fail_selected_stage)
    if failed_phase == "publishing":
        monkeypatch.setattr(repository, "publish", fail_publish)

    assert worker.run_once()
    row = repository.get_document(document["id"])
    assert row["status"] == "failed" and row["active_parse_version"] is None
    assert label in row["error"]
    with pytest.raises(KnowledgeError, match="尚未准备"):
        repository.content(document["id"])
    [job] = repository.ingestion_jobs(document["id"])["items"]
    assert job["stage"] == failed_phase and job["block_count"] == 2
    assert job["diagnostic_code"] == "failed"
    assert label in job["error"] and job["warnings"] == ["图片引用已忽略，未下载或识别"]
    assert "parsing" in job["stage_ms"] and failed_phase in job["stage_ms"]
    assert "Each sample" not in repr(job) and "unexpected internal failure" not in repr(job)
