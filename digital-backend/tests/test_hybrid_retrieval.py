from contextlib import contextmanager
from uuid import uuid4

import numpy as np
import pytest

from app.knowledge.embedding import make_chunks
from app.knowledge.lexical import query_terms, tokenize
from app.knowledge.parsing import parse_document
from app.knowledge.repository import KnowledgeError, KnowledgeRepository, project_connection
from app.knowledge.retrieval import revalidate_evidence


@pytest.fixture
def repository():
    repo = KnowledgeRepository(project_connection(), schema="knowledge_test_" + uuid4().hex)
    repo.migrate()
    yield repo
    repo.drop_test_schema()


def test_tokenize_preserves_english_and_cjk_terms():
    assert {"sumif", "餐饮", "支出"} <= set(tokenize("ＳＵＭＩＦ 餐饮支出"))
    assert query_terms("什么是 RAG？") == ["rag"]
    assert query_terms("什么是") == tokenize("什么是")
    long_identifier = "a" * 7000
    assert all(len(token) <= 128 for token in tokenize(long_identifier))
    assert tokenize(long_identifier) == query_terms(long_identifier)


def test_long_ascii_token_is_indexed_and_searchable(repository, tmp_path):
    long_identifier = "z" * 2000 + "abc"
    path = tmp_path / "identifier.md"
    path.write_text(long_identifier, encoding="utf-8")
    doc = repository.import_document(uuid4(), path.name, "markdown", path.stat().st_size, "f" * 64)
    owner = uuid4()
    job = repository.claim(owner)
    parsed = parse_document(path, "markdown", doc["id"], uuid4())
    chunks = make_chunks(parsed.blocks)
    vectors = np.zeros((len(chunks), 512), dtype=np.float32)
    vectors[:, 0] = 1
    repository.publish(job["id"], owner, parsed, chunks, vectors)
    version = repository.chapters(doc["id"])["parse_version"]
    scope = {"documents": [{"document_id": doc["id"], "parse_version": version}]}
    assert repository.search_hybrid(long_identifier, None, scope, mode="keyword")


def test_scope_first_bm25_rrf_and_original_sources(repository, tmp_path):
    path = tmp_path / "scope.md"
    path.write_text(
        "# 第一章\n\nSUMIF 能计算餐饮支出。\n\n另一个段落说明条件。\n\n"
        "# 第二章\n\nSUMIF 是不应从第一章检索到的内容。",
        encoding="utf-8",
    )
    doc = repository.import_document(uuid4(), path.name, "markdown", path.stat().st_size, "e" * 64)
    owner = uuid4()
    job = repository.claim(owner)
    parsed = parse_document(path, "markdown", doc["id"], uuid4())
    chunks = make_chunks(parsed.blocks)
    vectors = np.zeros((len(chunks), 512), dtype=np.float32)
    vectors[:, 0] = 1
    repository.publish(job["id"], owner, parsed, chunks, vectors)
    repository.update_metadata(doc["id"], {"course": "电子表格"})
    chapters = repository.chapters(doc["id"])
    scope = {
        "documents": [
            {
                "document_id": doc["id"],
                "parse_version": chapters["parse_version"],
                "chapter_id": chapters["items"][0]["id"],
            }
        ]
    }
    for mode in ("vector", "keyword", "hybrid"):
        results = repository.search_hybrid("SUMIF 餐饮", vectors[0], scope, mode=mode)
        assert results
        assert all("不应从第一章检索到" not in row["text"] for row in results)
        assert any("SUMIF" in row["text"] for row in results)
        assert all(row["locator"] for row in results)
        assert all(row["course"] == "电子表格" for row in results)
        assert all(row["chapter_path"] == ["第一章"] for row in results)
        assert all(isinstance(row["paragraph_order"], int) for row in results)
    assert repository.search_hybrid("notfoundkeyword2468", None, scope, mode="keyword") == []
    for row in repository.search_hybrid("SUMIF", None, scope, mode="keyword"):
        original = next(block for block in parsed.blocks if block.id == row["block_id"])
        assert original.text[row["start_offset"] : row["end_offset"]] == row["text"]
    repository.delete(doc["id"])
    with pytest.raises(KnowledgeError):
        repository.search_hybrid("SUMIF", None, scope, mode="keyword")


