"""Run the fixed learning workflow and assessment calibration in an isolated app."""

import asyncio
import io
import json
from pathlib import Path
from uuid import uuid4

import httpx2 as httpx
import numpy as np
from fastapi.encoders import jsonable_encoder
from fastapi.testclient import TestClient
from pydantic import SecretStr

from app.admin.common import AdminError
from app.demo import DemoError
from app.knowledge.embedding import DIMENSIONS, make_chunks
from app.knowledge.learning_store import LearningStore
from app.knowledge.parsing import parse_document
from app.learning.deepseek import DeepSeekGrader
from app.learning.service import LearningService
from evaluation_suites import learning as learning_suite

_FIXTURE_MODEL = "fixed-learning-fixture"
_SUPPORT_QUESTIONS = (
    ("首次解决是客服", "哪些联络能记为首次解决？", "一次联络满足原需求，且三天内无需再次联络。"),
    (
        "退款到账时间",
        "账号疑似被盗时，应怎样安排客服入口？",
        "提供人工核实入口，说明时限和所需信息。",
    ),
    ("常规订单查询", "自助多次没有结果，应如何分流？", "允许转人工，承担占用客服时段的代价。"),
    ("节假日异常工单", "节假日如何缩小人工接待扩大的范围？", "限定账号和金额异常，次日复盘。"),
    ("新分流试点", "复问率下降但异常漏处理率上升，适合扩大吗？", "先暂停扩大并抽查异常样本。"),
)
_INFRASTRUCTURE_ERRORS = {
    "INGESTION_FAILED",
    "KNOWLEDGE_STORAGE",
    "LEARNING_GRADING_NETWORK",
    "LEARNING_GRADING_UNCONFIGURED",
    "LEARNING_GRADING_UPSTREAM",
    "UPSTREAM_TIMEOUT",
}


def _provider_reply(result=None, *, tool=None):
    choice = (
        {"finish_reason": "tool_calls", "message": {"tool_calls": [tool]}}
        if tool is not None
        else {
            "finish_reason": "stop",
            "message": {"content": json.dumps(result, ensure_ascii=False)},
        }
    )
    return httpx.Response(200, json={"choices": [choice]})


def _transport(fixture_rows, onboarding):
    ratings = {
        (question["text"], raw["answer"] or ""): (raw["expected"], raw["reason"])
        for raw, question in fixture_rows
    }

    def reply(request):
        data = json.loads(request.content)
        if data.get("tools"):
            return _provider_reply(
                tool={
                    "id": "learning-material",
                    "type": "function",
                    "function": {"name": "read_learning_material", "arguments": "{}"},
                }
            )
        messages = data["messages"]
        payload = json.loads(messages[1]["content"])
        if messages[-1]["role"] == "tool":
            payload.update(json.loads(messages[-1]["content"]))
        if "answer" in payload:
            rating, reason = ratings[(payload["question"], payload["answer"])]
            return _provider_reply(
                {"rating": rating, "reason": reason, "reference_answer": payload["criterion"]}
            )
        if "questions" in payload:
            return _provider_reply(
                {
                    "verdicts": [
                        {"matches_knowledge": True, "matching_quote_indices": [1]}
                        for item in payload["questions"]
                    ]
                }
            )
        evidence = payload.get("evidence", [])
        if "types" in payload:
            return _provider_reply(_fixture_questions(payload, evidence, onboarding))
        if "document_summary" in payload:
            source = max(evidence, key=lambda item: len(item["text"]))
            return _provider_reply(
                {
                    "readings": [
                        {
                            "title": "从原文确认适用条件",
                            "goal": "识别决策所需的条件",
                            "text": "阅读该段并用自己的话说明适用条件。",
                            "check": "举一个可用的场景。",
                            "evidence_id": source["id"],
                            "quote": source["text"],
                        }
                    ]
                }
            )
        if "material" in payload:
            return _provider_reply(
                {"summary": "这份试点资料说明流程如何执行，并给出风险和验收条件。"}
            )
        raise ValueError("学习评测收到未声明的模型调用")

    return httpx.MockTransport(reply)


def _fixture_questions(payload, evidence, onboarding):
    support = any("首次解决" in item["text"] for item in evidence)
    rows = _SUPPORT_QUESTIONS if support else onboarding
    types = payload["types"]
    topics = tuple(payload["topics"])
    questions = []
    for index, (anchor, text, criterion) in enumerate(rows):
        source = next(item for item in evidence if anchor in item["text"])
        questions.append(
            {
                "type": types[index % len(types)],
                "topic_id": topics[index % len(topics)],
                "text": text,
                "criterion": criterion,
                "sources": [{"evidence_id": source["id"], "quote": source["text"]}],
            }
        )
    return {"questions": questions}


