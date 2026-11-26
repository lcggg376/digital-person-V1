"""Check Agent Harness through public interfaces using two fixed synthetic documents."""

import argparse
import hashlib
import json
import logging
import subprocess
import sys
import wave
from contextlib import contextmanager
from importlib.metadata import version
from io import BytesIO
from math import ceil
from pathlib import Path
from time import monotonic
from urllib.parse import urlsplit
from uuid import UUID, uuid4

PROJECT = Path(__file__).resolve().parents[1]
FIXTURES = PROJECT / "scripts/fixtures/agent-harness-v3-1"
EXPECTED_HASHES = {
    "excel-conditional-sum.md": "7d55558b96bb176bc721f880b8a74738b54436550a6c5bfd23c87b958a3201eb",
    "spreadsheet-archive.md": "eaa367096472324ef2f444f009b9e203516cadbecd743162ee5a47d42bbc6366",
}
EXCEL, ARCHIVE = EXPECTED_HASHES
QUESTION = "只依据所选资料。复制分类求和公式后，类别条件怎么固定？"
AGENT_LOG = "uvicorn.error.agent_harness"
KNOWLEDGE_LOG = "uvicorn.error.knowledge"
AGENT_EVENT = (
    "agent_turn turn_id=%s operation_id=%s path=agent step=%s index=%s name=%s "
    "elapsed_ms=%d status=%s remaining=%d"
)
LEGACY_EVENT = (
    "knowledge_generation turn_id=%s mode=%s candidates=%d verified_citations=%d "
    "elapsed_ms=%d outcome=%s"
)
DELIVERY_EVENT = "knowledge_delivery turn_id=%s state=%s"
SERVICE_FAILURES = {
    "AGENT_EMPTY_ANSWER",
    "AGENT_PROTOCOL_ERROR",
    "CONFIG_MISSING",
    "KNOWLEDGE_BUSY",
    "KNOWLEDGE_STORAGE",
    "KNOWLEDGE_TIMEOUT",
    "KNOWLEDGE_UNAVAILABLE",
    "KNOWLEDGE_VECTOR_UNAVAILABLE",
    "RATE_LIMITED",
    "TOOL_TIMEOUT",
    "TOOL_UNAVAILABLE",
    "TRANSPORT_TIMEOUT",
    "TURN_TIMEOUT",
    "UPSTREAM_AUTH",
    "UPSTREAM_ERROR",
    "UPSTREAM_INVALID",
    "UPSTREAM_NETWORK",
    "UPSTREAM_TIMEOUT",
}
STATUSES = SERVICE_FAILURES | {
    "EVIDENCE_LIMIT",
    "INVALID_ARGUMENT",
    "LEARNING_CONFLICT",
    "LEARNING_NOT_FOUND",
    "SCOPE_INVALID",
    "TOOL_LIMIT",
    "TOOL_NOT_ALLOWED",
    "TURN_CANCELLED",
    "answered",
    "cancelled",
    "clarification",
    "empty",
    "error",
    "insufficient_evidence",
    "late_discarded",
    "ok",
    "partial",
    "published",
    "ready",
    "uncovered",
}