def test_reciprocal_rank_fusion_combines_two_retrievers(repository, tmp_path):
    documents = []
    for index, text in enumerate(("普通内容", "ZXQ42 精确关键词")):
        path = tmp_path / f"{index}.md"
        path.write_text(f"# 标题\n\n{text}", encoding="utf-8")
        doc = repository.import_document(
            uuid4(), path.name, "markdown", path.stat().st_size, str(index) * 64
        )
        owner = uuid4()
        job = repository.claim(owner)
        parsed = parse_document(path, "markdown", doc["id"], uuid4())
        chunks = make_chunks(parsed.blocks)
        vectors = np.zeros((len(chunks), 512), dtype=np.float32)
        vectors[:, 0] = 1 if index == 0 else 0.8
        vectors[:, 1] = 0 if index == 0 else 0.6
        repository.publish(job["id"], owner, parsed, chunks, vectors)
        version = repository.chapters(doc["id"])["parse_version"]
        documents.append({"document_id": doc["id"], "parse_version": version})
    vector = np.zeros(512, dtype=np.float32)
    vector[0] = 1
    scope = {"documents": documents}
    vector_results = repository.search_hybrid("ZXQ42", vector, scope, mode="vector")
    fused_results = repository.search_hybrid("ZXQ42", vector, scope, mode="hybrid")
    assert vector_results[0]["document_id"] == documents[0]["document_id"]
    assert fused_results[0]["document_id"] == documents[1]["document_id"]


def test_damaged_chunk_source_does_not_supply_evidence(repository, tmp_path):
    path = tmp_path / "mapping.md"
    path.write_text("# 标题\n\nORIGINAL 可验证的原文。", encoding="utf-8")
    doc = repository.import_document(uuid4(), path.name, "markdown", path.stat().st_size, "a" * 64)
    owner = uuid4()
    job = repository.claim(owner)
    parsed = parse_document(path, "markdown", doc["id"], uuid4())
    chunks = make_chunks(parsed.blocks)
    vectors = np.zeros((len(chunks), 512), dtype=np.float32)
    vectors[:, 0] = 1
    repository.publish(job["id"], owner, parsed, chunks, vectors)
    version = repository.chapters(doc["id"])["parse_version"]
    scope = {"documents": [{"document_id": doc["id"], "parse_version": version}]}
    assert repository.search_hybrid("ORIGINAL", None, scope, mode="keyword")
    with repository.transaction() as connection:
        connection.execute(
            "UPDATE document_chunks SET text=replace(text, 'ORIGINAL', 'INVENTED') "
            "WHERE document_id=%s",
            [doc["id"]],
        )
    assert repository.search_hybrid("ORIGINAL", None, scope, mode="keyword") == []


def test_identical_text_in_another_document_does_not_validate_a_corrupted_mapping(
    repository, tmp_path
):
    path = tmp_path / "identical.md"
    path.write_text("# 标题\n\nORIGINAL 各资料独立定位。", encoding="utf-8")
    scope = {"documents": []}
    published = []
    for digest in ("a" * 64, "b" * 64):
        doc = repository.import_document(
            uuid4(), path.name, "markdown", path.stat().st_size, digest
        )
        owner, version = uuid4(), uuid4()
        job = repository.claim(owner)
        parsed = parse_document(path, "markdown", doc["id"], version)
        chunks = make_chunks(parsed.blocks)
        vectors = np.zeros((len(chunks), 512), dtype=np.float32)
        vectors[:, 0] = 1
        repository.publish(job["id"], owner, parsed, chunks, vectors)
        scope["documents"].append({"document_id": doc["id"], "parse_version": version})
        published.append(next(block for block in parsed.blocks if block.kind == "paragraph"))
    first, second = published
    with repository.transaction() as connection:
        connection.execute(
            "UPDATE document_chunk_sources SET block_id=%s WHERE block_id=%s", [second.id, first.id]
        )
    evidence = repository.search_hybrid("ORIGINAL", None, scope, mode="keyword")
    assert {row["document_id"] for row in evidence} == {second.document_id}


