"""Fixed knowledge and Agent suites for an already isolated evaluation schema."""

import asyncio
import hashlib
import json
from time import monotonic
from uuid import uuid4

from fastapi.encoders import jsonable_encoder

from app.admin.common import AdminError
from app.agent_harness.provider import DeepSeekAgent
from app.agent_harness.runtime import AgentRun, Turn
from app.companion_turn import Expression
from app.demo import DemoError
from app.knowledge.embedding import LocalEmbedding, make_chunks
from app.knowledge.harness_tools import MaterialTools
from app.knowledge.parsing import parse_document
from app.personality import DEFAULT_PERSONALITY, Scene
from evaluation_suites import agent as agent_suite
from evaluation_suites import knowledge as knowledge_suite

_CONDITION = "$D$2"


def _validate_isolation(repository):
    if not repository.schema.startswith("knowledge_test_"):
        raise ValueError("评测需要独立测试资料库")


def _models(model, settings, controlled, *, lane):
    models = [
        {
            "stage": "retrieval",
            "mode": "local",
            "model": model.model_id,
            "revision": model.revision,
        },
    ]
    if controlled or lane == "fixed-retrieval":
        models.append({"stage": lane, "mode": "controlled", "model": "固定评测替身"})
    if not controlled:
        models.append({"stage": lane, "mode": "real", "model": settings.deepseek_model})
    return models


def _knowledge_cases(report):
    cases = []
    lanes = [
        ("controlled", report["controlled"]["cases"]),
        ("same_version_rebuild", report["same_version_rebuild"]),
    ]
    if report["real_model"] is not None:
        lanes.append(("real", report["real_model"]["cases"]))
    for lane, rows in lanes:
        for row in rows:
            cases.append(
                {
                    **row,
                    "id": f"{lane}/{row['id']}/{row['mode']}",
                    "case_id": row["id"],
                    "lane": lane,
                    "passed": row["first_failure"] is None,
                }
            )
    for rows in report["controlled_failures"].values():
        for row in rows if isinstance(rows, list) else [rows]:
            passed = row["observed"] == row["expected"] and not row["citations"]
            if row["id"] == "empty-candidates":
                passed = passed and row["candidate_count"] == 0
            cases.append(
                {
                    **row,
                    "id": f"negative/{row['id']}/{row['mode']}",
                    "case_id": row["id"],
                    "lane": "controlled",
                    "passed": passed,
                }
            )
    for identity, result in report["history_anchors"].items():
        cases.append({**result, "id": f"anchors/{identity}", "lane": "controlled"})
    return cases


def evaluate_knowledge(settings, repository, workspace, *, controlled):
    _validate_isolation(repository)
    fixed_manifest = knowledge_suite.FIXTURES / "cases.json"
    manifest = json.loads(fixed_manifest.read_text(encoding="utf-8"))
    model = LocalEmbedding()
    result = asyncio.run(
        knowledge_suite.run(
            repository, model, settings, manifest, not controlled, history_available=True
        )
    )
    real = result["real_model"]
    failed_execution = real is not None and any(
        row["observed"] == "service_error" for row in real["cases"]
    )
    return jsonable_encoder(
        {
            "execution_status": "failed" if failed_execution else "succeeded",
            "fixtures": {
                "version": manifest["version"],
                "samples": {name: sample["sha256"] for name, sample in manifest["samples"].items()},
            },
            "models": _models(model, settings, controlled, lane="fixed-retrieval"),
            "cases": _knowledge_cases(result),
            "summary": {
                "controlled": result["controlled"]["summary"],
                "real": real["summary"] if real is not None else None,
            },
            "hard_failures": result["hard_failures"],
        }
    )


class _FixedAgent:
    """Exercise the real scoped search/read loop with deterministic completion messages."""

    @staticmethod
    def _tool(name, call_id, arguments):
        return {
            "role": "assistant",
            "tool_calls": [
                {
                    "id": call_id,
                    "type": "function",
                    "function": {
                        "name": name,
                        "arguments": json.dumps(arguments, ensure_ascii=False),
                    },
                }
            ],
        }

    @staticmethod
    def _reply(payload):
        return {"role": "assistant", "content": json.dumps(payload, ensure_ascii=False)}

    async def complete(self, messages, *, allow_tools, timeout):
        latest = messages[-1]
        payload = json.loads(latest["content"])
        if "items" in payload:
            return self._reply(
                {
                    "supported": [
                        _CONDITION in item["claim"] and _CONDITION in item["quote"]
                        for item in payload["items"]
                    ]
                }
            )
        if latest["role"] == "user" and allow_tools:
            return self._tool(
                "search_material",
                "fixed-search",
                {
                    "query": "复制公式 固定筛选条件 条件参数 D2",
                    "mode": "keyword",
                },
            )
        if latest.get("tool_call_id") == "fixed-search":
            anchor = next(
                (row for row in payload.get("evidence", []) if _CONDITION in row.get("text", "")),
                None,
            )
            if anchor and allow_tools:
                return self._tool(
                    "read_source", "fixed-read", {"evidence_id": anchor["evidence_id"]}
                )
        if latest.get("tool_call_id") == "fixed-read" and payload.get("status") == "ok":
            call = messages[-2]["tool_calls"][0]
            anchor = json.loads(call["function"]["arguments"])["evidence_id"]
            return self._reply(
                {
                    "status": "answered",
                    "claims": [
                        {
                            "evidence_id": anchor,
                            "quote": _CONDITION,
                            "text": f"条件参数写成 {_CONDITION}。",
                        }
                    ],
                }
            )
        return self._reply({"status": "insufficient_evidence"})


