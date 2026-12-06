"""Run V2.8 acceptance against the two locked, self-authored business fixtures."""

import argparse
import asyncio
import io
import json
import subprocess
import sys
from pathlib import Path
from uuid import uuid4

PROJECT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PROJECT / "digital-backend"))

from evaluation_suites.learning import (
    FIXTURE_HASHES,
    FIXTURES,
    TOPICS,
    calibration_inputs,
    file_hashes,
    published_questions,
)


async def calibrate(settings):
    from app.demo import DemoError
    from app.learning.deepseek import DeepSeekGrader

    if not settings.deepseek_api_key.get_secret_value().strip():
        raise ValueError("DIGITAL_DEEPSEEK_API_KEY 尚未配置")
    grader = DeepSeekGrader(settings)
    rows = []
    counts = {label: {"matched": 0, "total": 0} for label in ("答对", "部分答对", "答错", "未作答")}
    for raw, question in calibration_inputs():
        sample = {
            "id": raw["id"],
            "expected": raw["expected"],
            "human_reason": raw["reason"],
            "answer": raw["answer"],
            "question": question,
        }
        try:
            sample["result"] = await grader.grade(
                question, raw["answer"] or "", calibration_skip=raw["answer"] is None
            )
        except DemoError as error:
            sample["error_code"] = error.code
        sample["matched"] = sample.get("result", {}).get("rating") == raw["expected"]
        group = counts[raw["expected"]]
        group["matched"] += sample["matched"]
        group["total"] += 1
        rows.append(sample)
    matched = sum(sample["matched"] for sample in rows)
    return {
        "model": settings.deepseek_model,
        "rubric": "V2.8 §1.2 / §4.3 / §4.4",
        "results": rows,
        "by_label": counts,
        "matched": matched,
        "total": len(rows),
        "passed": matched >= 6,
    }


def generate(settings, output):
    from app.knowledge.api import KnowledgeService
    from app.knowledge.files import KnowledgeFiles
    from app.knowledge.repository import KnowledgeRepository, project_connection
    from app.knowledge.worker import DocumentWorker
    from app.main import create_app
    from fastapi.testclient import TestClient

    if not settings.deepseek_api_key.get_secret_value().strip():
        raise ValueError("DIGITAL_DEEPSEEK_API_KEY 尚未配置")
    identity = uuid4().hex
    repo = KnowledgeRepository(project_connection(), schema=f"knowledge_test_{identity}")
    repo.migrate()
    service = KnowledgeService(repo, KnowledgeFiles(output / f"files-{identity}"))
    worker = DocumentWorker(repo, service.files)
    app = create_app(settings)
    app.state.knowledge_service = service
    results = {}
    try:
        with TestClient(app) as client:
            for filename, names in TOPICS.items():
                raw = (FIXTURES / filename).read_bytes()
                doc = service.accept(io.BytesIO(raw), filename, "text/markdown", uuid4())
                worker.run_once()
                saved = repo.get_document(doc["id"])
                if saved["status"] != "ready":
                    results[filename] = {"phase": "ingest", "error_code": "INGESTION_FAILED"}
                    continue
                scope = {
                    "documents": [
                        {
                            "document_id": str(doc["id"]),
                            "parse_version": str(saved["active_parse_version"]),
                        }
                    ]
                }
                results[filename] = published_questions(client, repo, scope, names)
    finally:
        repo.drop_test_schema()
    sample_count = sum(len(group.get("questions", [])) for group in results.values())
    return {"model": settings.deepseek_model, "total": sample_count, "sources": results}


def write_review(path, result):
    lines = ["# 学习与教学 V2.8 出题抽检", "", "记录人工实际题型、理解判定和具体原因。"]
    for filename, group in result["sources"].items():
        lines.extend(["", f"## {filename}", ""])
        if "error_code" in group:
            lines.append(f"{group['phase']} · {group['error_code']}")
            continue
        lines.append(f"原文版本 `{group['parse_version']}`")
        for number, question in enumerate(group["questions"], 1):
            lines.extend(
                [
                    "",
                    f"### 第 {number} 题 · {question['type']}",
                    "",
                    question["text"],
                    "",
                    f"判定要点　{question['criterion']}",
                    f"来源校验　{'通过' if question['location_valid'] else '失败'}",
                ]
            )
            for source in question["sources"]:
                location = source["locator"].get("paragraph") or source["locator"]["block"]
                lines.append(f"- 原文位置 {location}　{source['quote']}")
            lines.extend(["", "实际题型　　必须理解　　符合业务视角　　理由"])
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("fixtures", "generate", "calibrate"))
    args = parser.parse_args()
    hashes = file_hashes()
    if hashes != FIXTURE_HASHES:
        parser.error("已锁定的验收资料或校准标签发生变化")
    if args.mode == "fixtures":
        print(f"{len(list(calibration_inputs()))} 条锁定校准样本，{len(TOPICS)} 份业务资料")
        return

    from app.core.config import Settings

    output = PROJECT / ".cache/learning-v2-8"
    output.mkdir(parents=True, exist_ok=True)
    settings = Settings()
    result = (
        generate(settings, output) if args.mode == "generate" else asyncio.run(calibrate(settings))
    )
    result["commit"] = subprocess.check_output(
        ["git", "rev-parse", "HEAD"], cwd=PROJECT, text=True
    ).strip()
    result["fixture_sha256"] = hashes
    path = output / f"{args.mode}.json"
    path.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    if args.mode == "generate":
        write_review(output / "question-review.md", result)
    print(f"{args.mode} · 样本 {result['total']} · {path}")
    if args.mode == "calibrate":
        print(f"与确认标签一致 {result['matched']} / {result['total']}")
    elif result["total"] != 10:
        return 1


if __name__ == "__main__":
    sys.exit(main())
