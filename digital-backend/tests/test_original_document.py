from uuid import uuid4

import pytest
from docx import Document
from docx.enum.text import WD_ALIGN_PARAGRAPH
from docx.oxml.ns import qn
from docx.shared import Inches, Pt
from fastapi import FastAPI
from fastapi.responses import JSONResponse
from fastapi.testclient import TestClient
from lxml import html
from pypdf import PdfWriter

from app.demo import DemoError
from app.knowledge import api
from app.knowledge.files import KnowledgeFiles
from app.knowledge.repository import KnowledgeError


class OriginalRepository:
    def __init__(self, document):
        self.document = document
        self.deleted = False

    def get_document(self, identity):
        if self.deleted or identity != self.document["id"]:
            raise KnowledgeError("DOCUMENT_NOT_FOUND", "资料不存在或已删除", 404)
        return self.document


@pytest.fixture
def original(tmp_path):
    def make(format):
        document = {
            "id": uuid4(),
            "format": format,
            "original_name": f"原文.{format}",
            "display_name": "原文 <学习>",
            "status": "queued",
            "active_parse_version": None,
        }
        files = KnowledgeFiles(tmp_path / str(document["id"]))
        path = files.original(document["id"], format)
        path.parent.mkdir(parents=True, exist_ok=True)
        repository = OriginalRepository(document)
        application = FastAPI()
        application.include_router(api.router)
        application.dependency_overrides[api.service] = lambda: api.KnowledgeService(
            repository, files
        )

        @application.exception_handler(DemoError)
        async def failure(_, error):
            return JSONResponse({"error": error.payload()}, status_code=error.status)

        client = TestClient(application)
        base = f"/api/v1/knowledge/documents/{document['id']}"
        return client, base, path, repository

    return make


def inner(response):
    assert response.status_code == 200, response.text
    page = html.fromstring(response.text)
    frame = page.xpath('//iframe[@id="document"]')[0]
    return html.fromstring(frame.get("srcdoc"))


def test_reader_responses_support_the_isolated_application(original):
    client, base, path, _ = original("markdown")
    path.write_text("# 原文\n\n可以在应用内阅读。", encoding="utf-8")
    response = client.get(base + "/reader")
    assert response.status_code == 200
    assert response.headers.get("cross-origin-embedder-policy") == "credentialless"
    path.unlink()
    missing = client.get(base + "/reader")
    assert missing.status_code == 404
    assert missing.headers.get("cross-origin-embedder-policy") == "credentialless"


def test_markdown_original_is_complete_before_indexing_and_keeps_structure(original):
    client, base, path, _ = original("markdown")
    path.write_text(
        "# 原始标题\n\n**粗体**与*斜体*\n\n- 第一个项目\n- 第二个项目\n\n"
        "| 名称 | 结果 |\n| --- | --- |\n| 样本 | 合格 |\n\n"
        + "\n\n".join(f"第{i}段全部正文。" for i in range(1600))
        + "\n\n![图片](https://example.invalid/picture.png)\n\n全文结束标记。",
        encoding="utf-8",
    )
    response = client.get(base + "/reader")
    source = inner(response)
    assert source.xpath("//h1")[0].text == "原始标题"
    assert source.xpath("//strong")[0].text == "粗体"
    assert source.xpath("//em")[0].text == "斜体"
    assert len(source.xpath("//li")) == 2
    assert source.xpath("//table//td")[1].text == "合格"
    assert "第1599段全部正文。" in source.text_content()
    assert "全文结束标记。" in source.text_content()
    assert not source.xpath("//img")
    assert "example.invalid" not in html.tostring(source, encoding="unicode")
    assert response.headers["cache-control"] == "no-store"
    assert "script-src 'sha256-" in response.headers["content-security-policy"]
    assert client.get(base + "/original").status_code == 415


def test_html_keeps_safe_styles_and_tables_without_executing_or_loading_resources(original):
    client, base, path, _ = original("html")
    path.write_text(
        """<!doctype html><html><head>
      <link rel="stylesheet" href="https://example.invalid/a.css">
      <style>.title {text-align:center;font-size:24pt;background:url(https://evil.invalid/a)}
      body {line-height:1.8} @import url(https://evil.invalid/b);</style></head>
      <body onload="alert(1)" style="color:#123456">
      <h1 id="pages" class="title" onclick="alert(2)">原文标题</h1>
      <p style="text-indent:2em;margin-bottom:12pt;position:fixed">首段<br>第二行</p>
      <table><tr><th colspan="2">合并标题</th></tr><tr><td>A</td><td>B</td></tr></table>
      <a href="javascript:alert(3)">链接文字保留</a><img src="https://evil.invalid/c">
      <script>不应显示的活动内容</script><iframe src="https://evil.invalid"></iframe>
      <div style="page-break-before:always">最后一页文字</div></body></html>""",
        encoding="utf-8",
    )
    source = inner(client.get(base + "/reader"))
    markup = html.tostring(source, encoding="unicode")
    assert "text-align:center" in markup and "font-size:24pt" in markup
    assert source.xpath("//h1")[0].get("id") == "original-pages"
    assert "text-indent:2em" in markup and "margin-bottom:12pt" in markup
    assert "break-before:column" in markup
    assert source.xpath("//th")[0].get("colspan") == "2"
    assert "链接文字保留" in source.text_content()
    assert "最后一页文字" in source.text_content()
    assert "不应显示的活动内容" not in source.text_content()
    assert not source.xpath("//script | //iframe | //img | //a | //link")
    assert all(
        word not in markup
        for word in ("evil.invalid", "example.invalid", "onload", "onclick", "position:fixed")
    )


