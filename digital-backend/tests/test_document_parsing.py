from dataclasses import replace
from uuid import UUID
from zipfile import ZIP_DEFLATED, ZipFile

import pytest
from docx import Document
from docx.oxml import OxmlElement
from pypdf import PdfWriter
from pypdf.generic import DecodedStreamObject, DictionaryObject, NameObject

from app.knowledge.limits import LIMITS
from app.knowledge.parsing import parse_document

DOCUMENT = UUID("25f848fe-aa37-41a0-b6d2-71c23a38259b")
VERSION = UUID("ea8a634f-02a7-48cd-b030-e728cafb8695")


def test_markdown_preserves_sections_code_tables_and_stable_sources(tmp_path):
    source = tmp_path / "lesson.md"
    source.write_text(
        "# 光合作用\n\n植物利用光能合成有机物。\n\n## 实验\n\n- 光照\n- 水分\n\n"
        "```python\nprint(2 + 2)\n```\n\n| 项目 | 结果 |\n| --- | --- |\n| 叶片 | 变蓝 |\n\n"
        "![示意图](https://example.invalid/picture.png)\n",
        encoding="utf-8",
    )
    result = parse_document(source, "markdown", DOCUMENT, VERSION)
    assert [b.text for b in result.blocks][:3] == ["光合作用", "植物利用光能合成有机物。", "实验"]
    assert any(b.kind == "code" and b.text == "print(2 + 2)" for b in result.blocks)
    assert [b.text for b in result.blocks if b.kind == "list"] == ["光照", "水分"]
    assert any(b.kind == "table" and "叶片" in b.text and "变蓝" in b.text for b in result.blocks)
    assert result.blocks[1].locator.heading_path == ("光合作用",)
    assert result.blocks[1].locator.line == 3
    assert result.quality == "partial"
    assert any("图片" in w for w in result.warnings)
    assert [b.id for b in result.blocks] == [
        b.id for b in parse_document(source, "markdown", DOCUMENT, VERSION).blocks
    ]


def test_markdown_skipped_heading_levels_keep_siblings_separate(tmp_path):
    source = tmp_path / "sections.md"
    source.write_text(
        "# 课程\n\n### 第一节\n\n第一节正文\n\n### 第二节\n\n第二节正文\n\n## 附录\n\n附录正文",
        encoding="utf-8",
    )

    result = parse_document(source, "markdown", DOCUMENT, VERSION)

    assert [(b.text, b.locator.heading_path) for b in result.blocks if b.kind == "paragraph"] == [
        ("第一节正文", ("课程", "第一节")),
        ("第二节正文", ("课程", "第二节")),
        ("附录正文", ("课程", "附录")),
    ]
    assert result.quality == "reliable"


def test_markdown_ignores_images_in_text_references_and_tables(tmp_path):
    source = tmp_path / "images.md"
    source.write_text(
        "# 学习笔记\n\n"
        "前文 ![普通说明](https://example.invalid/a.png) 后文\n\n"
        "第二段 ![引用说明][img] 结尾\n\n"
        "数据 ![数据说明](data:image/png;base64,QUFB) 完毕\n\n"
        "| 名称 | 内容 |\n|---|---|\n"
        "| 样例 | 文字 ![表格说明](https://example.invalid/b.png) `公式` |\n\n"
        '内嵌 <img src="https://example.invalid/c.png" alt="HTML说明"> 结束\n\n'
        "![只有图片](https://example.invalid/only.png)\n\n"
        "[img]: https://example.invalid/reference.png\n",
        encoding="utf-8",
    )
    result = parse_document(source, "markdown", DOCUMENT, VERSION)
    text = "\n".join(block.text for block in result.blocks)
    for excluded in (
        "普通说明",
        "引用说明",
        "数据说明",
        "表格说明",
        "HTML说明",
        "只有图片",
        "example.invalid",
        "data:image",
        "QUFB",
    ):
        assert excluded not in text
    assert "前文  后文" in text
    assert "第二段  结尾" in text
    assert "数据  完毕" in text
    assert "样例 | 文字  公式" in text
    assert "内嵌  结束" in text
    assert len(result.blocks) == 6
    assert result.blocks[1].locator.line == 3
    assert result.blocks[-1].locator.heading_path == ("学习笔记",)
    assert any("图片" in warning for warning in result.warnings)


