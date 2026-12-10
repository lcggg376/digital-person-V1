"""Read saved originals as inert, formatted text, independently of the index."""

import re
from html import escape
from pathlib import Path

from docx import Document
from docx.oxml.ns import qn
from docx.table import Table
from docx.text.paragraph import Paragraph
from lxml import etree, html
from markdown_it import MarkdownIt
from pypdf import PdfReader
from pypdf.errors import PyPdfError

from app.knowledge.limits import LIMITS
from app.knowledge.parsing import validate_docx
from app.knowledge.reader_page import render_reader
from app.knowledge.repository import KnowledgeError

_TAGS = set(
    "div p section article header footer main aside span h1 h2 h3 h4 h5 h6 "
    "strong b em i u s del sub sup small mark br hr pre code blockquote "
    "ul ol li dl dt dd table caption colgroup col thead tbody tfoot tr th td".split()
)
_DROP = set(
    "script iframe object embed svg math canvas template form input button select "
    "textarea img picture video audio source link meta base noscript".split()
)
_STYLE_PROPERTIES = set(
    "font-family font-size font-style font-weight font-variant line-height color background-color "
    "text-align text-indent text-decoration text-transform letter-spacing word-spacing "
    "white-space vertical-align margin margin-top margin-right margin-bottom margin-left "
    "padding padding-top padding-right padding-bottom padding-left width max-width min-width "
    "height max-height min-height border border-top border-right border-bottom border-left "
    "border-width border-style border-color border-collapse border-spacing table-layout "
    "list-style-type list-style-position break-before break-after break-inside "
    "page-break-before page-break-after page-break-inside display".split()
)
_SAFE_VALUE = re.compile(r"^[\w\s#.,%'\"+\-]+$", re.UNICODE)
_SAFE_SELECTOR = re.compile(r"^[a-zA-Z0-9_.#\s>+~*:-]+$")


def safe_style(value):
    """Allow text/layout declarations, never URLs, escapes or executable CSS."""
    result = []
    for declaration in value.split(";"):
        name, separator, value = declaration.partition(":")
        name, value = name.strip().lower(), value.strip()
        if not separator or name not in _STYLE_PROPERTIES or not _SAFE_VALUE.fullmatch(value):
            continue
        if name == "display" and value.lower() not in {
            "block",
            "inline",
            "inline-block",
            "table",
            "table-row",
            "table-cell",
            "list-item",
        }:
            continue
        if name in ("page-break-before", "page-break-after") and value.lower() == "always":
            name, value = name.removeprefix("page-"), "column"
        elif name in ("break-before", "break-after") and value.lower() in ("page", "always"):
            value = "column"
        result.append(f"{name}:{value}")
    return ";".join(result)


def _safe_stylesheet(sheet):
    parts, cursor = [], 0
    while (start := sheet.find("/*", cursor)) >= 0:
        parts.append(sheet[cursor:start])
        stop = sheet.find("*/", start + 2)
        if stop < 0:
            cursor = len(sheet)
            break
        cursor = stop + 2
    parts.append(sheet[cursor:])
    sheet = "".join(parts)
    result = []
    for rule in sheet.split("}"):
        selectors, separator, declarations = rule.partition("{")
        if not separator or "@" in selectors or "{" in declarations:
            continue
        style = safe_style(declarations)
        for selector in selectors.split(","):
            selector = selector.strip()
            if style and _SAFE_SELECTOR.fullmatch(selector):
                selector = re.sub(r"#([\w-]+)", r"#original-\1", selector)
                # Preserve body styling on our source container, never the reader controls.
                selector = re.sub(r"^(?:html\s+)?body\b|^html\b", "", selector).strip()
                result.append(f".original-document {selector}{{{style}}}")
    return "".join(result)


def safe_html(source):
    parser = html.HTMLParser(encoding="utf-8", no_network=True, remove_comments=True)
    document = html.document_fromstring(source.encode("utf-8"), parser=parser)
    if any(error.level_name == "FATAL" for error in parser.error_log):
        raise ValueError("HTML 结构超过安全解析限制")
    sheets = [_safe_stylesheet(item.text or "") for item in document.iter("style")]
    for element in list(document.iter()):
        if not isinstance(element.tag, str):
            continue
        tag = element.tag.lower()
        if tag in _DROP or tag == "style":
            if element.getparent() is not None:
                element.drop_tree()
            continue
        if tag in ("html", "head", "body"):
            continue
        if tag not in _TAGS:
            # Links become ordinary text; unknown wrappers cannot retain active attributes.
            element.tag = "span"
        attributes = {}
        style = safe_style(element.get("style", ""))
        if style:
            attributes["style"] = style
        for name in ("class", "id"):
            value = element.get(name, "")
            if re.fullmatch(r"[\w\- ]{1,200}", value):
                attributes[name] = f"original-{value}" if name == "id" else value
        for name in ("colspan", "rowspan", "start", "value"):
            value = element.get(name, "")
            if re.fullmatch(r"\d{1,4}", value):
                attributes[name] = value
        if element.get("align", "").lower() in ("left", "center", "right", "justify"):
            attributes["style"] = (
                attributes.get("style", "") + ";text-align:" + element.get("align").lower()
            ).lstrip(";")
        element.attrib.clear()
        element.attrib.update(attributes)
    body = document.find("body")
    if body is None:
        return ""
    body_style = safe_style(body.get("style", ""))
    content = escape(body.text or "") + "".join(
        html.tostring(item, encoding="unicode") for item in body
    )
    stylesheet = "".join(sheets)
    return (
        f"<style>{stylesheet}</style>" if stylesheet else ""
    ) + f'<div style="{escape(body_style, quote=True)}">{content}</div>'


