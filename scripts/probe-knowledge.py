"""Generate synthetic course fixtures and measure real local parsing/embedding."""

import ctypes
import json
import sys
import time
from dataclasses import asdict
from pathlib import Path
from uuid import uuid4
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "digital-backend"))

from app.knowledge.embedding import LocalEmbedding, make_chunks
from app.knowledge.limits import LIMITS
from app.knowledge.parsing import parse_document
from docx import Document
from docx.oxml import OxmlElement
from pypdf import PdfWriter
from pypdf.generic import (
    ArrayObject,
    DecodedStreamObject,
    DictionaryObject,
    NameObject,
    NumberObject,
)

OUT = ROOT / ".cache/knowledge"
SAMPLES = OUT / "samples"


def pdf(path, *, pages=1, scanned=False, encrypted=False, rotated=False):
    writer = PdfWriter()
    cid = DictionaryObject(
        {
            NameObject("/Type"): NameObject("/Font"),
            NameObject("/Subtype"): NameObject("/CIDFontType0"),
            NameObject("/BaseFont"): NameObject("/STSong-Light"),
            NameObject("/CIDSystemInfo"): DictionaryObject(
                {
                    NameObject("/Registry"): NameObject("/Adobe"),
                    NameObject("/Ordering"): NameObject("/GB1"),
                    NameObject("/Supplement"): NumberObject(0),
                }
            ),
        }
    )
    font = DictionaryObject(
        {
            NameObject("/Type"): NameObject("/Font"),
            NameObject("/Subtype"): NameObject("/Type0"),
            NameObject("/BaseFont"): NameObject("/STSong-Light"),
            NameObject("/Encoding"): NameObject("/UniGB-UCS2-H"),
            NameObject("/DescendantFonts"): ArrayObject([writer._add_object(cid)]),
        }
    )
    for index in range(pages):
        page = writer.add_blank_page(width=600, height=800)
        stream = DecodedStreamObject()
        if scanned:
            picture = DecodedStreamObject()
            picture.set_data(bytes([180, 200, 220]))
            picture.update(
                {
                    NameObject("/Type"): NameObject("/XObject"),
                    NameObject("/Subtype"): NameObject("/Image"),
                    NameObject("/Width"): NumberObject(1),
                    NameObject("/Height"): NumberObject(1),
                    NameObject("/ColorSpace"): NameObject("/DeviceRGB"),
                    NameObject("/BitsPerComponent"): NumberObject(8),
                }
            )
            page[NameObject("/Resources")] = DictionaryObject(
                {
                    NameObject("/XObject"): DictionaryObject(
                        {
                            NameObject("/Image1"): writer._add_object(picture),
                        }
                    ),
                }
            )
            stream.set_data(b"q 500 0 0 600 50 100 cm /Image1 Do Q")
        else:
            text = (
                f"第{index + 1}课：植物利用光能将二氧化碳和水转化为有机物，并释放氧气。"
            )
            page[NameObject("/Resources")] = DictionaryObject(
                {
                    NameObject("/Font"): DictionaryObject({NameObject("/F1"): font}),
                }
            )
            stream.set_data(
                (
                    "BT /F1 12 Tf 40 700 Td <"
                    + text.encode("utf-16-be").hex()
                    + "> Tj ET"
                ).encode()
            )
        page[NameObject("/Contents")] = writer._add_object(stream)
        if rotated:
            page.rotate(90)
    writer.add_outline_item("光合作用", 0)
    if encrypted:
        writer.encrypt("fixture-only")
    writer.write(path)


