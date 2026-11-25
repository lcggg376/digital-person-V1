import time
from uuid import uuid4

import numpy as np
import pytest
from docx import Document
from pypdf import PdfWriter
from pypdf.generic import DecodedStreamObject, DictionaryObject, NameObject

from app.knowledge.embedding import LocalEmbedding, make_chunks
from app.knowledge.parsing import parse_document
from app.knowledge.repository import KnowledgeError, KnowledgeRepository, project_connection
from app.knowledge.sources import source_statuses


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


def test_scoped_search_filters_before_ranking_and_retains_paragraph_positions(repository, tmp_path):
    path = tmp_path / "chapters.md"
    path.write_text(
        "# 第一章\n\n植物利用光能制造有机物。\n\n## 子章\n\n细胞膜控制物质。"
        "\n\n# 第二章\n\n植物利用光能进行光合作用。",
        encoding="utf-8",
    )
    document = repository.import_document(
        uuid4(), path.name, "markdown", path.stat().st_size, "e" * 64
    )
    owner = uuid4()
    job = repository.claim(owner)
    parsed = parse_document(path, "markdown", document["id"], uuid4())
    chunks = make_chunks(parsed.blocks)
    model = LocalEmbedding()
    repository.publish(job["id"], owner, parsed, chunks, model.embed([c.text for c in chunks]))
    chapters = repository.chapters(document["id"])
    parent, child, second = chapters["items"]
    scope = {
        "documents": [
            {
                "document_id": document["id"],
                "parse_version": chapters["parse_version"],
                "chapter_id": parent["id"],
            }
        ]
    }
    assert repository.validate_scope(scope)["valid"]
    vector = model.embed(["植物利用光能进行光合作用。"], query=True)[0]
    results = repository.search_scope(vector, scope)
    paragraphs = [row for row in results if row["kind"] == "paragraph"]
    assert {row["text"] for row in paragraphs} == {"植物利用光能制造有机物。", "细胞膜控制物质。"}
    assert sorted(row["locator"]["paragraph"] for row in paragraphs) == [1, 2]
    scope["documents"][0]["chapter_id"] = child["id"]
    assert {row["text"] for row in repository.search_scope(vector, scope)} == {
        "子章",
        "细胞膜控制物质。",
    }
    scope["documents"][0]["chapter_id"] = second["id"]
    last = repository.search_scope(vector, scope)
    assert next(row for row in last if row["kind"] == "paragraph")["locator"]["paragraph"] == 3
    repository.delete(document["id"])
    with pytest.raises(KnowledgeError):
        repository.validate_scope(scope)


def test_pdf_chapters_require_unambiguous_page_boundary():
    first, other = uuid4(), uuid4()
    blocks = [
        {
            "id": first,
            "kind": "heading",
            "heading_level": 1,
            "ordinal": 0,
            "locator": {"page": 1},
            "text": "第一章",
        },
        {
            "id": uuid4(),
            "kind": "paragraph",
            "ordinal": 1,
            "locator": {"page": 1},
            "text": "第一章\n正文",
        },
        {
            "id": other,
            "kind": "heading",
            "heading_level": 1,
            "ordinal": 2,
            "locator": {"page": 1},
            "text": "第二章",
        },
    ]
    assert not any(chapter["available"] for chapter in KnowledgeRepository._chapters(blocks, "pdf"))


def test_pdf_separate_visual_paragraphs_without_blank_line_use_block_location(repository, tmp_path):
    path = tmp_path / "visual-paragraphs.pdf"
    writer = PdfWriter()
    page = writer.add_blank_page(width=600, height=800)
    font = DictionaryObject(
        {
            NameObject("/Type"): NameObject("/Font"),
            NameObject("/Subtype"): NameObject("/Type1"),
            NameObject("/BaseFont"): NameObject("/Helvetica"),
        }
    )
    page[NameObject("/Resources")] = DictionaryObject(
        {NameObject("/Font"): DictionaryObject({NameObject("/F1"): font})}
    )
    stream = DecodedStreamObject()
    stream.set_data(
        b"BT /F1 12 Tf 50 700 Td (First paragraph.) Tj ET "
        b"BT /F1 12 Tf 50 500 Td (Second paragraph.) Tj ET"
    )
    page[NameObject("/Contents")] = writer._add_object(stream)
    writer.write(path)
    document = repository.import_document(uuid4(), path.name, "pdf", path.stat().st_size, "a" * 64)
    owner = uuid4()
    job = repository.claim(owner)
    parsed = parse_document(path, "pdf", document["id"], uuid4())
    assert len(parsed.blocks) == 1
    assert "First paragraph.\nSecond paragraph." in parsed.blocks[0].text
    chunks = make_chunks(parsed.blocks)
    model = LocalEmbedding()
    repository.publish(job["id"], owner, parsed, chunks, model.embed([c.text for c in chunks]))
    scope = {
        "documents": [
            {"document_id": document["id"], "parse_version": parsed.blocks[0].parse_version}
        ]
    }
    result = repository.search_scope(model.embed(["Second paragraph"], query=True)[0], scope)
    assert result[0]["locator"]["page"] == 1
    assert result[0]["locator"]["block"] == 1
    assert "paragraph" not in result[0]["locator"]
    assert result[0]["locator"].get("page_paragraph") is None