def test_html_image_alt_and_source_do_not_become_document_text(tmp_path):
    path = tmp_path / "images.html"
    path.write_text(
        '<p>前文<img src="data:image/png;base64,QUFB" alt="图片说明">后文</p>',
        encoding="utf-8",
    )
    result = parse_document(path, "html", DOCUMENT, VERSION)
    assert [block.text for block in result.blocks] == ["前文后文"]
    assert any("图片" in warning for warning in result.warnings)


def test_html_extracts_safe_ordered_content_without_loading_remote_resources(tmp_path):
    path = tmp_path / "lesson.html"
    path.write_text(
        "<html><head><title>网页</title><style>secret-style</style></head><body><h1>细胞</h1>"
        '<p onclick="evil()">细胞膜控制物质进出。</p><script>secret-script</script>'
        '<iframe src="https://example.invalid"></iframe><table><tr><th>结构</th><th>作用</th></tr>'
        "<tr><td>线粒体</td><td>呼吸</td></tr></table>"
        '<img src="https://example.invalid/a.png"><p>结束</body></html>',
        encoding="utf-8",
    )
    result = parse_document(path, "html", DOCUMENT, VERSION)
    assert [b.text for b in result.blocks] == [
        "细胞",
        "细胞膜控制物质进出。",
        "结构 | 作用\n线粒体 | 呼吸",
        "结束",
    ]
    assert result.blocks[2].kind == "table"
    assert result.blocks[2].locator.heading_path == ("细胞",)
    assert result.quality == "partial"
    assert any("活动内容" in warning for warning in result.warnings)


def test_html_paragraphs_and_nested_content_remain_list_items(tmp_path):
    path = tmp_path / "outline.html"
    path.write_text(
        "<p>引言</p><ul><li><p>实验器材</p><ol><li><p>放大镜</p></li></ol>"
        "<p>附加说明</p>注意安全</li><li>实验步骤</li></ul><p>正文</p>",
        encoding="utf-8",
    )

    result = parse_document(path, "html", DOCUMENT, VERSION)

    assert [(b.kind, b.text) for b in result.blocks] == [
        ("paragraph", "引言"),
        ("list", "实验器材"),
        ("list", "放大镜"),
        ("list", "附加说明"),
        ("list", "注意安全"),
        ("list", "实验步骤"),
        ("paragraph", "正文"),
    ]
    assert result.quality == "reliable"


@pytest.mark.parametrize("content", ["   ", "\ufffd" * 100, "\x00fake"])
def test_unreliable_text_fails_instead_of_becoming_ready(tmp_path, content):
    path = tmp_path / "empty.md"
    path.write_text(content, encoding="utf-8")
    with pytest.raises(ValueError):
        parse_document(path, "markdown", DOCUMENT, VERSION)


def write_pdf(path, *, blank=False, encrypted=False, mixed=False):
    writer = PdfWriter()
    page = writer.add_blank_page(width=600, height=800)
    if not blank:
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
        stream.set_data(b"BT /F1 12 Tf 50 700 Td (Plants use light to make organic matter.) Tj ET")
        page[NameObject("/Contents")] = writer._add_object(stream)
        writer.add_outline_item(title="Photosynthesis", page_number=0)
    if mixed:
        writer.add_blank_page(width=600, height=800)
    if encrypted:
        writer.encrypt("sample-password")
    writer.write(path)


