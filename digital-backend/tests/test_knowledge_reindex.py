from uuid import uuid4

import numpy as np
import pytest

from app.knowledge.embedding import make_chunks
from app.knowledge.parsing import parse_document
from app.knowledge.reindex import rebuild
from app.knowledge.repository import KnowledgeError, KnowledgeRepository, project_connection


@pytest.fixture
def repository():
    repo = KnowledgeRepository(project_connection(), schema="knowledge_test_" + uuid4().hex)
    repo.migrate()
    yield repo
    repo.drop_test_schema()


def vectors(texts):
    result = np.zeros((len(texts), 512), dtype=np.float32)
    result[:, 0] = 1
    return result


def test_rebuild_is_atomic_and_preserves_original_blocks(repository, tmp_path):
    path = tmp_path / "sample.md"
    path.write_text("# 标题\n\n第一段。\n\n第二段。", encoding="utf-8")
    doc = repository.import_document(uuid4(), path.name, "markdown", path.stat().st_size, "d" * 64)
    owner = uuid4()
    job = repository.claim(owner)
    parsed = parse_document(path, "markdown", doc["id"], uuid4())
    repository.publish(
        job["id"], owner, parsed, make_chunks(parsed.blocks), vectors(make_chunks(parsed.blocks))
    )
    before = repository.content(doc["id"])["items"]

    def fail(_):
        raise RuntimeError("embedding failed")

    with pytest.raises(RuntimeError):
        rebuild(repository, doc["id"], fail)
    assert repository.content(doc["id"])["items"] == before
    assert rebuild(repository, doc["id"], vectors) == 1
    assert repository.content(doc["id"])["items"] == before
    assert rebuild(repository, doc["id"], vectors) == 1
    with repository.transaction() as db:
        assert db.execute("SELECT count(*) AS n FROM document_chunk_sources").fetchone()["n"] == 3
        assert db.execute("SELECT count(*) AS n FROM document_chunk_terms").fetchone()["n"] > 0


def test_existing_single_block_index_is_backfilled_without_replacing_chunks(repository, tmp_path):
    path = tmp_path / "plain.md"
    path.write_text("原有段落 SUMIF。", encoding="utf-8")
    doc = repository.import_document(uuid4(), path.name, "markdown", path.stat().st_size, "c" * 64)
    owner = uuid4()
    job = repository.claim(owner)
    parsed = parse_document(path, "markdown", doc["id"], uuid4())
    chunks = make_chunks(parsed.blocks)
    repository.publish(job["id"], owner, parsed, chunks, vectors(chunks))
    with repository.transaction() as db:
        db.execute("DELETE FROM document_chunk_sources")
        db.execute("DELETE FROM document_chunk_terms")
        db.execute("UPDATE document_chunks SET token_count=NULL")
    repository.migrate()
    repository.migrate()
    with repository.transaction() as db:
        chunk = db.execute("SELECT id,token_count FROM document_chunks").fetchone()
        assert chunk["id"] == chunks[0].id
        assert chunk["token_count"] > 0
        assert db.execute("SELECT count(*) AS n FROM document_chunk_sources").fetchone()["n"] == 1
        assert db.execute("SELECT count(*) AS n FROM document_chunk_terms").fetchone()["n"] > 0


def test_rebuild_keeps_legacy_image_placeholder_in_source_but_not_index(repository, tmp_path):
    path = tmp_path / "image-placeholder.md"
    path.write_text("# 标题\n\n[图片：流程图]\n\n这是文字。", encoding="utf-8")
    doc = repository.import_document(uuid4(), path.name, "markdown", path.stat().st_size, "b" * 64)
    owner = uuid4()
    job = repository.claim(owner)
    parsed = parse_document(path, "markdown", doc["id"], uuid4())
    chunks = make_chunks(parsed.blocks)
    repository.publish(job["id"], owner, parsed, chunks, vectors(chunks))
    before = repository.content(doc["id"])["items"]
    image = next(block for block in before if block["text"] == "[图片：流程图]")
    assert rebuild(repository, doc["id"], vectors) == 1
    assert repository.content(doc["id"])["items"] == before
    with repository.transaction() as db:
        assert (
            db.execute(
                "SELECT count(*) AS n FROM document_chunk_sources WHERE block_id=%s", [image["id"]]
            ).fetchone()["n"]
            == 0
        )
        assert "图片" not in db.execute("SELECT text FROM document_chunks").fetchone()["text"]


def test_rebuild_cannot_revive_document_deleted_during_embedding(repository, tmp_path):
    path = tmp_path / "sample.md"
    path.write_text("# 标题\n\n第一段。", encoding="utf-8")
    doc = repository.import_document(uuid4(), path.name, "markdown", path.stat().st_size, "a" * 64)
    owner = uuid4()
    job = repository.claim(owner)
    parsed = parse_document(path, "markdown", doc["id"], uuid4())
    chunks = make_chunks(parsed.blocks)
    repository.publish(job["id"], owner, parsed, chunks, vectors(chunks))

    def deleting(texts):
        repository.delete(doc["id"])
        return vectors(texts)

    with pytest.raises(KnowledgeError):
        rebuild(repository, doc["id"], deleting)
    with repository.transaction() as db:
        assert (
            db.execute(
                "SELECT count(*) AS n FROM document_chunks WHERE document_id=%s", [doc["id"]]
            ).fetchone()["n"]
            == 0
        )