def test_previous_evidence_requires_current_chapter_and_gets_a_new_id(repository, tmp_path):
    path = tmp_path / "previous.md"
    path.write_text("# 第一章\n\n原文一可查。\n\n# 第二章\n\n原文二不可越界。", encoding="utf-8")
    doc = repository.import_document(uuid4(), path.name, "markdown", path.stat().st_size, "b" * 64)
    owner = uuid4()
    job = repository.claim(owner)
    parsed = parse_document(path, "markdown", doc["id"], uuid4())
    chunks = make_chunks(parsed.blocks)
    vectors = np.zeros((len(chunks), 512), dtype=np.float32)
    vectors[:, 0] = 1
    repository.publish(job["id"], owner, parsed, chunks, vectors)
    chapters = repository.chapters(doc["id"])
    scope = {
        "documents": [
            {
                "document_id": doc["id"],
                "parse_version": chapters["parse_version"],
                "chapter_id": chapters["items"][0]["id"],
            }
        ]
    }
    good, hidden = [
        {"document_id": doc["id"], "parse_version": block.parse_version, "block_id": block.id}
        for block in parsed.blocks
        if block.kind == "paragraph"
    ]
    prior = [good, {**good, "quote": "伪造"}, hidden, {**good, "parse_version": uuid4()}]
    [first] = revalidate_evidence(repository, scope, prior)
    [second] = revalidate_evidence(repository, scope, [first])
    assert first["block_id"] == str(good["block_id"]) and first["text"] == "原文一可查。"
    assert first["evidence_id"] != second["evidence_id"]


def test_sections_are_interleaved_and_relevant_paragraph_comes_first(repository, tmp_path):
    documents = []
    for index in range(2):
        path = tmp_path / f"section-{index}.md"
        text = "\n\n".join(["普通内容"] * 12 + [f"ZXQ42 唯一答案{index}"])
        path.write_text(f"# 标题{index}\n\n{text}", encoding="utf-8")
        doc = repository.import_document(
            uuid4(), path.name, "markdown", path.stat().st_size, str(index) * 64
        )
        owner = uuid4()
        job = repository.claim(owner)
        parsed = parse_document(path, "markdown", doc["id"], uuid4())
        chunks = make_chunks(parsed.blocks)
        assert len(chunks) == 1
        vectors = np.zeros((1, 512), dtype=np.float32)
        vectors[0, 0] = 1
        repository.publish(job["id"], owner, parsed, chunks, vectors)
        version = repository.chapters(doc["id"])["parse_version"]
        documents.append({"document_id": doc["id"], "parse_version": version})
    rows = repository.search_hybrid("ZXQ42", None, {"documents": documents}, mode="keyword")
    assert len(rows) > 20
    assert rows[0]["document_id"] != rows[1]["document_id"]
    assert all("ZXQ42" in row["text"] for row in rows[:2])


@pytest.mark.parametrize("delete_document", [False, True])
def test_search_snapshot_and_concurrent_deletion(repository, tmp_path, delete_document):
    path = tmp_path / "snapshot.md"
    path.write_text("# 标题\n\nTARGET 原始内容", encoding="utf-8")
    doc = repository.import_document(uuid4(), path.name, "markdown", path.stat().st_size, "a" * 64)
    owner = uuid4()
    job = repository.claim(owner)
    parsed = parse_document(path, "markdown", doc["id"], uuid4())
    chunks = make_chunks(parsed.blocks)
    vectors = np.zeros((len(chunks), 512), dtype=np.float32)
    vectors[:, 0] = 1
    repository.publish(job["id"], owner, parsed, chunks, vectors)
    version = repository.chapters(doc["id"])["parse_version"]
    scope = {"documents": [{"document_id": doc["id"], "parse_version": version}]}
    real_transaction = repository.transaction
    swapped = False

    class ConnectionProxy:
        def __init__(self, connection):
            self.connection = connection

        def execute(self, command, *args):
            nonlocal swapped
            result = self.connection.execute(command, *args)
            if not swapped and "WITH scoped AS" in str(command) and "embedding<=>" in str(command):
                swapped = True
                if delete_document:
                    repository.delete(doc["id"])
                else:
                    with real_transaction() as other:
                        other.execute("DELETE FROM document_chunks WHERE id=%s", [chunks[0].id])
            return result

    @contextmanager
    def transaction():
        with real_transaction() as connection:
            yield ConnectionProxy(connection)

    repository.transaction = transaction
    if delete_document:
        with pytest.raises(KnowledgeError):
            repository.search_hybrid("TARGET", vectors[0], scope, mode="hybrid")
        assert swapped
        return
    rows = repository.search_hybrid("TARGET", vectors[0], scope, mode="hybrid")
    assert swapped
    assert any("TARGET" in row["text"] for row in rows)