def _style_chain(style):
    seen = set()
    while style is not None and style.style_id not in seen:
        seen.add(style.style_id)
        yield style
        style = style.base_style


def _inherited(objects, name):
    return next((value for obj in objects if (value := getattr(obj, name, None)) is not None), None)


def _run_html(run, paragraph):
    fonts = [
        run.font,
        *[s.font for s in _style_chain(run.style)],
        *[s.font for s in _style_chain(paragraph.style)],
    ]
    styles = []
    size = _inherited(fonts, "size")
    if size is not None:
        styles.append(f"font-size:{size.pt:g}pt")
    family = _inherited(fonts, "name")
    if family:
        styles.append("font-family:" + family)
    for attribute, css in (
        ("bold", "font-weight:bold"),
        ("italic", "font-style:italic"),
        ("underline", "text-decoration:underline"),
        ("strike", "text-decoration:line-through"),
    ):
        if _inherited(fonts, attribute):
            styles.append(css)
    if _inherited(fonts, "superscript"):
        styles.append("vertical-align:super")
    if _inherited(fonts, "subscript"):
        styles.append("vertical-align:sub")
    color = next((font.color.rgb for font in fonts if font.color.rgb is not None), None)
    if color is not None:
        styles.append(f"color:#{color}")
    parts = []
    for item in run._r:
        if item.tag == qn("w:t"):
            parts.append(escape(item.text or ""))
        elif item.tag == qn("w:tab"):
            parts.append("&#9;")
        elif item.tag == qn("w:br") and item.get(qn("w:type")) == "page":
            parts.append(
                '<span class="page-break" style="display:block;break-before:column"></span>'
            )
        elif item.tag in (qn("w:br"), qn("w:cr")):
            parts.append("<br>")
    style = escape(safe_style(";".join(styles)), quote=True)
    return f'<span style="{style}">{"".join(parts)}</span>'


