import os
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path
from uuid import uuid4

import pytest
from test_knowledge_repository import repository as repository

from app.knowledge.api import KnowledgeService
from app.knowledge.embedding import LocalEmbedding, make_chunks
from app.knowledge.files import KnowledgeFiles
from app.knowledge.parsing import parse_document
from app.knowledge.repository import KnowledgeError, KnowledgeRepository


def test_failed_commit_orphan_recovery_preserves_live_originals_and_staging(repository, tmp_path):
    files = KnowledgeFiles(tmp_path)
    live = repository.import_document(uuid4(), "live.md", "markdown", 4, "a" * 64)
    original = files.original(live["id"], "markdown")
    original.parent.mkdir()
    original.write_text("live")
    job = repository.claim(uuid4())
    active_stage = files.stage(live["id"], job["id"])
    active_stage.mkdir(parents=True)
    (active_stage / "content").write_text("live")
    orphan = files.original(uuid4(), "markdown")
    orphan.parent.mkdir()
    orphan.write_text("rolled back")
    stale = files.stage(live["id"], uuid4())
    stale.mkdir()
    (stale / "content").write_text("stale")
    recent, abandoned = files.upload_path(), files.upload_path()
    recent.write_text("receiving")
    abandoned.write_text("interrupted")
    os.utime(abandoned, (1, 1))
    repository.recover_files(files)
    assert original.read_text() == "live"
    assert active_stage.exists() and recent.exists()
    assert not orphan.exists() and not stale.exists() and not abandoned.exists()


@pytest.mark.parametrize("disappearing", ["upload", "staging"])
def test_recovery_continues_when_a_concurrent_operation_removes_a_path(
    tmp_path, monkeypatch, disappearing
):
    files = KnowledgeFiles(tmp_path)
    abandoned = files.upload_path()
    abandoned.write_text("interrupted")
    os.utime(abandoned, (1, 1))
    incoming = files.upload_path()
    incoming.write_text("receiving")
    stage = files.stage_root(uuid4())
    stage.mkdir()
    uploads = incoming.parent
    original_iterdir = Path.iterdir

    def iterdir(directory):
        if disappearing == "upload" and directory == uploads:
            entries = list(original_iterdir(directory))
            incoming.unlink()
            return iter(entries)
        if disappearing == "staging" and directory == stage:
            stage.rmdir()
        return original_iterdir(directory)

    with monkeypatch.context() as patch:
        patch.setattr(Path, "iterdir", iterdir)
        files.recover(document_ids=set(), live_jobs=set())

    assert not abandoned.exists()
    assert incoming.exists() == (disappearing != "upload")
    assert stage.exists() == (disappearing != "staging")


def test_upload_stream_disconnect_removes_partial_file_and_has_no_record(repository, tmp_path):
    class BrokenStream:
        calls = 0

        def read(self, _):
            self.calls += 1
            if self.calls == 1:
                return b"partial"
            raise ConnectionResetError("disconnected")

    files = KnowledgeFiles(tmp_path)
    with pytest.raises(KnowledgeError, match="保存"):
        KnowledgeService(repository, files).accept(BrokenStream(), "test.md", "", uuid4())
    assert repository.list_documents()["total"] == 0
    assert list(files.path("uploads").iterdir()) == []