class Diagnostics(logging.Handler):
    def __init__(self):
        super().__init__()
        self.events = []
        self.legacy_turn = None
        self.legacy_first = {}

    def emit(self, record):
        args = record.args
        if not isinstance(args, tuple):
            return
        if record.name == AGENT_LOG and record.msg == AGENT_EVENT and len(args) == 8:
            turn, operation, step, index, name, elapsed, status, remaining = args
            if step not in ("work_order", "model", "tool", "verify", "terminal"):
                return
            event = {"path": "agent", "step": step}
            if name in ("search_material", "read_source"):
                event["tool"] = name
            if isinstance(operation, UUID):
                event["operation_id"] = str(operation)
            event.update(
                (key, value)
                for key, value in (("index", index), ("remaining", remaining))
                if type(value) is int and value >= 0
            )
        elif record.name == KNOWLEDGE_LOG and record.msg == LEGACY_EVENT and len(args) == 6:
            turn, mode, candidates, verified, elapsed, status = args
            event = {"path": "legacy", "step": "terminal"}
            if mode in ("keyword", "vector", "hybrid"):
                event["mode"] = mode
            event.update(
                (key, value)
                for key, value in (("candidates", candidates), ("verified_citations", verified))
                if type(value) is int and value >= 0
            )
        elif record.name == KNOWLEDGE_LOG and record.msg == DELIVERY_EVENT and len(args) == 2:
            turn, status = args
            elapsed = None
            event = {"step": "delivery"}
        else:
            return
        try:
            event["turn_id"] = str(UUID(str(turn)))
        except ValueError:
            return
        event["status"] = status if isinstance(status, str) and status in STATUSES else "other"
        if type(elapsed) is int and elapsed >= 0:
            event["elapsed_ms"] = elapsed
        self.events.append(event)


@contextmanager
def capture_diagnostics(mimo):
    diagnostics = Diagnostics()
    tracked = [
        (logging.getLogger(name), logging.getLogger(name).level)
        for name in (AGENT_LOG, KNOWLEDGE_LOG)
    ]
    original = mimo.call

    async def timed(*args, **kwargs):
        turn, started = diagnostics.legacy_turn, monotonic()
        try:
            return await original(*args, **kwargs)
        finally:
            if turn:
                diagnostics.legacy_first.setdefault(turn, round((monotonic() - started) * 1000))

    for logger, _ in tracked:
        logger.addHandler(diagnostics)
        logger.setLevel(logging.INFO)
    mimo.call = timed
    try:
        yield diagnostics
    finally:
        mimo.call = original
        for logger, level in tracked:
            logger.removeHandler(diagnostics)
            logger.setLevel(level)
        diagnostics.close()


def share(count, sample_size):
    return {
        "count": count,
        "sample_size": sample_size,
        "fraction": count / sample_size if sample_size else None,
    }


def timings(samples):
    values = sorted(item for item in samples if item is not None)
    return {
        "samples_ms": values,
        "sample_size": len(values),
        "p95_ms": values[ceil(len(values) * 0.95) - 1] if values else None,
    }


def diagnostic_report(diagnostics, results):
    groups = {}
    for phase, rows in results.items():
        identifiers = {item.get("turn_id") or item.get("operation_id") for item in rows}
        events = [event for event in diagnostics.events if event["turn_id"] in identifiers]
        first_model = {
            event["turn_id"]: event["elapsed_ms"]
            for event in events
            if event["step"] == "model" and event.get("index") == 1 and "elapsed_ms" in event
        }
        first_model.update(
            (turn, elapsed)
            for turn, elapsed in diagnostics.legacy_first.items()
            if turn in identifiers
        )
        terminals = [event for event in events if event["step"] == "terminal"]
        agent_turns = [event for event in terminals if event["path"] == "agent"]
        tool_attempts = [
            event
            for event in events
            if event["step"] == "tool" and event["status"] not in ("TOOL_LIMIT", "late_discarded")
        ]
        groups[phase] = {
            "turn_sample_size": len(rows),
            "first_model_elapsed": timings(first_model.values()),
            "turn_elapsed": timings(item.get("elapsed_ms") for item in rows),
            "tool_timeout": share(
                sum(e["status"] == "TOOL_TIMEOUT" for e in tool_attempts), len(tool_attempts)
            ),
            "tool_budget_exhausted": share(
                sum(e.get("remaining") == 0 for e in agent_turns), len(agent_turns)
            ),
            "insufficient_evidence": share(
                sum(e["status"] in ("uncovered", "insufficient_evidence") for e in terminals),
                len(rows),
            ),
            "knowledge_unavailable": share(
                sum(row.get("error_code") == "KNOWLEDGE_UNAVAILABLE" for row in rows), len(rows)
            ),
            "service_failure": share(
                sum(
                    row.get("error_code") in SERVICE_FAILURES or row.get("http_status", 0) >= 500
                    for row in rows
                ),
                len(rows),
            ),
            "events": events,
        }
    return {
        "sample_note": "固定自编样本量很小，最近秩 P95 仅描述本次样本。",
        "first_model_timing": "首个模型请求的往返耗时，以毫秒计。",
        "phases": groups,
    }