def test_docx_preserves_runs_indentation_lists_tables_page_breaks_and_paper(original):
    client, base, path, _ = original("docx")
    document = Document()
    document.sections[0].page_width = Inches(8.5)
    document.sections[0].page_height = Inches(11)
    document.sections[0].left_margin = Inches(1)
    document.add_heading("文档标题", level=1)
    paragraph = document.add_paragraph()
    paragraph.alignment = WD_ALIGN_PARAGRAPH.CENTER
    paragraph.paragraph_format.first_line_indent = Pt(24)
    run = paragraph.add_run("粗体正文")
    run.bold, run.italic = True, True
    run.font.size = Pt(18)
    paragraph.add_run("\t制表后\n下一行")
    document.add_paragraph("项目甲", style="List Bullet")
    document.add_paragraph("项目乙", style="List Number")
    document.add_paragraph("项目丙", style="List Number")
    table = document.add_table(rows=3, cols=2)
    table.cell(0, 0).merge(table.cell(0, 1)).text = "横向合并"
    table.cell(1, 0).merge(table.cell(2, 0)).text = "纵向合并"
    table.cell(1, 1).text = "表格原文"
    document.add_page_break()
    document.add_paragraph("末页全文标记")
    document.save(path)
    response = client.get(base + "/reader")
    source = inner(response)
    markup = html.tostring(source, encoding="unicode")
    assert source.xpath("//h1")[0].text_content() == "文档标题"
    for formatting in (
        "text-align:center",
        "text-indent:24pt",
        "font-size:18pt",
        "font-weight:bold",
        "font-style:italic",
        "break-before:column",
    ):
        assert formatting in markup
    assert [item.text for item in source.xpath('//span[@class="list-marker"]')] == [
        "• ",
        "1. ",
        "2. ",
    ]
    assert len(source.xpath('//td[@colspan="2"]')) == 1
    assert len(source.xpath('//td[@rowspan="2"]')) == 1
    assert source.text_content().count("纵向合并") == 1
    assert source.text_content().index("表格原文") < source.text_content().index("末页全文标记")
    outer = html.fromstring(response.text)
    paper = outer.xpath('//*[@id="paper"]')[0]
    assert float(paper.get("data-width")) == 816
    assert float(paper.get("data-height")) == 1056


def test_pdf_keeps_original_pages_and_supports_range_requests(original):
    client, base, path, repository = original("pdf")
    writer = PdfWriter()
    for _ in range(3):
        writer.add_blank_page(width=612, height=792)
    writer.write(path)
    response = client.get(base + "/reader")
    assert response.status_code == 200
    frame = html.fromstring(response.text).xpath('//iframe[@id="document"]')[0]
    assert frame.get("data-pages") == "3"
    assert base + "/original" in response.text
    full = client.get(base + "/original")
    assert full.content == path.read_bytes()
    assert full.headers["content-type"] == "application/pdf"
    assert full.headers["cross-origin-embedder-policy"] == "credentialless"
    assert full.headers["content-disposition"].startswith("inline;")
    partial = client.get(base + "/original", headers={"Range": "bytes=0-15"})
    assert partial.status_code == 206
    assert partial.content == path.read_bytes()[:16]
    repository.deleted = True
    assert client.get(base + "/original").status_code == 404
    assert client.get(base + "/reader").status_code == 404


def test_docx_without_page_properties_uses_reader_defaults(original):
    client, base, path, _ = original("docx")
    document = Document()
    document.add_paragraph("缺省页面属性的完整正文")
    section = document.sections[0]._sectPr
    for tag in ("w:pgSz", "w:pgMar"):
        section.remove(section.find(qn(tag)))
    document.save(path)

    response = client.get(base + "/reader")
    source = inner(response)
    assert "缺省页面属性的完整正文" in source.text_content()
    paper = html.fromstring(response.text).xpath('//*[@id="paper"]')[0]
    assert float(paper.get("data-width")) == 794
    assert float(paper.get("data-height")) == 1123


def test_missing_original_and_bad_pdf_are_readable_errors(original):
    client, base, path, _ = original("pdf")
    missing = client.get(base + "/reader")
    assert missing.status_code == 404
    assert "原文件已缺失" in missing.text
    assert "刷新重试" in missing.text
    path.write_bytes(b"%PDF-broken")
    broken = client.get(base + "/reader")
    assert broken.status_code == 422
    assert "原文件无法阅读" in broken.text


def test_encrypted_pdf_and_deleted_document_report_readable_errors(original):
    client, base, path, repository = original("pdf")
    writer = PdfWriter()
    writer.add_blank_page(width=612, height=792)
    writer.encrypt("private")
    writer.write(path)
    assert client.get(base + "/reader").status_code == 422
    repository.deleted = True
    response = client.get(base + "/reader")
    assert response.status_code == 404
    assert "资料不存在或已删除" in response.text
    assert "刷新重试" in response.text


def test_css_document_ids_are_scoped_and_large_incomplete_rules_do_not_hide_text(original):
    client, base, path, _ = original("html")
    path.write_text(
        "<style>#pages {color:red} body {display:none}"
        + "unclosed selector " * 30000
        + '</style><p id="pages">完整正文仍可阅读</p>',
        encoding="utf-8",
    )
    source = inner(client.get(base + "/reader"))
    markup = html.tostring(source, encoding="unicode")
    assert ".original-document #original-pages{color:red}" in markup
    assert source.xpath("//p")[0].get("id") == "original-pages"
    assert "display:none" not in markup
    assert "完整正文仍可阅读" in source.text_content()
