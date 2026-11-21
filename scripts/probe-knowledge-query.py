"""Measure exact pgvector queries against the real browser-imported documents."""

import json
import sys
import time
from pathlib import Path
from uuid import UUID

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "digital-backend"))
from app.knowledge.embedding import LocalEmbedding
from app.knowledge.repository import KnowledgeRepository, project_connection

repo, model = KnowledgeRepository(project_connection()), LocalEmbedding()
evidence = ROOT / ".cache/knowledge"
saved = json.loads((evidence / "browser-library.json").read_text(encoding="utf-8"))
by_format = {r["extension"]: UUID(r["id"]) for r in saved["records"]}
rows = []
for format, question, expected in [
    ("pdf", "植物怎样把太阳能变成养分？", "有机物"),
    ("md", "细胞膜", "控制物质进出"),
    ("docx", "物体受力越大是否加速越快？", "加速度"),
]:
    start = time.perf_counter()
    query = model.embed([question], query=True)[0]
    embedded = time.perf_counter()
    matches = repo.search(query, [by_format[format]])
    finished = time.perf_counter()
    assert expected in matches[0]["text"]
    assert matches[0]["document_id"] == by_format[format]
    assert matches[0]["locator"]
    rows.append(
        {
            "query": question,
            "embedding_ms": (embedded - start) * 1000,
            "query_ms": (finished - embedded) * 1000,
            "top_score": matches[0]["score"],
            "matched_text": matches[0]["text"],
            "locator": matches[0]["locator"],
        }
    )
(evidence / "pgvector-query.json").write_text(
    json.dumps(rows, ensure_ascii=False, indent=2), encoding="utf-8"
)
print(json.dumps(rows, ensure_ascii=False))