def payload(response):
    try:
        value = response.json()
    except ValueError:
        return {}
    return value if isinstance(value, dict) else {}


def import_material(client, worker, name, raw):
    upload = client.post(
        "/api/v1/knowledge/documents",
        data={"requestId": str(uuid4())},
        files={"file": (name, raw, "text/markdown")},
    )
    if upload.status_code != 201:
        raise ValueError(f"固定自编资料上传失败，HTTP {upload.status_code}")
    identity = payload(upload)["id"]
    if not worker.run_once():
        raise ValueError("固定自编资料未被本机处理器领取")
    document = payload(client.get(f"/api/v1/knowledge/documents/{identity}"))
    if document.get("status") != "ready" or not document.get("active_parse_version"):
        raise ValueError("固定自编资料未完成本机入库")
    return {"document_id": identity, "parse_version": document["active_parse_version"]}


def check_citation(client, source, wanted):
    result = {
        field: source.get(field)
        for field in (
            "document_id",
            "parse_version",
            "block_id",
            "locator",
            "start_offset",
            "end_offset",
        )
    }
    if any(result[field] != wanted[field] for field in wanted) or not result["block_id"]:
        return {**result, "valid": False, "condition_rule": False}
    actual = client.get(
        f"/api/v1/knowledge/documents/{wanted['document_id']}/content",
        params={"blockId": result["block_id"], "parseVersion": wanted["parse_version"], "limit": 1},
    )
    rows = payload(actual).get("items", [])
    block = rows[0] if actual.status_code == 200 and rows else {}
    block_text = block.get("text", "")
    start, end = result["start_offset"], result["end_offset"]
    valid = (
        block.get("id") == result["block_id"]
        and type(start) is int
        and type(end) is int
        and 0 <= start < end <= len(block_text)
    )
    quote = block_text[start:end] if valid else ""
    return {
        **result,
        "quote": quote,
        "valid": valid,
        "condition_rule": valid
        and (result["locator"] or {}).get("paragraph") == 2
        and "$D$2" in quote,
    }


def condition_answer(answer, citations):
    return (
        isinstance(answer, str)
        and "$D$2" in answer.replace(r"\$", "$")
        and any(source["condition_rule"] for source in citations)
    )


def ask(client, name, scope, agent, diagnostics):
    turn_id = str(uuid4())
    diagnostics.legacy_turn = turn_id if not agent else None
    started = monotonic()
    try:
        response = client.post(
            "/api/v1/chat/respond",
            json={
                "conversation_id": str(uuid4()),
                "turn_id": turn_id,
                "user_text": QUESTION,
                "scope": {"documents": [scope]},
                "history": [],
            },
        )
    finally:
        diagnostics.legacy_turn = None
    elapsed = round((monotonic() - started) * 1000)
    data = payload(response)
    citations = [check_citation(client, source, scope) for source in data.get("citations", [])]
    answer = data.get("assistant_text", "")
    statuses = {"answered", "partial"} if name == EXCEL else {"insufficient_evidence"}
    status_matches = (
        (data.get("answer_status") in statuses) if agent else ("answer_status" not in data)
    )
    if name == EXCEL:
        expected = condition_answer(answer, citations)
    else:
        expected = isinstance(answer, str) and "证据不足" in answer and not citations
    return {
        "turn_id": turn_id,
        "fixture": name,
        "http_status": response.status_code,
        "answer_status": data.get("answer_status"),
        "assistant_text": answer,
        "speech_text": data.get("speech_text"),
        "citations": citations,
        "error_code": data.get("error", {}).get("code"),
        "elapsed_ms": elapsed,
        "passed": response.status_code == 200
        and expected
        and status_matches
        and all(source["valid"] for source in citations)
        and (not agent or elapsed <= 90_000),
    }


