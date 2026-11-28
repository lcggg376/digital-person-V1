"""Local-only parsers. Output is structured text, never executable HTML."""

import re
import unicodedata
from html.parser import HTMLParser
from pathlib import Path, PurePosixPath
from uuid import UUID, uuid5
from zipfile import BadZipFile, ZipFile

from docx import Document
from docx.table import Table
from docx.text.paragraph import Paragraph
from markdown_it import MarkdownIt
from pydantic import BaseModel
from pypdf import PdfReader

from app.knowledge.contracts import PdfLocator, SourceBlock, TextLocator
from app.knowledge.limits import LIMITS, ParseLimits


class ParseError(ValueError):
    pass


class ParseResult(BaseModel):
    blocks: list[SourceBlock]
    quality: str
    warnings: list[str]


class Builder:
    def __init__(self, document_id: UUID, version: UUID, format: str, limits: ParseLimits):
        self.document_id, self.version, self.format = document_id, version, format
        self.blocks: list[SourceBlock] = []
        self.warnings: list[str] = []
        self.headings: list[tuple[int, str]] = []
        self.limits, self.characters = limits, 0

    def add(self, text: str, kind="paragraph", level=None, **position):
        text = text.strip()
        if not text:
            return
        bad = sum(c == "\ufffd" or unicodedata.category(c) in ("Co", "Cs") for c in text)
        if bad / len(text) > 0.1 or not any(c.isalnum() for c in text):
            self.warnings.append(f"内容块 {len(self.blocks) + 1} 无可靠文本，已排除")
            return
        if level:
            while self.headings and self.headings[-1][0] >= level:
                self.headings.pop()
            self.headings.append((level, text))
        ordinal = len(self.blocks)
        self.characters += len(text)
        if self.characters > self.limits.characters:
            raise ParseError(f"解析正文超过 {self.limits.characters} 字符限制")
        if ordinal >= self.limits.blocks:
            raise ParseError(f"解析超过 {self.limits.blocks} 个正文块限制")
        self.blocks.append(
            SourceBlock(
                id=uuid5(self.version, str(ordinal)),
                document_id=self.document_id,
                parse_version=self.version,
                ordinal=ordinal,
                text=text,
                kind=kind,
                heading_level=level,
                locator=PdfLocator(kind="pdf", **position)
                if self.format == "pdf"
                else TextLocator(
                    kind=self.format,
                    block=ordinal + 1,
                    heading_path=tuple(title for _, title in self.headings),
                    **position,
                ),
            )
        )

    def result(self):
        if not self.blocks:
            raise ParseError("没有可读取的正文；不支持扫描 OCR 或图片识别")
        return ParseResult(
            blocks=self.blocks,
            quality="partial" if self.warnings else "reliable",
            warnings=list(dict.fromkeys(self.warnings)),
        )


def _markdown_inline(token, out: Builder):
    content = ""
    for child in token.children or []:
        if child.type == "image":
            out.warnings.append("图片引用已忽略，未下载或识别")
        elif child.type == "html_inline":
            out.warnings.append("内嵌 HTML 作为受限内容省略，未执行或加载外部资源")
        elif child.type in ("softbreak", "hardbreak"):
            content += "\n"
        elif child.type in ("text", "code_inline"):
            content += child.content
    return content


def markdown(text: str, out: Builder):
    tokens = MarkdownIt("commonmark", {"html": True}).enable("table").parse(text)
    index, list_depth = 0, 0
    while index < len(tokens):
        token = tokens[index]
        if token.type == "list_item_open":
            list_depth += 1
        elif token.type == "list_item_close":
            list_depth -= 1
        if token.type == "table_open":
            cells, rows = [], []
            start = token.map[0] + 1
            index += 1
            while tokens[index].type != "table_close":
                item = tokens[index]
                if item.type == "inline":
                    cells.append(_markdown_inline(item, out))
                if item.type == "tr_close":
                    rows.append(" | ".join(cells))
                    cells = []
                index += 1
            out.add("\n".join(rows), "table", line=start)
        elif token.type in ("fence", "code_block"):
            out.add(token.content, "code", line=token.map[0] + 1)
        elif token.type == "inline":
            prior = tokens[index - 1]
            content = _markdown_inline(token, out)
            is_heading = prior.type == "heading_open"
            out.add(
                content,
                "heading" if is_heading else "list" if list_depth else "paragraph",
                int(prior.tag[1]) if is_heading else None,
                line=token.map[0] + 1,
            )
        elif token.type == "html_block":
            out.warnings.append("内嵌 HTML 未执行，活动内容不纳入正文")
        index += 1