def generate():
    SAMPLES.mkdir(parents=True, exist_ok=True)
    markdown = "# 生物课程\n\n## 细胞结构\n\n细胞膜控制物质进出细胞。\n\n"
    markdown += "- 线粒体进行呼吸作用。\n- 叶绿体进行光合作用。\n\n"
    markdown += "| 结构 | 功能 |\n| --- | --- |\n| 细胞核 | 储存遗传信息 |\n\n"
    markdown += "```text\n光能 + 二氧化碳 + 水 → 有机物 + 氧气\n```\n"
    (SAMPLES / "course.md").write_text(markdown, encoding="utf-8")
    (SAMPLES / "restricted.md").write_text(
        markdown + "\n![图](https://example.invalid/a.png)", encoding="utf-8"
    )
    (SAMPLES / "invalid.md").write_bytes(b"\xff\x00")
    html = "<html><body><h1>细胞结构</h1><p>细胞膜控制物质进出细胞。</p>"
    html += "<table><tr><td>线粒体</td><td>呼吸作用</td></tr></table></body></html>"
    (SAMPLES / "course.html").write_text(html, encoding="utf-8")
    (SAMPLES / "restricted.html").write_text(
        html.replace(
            "</body>", '<script>evil()</script><img src="https://example.invalid/x">'
        ),
        encoding="utf-8",
    )
    (SAMPLES / "invalid.html").write_text("<script>evil()</script>", encoding="utf-8")
    doc = Document()
    doc.add_heading("物理课程", 1)
    doc.add_paragraph("牛顿第二定律：加速度与合外力成正比，与质量成反比。")
    table = doc.add_table(rows=1, cols=2)
    table.cell(0, 0).text, table.cell(0, 1).text = "公式", "F = ma"
    doc.add_paragraph("相同质量下，力越大，加速度越大。")
    doc.save(SAMPLES / "course.docx")
    doc.paragraphs[-1]._p.append(OxmlElement("m:oMath"))
    doc.save(SAMPLES / "restricted.docx")
    (SAMPLES / "invalid.docx").write_bytes(b"PKbroken")
    pdf(SAMPLES / "course.pdf")
    pdf(SAMPLES / "restricted.pdf", rotated=True)
    pdf(SAMPLES / "scanned.pdf", scanned=True)
    pdf(SAMPLES / "encrypted.pdf", encrypted=True)
    pdf(SAMPLES / "pages-limit.pdf", pages=201)
    pdf(SAMPLES / "representative-100-pages.pdf", pages=100)
    # A larger synthetic course: 300 unique numbered paragraphs, about 36k Chinese chars.
    (SAMPLES / "representative.md").write_text(
        "# 生物复习\n\n"
        + "\n\n".join(
            f"知识点{i}："
            + "细胞膜控制物质进出，细胞核储存遗传信息，线粒体进行呼吸作用。" * 4
            for i in range(300)
        ),
        encoding="utf-8",
    )


def peak_memory():
    class Counters(ctypes.Structure):
        _fields_ = [("size", ctypes.c_ulong), ("faults", ctypes.c_ulong)] + [
            (name, ctypes.c_size_t)
            for name in (
                "peak",
                "working",
                "peak_paged",
                "paged",
                "peak_nonpaged",
                "nonpaged",
                "pagefile",
                "peak_pagefile",
            )
        ]

    counters = Counters()
    counters.size = ctypes.sizeof(counters)
    kernel = ctypes.WinDLL("kernel32")
    kernel.GetCurrentProcess.restype = ctypes.c_void_p
    psapi = ctypes.WinDLL("psapi")
    psapi.GetProcessMemoryInfo.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_ulong,
    ]
    psapi.GetProcessMemoryInfo(
        kernel.GetCurrentProcess(), ctypes.byref(counters), counters.size
    )
    return counters.peak


def main():
    generate()
    report = {"limits": asdict(LIMITS), "samples": [], "synthetic_course_content": True}
    model = LocalEmbedding()
    for path in sorted(SAMPLES.iterdir()):
        format = {"md": "markdown"}.get(path.suffix[1:], path.suffix[1:])
        row = {"file": path.name, "bytes": path.stat().st_size}
        if format == "docx" and not path.name.startswith("invalid"):
            with ZipFile(path) as archive:
                row["unpacked_bytes"] = sum(i.file_size for i in archive.infolist())
                row["maximum_compression_ratio"] = max(
                    i.file_size / max(1, i.compress_size) for i in archive.infolist()
                )
        started = time.perf_counter()
        try:
            result = parse_document(path, format, uuid4(), uuid4())
            row.update(
                parse_seconds=time.perf_counter() - started,
                quality=result.quality,
                blocks=len(result.blocks),
                characters=sum(len(b.text) for b in result.blocks),
                warnings=result.warnings,
                first_locator=result.blocks[0].locator.model_dump(),
            )
            chunks = make_chunks(result.blocks)
            started = time.perf_counter()
            vectors = model.embed([c.text for c in chunks])
            row.update(
                embedding_seconds=time.perf_counter() - started,
                vector_shape=list(vectors.shape),
            )
        except ValueError as error:
            row.update(error=str(error), seconds=time.perf_counter() - started)
        report["samples"].append(row)
    texts = [
        "植物利用光能制造有机物。",
        "细胞膜控制物质进出细胞。",
        "牛顿第二定律：加速度与合外力成正比，与质量成反比。",
        "DNA储存遗传信息。",
    ]
    queries = ["植物怎样把太阳能变成养分？", "细胞膜", "物体受力越大是否加速越快？"]
    vectors, query_vectors = model.embed(texts), model.embed(queries, query=True)
    scores = query_vectors @ vectors.T
    report["retrieval"] = [
        {
            "query": q,
            "expected": i,
            "actual": int(scores[i].argmax()),
            "scores": scores[i].tolist(),
        }
        for i, q in enumerate(queries)
    ]
    report["peak_working_set_bytes"] = peak_memory()
    (OUT / "measurements.json").write_text(
        json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    print(json.dumps(report, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