def ask_voice(client, app, scope):
    from app.realtime import HEADER

    class Capture:
        def push(self, data):
            return "end", b"controlled local input"

    buffer = BytesIO()
    with wave.open(buffer, "wb") as wav:
        wav.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
        wav.writeframes(b"\0" * 1024)
    audio, spoken = buffer.getvalue(), []

    async def transcribe(_):
        return QUESTION

    async def synthesize(text):
        spoken.append(text)
        return audio

    app.state.voice_factory = Capture
    app.state.mimo.transcribe = transcribe
    app.state.mimo.synthesize = synthesize
    conversation, turn = str(uuid4()), str(uuid4())
    events, output_audio = {}, bytearray()
    elapsed = None
    with client.websocket_connect("/api/v1/realtime") as socket:

        def send(event, seq, *, session=None, turn_id=None, details=None):
            socket.send_json(
                {
                    "version": 1,
                    "event": event,
                    "conversation_id": conversation,
                    "session_id": session,
                    "turn_id": turn_id,
                    "command_id": str(uuid4()),
                    "seq": seq,
                    "payload": details or {},
                }
            )

        send("session.init", 1, details={"capabilities": ["document_qa"]})
        ready = socket.receive_json()
        if (
            ready["event"] != "session.ready"
            or "document_qa" not in ready["payload"]["capabilities"]
        ):
            raise ValueError("桌面语音未协商资料问答能力")
        session = ready["session_id"]
        send(
            "voice.start",
            2,
            session=session,
            turn_id=turn,
            details={"scope": {"documents": [scope]}},
        )
        started = monotonic()
        if socket.receive_json()["event"] != "capture.resume":
            raise ValueError("桌面语音未进入录音状态")
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + b"\0" * 1024)
        for _ in range(24):
            packet = socket.receive()
            if frame := packet.get("bytes"):
                magic, identity, segment, _, length = HEADER.unpack(frame[: HEADER.size])
                sound = frame[HEADER.size :]
                if (magic, identity, segment, length) != (b"DP01", UUID(turn).bytes, 1, len(sound)):
                    raise ValueError("公开语音帧与回合不匹配")
                output_audio.extend(sound)
                continue
            event = json.loads(packet["text"])
            name = event["event"]
            if event["turn_id"] != turn or name in events:
                raise ValueError("公开语音事件与回合不匹配")
            events[name] = event["payload"]
            if name == "llm.done":
                elapsed = round((monotonic() - started) * 1000)
            elif name == "tts.done":
                send("playback.finished", 3, session=session, turn_id=turn)
            elif name in {"turn.completed", "turn.error"}:
                break

    result = events.get("llm.done", {})
    citations = [check_citation(client, item, scope) for item in result.get("citations", [])]
    spoken_text = result.get("speech_text")
    return {
        "turn_id": turn,
        "fixture": EXCEL,
        "answer_status": result.get("answer_status"),
        "assistant_text": result.get("text"),
        "spoken_text": spoken_text,
        "citations": citations,
        "events": list(events),
        "wav_bytes": len(output_audio),
        "error_code": events.get("turn.error", {}).get("code"),
        "elapsed_ms": elapsed,
        "passed": events.get("asr.final", {}).get("text") == QUESTION
        and "turn.completed" in events
        and result.get("answer_status") == "answered"
        and condition_answer(result.get("text", ""), citations)
        and all(item["valid"] for item in citations)
        and bool(spoken_text)
        and "《" not in spoken_text
        and spoken == [spoken_text] == [events.get("tts.segment_start", {}).get("text")]
        and output_audio == audio
        and elapsed is not None
        and elapsed <= 90_000,
    }