class SafeHTML(HTMLParser):
    suppressed = {
        "head",
        "script",
        "style",
        "iframe",
        "object",
        "embed",
        "svg",
        "canvas",
        "template",
    }
    void = {
        "area",
        "base",
        "br",
        "col",
        "embed",
        "hr",
        "img",
        "input",
        "link",
        "meta",
        "param",
        "source",
        "track",
        "wbr",
    }
    boundaries = {
        "p",
        "div",
        "section",
        "article",
        "li",
        "pre",
        "blockquote",
        "h1",
        "h2",
        "h3",
        "h4",
        "h5",
        "h6",
    }

    def __init__(self, out: Builder):
        super().__init__(convert_charrefs=True)
        self.out, self.text = out, []
        self.stack, self.skip = [], []
        self.kind, self.level = "paragraph", None
        self.rows, self.cells, self.table_depth = [], [], 0

    def flush(self):
        value = "".join(self.text)
        if self.kind != "code":
            value = re.sub(r"\s+", " ", value)
        self.out.add(value, self.kind, self.level)
        self.text, self.level = [], None
        self.kind = "list" if "li" in self.stack else "paragraph"

    def handle_starttag(self, tag, attrs):
        if tag not in self.void:
            self.stack.append(tag)
        if tag in self.suppressed or self.skip:
            if tag not in self.void:
                self.skip.append(tag)
            if tag != "head":
                self.out.warnings.append("活动内容/样式/嵌入对象已省略，未执行或加载外部资源")
            return
        if tag in ("img", "link") or any(k.startswith("on") for k, _ in attrs):
            self.out.warnings.append("图片、外部资源或活动内容未加载/执行；仅提取安全正文")
        if tag == "table":
            if self.table_depth:
                self.out.warnings.append("嵌套表格仅保留可读取文本，结构可能不完整")
            else:
                self.flush()
                self.rows, self.cells = [], []
            self.table_depth += 1
        elif self.table_depth:
            if tag in ("td", "th"):
                self.text = []
            elif tag == "br":
                self.text.append(" ")
        elif tag in self.boundaries:
            self.flush()
            if re.fullmatch(r"h[1-6]", tag):
                self.kind, self.level = "heading", int(tag[1])
            elif tag == "pre":
                self.kind = "code"
        elif tag == "br":
            self.text.append("\n")

    def handle_endtag(self, tag):
        if tag in self.stack:
            index = len(self.stack) - 1 - self.stack[::-1].index(tag)
            if index != len(self.stack) - 1:
                self.out.warnings.append("HTML 结构不完整，已按可读取内容恢复")
            self.stack = self.stack[:index]
        elif tag not in self.void:
            self.out.warnings.append("HTML 含不匹配结束标签，结构可能不完整")
        if self.skip:
            if tag in self.skip:
                self.skip = self.skip[: len(self.skip) - 1 - self.skip[::-1].index(tag)]
            return
        if self.table_depth:
            if tag in ("td", "th"):
                self.cells.append(re.sub(r"\s+", " ", "".join(self.text)).strip())
                self.text = []
            elif tag == "tr":
                self.rows.append(" | ".join(self.cells))
                self.cells = []
            elif tag == "table":
                self.table_depth -= 1
                if not self.table_depth:
                    self.out.add("\n".join(self.rows), "table")
                    self.text = []
        elif tag in self.boundaries or tag in ("body", "html"):
            self.flush()

    def handle_data(self, data):
        if not self.skip:
            self.text.append(data)

    def finish(self):
        self.close()
        if self.stack:
            self.out.warnings.append("HTML 存在未闭合标签，仅保留已提取的可靠正文")
        self.flush()


def pdf(path: Path, out: Builder):
    try:
        reader = PdfReader(path)
        if reader.is_encrypted:
            raise ParseError("加密 PDF 暂不支持，请先导出未加密副本")
        if len(reader.pages) > out.limits.pdf_pages:
            raise ParseError(f"PDF 页数超过 {out.limits.pdf_pages} 页限制")
        headings = {}

        def outline(items, level=1):
            for item in items:
                if isinstance(item, list):
                    outline(item, min(level + 1, 6))
                else:
                    number = reader.get_destination_page_number(item)
                    if number is not None:
                        headings.setdefault(number, []).append((item.title, level))

        try:
            outline(reader.outline)
        except Exception:
            out.warnings.append("PDF 目录无法可靠读取，正文按物理页与内容块展示")
        for number, page in enumerate(reader.pages):
            try:
                contents = page.get_contents()
                if contents and len(contents.get_data()) > out.limits.pdf_stream_bytes:
                    raise ParseError("PDF 单页解压内容超过限制")
                text = page.extract_text()
            except ParseError:
                raise
            except Exception:
                out.warnings.append(f"PDF 第 {number + 1} 页文字提取失败，该页已省略")
                continue
            if not text.strip():
                out.warnings.append(
                    f"PDF 第 {number + 1} 页无可提取正文，可能为空白或扫描页；未执行 OCR"
                )
                continue
            block = 0
            page_headings = headings.get(number, [])
            for title, level in page_headings:
                block += 1
                out.add(title, "heading", level, page=number + 1, block=block)
            resources = page.get("/Resources", {})
            has_objects = bool(resources and resources.get("/XObject"))
            paragraphs = re.split(r"\n\s*\n", text)
            positions = {}
            if not has_objects and not page.rotation:
                outline_titles = {title.strip() for title, _ in page_headings}
                body = [
                    (index, part.strip())
                    for index, part in enumerate(paragraphs)
                    if part.strip() and part.strip() not in outline_titles
                ]
                # Physical gaps alone are not paragraph boundaries. Only the explicit
                # blank-line splits in readable text qualify, without reusing block indices.
                if len(body) > 1 and all(
                    any(c.isalnum() for c in part)
                    and not any(
                        c == "\ufffd" or unicodedata.category(c) in ("Co", "Cs") for c in part
                    )
                    for _, part in body
                ):
                    positions = {index: order for order, (index, _) in enumerate(body, 1)}
            for index, paragraph in enumerate(paragraphs):
                block += 1
                out.add(
                    paragraph, page=number + 1, block=block, page_paragraph=positions.get(index)
                )
            if has_objects:
                out.warnings.append(f"PDF 第 {number + 1} 页包含图像或复杂对象，仅保留可读取文字")
            if page.rotation:
                out.warnings.append(f"PDF 第 {number + 1} 页包含旋转排版，请核对文字阅读顺序")
        if not any(block.kind != "heading" for block in out.blocks):
            raise ParseError("没有可读取的 PDF 正文，目录不能替代正文；未执行 OCR")
    except ParseError:
        raise
    except Exception as error:
        raise ParseError("PDF 结构损坏或无法解析") from error