def test_pdf_preserves_physical_page_and_reports_missing_page(tmp_path):
    path = tmp_path / "lesson.pdf"
    write_pdf(path, mixed=True)
    result = parse_document(path, "pdf", DOCUMENT, VERSION)
    assert any(
        b.text == "Plants use light to make organic matter." and b.locator.page == 1
        for b in result.blocks
    )
    assert any(b.kind == "heading" and b.text == "Photosynthesis" for b in result.blocks)
    assert result.quality == "partial"
    assert any("2" in warning and "无可提取正文" in warning for warning in result.warnings)


@pytest.mark.parametrize("options", [{"blank": True}, {"encrypted": True}])
def test_pdf_without_reliable_text_cannot_be_ready(tmp_path, options):
    path = tmp_path / "restricted.pdf"
    write_pdf(path, **options)
    with pytest.raises(ValueError, match="正文|加密"):
        parse_document(path, "pdf", DOCUMENT, VERSION)


def test_docx_keeps_paragraph_table_order_and_discloses_unsupported_math(tmp_path):
    path = tmp_path / "lesson.docx"
    doc = Document()
    doc.add_heading("细胞结构", level=1)
    doc.add_paragraph("细胞膜控制物质进出。")
    table = doc.add_table(rows=1, cols=2)
    table.cell(0, 0).text = "线粒体"
    table.cell(0, 1).text = "进行呼吸作用"
    doc.add_paragraph("表格之后的正文。")
    doc.paragraphs[-1]._p.append(OxmlElement("m:oMath"))
    doc.save(path)
    result = parse_document(path, "docx", DOCUMENT, VERSION)
    assert [b.text for b in result.blocks] == [
        "细胞结构",
        "细胞膜控制物质进出。",
        "线粒体 | 进行呼吸作用",
        "表格之后的正文。",
    ]
    assert result.blocks[2].locator.table == 1
    assert result.blocks[2].locator.row == 1
    assert result.blocks[3].locator.paragraph == 3
    assert result.quality == "partial"
    assert any("公式" in w for w in result.warnings)
    assert "page" not in result.blocks[2].locator.model_dump()


def test_upload_and_parser_budgets_stop_oversized_results(tmp_path):
    path = tmp_path / "lesson.md"
    path.write_text("# 标题\n\n第一段文本\n\n第二段文本", encoding="utf-8")
    with pytest.raises(ValueError, match="文件大小"):
        parse_document(path, "markdown", DOCUMENT, VERSION, limits=replace(LIMITS, file_bytes=5))
    with pytest.raises(ValueError, match="正文块"):
        parse_document(path, "markdown", DOCUMENT, VERSION, limits=replace(LIMITS, blocks=2))
    with pytest.raises(ValueError, match="字符"):
        parse_document(path, "markdown", DOCUMENT, VERSION, limits=replace(LIMITS, characters=5))
    pdf = tmp_path / "pages.pdf"
    write_pdf(pdf, mixed=True)
    with pytest.raises(ValueError, match="页数"):
        parse_document(pdf, "pdf", DOCUMENT, VERSION, limits=replace(LIMITS, pdf_pages=1))


@pytest.mark.parametrize("extra", ["../outside.txt", "C:/outside.txt"])
def test_docx_rejects_path_traversal_without_extracting(tmp_path, extra):
    path = tmp_path / "bad.docx"
    with ZipFile(path, "w") as z:
        z.writestr("[Content_Types].xml", "<Types/>")
        z.writestr("word/document.xml", "<document/>")
        z.writestr(extra, "no")
    with pytest.raises(ValueError, match="路径"):
        parse_document(path, "docx", DOCUMENT, VERSION)
    assert not (tmp_path.parent / "outside.txt").exists()


def test_docx_rejects_compression_bomb_before_parsing(tmp_path):
    path = tmp_path / "bomb.docx"
    with ZipFile(path, "w", ZIP_DEFLATED) as z:
        z.writestr("[Content_Types].xml", "<Types/>")
        z.writestr("word/document.xml", "a" * 200000)
    with pytest.raises(ValueError, match="压缩比"):
        parse_document(path, "docx", DOCUMENT, VERSION)