def ask_study(client, app, repository, scope):
    from app.knowledge.learning_store import LearningStore
    from app.learning.deepseek import DeepSeekGrader
    from app.learning.service import LearningService

    prep_steps = []

    class LocalPreparation(DeepSeekGrader):
        async def request_json(self, instruction, data, **kwargs):
            if "summary" in instruction:
                prep_steps.append("summary")
                return {"summary": "资料介绍分类求和、固定筛选条件及复核原始金额。"}
            if "readings" in instruction:
                prep_steps.append("plan")
                source = next(item for item in data["evidence"] if "$D$2" in item["text"])
                return {
                    "readings": [
                        {
                            "title": "复制公式时固定筛选条件",
                            "goal": "识别需要固定的筛选条件",
                            "check": "说明向下复制时类别条件如何保留",
                            "text": "阅读绝对引用固定行与列的示例。",
                            "evidence_id": source["id"],
                            "quote": source["text"],
                        }
                    ]
                }
            if '"supported"' in instruction:
                prep_steps.append("verify_plan")
                return {"supported": [True] * len(data["items"])}
            raise ValueError("本机准备桩仅处理摘要和学习规划")

    state = app.state
    state.learning_service = LearningService(
        LearningStore(repository),
        state.mimo,
        state.qa_registry,
        grader=LocalPreparation(state.settings),
        harness_state=state,
    )
    root = "/api/v1/learning"
    opening = client.post(
        root + "/whole-documents",
        json={"rules_version": "2.8", "scope": {"documents": [scope]}},
    )
    if not opening.is_success:
        raise ValueError(f"V2.8 学习单元打开失败，HTTP {opening.status_code}")
    record = payload(opening)["record"]
    path = root + f"/records/{record['id']}"
    for action in ("document-summary", "document-plan"):
        prepared = client.post(
            path + "/actions",
            json={"action": action, "revision": record["revision"], "operation_id": str(uuid4())},
        )
        if not prepared.is_success:
            raise ValueError(f"V2.8 本机学习准备失败，{action} HTTP {prepared.status_code}")
        record = payload(prepared)["record"]
    if record["state"]["phase"] != "study":
        raise ValueError("V2.8 学习准备未进入自学阶段")
    operation_id = str(uuid4())
    started = monotonic()
    response = client.post(
        path + "/actions",
        json={
            "action": "document-ask",
            "revision": record["revision"],
            "operation_id": operation_id,
            "conversation_id": str(uuid4()),
            "text": QUESTION,
        },
    )
    elapsed = round((monotonic() - started) * 1000)
    data = payload(response)
    reply = data.get("message", {})
    citations = [check_citation(client, item, scope) for item in reply.get("citations", [])]
    same_record = record == data.get("record") == payload(client.get(path))
    return {
        "operation_id": operation_id,
        "fixture": EXCEL,
        "record_id": record["id"],
        "phase": record["state"]["phase"],
        "revision": record["revision"],
        "unchanged": same_record,
        "preparation_steps": prep_steps,
        "http_status": response.status_code,
        "answer_status": reply.get("answer_status"),
        "assistant_text": reply.get("assistant_text"),
        "citations": citations,
        "error_code": data.get("error", {}).get("code"),
        "elapsed_ms": elapsed,
        "passed": response.status_code == 200
        and same_record
        and reply.get("answer_status") == "answered"
        and condition_answer(reply.get("assistant_text", ""), citations)
        and all(item["valid"] for item in citations)
        and elapsed <= 90_000,
    }