def validate_docx(path: Path, limits: ParseLimits = LIMITS):
    try:
        with ZipFile(path) as archive:
            names = set(archive.namelist())
            if len(archive.infolist()) > limits.zip_entries:
                raise ParseError("DOCX 内部文件数量超过限制")
            if sum(i.file_size for i in archive.infolist()) > limits.unpacked_bytes:
                raise ParseError("DOCX 解包量超过限制")
            if not {"[Content_Types].xml", "word/document.xml"}.issubset(names):
                raise ParseError("文件不是有效 DOCX 文档")
            for info in archive.infolist():
                name = PurePosixPath(info.filename.replace("\\", "/"))
                if name.is_absolute() or ".." in name.parts or ":" in info.filename:
                    raise ParseError("DOCX 含不安全内部路径")
                if info.flag_bits & 1:
                    raise ParseError("加密压缩文档暂不支持")
                if info.file_size > max(1, info.compress_size) * limits.compression_ratio:
                    raise ParseError("DOCX 压缩比超过限制")
            return names
    except BadZipFile as error:
        raise ParseError("DOCX 压缩包损坏") from error


def docx(path: Path, out: Builder):
    names = validate_docx(path, out.limits)
    try:
        document = Document(path)
        paragraph, table = 0, 0
        for item in document.iter_inner_content():
            if isinstance(item, Paragraph):
                paragraph += 1
                match = re.fullmatch(r"Heading ([1-6])", item.style.name or "")
                level = int(match[1]) if match else None
                out.add(item.text, "heading" if level else "paragraph", level, paragraph=paragraph)
            elif isinstance(item, Table):
                table += 1
                for row, cells in enumerate(item.rows, 1):
                    out.add(" | ".join(c.text for c in cells.cells), "table", table=table, row=row)
        xml = document.element.xml
        if any(tag in xml for tag in ("<m:oMath", "<w:object", "<w:drawing", "<w:txbxContent")):
            out.warnings.append("公式、图片、文本框或嵌入对象未完整识别，仅保存可读取正文和表格")
        if "<w:ins" in xml or "<w:del" in xml:
            out.warnings.append("修订内容可能未完整提取，请在原件接受修订后重新导入")
        if any(re.match(r"word/(?:header|footer|footnotes|endnotes)", name) for name in names):
            out.warnings.append("页眉、页脚及脚注未纳入正文，不虚构固定页码")
        if any(
            cell.tables for table in document.tables for row in table.rows for cell in row.cells
        ):
            out.warnings.append("嵌套表格未完整提取，仅保留普通表格与正文")
    except ParseError:
        raise
    except Exception as error:
        raise ParseError("DOCX 结构损坏或无法解析") from error


def parse_document(
    path: Path, format: str, document_id: UUID, version: UUID, *, limits: ParseLimits = LIMITS
) -> ParseResult:
    if path.stat().st_size > limits.file_bytes:
        raise ParseError(f"文件大小超过 {limits.file_bytes // (1024 * 1024)} MiB 限制")
    out = Builder(document_id, version, format, limits)
    if format in ("markdown", "html"):
        try:
            text = path.read_text(encoding="utf-8-sig")
        except UnicodeError as error:
            raise ParseError("文本编码无效，请另存为 UTF-8") from error
        if "\x00" in text or re.search(r"[\x01-\x08\x0b\x0c\x0e-\x1f]", text):
            raise ParseError("文本含二进制或无效控制字符")
        if format == "markdown":
            markdown(text, out)
        else:
            if not re.search(
                r"<(?:html|body|p|div|h[1-6]|table|ul|ol|section|article|pre)\b", text, re.I
            ):
                raise ParseError("文件不是可识别的 HTML 正文")
            parser = SafeHTML(out)
            parser.feed(text)
            parser.finish()
    elif format == "pdf":
        pdf(path, out)
    elif format == "docx":
        docx(path, out)
    else:
        raise ParseError("不支持的文件格式")
    return out.result()
