"""Locked learning fixtures and the published-question workflow shared by evaluations."""

import hashlib
import json
from collections import Counter
from pathlib import Path
from uuid import UUID, uuid4

PROJECT = Path(__file__).resolve().parents[2]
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


def _request(client, method, path, **kwargs):
    response = client.request(method, LEARNING + path, **kwargs)
    payload = response.json()
    if not response.is_success:
        return None, payload.get("error", {}).get("code", f"HTTP_{response.status_code}")
    return payload, None


def published_questions(client, repository, scope, names):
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