@pytest.mark.parametrize("format", ["pdf", "docx", "markdown", "html"])
def test_existing_document_locations_survive_scope_and_rename(repository, tmp_path, format):
    extension = {"markdown": "md"}.get(format, format)
    path = tmp_path / f"locations.{extension}"
    if format == "pdf":
        writer = PdfWriter()
        font = DictionaryObject(
            {
                NameObject("/Type"): NameObject("/Font"),
                NameObject("/Subtype"): NameObject("/Type1"),
                NameObject("/BaseFont"): NameObject("/Helvetica"),
            }
        )
        for text in (b"First page 10\\n\\nAnother paragraph", b"Second page 11"):
            page = writer.add_blank_page(width=600, height=800)
            page[NameObject("/Resources")] = DictionaryObject(
                {NameObject("/Font"): DictionaryObject({NameObject("/F1"): font})}
            )
            stream = DecodedStreamObject()
            stream.set_data(b"BT /F1 12 Tf 50 700 Td (" + text + b") Tj ET")
            page[NameObject("/Contents")] = writer._add_object(stream)
        writer.add_outline_item(title="Chapter one", page_number=0)
        writer.add_outline_item(title="Chapter two", page_number=1)
        writer.add_blank_page(width=600, height=800)
        writer.write(path)
    elif format == "docx":
        doc = Document()
        doc.add_heading("First", level=1)
        doc.add_paragraph("First paragraph")
        doc.add_table(rows=1, cols=1).cell(0, 0).text = "Table content"
        doc.add_heading("Second", level=1)
        doc.add_paragraph("Second paragraph")
        doc.save(path)
    else:
        text = (
            "# First\n\n" + "First paragraph " * 30 + "\n\n| H |\n|---|\n| Table content |\n\n"
            "# Second\n\nSecond paragraph"
            if format == "markdown"
            else "<h1>First</h1><p>First paragraph</p><table><tr><td>Table content</td>"
            "</tr></table><h1>Second</h1><p>Second paragraph</p>"
        )
        path.write_text(text, encoding="utf-8")
    document = repository.import_document(uuid4(), path.name, format, path.stat().st_size, "f" * 64)
    owner = uuid4()
    job = repository.claim(owner)
    parsed = parse_document(path, format, document["id"], uuid4())
    chunks = make_chunks(parsed.blocks)
    model = LocalEmbedding()
    repository.publish(job["id"], owner, parsed, chunks, model.embed([c.text for c in chunks]))
    scope = {
        "documents": [
            {"document_id": document["id"], "parse_version": parsed.blocks[0].parse_version}
        ]
    }
    query = model.embed(["paragraph page table"], query=True)[0]
    initial = repository.search_scope(query, scope, limit=20)
    paragraph_rows = [r for r in initial if r["kind"] == "paragraph"]
    if format == "pdf":
        assert sorted(r["locator"]["page"] for r in paragraph_rows) == [1, 1, 2]
        assert all("paragraph" not in r["locator"] for r in paragraph_rows)
        assert sorted(
            r["locator"].get("page_paragraph") or 0
            for r in paragraph_rows
            if r["locator"]["page"] == 1
        ) == [1, 2]
        assert (
            next(r for r in paragraph_rows if r["locator"]["page"] == 2)["locator"].get(
                "page_paragraph"
            )
            is None
        )
        assert all(r["locator"]["block"] > 0 for r in paragraph_rows)
        assert all(r["kind"] != "heading" for r in initial)
        assert parsed.quality == "partial"
        second = next(r for r in paragraph_rows if r["locator"].get("page_paragraph") == 2)
        source = {
            **scope["documents"][0],
            "block_id": second["block_id"],
            "locator": second["locator"],
        }
        wrong_paragraph = {**source, "locator": {**source["locator"], "page_paragraph": 1}}
        with repository.transaction() as connection:
            assert [
                result["status"]
                for result in source_statuses(connection, [source, wrong_paragraph])
            ] == [
                "available",
                "invalid_location",
            ]
    else:
        assert len({r["block_id"] for r in paragraph_rows}) == 2
        assert all("page" not in r["locator"] for r in initial)
        assert any(r["kind"] == "table" and r["locator"].get("paragraph") is None for r in initial)
        assert sorted({r["locator"]["paragraph"] for r in paragraph_rows}) == (
            [2, 4] if format == "docx" else [1, 2]
        )
        if format == "markdown":
            first_block = next(
                r["block_id"] for r in paragraph_rows if r["locator"]["paragraph"] == 1
            )
            assert sum(r["block_id"] == first_block for r in paragraph_rows) > 1
        second_chapter = repository.chapters(document["id"])["items"][-1]
        chapter_scope = {
            "documents": [{**scope["documents"][0], "chapter_id": second_chapter["id"]}]
        }
        chapter_results = repository.search_scope(query, chapter_scope, limit=20)
        second_paragraph = next(
            r for r in paragraph_rows if r["locator"]["paragraph"] == (4 if format == "docx" else 2)
        )
        assert (
            next(r for r in chapter_results if r["kind"] == "paragraph")["locator"]
            == second_paragraph["locator"]
        )
    snapshot = {r["block_id"]: r["locator"] for r in initial}
    repository.update_metadata(document["id"], {"display_name": "renamed"})
    reopened = KnowledgeRepository(project_connection(), schema=repository.schema)
    after = reopened.search_scope(query, scope, limit=20)
    assert {r["block_id"]: r["locator"] for r in after} == snapshot
    assert all(r["display_name"] == "renamed" for r in after)
    for block_id in snapshot:
        assert (
            reopened.content(document["id"], block_id=block_id, limit=1)["items"][0]["id"]
            == block_id
        )
