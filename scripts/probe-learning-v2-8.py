"""Run V2.8 acceptance against the two locked, self-authored business fixtures."""

import argparse
import asyncio
import hashlib
import io
import json
import subprocess
import sys
from collections import Counter
from pathlib import Path
from uuid import UUID, uuid4

PROJECT = Path(__file__).resolve().parents[1]
FIXTURES = PROJECT / "scripts/fixtures/learning-v2-8"
TOPICS = {
    "onboarding-pilot.md": ("使用与完成率", "填写与导入", "人工复核与扩张"),
    "support-triage.md": ("首次解决", "自助与人工分流", "覆盖范围与风险"),
}
FIXTURE_HASHES = {
    "onboarding-pilot.md": "dc98fdc7c814284bf00f056780881cd90500315a5026f0cef39a1c127deda129",
    "support-triage.md": "484f8486f1fe68f48667d6f1fd05433c4a165a9b9d7f9002b4d2c3ddd9bcc2e1",
    "calibration.json": "4acb00f3fb6e99eeda81b9799905e6bae98adf64f62176bd3f8f2780293eee2a",
}
LEARNING = "/api/v1/learning"
RETRYABLE_GENERATION_ERRORS = {
    "LEARNING_GRADING_INVALID",
    "LEARNING_GRADING_NETWORK",
    "LEARNING_INSUFFICIENT_EVIDENCE",
    "LEARNING_INVALID_RESULT",
    "LEARNING_UNSUITABLE_QUESTIONS",
    "UPSTREAM_TIMEOUT",
}


def calibration_inputs():
    manifest = json.loads((FIXTURES / "calibration.json").read_text(encoding="utf-8"))
    original = (FIXTURES / manifest["source"]).read_text(encoding="utf-8").strip()
    _, *paragraphs = original.split("\n\n")
    if len(paragraphs) != 5 or len(manifest["samples"]) != 10:
        raise ValueError("校准样本数量与方案 V2.8 不符")
    expected = Counter(row["expected"] for row in manifest["samples"])
    if expected != {"答对": 3, "部分答对": 3, "答错": 2, "未作答": 2}:
        raise ValueError("校准标签分布与已确认版本不符")
    for row in manifest["samples"]:
        question = manifest["questions"][row["question"]]
        paragraph = question["paragraph"]
        yield (
            row,
            {
                "text": question["text"],
                "criterion": question["criterion"],
                "sources": [
                    {"quote": paragraphs[paragraph - 1], "locator": {"paragraph": paragraph}}
                ],
            },
        )


def file_hashes():
    return {
        name: hashlib.sha256((FIXTURES / name).read_bytes()).hexdigest()
        for name in (*TOPICS, "calibration.json")
    }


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


def _request(client, method, path, **kwargs):
    response = client.request(method, LEARNING + path, **kwargs)
    payload = response.json()
    if not response.is_success:
        return None, payload.get("error", {}).get("code", f"HTTP_{response.status_code}")
    return payload, None


def _published_questions(client, repository, scope, names):
    from app.knowledge.sources import source_statuses

    doc = scope["documents"][0]
    for name in names:
        _, error = _request(
            client, "POST", "/topics", json={"document_id": doc["document_id"], "name": name}
        )
        if error:
            return {"phase": "topic", "error_code": error}
    payload, error = _request(
        client, "POST", "/whole-documents", json={"scope": scope, "rules_version": "2.8"}
    )
    if error:
        return {"phase": "open", "error_code": error}
    record = payload["record"]
    prior_failures = []
    for action in ("document-summary", "document-plan", "document-assessment"):
        record_path = f"/records/{record['id']}"
        for attempt in range(1, 4):
            payload, error = _request(
                client,
                "POST",
                record_path + "/actions",
                json={
                    "action": action,
                    "revision": record["revision"],
                    "operation_id": str(uuid4()),
                },
            )
            if not error:
                record = payload["record"]
                break
            prior_failures.append({"phase": action, "attempt": attempt, "error_code": error})
            if error not in RETRYABLE_GENERATION_ERRORS or attempt == 3:
                break
            payload, refresh_error = _request(client, "GET", record_path)
            if refresh_error:
                return {
                    "phase": "refresh",
                    "error_code": refresh_error,
                    "prior_failures": prior_failures,
                }
            record = payload
        if error:
            return {"phase": action, "error_code": error, "prior_failures": prior_failures}
    with repository.transaction() as connection:
        raw = connection.execute(
            "SELECT state FROM learning_records WHERE id=%s", [UUID(record["id"])]
        ).fetchone()["state"]
        questions = raw["assessment"]["questions"]
        for question in questions:
            anchors = question["sources"]
            statuses = source_statuses(connection, anchors)
            question["location_valid"] = bool(statuses) and all(
                row["status"] == "available"
                and str(row["document_id"]) == doc["document_id"]
                and str(row["parse_version"]) == doc["parse_version"]
                for row in statuses
            )
    return {
        "record_id": record["id"],
        "parse_version": doc["parse_version"],
        "questions": questions,
        "prior_failures": prior_failures,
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
                results[filename] = _published_questions(client, repo, scope, names)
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

    sys.path.insert(0, str(PROJECT / "digital-backend"))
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
