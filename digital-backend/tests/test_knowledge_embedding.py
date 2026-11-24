from uuid import uuid4

import numpy as np
import pytest

from app.knowledge.contracts import SourceBlock
from app.knowledge.embedding import LocalEmbedding, make_chunks


def test_sections_group_short_blocks_without_crossing_heading_and_retain_sources():
    document, version = uuid4(), uuid4()

    def block(text, ordinal, kind="paragraph", level=None):
        return SourceBlock(
            id=uuid4(),
            document_id=document,
            parse_version=version,
            ordinal=ordinal,
            text=text,
            kind=kind,
            heading_level=level,
            locator={"kind": "markdown", "block": ordinal + 1},
        )

    blocks = [
        block("第一章", 0, "heading", 1),
        block("第一段", 1),
        block("第二段", 2),
        block("第二节", 3, "heading", 2),
        block("内容", 4),
    ]
    chunks = make_chunks(blocks)
    assert [c.text for c in chunks] == ["第一章\n第一段\n第二段", "第二节\n内容"]
    for chunk in chunks:
        for source in chunk.sources:
            original = next(b for b in blocks if b.id == source.block_id)
            assert (
                chunk.text[source.chunk_start : source.chunk_end]
                == original.text[source.start : source.end]
            )
    assert set(s.block_id for s in chunks[0].sources).isdisjoint(
        s.block_id for s in chunks[1].sources
    )


def test_no_heading_keeps_paragraphs_and_long_paragraph_overlaps():
    document, version = uuid4(), uuid4()

    def block(text, ordinal):
        return SourceBlock(
            id=uuid4(),
            document_id=document,
            parse_version=version,
            ordinal=ordinal,
            text=text,
            locator={"kind": "markdown", "block": ordinal + 1},
        )

    first, second = block("一" * 500, 0), block("另一段", 1)
    chunks = make_chunks([first, second])
    assert [(c.start, c.end) for c in chunks[:2]] == [(0, 350), (310, 500)]
    assert chunks[-1].text == second.text


def test_image_only_placeholders_not_indexed_but_text_and_boundaries_preserved():
    document, version = uuid4(), uuid4()

    def block(text, ordinal, kind="paragraph", level=None):
        return SourceBlock(
            id=uuid4(),
            document_id=document,
            parse_version=version,
            ordinal=ordinal,
            text=text,
            kind=kind,
            heading_level=level,
            locator={"kind": "markdown", "block": ordinal + 1},
        )

    blocks = [
        block("第一章", 0, "heading", 1),
        block("  [图片：图示]  \n[图片：另一张图]  ", 1),
        block("说明文字。[图片：示意图]", 2),
        block("第二章", 3, "heading", 1),
        block("第二章正文", 4),
    ]
    chunks = make_chunks(blocks)
    assert [chunk.text for chunk in chunks] == [
        "第一章\n说明文字。[图片：示意图]",
        "第二章\n第二章正文",
    ]
    assert blocks[1].id not in {source.block_id for c in chunks for source in c.sources}
    assert {source.block_id for source in chunks[0].sources} == {blocks[0].id, blocks[2].id}
    assert {source.block_id for source in chunks[1].sources} == {blocks[3].id, blocks[4].id}

    # Even an ignored placeholder heading must prevent adjacent sections merging.
    boundary = [
        block("上节", 0, "heading", 1),
        block("上节正文", 1),
        block("[图片：标题占位]", 2, "heading", 2),
        block("下节正文", 3),
    ]
    boundary_chunks = make_chunks(boundary)
    assert [chunk.text for chunk in boundary_chunks] == ["上节\n上节正文", "下节正文"]


def test_pdf_heading_sections_use_the_same_reliability_rule_as_scope():
    from app.knowledge.repository import KnowledgeRepository

    document, version = uuid4(), uuid4()

    def block(text, ordinal, page, kind="paragraph", level=None):
        return SourceBlock(
            id=uuid4(),
            document_id=document,
            parse_version=version,
            ordinal=ordinal,
            text=text,
            kind=kind,
            heading_level=level,
            locator={"kind": "pdf", "page": page, "block": ordinal + 1},
        )

    blocks = [
        block("第一章", 0, 1, "heading", 1),
        block("第一章 原文", 1, 1),
        block("第二章", 2, 2, "heading", 1),
        block("第二章 原文", 3, 2),
    ]
    chapters = KnowledgeRepository._chapters([b.model_dump() for b in blocks], "pdf")
    assert all(chapter["available"] for chapter in chapters)
    chunks = make_chunks(blocks)
    assert [c.text for c in chunks] == ["第一章\n第一章 原文", "第二章\n第二章 原文"]
    assert all(len(c.sources) == 2 for c in chunks)

    # A page with multiple outline entries has ambiguous boundaries: no grouping.
    ambiguous = [blocks[0], block("不明小节", 1, 1, "heading", 2), blocks[1]]
    chunks = make_chunks(ambiguous)
    assert all(len(c.sources) == 1 for c in chunks)


@pytest.mark.parametrize("reliable", [True, False])
def test_parsed_pdf_outline_is_grouped_only_when_page_start_is_reliable(tmp_path, reliable):
    from pypdf import PdfWriter
    from pypdf.generic import DecodedStreamObject, DictionaryObject, NameObject

    from app.knowledge.parsing import parse_document

    path = tmp_path / "outline.pdf"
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
    content = b"Chapter One body" if reliable else b"Unrelated beginning"
    stream = DecodedStreamObject()
    stream.set_data(b"BT /F1 12 Tf 50 700 Td (" + content + b") Tj ET")
    page[NameObject("/Contents")] = writer._add_object(stream)
    writer.add_outline_item(title="Chapter One", page_number=0)
    writer.write(path)
    parsed = parse_document(path, "pdf", uuid4(), uuid4())
    chunks = make_chunks(parsed.blocks)
    assert any(len(c.sources) > 1 for c in chunks) == reliable


def test_local_chinese_model_retrieves_synonyms_short_terms_and_preserves_chunk_sources():
    model = LocalEmbedding()
    texts = [
        "植物通过光合作用，将光能转化为化学能并制造有机物。",
        "细胞膜具有选择透过性，控制物质进出细胞。",
        "牛顿第二定律：物体的加速度与所受合外力成正比，与质量成反比。",
        "唐代诗人李白善用夸张和想象表达情感。",
    ]
    vectors = model.embed(texts)
    queries = model.embed(
        ["植物怎样利用太阳能制造养分？", "细胞膜", "质量不变，施加更大的力，运动会怎样变化？"],
        query=True,
    )
    assert vectors.shape == (4, 512)
    assert np.isfinite(vectors).all()
    assert np.allclose(np.linalg.norm(vectors, axis=1), 1, atol=1e-5)
    assert (queries @ vectors.T).argmax(axis=1).tolist() == [0, 1, 2]
    block = SourceBlock(
        id=uuid4(),
        document_id=uuid4(),
        parse_version=uuid4(),
        ordinal=0,
        text=texts[0] * 30,
        locator={"kind": "pdf", "page": 3, "block": 1},
    )
    chunks = make_chunks([block])
    assert len(chunks) > 1
    assert "".join(c.text if i == 0 else c.text[40:] for i, c in enumerate(chunks)) == block.text
    assert all(c.block_id == block.id and c.text == block.text[c.start : c.end] for c in chunks)
    model.embed([c.text for c in chunks])


def test_missing_model_never_returns_placeholder_vectors(tmp_path):
    with pytest.raises(ValueError, match="模型"):
        LocalEmbedding(tmp_path).embed(["有效正文"])