def _publish_document(repository, service, name, fixture):
    document = service.accept(io.BytesIO(fixture.read_bytes()), name, "text/markdown", uuid4())
    identity = document["id"]
    owner = uuid4()
    job = repository.claim(owner)
    if job is None or job["document_id"] != identity:
        raise RuntimeError("学习评测资料未取得独立入库任务")
    version = uuid4()
    parsed = parse_document(
        service.files.original(identity, "markdown"), "markdown", identity, version
    )
    chunks = make_chunks(parsed.blocks)
    # Whole-document teaching uses parsed blocks. An index row completes fixture publication.
    vectors = np.zeros((len(chunks), DIMENSIONS), dtype=np.float32)
    vectors[:, 0] = 1
    repository.publish(job["id"], owner, parsed, chunks, vectors)
    repository.acknowledge(job["id"], owner)
    return {"documents": [{"document_id": str(identity), "parse_version": str(version)}]}


async def _calibrate(grader, fixture_rows):
    report = []
    for raw, question in fixture_rows:
        row = {
            "id": f"calibration/{raw['id']}",
            "expected": raw["expected"],
            "question": question["text"],
            "answer": raw["answer"],
            "human_reason": raw["reason"],
        }
        try:
            result = await grader.grade(
                question, raw["answer"] or "", calibration_skip=raw["answer"] is None
            )
        except DemoError as error:
            row.update(passed=False, error_code=error.code)
        else:
            row.update(result=result, passed=result["rating"] == raw["expected"])
        report.append(row)
    return report


def evaluate_learning(settings, repository, workspace: Path, *, controlled):
    from app.admin.evaluation import isolated_application

    hashes = learning_suite.file_hashes()
    if hashes != learning_suite.FIXTURE_HASHES:
        raise AdminError("EVALUATION_FIXTURE_CHANGED", "学习评测资料与锁定版本不符", 503)
    fixture_rows = list(learning_suite.calibration_inputs())
    if controlled:
        onboarding = {}
        for raw, question in fixture_rows:
            onboarding[raw["question"]] = (
                question["sources"][0]["quote"],
                question["text"],
                question["criterion"],
            )
        settings = settings.model_copy(
            update={
                "deepseek_api_key": SecretStr("learning-fixture"),
                "deepseek_model": _FIXTURE_MODEL,
            }
        )
        grader = DeepSeekGrader(
            settings, transport=_transport(fixture_rows, tuple(onboarding.values()))
        )
    else:
        grader = DeepSeekGrader(settings)
    app = isolated_application(settings, repository, workspace, controlled=controlled)
    state = app.state
    state.learning_service = LearningService(
        LearningStore(repository),
        state.text_model,
        state.qa_registry,
        grader=grader,
        harness_state=state,
    )
    cases, review = [], []
    with TestClient(app) as client:
        for name, topics in learning_suite.TOPICS.items():
            scope = _publish_document(
                repository, state.knowledge_service, name, learning_suite.FIXTURES / name
            )
            result = learning_suite.published_questions(client, repository, scope, topics)
            questions = result.get("questions", [])
            review.extend(
                {
                    "id": row["id"],
                    "fixture": name,
                    "question": row["text"],
                    "type": row["type"],
                    "status": "pending",
                }
                for row in questions
            )
            cases.append(
                {
                    "id": f"generated/{name}",
                    **result,
                    "passed": len(questions) == 5
                    and all(row["location_valid"] for row in questions),
                    "manual_review": bool(questions),
                }
            )
    calibration = asyncio.run(_calibrate(grader, fixture_rows))
    matched = sum(row["passed"] for row in calibration)
    cases.extend(calibration)
    execution_failed = any(
        case.get("error_code") in _INFRASTRUCTURE_ERRORS
        or case.get("phase") in {"ingest", "topic", "open", "refresh"}
        for case in cases
    )
    return jsonable_encoder(
        {
            "execution_status": "failed" if execution_failed else "completed",
            "fixtures": {"samples": hashes, "rubric": "V2.8 §1.2 / §4.3 / §4.4"},
            "models": [
                {
                    "stage": "teaching-and-grading",
                    "mode": "controlled" if controlled else "real",
                    "model": settings.deepseek_model,
                    "source": "fixture" if controlled else "provider",
                }
            ],
            "cases": cases,
            "manual_review": review,
            "requires_human_review": bool(review),
            "summary": {
                "matched": matched,
                "total": len(calibration),
                "calibration_passed": matched >= 6,
            },
        }
    )