class _DocxRenderer:
    def __init__(self, document):
        self.document = document
        self.counters = {}

    def _numbering(self, paragraph):
        properties = [paragraph._p.pPr] + [
            style.element.pPr for style in _style_chain(paragraph.style)
        ]
        num = next((p.numPr for p in properties if p is not None and p.numPr is not None), None)
        if num is None or num.numId is None or num.numId.val == 0:
            return "", 0
        identity = num.numId.val
        level = num.ilvl.val if num.ilvl is not None else 0
        numbering = self.document.part.numbering_part.element
        node = numbering.find(
            f'{{{numbering.nsmap["w"]}}}num[@{{{numbering.nsmap["w"]}}}numId="{identity}"]'
        )
        if node is None:
            return "•", level
        abstract = node.find(qn("w:abstractNumId")).get(qn("w:val"))
        levels = numbering.xpath(
            f'./w:abstractNum[@w:abstractNumId="{abstract}"]/w:lvl[@w:ilvl="{level}"]'
        )
        if not levels:
            return "•", level
        definition = levels[0]
        kind = definition.find(qn("w:numFmt"))
        if kind is None or kind.get(qn("w:val")) == "bullet":
            return "•", level
        start = definition.find(qn("w:start"))
        key = identity, level
        value = (
            self.counters.get(key, int(start.get(qn("w:val"))) - 1 if start is not None else 0) + 1
        )
        self.counters[key] = value
        for deeper in [key for key in self.counters if key[0] == identity and key[1] > level]:
            del self.counters[deeper]
        return f"{value}.", level

    def paragraph(self, paragraph):
        formats = [
            paragraph.paragraph_format,
            *[style.paragraph_format for style in _style_chain(paragraph.style)],
        ]
        styles = ["white-space:pre-wrap"]
        alignment = _inherited(formats, "alignment")
        if alignment is not None:
            styles.append(
                "text-align:"
                + {0: "left", 1: "center", 2: "right", 3: "justify"}.get(int(alignment), "left")
            )
        for name, css in (
            ("left_indent", "margin-left"),
            ("right_indent", "margin-right"),
            ("first_line_indent", "text-indent"),
            ("space_before", "margin-top"),
            ("space_after", "margin-bottom"),
        ):
            value = _inherited(formats, name)
            if value is not None:
                styles.append(f"{css}:{value.pt:g}pt")
        spacing = _inherited(formats, "line_spacing")
        if spacing is not None:
            styles.append(
                f"line-height:{spacing.pt:g}pt"
                if hasattr(spacing, "pt")
                else f"line-height:{spacing:g}"
            )
        if _inherited(formats, "page_break_before"):
            styles.append("break-before:column")
        if _inherited(formats, "keep_together"):
            styles.append("break-inside:avoid")
        runs = []
        for item in paragraph.iter_inner_content():
            for run in getattr(item, "runs", [item]):
                runs.append(_run_html(run, paragraph))
        label, level = self._numbering(paragraph)
        if label:
            runs.insert(0, f'<span class="list-marker">{escape(label)} </span>')
            if _inherited(formats, "left_indent") is None:
                styles.append(f"margin-left:{(level + 1) * 18}pt")
        heading = re.fullmatch(r"Heading ([1-6])", paragraph.style.name or "", re.I)
        tag = f"h{heading[1]}" if heading else "p"
        style = escape(";".join(styles), quote=True)
        return f'<{tag} style="{style}">{"".join(runs) or "<br>"}</{tag}>'

    def table(self, table):
        rows, seen = [], set()
        grid = [list(row.cells) for row in table.rows]
        for index, row in enumerate(grid):
            cells = []
            for cell in row:
                if cell._tc in seen:
                    continue
                seen.add(cell._tc)
                span = cell._tc.grid_span
                rowspan = 1
                for following in grid[index + 1 :]:
                    if not any(other._tc is cell._tc for other in following):
                        break
                    rowspan += 1
                width = f"width:{cell.width.pt:g}pt" if cell.width else ""
                content = self.blocks(cell.iter_inner_content())
                cells.append(
                    f'<td colspan="{span}" rowspan="{rowspan}" style="{width}">{content}</td>'
                )
            rows.append("<tr>" + "".join(cells) + "</tr>")
        return (
            '<table style="border-collapse:collapse"><tbody>' + "".join(rows) + "</tbody></table>"
        )

    def blocks(self, blocks):
        return "".join(
            self.paragraph(item) if isinstance(item, Paragraph) else self.table(item)
            for item in blocks
            if isinstance(item, (Paragraph, Table))
        )


def original_path(document, files):
    path = files.original(document["id"], document["format"])
    if not path.is_file():
        raise KnowledgeError("ORIGINAL_NOT_FOUND", "原文件已缺失，无法打开原文", 404)
    try:
        size = path.stat().st_size
    except FileNotFoundError as error:
        raise KnowledgeError("ORIGINAL_NOT_FOUND", "原文件已缺失，无法打开原文", 404) from error
    if size > LIMITS.file_bytes:
        raise KnowledgeError("FILE_TOO_LARGE", "原文件超过阅读大小限制", 413)
    return path


def reader_document(document: dict, path: Path, pdf_url: str):
    title = document.get("display_name") or document["original_name"]
    try:
        match document["format"]:
            case "pdf":
                with path.open("rb") as stream:
                    pdf = PdfReader(stream)
                    if pdf.is_encrypted:
                        raise ValueError("加密 PDF 暂不支持原文阅读")
                    pages = len(pdf.pages)
                return render_reader(title, page_count=pages, pdf_url=pdf_url)
            case "docx":
                validate_docx(path)
                source = Document(path)
                content = _DocxRenderer(source).blocks(source.iter_inner_content())
                section = source.sections[0]

                def pixels(value, fallback=48):
                    return value.pt * 96 / 72 if value is not None else fallback

                return render_reader(
                    title,
                    content_html=content,
                    page_width=pixels(section.page_width, 794),
                    page_height=pixels(section.page_height, 1123),
                    margins=tuple(
                        pixels(value)
                        for value in (
                            section.top_margin,
                            section.right_margin,
                            section.bottom_margin,
                            section.left_margin,
                        )
                    ),
                )
            case "markdown":
                markdown = MarkdownIt("commonmark", {"html": False}).enable("table")
                markdown.renderer.rules["image"] = lambda *_: ""
                content = safe_html(markdown.render(path.read_text(encoding="utf-8-sig")))
            case "html":
                content = safe_html(path.read_text(encoding="utf-8-sig"))
            case _:
                raise ValueError("不支持的原文件格式")
        return render_reader(title, content_html=content)
    except (OSError, ValueError, etree.Error, PyPdfError) as error:
        raise KnowledgeError(
            "ORIGINAL_UNREADABLE", "原文件无法阅读，请检查文件是否损坏或加密", 422
        ) from error