def _publish_agent_sample(repository, model, workspace, name, expected):
    contents = (agent_suite.FIXTURES / name).read_bytes().replace(b"\r\n", b"\n")
    digest = hashlib.sha256(contents).hexdigest()
    if digest != expected:
        raise AdminError("EVALUATION_FIXTURE_CHANGED", "Agent 固定测试资料校验失败", 503)
    path = workspace / name
    path.write_bytes(contents)
    document = repository.import_document(uuid4(), name, "markdown", len(contents), digest)
    owner = uuid4()
    job = repository.claim(owner)
    if job is None or job["document_id"] != document["id"]:
        raise ValueError("Agent 评测入库任务不匹配")
    version = uuid4()
    parsed = parse_document(path, "markdown", document["id"], version)
    chunks = make_chunks(parsed.blocks)
    repository.publish(
        job["id"], owner, parsed, chunks, model.embed([item.text for item in chunks])
    )
    return {"document_id": document["id"], "parse_version": version}


def _citation(repository, source, document):
    valid = all(str(source.get(field)) == str(value) for field, value in document.items())
    if not valid:
        return {**source, "valid": False, "condition_rule": False}
    rows = repository.content(
        document["document_id"],
        block_id=source["block_id"],
        parse_version=document["parse_version"],
        limit=1,
    )["items"]
    start, end = source["start_offset"], source["end_offset"]
    text = rows[0]["text"] if rows else ""
    valid = (
        bool(rows)
        and str(rows[0]["id"]) == str(source["block_id"])
        and 0 <= start < end <= len(text)
    )
    quote = text[start:end] if valid else ""
    return {
        **source,
        "valid": valid,
        "quote": quote,
        "condition_rule": valid and source["locator"].get("paragraph") == 2 and _CONDITION in quote,
    }


async def _agent_cases(repository, provider, documents):
    cases = []
    for name, document in documents.items():
        turn = Turn.start(uuid4(), uuid4())
        tool_scope = {"documents": [document]}
        expression = Expression(DEFAULT_PERSONALITY, Scene.DOCUMENT_QA)
        run = AgentRun(provider, MaterialTools(repository, tool_scope), turn, expression)
        started = monotonic()
        try:
            response = await run.run(agent_suite.QUESTION, [], [])
            citations = [_citation(repository, row, document) for row in response["citations"]]
        except DemoError as error:
            cases.append(
                {
                    "id": name,
                    "passed": False,
                    "error_code": error.code,
                    "elapsed_ms": round((monotonic() - started) * 1000),
                }
            )
            continue
        elapsed_ms = round((monotonic() - started) * 1000)
        status = response["answer_status"]
        text = response["assistant_text"]
        tool_steps = [step for step in run.steps if step["stage"] == "tool"]
        if name == agent_suite.EXCEL:
            expected = status in {"answered", "partial"} and agent_suite.condition_answer(
                text, citations
            )
            expected = expected and any(step["disposition"] == "executed" for step in tool_steps)
        else:
            expected = status == "insufficient_evidence" and not citations and "证据不足" in text
        cases.append(
            {
                "id": name,
                "passed": expected and all(row["valid"] for row in citations),
                "answer_status": status,
                "answer": text,
                "citations": citations,
                "tool_steps": tool_steps,
                "elapsed_ms": elapsed_ms,
            }
        )
    return cases


def evaluate_agent(settings, repository, workspace, *, controlled):
    _validate_isolation(repository)
    fixed_hashes = agent_suite.EXPECTED_HASHES
    model = LocalEmbedding()
    documents = {
        name: _publish_agent_sample(repository, model, workspace, name, digest)
        for name, digest in fixed_hashes.items()
    }
    provider = _FixedAgent() if controlled else DeepSeekAgent(settings)
    cases = asyncio.run(_agent_cases(repository, provider, documents))
    return jsonable_encoder(
        {
            "execution_status": "failed"
            if any(case.get("error_code") for case in cases)
            else "succeeded",
            "fixtures": {"samples": fixed_hashes},
            "models": _models(model, settings, controlled, lane="agent"),
            "cases": cases,
        }
    )