def run(settings, fixtures, output, mode):
    from app.knowledge.api import KnowledgeService
    from app.knowledge.files import KnowledgeFiles
    from app.knowledge.repository import KnowledgeRepository, project_connection
    from app.knowledge.worker import DocumentWorker
    from app.main import create_app
    from fastapi.testclient import TestClient

    identity = uuid4().hex
    repository = KnowledgeRepository(project_connection(), schema=f"knowledge_test_{identity}")
    repository.migrate()
    try:
        service = KnowledgeService(repository, KnowledgeFiles(output / f"files-{identity}"))
        worker = DocumentWorker(repository, service.files)
        app = create_app(settings)
        app.state.knowledge_service = service
        with (
            capture_diagnostics(app.state.mimo) as diagnostics,
            TestClient(app, raise_server_exceptions=False) as client,
        ):
            if mode in {"real-ws", "real-study"}:
                settings.agent_scoped_qa_enabled = mode == "real-ws"
                settings.agent_study_qa_enabled = mode == "real-study"
                scope = import_material(client, worker, EXCEL, fixtures[EXCEL])
                result = (
                    ask_voice(client, app, scope)
                    if mode == "real-ws"
                    else ask_study(client, app, repository, scope)
                )
                scopes, results = {EXCEL: scope}, {mode.replace("-", "_"): [result]}
            else:
                scopes = {
                    name: import_material(client, worker, name, raw)
                    for name, raw in fixtures.items()
                }
                results = {}
                for phase, agent, names in (
                    ("legacy_baseline", False, (EXCEL, ARCHIVE)),
                    ("new_dispatch", True, (EXCEL, ARCHIVE)),
                    ("rolled_back", False, (EXCEL,)),
                ):
                    settings.agent_scoped_qa_enabled = agent
                    results[phase] = [
                        ask(client, name, scopes[name], agent, diagnostics) for name in names
                    ]
        return {
            "scopes": scopes,
            "results": results,
            "diagnostics": diagnostic_report(diagnostics, results),
        }
    finally:
        repository.drop_test_schema()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("fixtures", "real-http", "real-ws", "real-study"))
    args = parser.parse_args()
    fixtures = {
        name: (FIXTURES / name).read_bytes().replace(b"\r\n", b"\n") for name in EXPECTED_HASHES
    }
    fingerprints = {name: hashlib.sha256(raw).hexdigest() for name, raw in fixtures.items()}
    if fingerprints != EXPECTED_HASHES:
        parser.error("自编验收资料与锁定版本不符")
    if args.mode == "fixtures":
        print("已核对两份自编资料的锁定版本")
        return 0

    sys.path.insert(0, str(PROJECT / "digital-backend"))
    from app.core.config import Settings

    settings = Settings(agent_scoped_qa_enabled=False, agent_study_qa_enabled=False)
    if not settings.mimo_api_key.get_secret_value().strip():
        parser.error("DIGITAL_MIMO_API_KEY 尚未配置")
    host = urlsplit(settings.mimo_base_url).hostname
    output = PROJECT / ".cache/agent-harness-v3-1"
    output.mkdir(parents=True, exist_ok=True)
    result = run(settings, fixtures, output, args.mode)
    result.update(
        model=settings.mimo_chat_model,
        endpoint_host=host,
        sdk_version=version("openai"),
        baseline_commit=subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=PROJECT, text=True
        ).strip(),
        fixture_sha256=fingerprints,
        question=QUESTION,
    )
    diagnostics = result.pop("diagnostics")
    results = [row for group in result["results"].values() for row in group]
    passed = sum(row["passed"] for row in results)
    suffix = ""
    if passed != len(results):
        suffix = f"-incomplete-{uuid4().hex[:8]}"
    elif (output / f"{args.mode}.json").exists():
        suffix = f"-rerun-{uuid4().hex[:8]}"
    report = output / f"{args.mode}{suffix}.json"
    diagnostics_path = output / f"{args.mode}{suffix}-diagnostics.json"
    report.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    diagnostics_path.write_text(
        json.dumps(diagnostics, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    print(f"{args.mode} {passed}/{len(results)} · {report}")
    print(f"诊断 · {diagnostics_path}")
    return int(passed != len(results))


if __name__ == "__main__":
    sys.exit(main())