def test_publication_commit_failure_rolls_back_all_content_and_rejects_incomplete_chunks(
    repository, tmp_path, monkeypatch
):
    doc = repository.import_document(uuid4(), "test.md", "markdown", 20, "b" * 64)
    path = tmp_path / "test.md"
    path.write_text(
        "# 课程\n\n细胞膜控制物质进出。\n\n## 第二节\n\n细胞核保存遗传信息。", encoding="utf-8"
    )
    owner = uuid4()
    job = repository.claim(owner)
    result = parse_document(path, "markdown", doc["id"], uuid4())
    chunks = make_chunks(result.blocks)
    assert len(chunks) >= 2
    vectors = LocalEmbedding().embed([c.text for c in chunks])
    with pytest.raises(KnowledgeError, match="不完整"):
        repository.publish(job["id"], owner, result, chunks[:1], vectors[:1])
    transaction = repository.transaction

    @contextmanager
    def failed_commit():
        with transaction() as connection:
            yield connection
            # The duplicate is accepted now and rejected by PostgreSQL at COMMIT.
            connection.execute("""CREATE TEMP TABLE commit_fault
                (value INTEGER UNIQUE DEFERRABLE INITIALLY DEFERRED) ON COMMIT DROP""")
            connection.execute("INSERT INTO commit_fault VALUES (1),(1)")

    with monkeypatch.context() as patch:
        patch.setattr(repository, "transaction", failed_commit)
        with pytest.raises(KnowledgeError, match="数据库操作"):
            repository.publish(job["id"], owner, result, chunks, vectors)
    assert repository.get_document(doc["id"])["status"] == "running"
    with transaction() as connection:
        assert connection.execute("SELECT count(*) AS n FROM document_blocks").fetchone()["n"] == 0
        assert connection.execute("SELECT count(*) AS n FROM document_chunks").fetchone()["n"] == 0

    def publish():
        try:
            repository.publish(job["id"], owner, result, chunks, vectors)
        except KnowledgeError:
            pass  # Delete acquired the row first.

    with ThreadPoolExecutor(2) as pool:
        futures = [pool.submit(publish), pool.submit(repository.delete, doc["id"])]
        for future in futures:
            future.result()
    assert repository.list_documents()["total"] == 0
    with pytest.raises(KnowledgeError):
        repository.content(doc["id"])
    with transaction() as connection:
        assert connection.execute("SELECT count(*) AS n FROM document_chunks").fetchone()["n"] == 0


def test_api_recreation_keeps_live_job_and_future_schema_is_read_only(repository):
    doc = repository.import_document(uuid4(), "test.md", "markdown", 4, "c" * 64)
    owner = uuid4()
    job = repository.claim(owner)
    restarted = KnowledgeRepository(repository.connection, schema=repository.schema)
    restarted.migrate()
    restarted.recover_expired()
    assert restarted.get_document(doc["id"])["status"] == "running"
    restarted.heartbeat(job["id"], owner)
    with repository.transaction() as connection:
        connection.execute("UPDATE knowledge_schema SET version=99")
    with pytest.raises(KnowledgeError, match="版本不兼容"):
        restarted.migrate()
    with repository.transaction() as connection:
        assert (
            connection.execute("SELECT version FROM knowledge_schema").fetchone()["version"] == 99
        )
        assert connection.execute("SELECT count(*) AS n FROM documents").fetchone()["n"] == 1


@pytest.mark.parametrize("running", [False, True])
def test_delete_revokes_queued_running_jobs_and_cleanup_survives_reopen(
    repository, tmp_path, running
):
    files = KnowledgeFiles(tmp_path)
    upload = files.upload_path()
    upload.write_text("safe content")
    doc = repository.import_document(
        uuid4(),
        "test.md",
        "markdown",
        12,
        "e" * 64,
        commit_file=lambda identity: files.commit(upload, identity, "markdown"),
    )
    owner = uuid4()
    job = repository.claim(owner) if running else None
    if job:
        repository.prepare_stage(
            job["id"], owner, lambda: files.stage(doc["id"], job["id"]).mkdir(parents=True)
        )
    repository.delete(doc["id"])
    repository.delete(doc["id"])
    assert repository.claim(uuid4()) is None
    if job:
        with pytest.raises(KnowledgeError):
            repository.prepare_stage(job["id"], owner, lambda: pytest.fail("Late creation"))
        assert repository.cleanup(doc["id"], lambda: files.remove_document(doc["id"]))[
            "cleanup_pending"
        ]
        repository.acknowledge(job["id"], owner)

    def occupied():
        raise PermissionError("injected file lock")

    assert repository.cleanup(doc["id"], occupied)["cleanup_pending"]
    reopened = KnowledgeRepository(repository.connection, schema=repository.schema)
    assert reopened.deletions()["items"][0]["id"] == doc["id"]
    assert not reopened.cleanup(doc["id"], lambda: files.remove_document(doc["id"]))[
        "cleanup_pending"
    ]
    assert not files.original(doc["id"], "markdown").exists()
    assert not files.stage_root(doc["id"]).exists()
