import asyncio
import json
import threading
from types import SimpleNamespace
from uuid import uuid4

import pytest

from app.demo import DemoError
from app.knowledge import organization_worker
from app.knowledge.organization_generation import (
    Evidence,
    Fact,
    _condense,
    _extract,
    _passages,
    _relations,
    _request,
    _source_claims,
    _synthesize,
    _verify,
    generate,
    generate_full_document,
    plan_full_document,
)
from app.knowledge.organization_worker import OrganizationWorker
from app.knowledge.repository import KnowledgeError


class Mimo:
    settings = SimpleNamespace(deepseek_model="test")

    def __init__(self, **overrides):
        self.calls = []
        self.overrides = overrides

    async def call(self, body):
        assert body["thinking"] == {"type": "disabled"}
        assert body["temperature"] == 0.2
        request = json.loads(body["messages"][1]["content"])
        self.calls.append(request)
        handlers = {
            "extract": extract,
            "condense": condense,
            "synthesize": synthesize,
            "relations": lambda _: {"relations": []},
            "extract_verify": lambda data: {
                "supported": {item["id"]: True for item in data["items"]}
            },
            "classification": lambda _: {
                "subject": "数学",
                "course": "",
                "topic": "优化方法",
                "facts": ["F1"],
            },
            "verify": lambda data: {"supported": {item["id"]: True for item in data["items"]}},
        }
        handlers.update(self.overrides)
        output = handlers[request["stage"]](request)
        return {"choices": [{"finish_reason": "stop", "message": {"content": json.dumps(output)}}]}

    @staticmethod
    def message(response):
        return response["choices"][0]["message"]


def extract(data):
    result = []
    for passage in data["passages"][:8]:
        quote = passage["text"][:40]
        result.append(
            {
                "topic": "梯度下降",
                "text": quote,
                "sources": [{"id": passage["id"], "quote": quote}],
            }
        )
    return {"facts": result}


def condense(data):
    return {"keep": [fact["id"] for fact in data["facts"][:8]]}


def synthesize(data):
    chapter = "C1" if data["make_chapters"] else None
    parts = [{"text": fact["text"], "facts": [fact["id"]]} for fact in data["facts"][:3]]
    items = [
        {"id": "P1", "kind": "point", "title": "梯度下降", "chapter": chapter, "parts": parts},
    ]
    if data["make_summary"]:
        items.insert(
            0,
            {
                "id": "S1",
                "kind": "summary",
                "title": "概要",
                "chapter": chapter,
                "parts": parts[:1],
            },
        )
    if chapter:
        items.insert(
            0,
            {"id": chapter, "kind": "chapter", "title": "优化", "chapter": None, "parts": parts},
        )
    return {"items": items}


def block(text, *, chapter=None, ordinal=1):
    return {
        "id": uuid4(),
        "text": text,
        "locator": {"kind": "md", "block": ordinal},
        "chapter_id": chapter,
    }


def full_data(rows, *chapters):
    return {
        "blocks": rows,
        "chapters": [{"id": title, "title": title, "available": True} for title in chapters],
        "chapter_id": None,
    }


def run_full(mimo, data):
    batches, reports = plan_full_document(data), []

    async def report(item):
        reports.append(item)

    results = asyncio.run(generate_full_document(mimo, data, batches, on_batch=report))
    return results, reports


def test_full_plan_preserves_order_and_original_offsets_with_images():
    long_text = "未" * 3400
    rows = [
        block("前言[图片：内嵌一]说明"),
        block("父章正文", chapter="父章"),
        block("[图片：独立]", chapter="父章"),
        block(long_text + "[图片：内嵌二]子章尾", chapter="子章"),
        block("回到父章", chapter="父章"),
        block("末尾正文"),
    ]
    batches = plan_full_document(full_data(rows, "父章", "子章"))
    assert [batch["chapter_id"] for batch in batches] == [None, "父章", "子章", "父章", None]
    assert [batch["chapter_number"] for batch in batches] == [1, 1, 1, 2, 2]
    assert [batch["number"] for batch in batches] == [1, 2, 3, 4, 5]
    source_by_id = {str(row["id"]): row for row in rows}
    passages = [source for batch in batches for source in batch["passages"]]
    for source in passages:
        row = source_by_id[source["block_id"]]
        assert source["text"] == row["text"][source["start_offset"] : source["end_offset"]]
        assert source["locator"] == row["locator"]
        assert "图片" not in source["text"]
    covered = {
        offset
        for source in batches[2]["passages"]
        for offset in range(source["start_offset"], source["end_offset"])
    }
    assert set(range(len(long_text))).issubset(covered)
    assert [source["text"] for source in batches[0]["passages"]] == ["前言", "说明"]
    assert passages[-1]["text"] == "末尾正文"


@pytest.mark.parametrize(
    ("field", "expected"),
    [
        (None, None),
        ("facts", "抽取事实数为 25 条，上限为 24 条"),
        ("quotes", "事实引用的原文摘录数为 13 段，上限为 12 段"),
        ("fact_text", "事实文字长度为 513 字符，上限为 512 字符"),
        ("quote_text", "原文摘录长度为 513 字符，上限为 512 字符"),
        ("quote_total", "事实摘录总长度为 3073 字符，上限为 3072 字符"),
        ("suggestions", "整理建议数为 49 条，上限为 48 条"),
        ("parts", "建议表述数为 13 段，上限为 12 段"),
        ("part_facts", "引用了 13 个事实，上限为 12 个"),
        ("part_text", "表述长度为 601 字符，上限为 600 字符"),
    ],
)
def test_full_document_limits_accept_boundaries_and_report_exact_overflow(field, expected):
    def extract_at_limit(data):
        source = data["passages"][0]["id"]
        quotes = ["证" * 512] + [str(index) + "证" * 231 for index in range(10)] + ["证" * 240]
        if field == "quotes":
            quotes.append("证")
        elif field == "quote_text":
            quotes[0] += "证"
        elif field == "quote_total":
            quotes[-1] += "证"
        facts = [
            {
                "topic": f"事实{index}",
                "text": "证" * (512 + (field == "fact_text")),
                "sources": [{"id": source, "quote": quote} for quote in quotes],
            }
            for index in range(24 + (field == "facts"))
        ]
        return {"facts": facts}

    def synthesize_at_limit(data):
        references = [fact["id"] for fact in data["facts"][: 12 + (field == "part_facts")]]
        part = {"facts": references, "text": "证" * (600 + (field == "part_text"))}
        summary = {"id": "S1", "kind": "summary", "title": "概要", "chapter": None, "parts": [part]}
        points = [
            {
                "id": f"P{index}",
                "kind": "point",
                "title": f"主题{index}",
                "chapter": None,
                "parts": [part] * (12 + (field == "parts")) if index == 0 else [part],
            }
            for index in range(47 + (field == "suggestions"))
        ]
        return {"items": [summary, *points]}

    text = "证" * 540 + "".join(str(index) + "证" * 231 for index in range(10))
    data = full_data([block(text, chapter="第一章")], "第一章")
    mimo = Mimo(
        extract=extract_at_limit, synthesize=synthesize_at_limit, classification=lambda _: {}
    )
    results, reports = run_full(mimo, data)
    assert len(reports) == 1
    if expected:
        assert not results
        assert reports[0]["status"] == "incomplete"
        assert reports[0]["reason"] == expected
    else:
        assert reports[0]["status"] == "completed"
        assert len(results) == 48
        point = next(item for item in results if item["title"] == "主题0")
        assert [len(part) for part in point["body"].splitlines()] == [600] * 12


def test_full_document_continues_after_timeout_and_invalid_verdict_without_retry():
    rows = [block(text, chapter=text) for text in ("先超时", "核对格式错", "文末正文")]

    def extract_once(data):
        if data["passages"][0]["text"] == "先超时":
            raise DemoError("UPSTREAM_TIMEOUT", "请求超时", 504, True)
        return extract(data)

    def verify_once(data):
        if any(value["claim"] == "核对格式错" for value in data["items"]):
            return {"supported": {}}
        return {"supported": dict.fromkeys((item["id"] for item in data["items"]), False)}

    mimo = Mimo(extract=extract_once, verify=verify_once)
    results, reports = run_full(mimo, full_data(rows, *(row["chapter_id"] for row in rows)))
    assert [item["status"] for item in reports] == ["incomplete", "incomplete", "completed"]
    assert [item.get("stage") for item in reports] == ["抽取事实", "核对建议", None]
    assert reports[0]["reason"] == "DeepSeek 请求超时"
    assert reports[0]["sources"][0]["block_id"] == str(rows[0]["id"])
    assert all(item["verification_status"] == "unverified" for item in results)
    assert len(results) == 3
    assert [call["stage"] for call in mimo.calls].count("extract") == 3
    assert [call["stage"] for call in mimo.calls].count("verify") == 2


@pytest.mark.parametrize("invalid", ["\x00", "\ud800"])
def test_full_document_rejects_unstorable_text_within_its_batch(invalid):
    def generate_title(data):
        result = synthesize(data)
        if data["facts"][0]["text"] == "首章":
            result["items"][-1]["title"] += invalid
        return result

    rows = [block(title, chapter=title) for title in ("首章", "末章")]
    results, reports = run_full(Mimo(synthesize=generate_title), full_data(rows, "首章", "末章"))
    assert reports[0]["reason"] == "包含无效文字字符"
    assert reports[0]["stage"] == "生成建议"
    assert reports[1]["status"] == "completed"
    assert results


def test_full_document_merges_identical_suggestions_with_distinct_original_sources():
    rows = [
        block("相同陈述", chapter="父章"),
        block("[图片：排除图]", chapter="子章"),
        block("相同陈述", chapter="父章"),
    ]
    results, reports = run_full(Mimo(), full_data(rows, "父章", "子章"))
    assert len(reports) == 2
    assert [item["kind"] for item in results] == ["summary", "point", "classification"]
    assert all(
        {source["block_id"] for source in item["sources"]}
        == {str(rows[0]["id"]), str(rows[2]["id"])}
        for item in results
    )


def test_full_document_omits_relation_between_points_sharing_one_review_identity():
    def two_chapters(_):
        parts = [{"text": "同一条原文", "facts": ["F1"]}]
        items = []
        for index in (1, 2):
            items.extend(
                [
                    {
                        "id": f"C{index}",
                        "kind": "chapter",
                        "title": f"主题{index}",
                        "chapter": None,
                        "parts": parts,
                    },
                    {
                        "id": f"S{index}",
                        "kind": "summary",
                        "title": "概要",
                        "chapter": f"C{index}",
                        "parts": parts,
                    },
                    {
                        "id": f"P{index}",
                        "kind": "point",
                        "title": "同一知识点",
                        "chapter": f"C{index}",
                        "parts": parts,
                    },
                ]
            )
        return {"items": items}

    def relate(_):
        return {
            "relations": [
                {
                    "from": "P1",
                    "to": "P2",
                    "type": "related",
                    "title": "关系",
                    "parts": [{"text": "同一条原文", "facts": ["F1"]}],
                }
            ]
        }

    mimo = Mimo(synthesize=two_chapters, relations=relate)
    results, reports = run_full(mimo, full_data([block("同一条原文")]))
    assert reports[0]["status"] == "completed"
    assert sum(item["kind"] == "point" for item in results) == 2
    assert all(item["kind"] != "relation" for item in results)


def test_full_worker_records_plan_and_failures_before_publishing():
    job_id = uuid4()
    rows = [block(title, chapter=title) for title in ("首章", "末章")]
    events = []

    def check_job(identity, owner):
        assert identity == job_id and owner == worker.owner

    def record(identity, owner, batch, *, total_batches):
        check_job(identity, owner)
        assert total_batches == 2
        events.append(batch["status"] if batch else "planned")

    def publish(identity, owner, suggestions, *, batch_report):
        check_job(identity, owner)
        assert batch_report == {"total_batches": 2}
        assert suggestions
        assert all(
            source["block_id"] == str(rows[-1]["id"])
            for suggestion in suggestions
            for source in suggestion["sources"]
        )
        events.append("published")

    def extract_one(data):
        if data["passages"][0]["text"] == "首章":
            return {"facts": "invalid"}
        return extract(data)

    store = SimpleNamespace(
        claim=lambda _: {"id": job_id},
        read_input=lambda *_: full_data(rows, "首章", "末章"),
        heartbeat=check_job,
        record_batch=record,
        publish=publish,
    )
    worker = OrganizationWorker(store, Mimo(extract=extract_one))
    assert asyncio.run(worker.run_once())
    assert events == ["planned", "incomplete", "completed", "published"]


def test_worker_cancels_in_flight_model_when_stop_revokes_lease(monkeypatch):
    monkeypatch.setattr(organization_worker, "HEARTBEAT_SECONDS", 0.01)
    job_id = uuid4()
    rows = [block("合成示例", chapter="首章"), block("末章示例", chapter="末章")]
    records, calls = [], []
    request_in_flight = threading.Event()

    class BlockingMimo(Mimo):
        async def call(self, body):
            calls.append(json.loads(body["messages"][1]["content"])["stage"])
            request_in_flight.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                calls.append("cancelled")
                raise

    def heartbeat(*_):
        if request_in_flight.is_set():
            raise KnowledgeError("ORGANIZATION_JOB_INACTIVE", "整理任务已结束", 409)

    def unexpected(*_, **__):
        pytest.fail("Stopping must not publish or overwrite the job status")

    store = SimpleNamespace(
        claim=lambda _: {"id": job_id},
        read_input=lambda *_: full_data(rows, "首章", "末章"),
        heartbeat=heartbeat,
        record_batch=lambda *args, **kwargs: records.append((args[2], kwargs["total_batches"])),
        fail=unexpected,
        publish=unexpected,
    )

    async def run():
        return await asyncio.wait_for(OrganizationWorker(store, BlockingMimo()).run_once(), 2)

    assert asyncio.run(run())
    assert calls == ["extract", "cancelled"]
    assert records == [(None, 2)]


def test_organization_skips_only_pure_image_placeholders():
    image_only = block("  [图片：图示]  \n[图片：另一张图]  ")
    mixed = block("这是说明文字。[图片：示意图]")
    ordinary = block("这是另一段正文。")
    passages = list(_passages([image_only, mixed, ordinary]))
    assert [p["block_id"] for p in passages] == [str(mixed["id"]), str(ordinary["id"])]
    assert passages[0]["text"] == mixed["text"]
    assert image_only["text"] == "  [图片：图示]  \n[图片：另一张图]  "


def test_organization_never_sends_pure_image_placeholder_to_model():
    mimo = Mimo()
    rows = [block("[图片：流程图]"), block("梯度下降用于优化。")]
    result = asyncio.run(generate(mimo, {"blocks": rows, "chapters": [], "chapter_id": None}))
    assert result
    passages = [
        p["text"] for call in mimo.calls if call["stage"] == "extract" for p in call["passages"]
    ]
    assert passages == ["梯度下降用于优化。"]


def test_only_image_document_produces_no_suggestions_or_model_calls():
    mimo = Mimo()
    with pytest.raises(DemoError, match="缺少可用正文依据"):
        asyncio.run(
            generate(
                mimo, {"blocks": [block("[图片：示意图]")], "chapters": [], "chapter_id": None}
            )
        )
    assert not mimo.calls


def test_synthesis_accepts_25_items_without_dropping_evidence(monkeypatch):
    import app.knowledge.organization_generation as module

    async def request(_mimo, _before, stage, _instructions, **_payload):
        assert stage == "synthesize"
        parts = [{"text": "原文", "facts": ["F1"]}]
        return {
            "items": [
                {"id": "S1", "kind": "summary", "title": "概要", "chapter": None, "parts": parts},
                *[
                    {
                        "id": f"P{i}",
                        "kind": "point",
                        "title": f"知识点{i}",
                        "chapter": None,
                        "parts": parts,
                    }
                    for i in range(1, 25)
                ],
            ]
        }

    monkeypatch.setattr(module, "_request", request)
    catalogue = {"F1": Fact("主题", "原文", (Evidence("b1", {}, "原文"),))}
    suggestions, assertions = asyncio.run(
        _synthesize(None, None, catalogue, "chapter", "g:", headless=False)
    )
    assert len(suggestions) == 25
    assert all(item["sources"][0]["block_id"] == "b1" for item in suggestions)
    assert len(assertions) == 49


def test_synthesis_exceeding_bounded_capacity_is_rejected(monkeypatch):
    import app.knowledge.organization_generation as module

    async def request(_mimo, _before, _stage, _instructions, **_payload):
        return {"items": [{}] * 33}

    monkeypatch.setattr(module, "_request", request)
    catalogue = {"F1": Fact("主题", "原文", (Evidence("b1", {}, "原文"),))}
    with pytest.raises(DemoError, match="结构无效"):
        asyncio.run(_synthesize(None, None, catalogue, "chapter", "g:", headless=False))


def test_missing_summary_is_repaired_after_25_points(monkeypatch):
    import app.knowledge.organization_generation as module

    async def request(_mimo, _before, stage, _instructions, **_payload):
        parts = [{"text": "原文", "facts": ["F1"]}]
        if stage == "summary":
            return {"title": "概要", "parts": parts}
        return {
            "items": [
                {
                    "id": f"P{i}",
                    "kind": "point",
                    "title": f"知识点{i}",
                    "chapter": None,
                    "parts": parts,
                }
                for i in range(1, 26)
            ]
        }

    monkeypatch.setattr(module, "_request", request)
    catalogue = {"F1": Fact("主题", "原文", (Evidence("b1", {}, "原文"),))}
    suggestions, _ = asyncio.run(
        _synthesize(None, None, catalogue, "chapter", "g:", headless=False)
    )
    assert len(suggestions) == 26
    assert sum(item["kind"] == "summary" for item in suggestions) == 1


def test_malformed_synthesis_is_retried_without_repeating_extraction():
    attempts = 0

    def flaky_synthesis(data):
        nonlocal attempts
        attempts += 1
        return {"items": "wrong shape"} if attempts == 1 else synthesize(data)

    mimo = Mimo(synthesize=flaky_synthesis)
    result = asyncio.run(
        generate(
            mimo, {"blocks": [block("梯度下降是优化方法。")], "chapters": [], "chapter_id": None}
        )
    )
    assert any(item["kind"] == "point" for item in result)
    assert [call["stage"] for call in mimo.calls].count("extract") == 1
    assert attempts == 2


def test_empty_summary_parts_retry_synthesis_without_repeating_extraction():
    attempts = 0

    def empty_then_valid(data):
        nonlocal attempts
        attempts += 1
        result = synthesize(data)
        if attempts == 1:
            next(item for item in result["items"] if item["kind"] == "summary")["parts"] = []
        return result

    mimo = Mimo(synthesize=empty_then_valid)
    result = asyncio.run(
        generate(
            mimo, {"blocks": [block("梯度下降是优化方法。")], "chapters": [], "chapter_id": None}
        )
    )
    assert attempts == 2
    assert sum(call["stage"] == "extract" for call in mimo.calls) == 1
    assert all(item["body"].strip() for item in result if item["kind"] in {"summary", "point"})


def test_repeated_empty_parts_rejected_and_logged_without_content(caplog):
    def empty(data):
        result = synthesize(data)
        next(item for item in result["items"] if item["kind"] == "point")["parts"] = []
        return result

    mimo = Mimo(synthesize=empty)
    with pytest.raises(DemoError, match="缺少可核对的表述"):
        asyncio.run(
            generate(mimo, {"blocks": [block("私密测试内容")], "chapters": [], "chapter_id": None})
        )
    assert sum(call["stage"] == "synthesize" for call in mimo.calls) == 2
    assert "organization_invalid_parts stage=synthesize value_type=list count=0" in caplog.text
    assert "私密测试内容" not in caplog.text


def test_empty_relation_parts_retry_relation_without_repeating_synthesis():
    attempts = 0

    def two_points(data):
        result = synthesize(data)
        point = result["items"][-1]
        result["items"].append({**point, "id": "P2", "title": "学习率"})
        return result

    def relation(data):
        nonlocal attempts
        attempts += 1
        return {
            "relations": [
                {
                    "title": "联系",
                    "from": "P1",
                    "to": "P2",
                    "type": "related",
                    "parts": []
                    if attempts == 1
                    else [{"text": "学习率用于优化。", "facts": ["F1"]}],
                }
            ]
        }

    mimo = Mimo(synthesize=two_points, relations=relation)
    result = asyncio.run(
        generate(mimo, {"blocks": [block("学习率用于优化。")], "chapters": [], "chapter_id": None})
    )
    assert attempts == 2
    assert sum(call["stage"] == "synthesize" for call in mimo.calls) == 1
    assert any(item["kind"] == "relation" for item in result)


def test_duplicate_summaries_merge_without_losing_claims_or_sources():
    def duplicate(data):
        result = synthesize(data)
        summary = next(item for item in result["items"] if item["kind"] == "summary")
        result["items"].append(
            {
                **summary,
                "id": "S2",
                "title": "第二个概要",
                "parts": [{"text": "学习率控制更新幅度。", "facts": ["F2"]}],
            }
        )
        return result

    rows = [block("梯度下降是优化方法。"), block("学习率控制更新幅度。")]
    mimo = Mimo(synthesize=duplicate)
    result = asyncio.run(generate(mimo, {"blocks": rows, "chapters": [], "chapter_id": None}))
    (summary,) = [item for item in result if item["kind"] == "summary"]
    assert summary["body"].splitlines() == [rows[0]["text"], "第二个概要", rows[1]["text"]]
    assert {source["block_id"] for source in summary["sources"]} == {str(row["id"]) for row in rows}
    assert next(s for s in summary["sources"] if s["block_id"] == str(rows[1]["id"]))[
        "claim_indices"
    ] == [1, 2]
    assert sum(call["stage"] == "synthesize" for call in mimo.calls) == 1
    verified = [
        item["claim"] for call in mimo.calls if call["stage"] == "verify" for item in call["items"]
    ]
    assert "第二个概要" in verified and rows[1]["text"] in verified


def test_duplicate_summary_rejects_forged_source():
    def duplicate(data):
        result = synthesize(data)
        summary = next(item for item in result["items"] if item["kind"] == "summary")
        result["items"].append(
            {**summary, "id": "S2", "parts": [{"text": "伪造", "facts": ["F999"]}]}
        )
        return result

    mimo = Mimo(synthesize=duplicate)
    with pytest.raises(DemoError, match="范围外"):
        asyncio.run(
            generate(
                mimo,
                {"blocks": [block("梯度下降是优化方法。")], "chapters": [], "chapter_id": None},
            )
        )


def test_duplicate_summary_overlong_fails_without_truncation(monkeypatch):
    import app.knowledge.organization_generation as module

    def duplicate(data):
        result = synthesize(data)
        summary = next(item for item in result["items"] if item["kind"] == "summary")
        for i in range(2, 10):
            result["items"].append(
                {**summary, "id": f"S{i}", "parts": [{"text": "长" * 320, "facts": ["F1"]}] * 6}
            )
        return result

    async def request(mimo, before_call, stage, instructions, **payload):
        return duplicate(payload)

    monkeypatch.setattr(module, "_request", request)
    catalogue = {"F1": Fact("主题", "原文", (Evidence("b1", {}, "原文"),))}
    with pytest.raises(DemoError, match="超出处理容量"):
        asyncio.run(_synthesize(None, None, catalogue, None, "g:", headless=True))


def test_merged_summary_rejects_unsupported_claim():
    def duplicate(data):
        result = synthesize(data)
        summary = next(item for item in result["items"] if item["kind"] == "summary")
        result["items"].append(
            {**summary, "id": "S2", "parts": [{"text": "无依据的说法", "facts": ["F1"]}]}
        )
        return result

    def verify(data):
        return {
            "supported": {item["id"]: item["claim"] != "无依据的说法" for item in data["items"]}
        }

    with pytest.raises(DemoError, match="未通过原文核对"):
        asyncio.run(
            generate(
                Mimo(synthesize=duplicate, verify=verify),
                {"blocks": [block("梯度下降是优化方法。")], "chapters": [], "chapter_id": None},
            )
        )


def test_synthesis_receives_original_quotes_not_only_generated_facts():
    row = block("修改 D2 中的类别后，公式会根据新条件重新计算。")
    mimo = Mimo()
    asyncio.run(generate(mimo, {"blocks": [row], "chapters": [], "chapter_id": None}))
    request = next(call for call in mimo.calls if call["stage"] == "synthesize")
    assert request["facts"][0]["quotes"] == [row["text"][:40]]


def test_rejected_chapter_is_regenerated_once_without_repeating_other_chapters():
    first, second = title("第一章"), title("第二章")
    rows = [
        block("第一章的原文内容。", chapter=first["id"]),
        block("第二章的原文内容。", chapter=second["id"]),
    ]
    attempts = []

    def draft(data):
        text = data["facts"][0]["text"]
        attempts.append(text)
        result = synthesize(data)
        if "第二章" in text and attempts.count(text) == 1:
            result["items"][-1]["parts"][0]["text"] = "原文不支持的说法"
        return result

    def verify(data):
        return {
            "supported": {item["id"]: item["claim"] != "原文不支持的说法" for item in data["items"]}
        }

    mimo = Mimo(synthesize=draft, verify=verify)
    result = asyncio.run(
        generate(mimo, {"blocks": rows, "chapters": [first, second], "chapter_id": None})
    )
    assert attempts == [rows[0]["text"], rows[1]["text"], rows[1]["text"]]
    assert all("原文不支持的说法" not in item["body"] for item in result)
    assert len([c for c in mimo.calls if c["stage"] == "extract"]) == 2


def test_chapter_regeneration_is_bounded_if_evidence_never_supports_it():
    chapter = title("章节")
    row = block("章节原文。", chapter=chapter["id"])

    def verify(data):
        return {"supported": {item["id"]: False for item in data["items"]}}

    mimo = Mimo(verify=verify)
    with pytest.raises(DemoError, match="未通过原文核对"):
        asyncio.run(generate(mimo, {"blocks": [row], "chapters": [chapter], "chapter_id": None}))
    assert [c["stage"] for c in mimo.calls].count("synthesize") == 2
    assert [c["stage"] for c in mimo.calls].count("extract") == 1


def test_cancellation_during_chapter_validation_is_not_retried():
    chapter = title("章节")
    row = block("章节原文。", chapter=chapter["id"])

    class CancelledMimo(Mimo):
        async def call(self, body):
            request = json.loads(body["messages"][1]["content"])
            if request["stage"] == "verify":
                self.calls.append(request)
                raise asyncio.CancelledError()
            return await super().call(body)

    mimo = CancelledMimo()
    with pytest.raises(asyncio.CancelledError):
        asyncio.run(generate(mimo, {"blocks": [row], "chapters": [chapter], "chapter_id": None}))
    assert [c["stage"] for c in mimo.calls].count("synthesize") == 1
    assert [c["stage"] for c in mimo.calls].count("verify") == 1


def test_invalid_relation_endpoint_is_retried_and_verified():
    attempts = 0

    def two_points(data):
        result = synthesize(data)
        point = result["items"][-1]
        result["items"].append({**point, "id": "P2", "title": "学习率"})
        return result

    def flaky_relation(data):
        nonlocal attempts
        attempts += 1
        return {
            "relations": [
                {
                    "title": "关联",
                    "from": "P1",
                    "to": "P1" if attempts == 1 else "P2",
                    "type": "related",
                    "parts": [{"text": "学习率用于优化。", "facts": ["F1"]}],
                }
            ]
        }

    mimo = Mimo(synthesize=two_points, relations=flaky_relation)
    result = asyncio.run(
        generate(mimo, {"blocks": [block("学习率用于优化。")], "chapters": [], "chapter_id": None})
    )
    assert attempts == 2
    assert any(item["kind"] == "relation" for item in result)
    assert any(call["stage"] == "verify" for call in mimo.calls)


def test_repeated_malformed_output_fails_and_does_not_skip_validation():
    mimo = Mimo(synthesize=lambda _: {"items": "invalid"})
    with pytest.raises(DemoError, match="结构无效"):
        asyncio.run(
            generate(
                mimo, {"blocks": [block("学习率用于优化。")], "chapters": [], "chapter_id": None}
            )
        )
    assert sum(call["stage"] == "synthesize" for call in mimo.calls) == 2


def test_invalid_structure_diagnostics_exclude_model_content(caplog):
    secret = "不可写入日志的样例正文"
    mimo = Mimo(synthesize=lambda _: {"items": secret})
    with pytest.raises(DemoError, match="结构无效"):
        asyncio.run(
            generate(
                mimo,
                {"blocks": [block("学习率用于优化。")], "chapters": [], "chapter_id": None},
            )
        )
    assert "stage=synthesize field=items value_type=str count=n/a" in caplog.text
    assert secret not in caplog.text


def test_invalid_text_diagnostics_exclude_document_and_model_content(caplog):
    secret = "私密内容" * 30

    def invalid_topic(data):
        result = extract(data)
        result["facts"][0]["topic"] = secret
        return result

    mimo = Mimo(extract=invalid_topic)
    with pytest.raises(DemoError, match="无效文字"):
        asyncio.run(
            generate(
                mimo,
                {"blocks": [block("学习率用于优化。")], "chapters": [], "chapter_id": None},
            )
        )
    assert (
        "organization_invalid_text stage=extract value_type=str length=120 limit=60" in caplog.text
    )
    assert secret not in caplog.text


@pytest.mark.parametrize(
    ("value", "expected"),
    [
        (None, "reason=invalid_count value_type=null count=n/a"),
        ("私密正文", "reason=invalid_count value_type=other count=n/a"),
        ([], "reason=invalid_count value_type=list count=0"),
        (["私密编号"] * 5, "reason=invalid_count value_type=list count=5"),
        (["私密编号"], "reason=invalid_reference value_type=string count=1"),
        ([{"私密正文": "私密编号"}], "reason=invalid_reference value_type=other count=1"),
    ],
)
def test_invalid_reference_diagnostics_never_include_values(value, expected, caplog):
    from app.knowledge import organization_generation as module

    token = module._current_stage.set("synthesize")
    try:
        with pytest.raises(DemoError):
            module._references(value, {"有效编号": object()}, 4)
    finally:
        module._current_stage.reset(token)
    assert f"organization_invalid_references stage=synthesize {expected}" in caplog.text
    assert "私密正文" not in caplog.text
    assert "私密编号" not in caplog.text
    assert "有效编号" not in caplog.text


def test_transient_request_retry_keeps_lease_and_returns_success(monkeypatch):
    import app.knowledge.organization_generation as module

    calls = []
    heartbeats = []

    async def transient(*args, **kwargs):
        calls.append(1)
        if len(calls) == 1:
            raise DemoError("UPSTREAM_TIMEOUT", "超时", 504, True)
        return {"facts": []}

    async def heartbeat():
        heartbeats.append(1)

    monkeypatch.setattr(module, "_call_json", transient)
    result = asyncio.run(_request(None, heartbeat, "extract", "test"))
    assert result == {"facts": []}
    assert len(calls) == len(heartbeats) == 2


def test_each_transient_error_has_one_retry_and_failure_surfaces(monkeypatch):
    import app.knowledge.organization_generation as module

    codes = iter(["UPSTREAM_NETWORK", "UPSTREAM_TIMEOUT", "UPSTREAM_NETWORK"])
    calls = []

    async def transient(*args, **kwargs):
        code = next(codes)
        calls.append(code)
        raise DemoError(code, "连接失败", 502, True)

    monkeypatch.setattr(module, "_call_json", transient)
    with pytest.raises(DemoError) as error:
        asyncio.run(_request(None, None, "extract", "test"))
    assert error.value.code == "UPSTREAM_NETWORK"
    assert calls == ["UPSTREAM_NETWORK", "UPSTREAM_TIMEOUT", "UPSTREAM_NETWORK"]


def test_synthesis_timeout_splits_one_chapter_without_losing_claims_or_sources(monkeypatch):
    import app.knowledge.organization_generation as module

    facts = [Fact("主题", str(i), (Evidence(str(i), {"block": i}, str(i)),)) for i in range(1, 13)]
    calls = []

    async def synthesize_batch(mimo, before, catalogue, chapter, prefix, *, headless):
        calls.append(len(catalogue))
        if len(catalogue) > 8:
            raise DemoError("UPSTREAM_TIMEOUT", "超时", 504, True)
        statements = [(fact.text, fact.evidence) for fact in catalogue.values()]
        return (
            [
                module._suggestion(prefix + "P1", "point", "共同主题", chapter, statements),
                module._suggestion(prefix + "S1", "summary", "概要", chapter, statements),
            ],
            module._source_claims(statements),
        )

    monkeypatch.setattr(module, "_synthesize_single", synthesize_batch)
    results, assertions = asyncio.run(
        _synthesize(None, None, module._catalogue(facts), "chapter", "g:", headless=False)
    )
    assert calls == [12, 8, 4]
    assert len(results) == 2 and len(assertions) == 12
    for item in results:
        assert item["body"].split("\n") == [str(i) for i in range(1, 13)]
        assert len(item["sources"]) == 12
        assert item["sources"][-1]["claim_indices"] == [11]


def test_synthesis_timeout_does_not_split_unidentified_chapters_or_hide_cancellation(monkeypatch):
    import app.knowledge.organization_generation as module

    calls = []

    async def timeout(*args, **kwargs):
        calls.append(1)
        raise DemoError("UPSTREAM_TIMEOUT", "超时", 504, True)

    monkeypatch.setattr(module, "_synthesize_single", timeout)
    catalogue = {str(i): None for i in range(12)}
    with pytest.raises(DemoError, match="超时"):
        asyncio.run(_synthesize(None, None, catalogue, None, "g:", headless=True))
    assert len(calls) == 1

    async def cancelled(*args, **kwargs):
        raise asyncio.CancelledError()

    monkeypatch.setattr(module, "_synthesize_single", cancelled)
    with pytest.raises(asyncio.CancelledError):
        asyncio.run(_synthesize(None, None, catalogue, "chapter", "g:", headless=False))


def test_synthesis_fallback_failure_never_returns_partial_batch(monkeypatch):
    import app.knowledge.organization_generation as module

    facts = [Fact("主题", str(i), (Evidence(str(i), {"block": i}, str(i)),)) for i in range(1, 13)]
    calls = []

    async def flaky(mimo, before, catalogue, chapter, prefix, *, headless):
        calls.append(len(catalogue))
        if len(catalogue) > 8:
            raise DemoError("UPSTREAM_TIMEOUT", "超时", 504, True)
        if len(catalogue) == 4:
            raise DemoError("ORGANIZATION_INVALID", "知识整理结果缺少有效来源，请重试", 502, True)
        item = module._suggestion(
            prefix + "P1",
            "point",
            "主题",
            chapter,
            [(fact.text, fact.evidence) for fact in catalogue.values()],
        )
        return [item], []

    monkeypatch.setattr(module, "_synthesize_single", flaky)
    with pytest.raises(DemoError, match="缺少有效来源"):
        asyncio.run(
            _synthesize(None, None, module._catalogue(facts), "chapter", "g:", headless=False)
        )
    assert calls == [12, 8, 4]


def test_relation_format_fallback_covers_all_pairs_without_dropping_references(monkeypatch):
    from itertools import combinations

    import app.knowledge.organization_generation as module

    points = {f"P{i}": {"key": str(i)} for i in range(1, 10)}
    evidence = Evidence("original-block", {"block": 1}, "原文依据")
    seen = []

    async def request(mimo, before, current, catalogue):
        values = list(current.values())
        seen.append(len(values))
        if len(values) > 6:
            raise DemoError("ORGANIZATION_INVALID", "知识整理结果格式无效，请重试", 502, True)
        return [
            (first, second, "related", "关系", [("原文依据", [evidence])])
            for first, second in combinations(values, 2)
        ]

    monkeypatch.setattr(module, "_relations_batch", request)
    output = asyncio.run(module._relations_with_format_fallback(None, None, points, {}))
    pairs = {frozenset((first["key"], second["key"])) for first, second, *_ in output}
    expected = {frozenset((str(i), str(j))) for i, j in combinations(range(1, 10), 2)}
    assert pairs == expected
    assert seen == [9, 6, 6, 6]
    assert all(row[4][0][1][0].quote == "原文依据" for row in output)


def test_relation_fallback_follows_two_real_json_parse_failures():
    import app.knowledge.organization_generation as module

    class TruncatedMimo(Mimo):
        async def call(self, body):
            request = json.loads(body["messages"][1]["content"])
            self.calls.append(request)
            content = "{" if len(request["points"]) > 6 else '{"relations": []}'
            return {"choices": [{"finish_reason": "stop", "message": {"content": content}}]}

    points = {f"P{i}": {"key": str(i), "title": f"概念{i}"} for i in range(1, 10)}
    facts = {"F1": Fact("主题", "依据", (Evidence("block", {}, "依据"),))}
    mimo = TruncatedMimo()
    output = asyncio.run(module._relations_with_format_fallback(mimo, None, points, facts))
    assert output == []
    assert [len(call["points"]) for call in mimo.calls] == [9, 9, 6, 6, 6]
    assert all(call["facts"][0]["id"] == "F1" for call in mimo.calls)


def test_relation_fallback_never_skips_failed_subsets_or_invalid_sources(monkeypatch):
    import app.knowledge.organization_generation as module

    points = {f"P{i}": {"key": str(i)} for i in range(1, 10)}
    calls = []

    async def request(mimo, before, current, catalogue):
        calls.append(len(current))
        if len(current) > 6:
            raise DemoError("ORGANIZATION_INVALID", "知识整理结果格式无效，请重试", 502, True)
        raise DemoError("ORGANIZATION_INVALID", "知识整理结果缺少有效来源，请重试", 502, True)

    monkeypatch.setattr(module, "_relations_batch", request)
    with pytest.raises(DemoError, match="缺少有效来源"):
        asyncio.run(module._relations_with_format_fallback(None, None, points, {}))
    assert calls == [9, 6]


def test_relation_fallback_is_bounded_and_cancellation_propagates(monkeypatch):
    import app.knowledge.organization_generation as module

    calls = []

    async def invalid(mimo, before, current, catalogue):
        calls.append(len(current))
        raise DemoError("ORGANIZATION_INVALID", "知识整理结果格式无效，请重试", 502, True)

    monkeypatch.setattr(module, "_relations_batch", invalid)
    points = {f"P{i}": {"key": str(i)} for i in range(1, 21)}
    with pytest.raises(DemoError, match="格式无效"):
        asyncio.run(module._relations_with_format_fallback(None, None, points, {}))
    assert len(calls) <= 18

    async def cancelled(*args, **kwargs):
        raise asyncio.CancelledError()

    monkeypatch.setattr(module, "_relations_batch", cancelled)
    with pytest.raises(asyncio.CancelledError):
        asyncio.run(module._relations_with_format_fallback(None, None, points, {}))


def test_synthesis_split_retries_only_batch_with_missing_sources(monkeypatch):
    import app.knowledge.organization_generation as module

    sizes = []
    invalid_once = True

    def flaky(data):
        nonlocal invalid_once
        count = len(data["facts"])
        sizes.append(count)
        if count > 8:
            raise DemoError("UPSTREAM_TIMEOUT", "超时", 504, True)
        result = synthesize(data)
        if count == 8 and invalid_once:
            invalid_once = False
            result["items"][-1]["parts"][0]["facts"] = []
        return result

    async def no_wait(_):
        pass

    monkeypatch.setattr(module.asyncio, "sleep", no_wait)
    facts = [Fact("主题", str(i), (Evidence(str(i), {"block": i}, str(i)),)) for i in range(1, 13)]
    results, assertions = asyncio.run(
        _synthesize(
            Mimo(synthesize=flaky), None, module._catalogue(facts), "chapter", "g:", headless=False
        )
    )
    assert sizes == [12, 12, 8, 8, 4]
    assert results and assertions
    assert all(source["block_id"] for item in results for source in item["sources"])


def test_synthesis_split_repeated_missing_sources_fails(monkeypatch):
    import app.knowledge.organization_generation as module

    sizes = []

    def flaky(data):
        count = len(data["facts"])
        sizes.append(count)
        if count > 8:
            raise DemoError("UPSTREAM_TIMEOUT", "超时", 504, True)
        result = synthesize(data)
        result["items"][-1]["parts"][0]["facts"] = []
        return result

    async def no_wait(_):
        pass

    monkeypatch.setattr(module.asyncio, "sleep", no_wait)
    facts = [Fact("主题", str(i), (Evidence(str(i), {"block": i}, str(i)),)) for i in range(1, 13)]
    with pytest.raises(DemoError, match="缺少有效来源"):
        asyncio.run(
            _synthesize(
                Mimo(synthesize=flaky),
                None,
                module._catalogue(facts),
                "chapter",
                "g:",
                headless=False,
            )
        )
    assert sizes == [12, 12, 8, 8]


def test_timeout_diagnostic_contains_stage_and_size_but_not_private_content(monkeypatch, caplog):
    import app.knowledge.organization_generation as module

    async def timeout(*args, **kwargs):
        raise DemoError("UPSTREAM_TIMEOUT", "超时", 504, True)

    async def no_wait(_):
        pass

    monkeypatch.setattr(module, "_call_json", timeout)
    monkeypatch.setattr(module.asyncio, "sleep", no_wait)
    with pytest.raises(DemoError, match="超时"):
        asyncio.run(_request(None, None, "extract", "test", passages=["隐私内容"]))
    assert "organization_request_failed stage=extract code=UPSTREAM_TIMEOUT" in caplog.text
    assert "payload_chars=" in caplog.text
    assert "隐私内容" not in caplog.text


def test_cancellation_during_retry_is_not_retried(monkeypatch):
    import app.knowledge.organization_generation as module

    calls = []
    beats = []

    async def transient(*args, **kwargs):
        calls.append(1)
        raise DemoError("UPSTREAM_NETWORK", "连接失败", 502, True)

    async def heartbeat():
        beats.append(1)
        if len(beats) == 2:
            raise asyncio.CancelledError()

    monkeypatch.setattr(module, "_call_json", transient)
    with pytest.raises(asyncio.CancelledError):
        asyncio.run(_request(None, heartbeat, "extract", "test"))
    assert len(calls) == 1


def test_only_failed_extraction_batch_is_retried():
    seen = []

    def flaky(data):
        identity = data["passages"][0]["text"][0]
        seen.append(identity)
        if identity == "丙" and seen.count(identity) == 1:
            return {"facts": "invalid"}
        return extract(data)

    rows = [block(char * 3200) for char in ("甲", "乙", "丙")]
    result = asyncio.run(_extract(Mimo(extract=flaky), None, rows))
    assert len(result) == 3
    assert seen == ["甲", "丙", "丙"]


def test_extract_accepts_six_sources_and_validates_each_quote():
    rows = [block(f"原文{i}：这是一段不同的证据。") for i in range(6)]

    def six_sources(data):
        return {
            "facts": [
                {
                    "topic": "主题",
                    "text": "多段依据",
                    "sources": [{"id": p["id"], "quote": p["text"]} for p in data["passages"]],
                }
            ]
        }

    (fact,) = asyncio.run(_extract(Mimo(extract=six_sources), None, rows))
    assert len(fact.evidence) == 6
    assert {source.quote for source in fact.evidence} == {row["text"] for row in rows}

    def invalid_sixth(data):
        result = six_sources(data)
        result["facts"][0]["sources"][-1]["quote"] = "不存在的原文"
        return result

    with pytest.raises(DemoError, match="错误摘录"):
        asyncio.run(_extract(Mimo(extract=invalid_sixth), None, rows))


@pytest.mark.parametrize("count", [9, 12])
def test_extract_accepts_and_checks_every_fact_up_to_twelve(count):
    row = block("这是允许核对的原文。")

    def produce(data):
        return {
            "facts": [
                {
                    "topic": f"主题{i}",
                    "text": "允许核对",
                    "sources": [{"id": "B1", "quote": "允许核对"}],
                }
                for i in range(count)
            ]
        }

    mimo = Mimo(extract=produce)
    result = asyncio.run(_extract(mimo, None, [row]))
    assert len(result) == count
    checks = [
        item for call in mimo.calls if call["stage"] == "extract_verify" for item in call["items"]
    ]
    assert len(checks) == count

    def invalid_last(data):
        generated = produce(data)
        generated["facts"][-1]["sources"][0]["quote"] = "伪造文字"
        return generated

    with pytest.raises(DemoError, match="错误摘录"):
        asyncio.run(_extract(Mimo(extract=invalid_last), None, [row]))


def test_extract_rejects_thirteen_facts_instead_of_dropping_them():
    row = block("这是允许核对的原文。")

    def produce(data):
        return {
            "facts": [
                {
                    "topic": f"主题{i}",
                    "text": "允许核对",
                    "sources": [{"id": "B1", "quote": "允许核对"}],
                }
                for i in range(13)
            ]
        }

    with pytest.raises(DemoError, match="结构无效"):
        asyncio.run(_extract(Mimo(extract=produce), None, [row]))


def test_extract_accepts_218_character_fact_and_full_quote():
    paragraph = "资料" * 109
    rows = [block(paragraph)]

    def longer(data):
        return {
            "facts": [
                {
                    "topic": "主题",
                    "text": paragraph,
                    "sources": [{"id": data["passages"][0]["id"], "quote": paragraph}],
                }
            ]
        }

    (fact,) = asyncio.run(_extract(Mimo(extract=longer), None, rows))
    assert fact.text == paragraph
    assert fact.evidence[0].quote == paragraph

    def forged(data):
        result = longer(data)
        result["facts"][0]["sources"][0]["quote"] = paragraph[:-1] + "伪"
        return result

    with pytest.raises(DemoError, match="错误摘录"):
        asyncio.run(_extract(Mimo(extract=forged), None, rows))


def test_extract_bounds_total_quotes_without_truncating():
    rows = [block(str(i) + "资" * 216) for i in range(5)]

    def excessive(data):
        return {
            "facts": [
                {
                    "topic": "主题",
                    "text": "知识",
                    "sources": [{"id": p["id"], "quote": p["text"]} for p in data["passages"]],
                }
            ]
        }

    with pytest.raises(DemoError, match="超出处理容量"):
        asyncio.run(_extract(Mimo(extract=excessive), None, rows))


def test_extract_rejects_more_than_six_sources():
    rows = [block(f"第{i}段证据。") for i in range(7)]

    def seven_sources(data):
        return {
            "facts": [
                {
                    "topic": "主题",
                    "text": "多段依据",
                    "sources": [{"id": p["id"], "quote": p["text"]} for p in data["passages"]],
                }
            ]
        }

    with pytest.raises(DemoError, match="结构无效"):
        asyncio.run(_extract(Mimo(extract=seven_sources), None, rows))


def test_six_sources_per_fact_stay_verifiable_with_four_facts():
    sources = [Evidence(str(i), {}, f"{i}:" + "证" * 170) for i in range(24)]
    claims = _source_claims([("可核实的说法", sources)])
    mimo = Mimo()
    rejected = asyncio.run(_verify(mimo, None, claims, {}))
    assert not rejected
    verify_request = next(call for call in mimo.calls if call["stage"] == "verify")
    assert len(verify_request["items"][0]["quotes"]) == 24


def test_only_failed_condense_batch_is_retried():
    seen = []

    def flaky(data):
        identity = data["facts"][0]["text"]
        seen.append(identity)
        if identity == "24" and seen.count(identity) == 1:
            return {"keep": "invalid"}
        return condense(data)

    facts = [Fact("主题", str(i), (Evidence(str(i), {}, "原文"),)) for i in range(48)]
    result = asyncio.run(_condense(Mimo(condense=flaky), None, facts))
    assert len(result) == 16
    assert seen == ["0", "24", "24"]


def test_only_failed_relation_batch_is_retried():
    seen = []

    def flaky(data):
        identity = data["points"][0]["title"]
        seen.append(identity)
        if identity == "12" and seen.count(identity) == 1:
            return {"relations": "invalid"}
        return {"relations": []}

    source = Evidence("block", {}, "原文")
    facts = [Fact("主题", "原文", (source,))]
    points = [
        {"title": f"{i:02}", "key": str(i), "sources": [{"block_id": "block"}]} for i in range(20)
    ]
    suggestions, _ = asyncio.run(_relations(Mimo(relations=flaky), None, points, facts))
    assert not suggestions
    assert seen == ["00", "12", "12"]


def title(name, *, available=True):
    return {"id": uuid4(), "title": name, "level": 1, "available": available}


def test_no_original_chapters_groups_method_definition_formula_and_steps():
    rows = [
        block("梯度下降是逐步优化参数的方法。"),
        block("更新公式是 x' = x - η∇f(x)。", ordinal=2),
        block("每一步先计算梯度，再用学习率缩放并更新参数。", ordinal=3),
    ]
    mimo = Mimo()
    result = asyncio.run(generate(mimo, {"blocks": rows, "chapters": [], "chapter_id": None}))
    generated_chapter = next(item for item in result if item["kind"] == "chapter")
    (point,) = [item for item in result if item["kind"] == "point"]
    assert point["chapter_id"] == generated_chapter["key"]
    assert point["body"].splitlines() == [row["text"] for row in rows]
    assert point["sources"] == [
        {"block_id": str(row["id"]), "locator": row["locator"], "claim_indices": [index]}
        for index, row in enumerate(rows)
    ]
    title_check = next(
        item
        for call in mimo.calls
        if call["stage"] == "verify"
        for item in call["items"]
        if item["claim"] == point["title"]
    )
    assert title_check["quotes"] == point["body"].splitlines()
    assert next(item for item in result if item["kind"] == "classification")["classification"] == {
        "subject": "数学",
        "topic": "优化方法",
    }
    assert str(rows[0]["id"]) not in json.dumps(mimo.calls)


def test_original_chapter_limits_generation_and_omits_classification():
    selected, outside = title("梯度下降"), title("线性代数")
    row = block("梯度下降沿着负梯度更新参数。", chapter=selected["id"])
    mimo = Mimo()
    result = asyncio.run(
        generate(
            mimo, {"blocks": [row], "chapters": [selected, outside], "chapter_id": selected["id"]}
        )
    )
    assert [item["kind"] for item in result] == ["summary", "point"]
    assert all(item["chapter_id"] == str(selected["id"]) for item in result)
    assert "线性代数" not in json.dumps(mimo.calls, ensure_ascii=False)
    assert mimo.calls[0]["passages"] == [{"id": "B1", "text": row["text"]}]


def test_existing_unreliable_chapter_suppresses_generated_structure():
    chapter = title("可识别但边界不可靠", available=False)
    mimo = Mimo()
    data = {"blocks": [block("根据梯度调整参数。")], "chapters": [chapter], "chapter_id": None}
    result = asyncio.run(generate(mimo, data))
    assert {item["kind"] for item in result} == {"point", "classification"}
    assert all(item["chapter_id"] is None for item in result)

    mimo = Mimo()
    with pytest.raises(DemoError, match="章节范围不可用"):
        asyncio.run(generate(mimo, {**data, "chapter_id": chapter["id"]}))
    assert not mimo.calls


def test_summary_cannot_be_assigned_to_ungrouped_incoming_material():
    chapter = title("有章节，正文未能定位", available=False)
    data = {"blocks": [block("独立正文。")], "chapters": [chapter], "chapter_id": None}
    mimo = Mimo(synthesize=lambda data: synthesize({**data, "make_summary": True}))
    with pytest.raises(DemoError, match="无所属章节的概要"):
        asyncio.run(generate(mimo, data))


def test_generated_chapter_title_requires_grounds_in_its_source_verified_parts():
    row = block("梯度下降用于求函数极值。")

    def verify(data):
        verifications = {item["claim"]: item for item in data["items"]}
        assert verifications["优化"]["quotes"] == [row["text"]]
        return {"supported": {item["id"]: item["claim"] != "优化" for item in data["items"]}}

    data = {"blocks": [row], "chapters": [], "chapter_id": None}
    with pytest.raises(DemoError, match="未通过原文核对"):
        asyncio.run(generate(Mimo(verify=verify), data))


def test_unsubstantiated_classification_counts_against_threshold():
    row = block("梯度下降用于求函数极值。")
    seen_labels = []

    def verify(data):
        labels = [item for item in data["items"] if "可归类" in item["claim"]]
        if labels:
            seen_labels.extend(labels)
        assert all(item["quotes"] == [row["text"]] for item in labels)
        return {
            "supported": {item["id"]: "优化方法" not in item["claim"] for item in data["items"]}
        }

    data = {"blocks": [row], "chapters": [], "chapter_id": None}
    with pytest.raises(DemoError, match="不足 80%"):
        asyncio.run(generate(Mimo(verify=verify), data))
    assert len(seen_labels) == 2


@pytest.mark.parametrize("rejected_count,passes", [(1, True), (2, False)])
def test_eighty_percent_preserves_rejected_sources_as_unverified(rejected_count, passes):
    chapter = str(uuid4())
    row = block("这是一段可核对的资料内容。", chapter=chapter)

    def five_suggestions(data):
        parts = [{"text": data["facts"][0]["text"], "facts": ["F1"]}]
        return {
            "items": [
                {"id": "S1", "kind": "summary", "title": "概要", "chapter": None, "parts": parts},
                *[
                    {
                        "id": f"P{i}",
                        "kind": "point",
                        "title": f"知识点{i}",
                        "chapter": None,
                        "parts": parts,
                    }
                    for i in range(1, 5)
                ],
            ]
        }

    def verify(data):
        rejected = {f"知识点{i}" for i in range(1, rejected_count + 1)}
        return {"supported": {item["id"]: item["claim"] not in rejected for item in data["items"]}}

    mimo = Mimo(synthesize=five_suggestions, verify=verify, relations=lambda _: {"relations": []})
    data = {
        "blocks": [row],
        "chapters": [{"id": chapter, "available": True}],
        "chapter_id": chapter,
    }
    if not passes:
        with pytest.raises(DemoError, match="不足 80%"):
            asyncio.run(generate(mimo, data))
        return
    result = asyncio.run(generate(mimo, data))
    assert len(result) == 5
    assert sum(item["verification_status"] == "verified" for item in result) == 4
    (pending,) = [item for item in result if item["verification_status"] == "unverified"]
    assert pending["title"] == "待核对的知识建议" and pending["body"] == ""
    assert pending["sources"][0]["block_id"] == str(row["id"])
    assert pending["sources"][0]["claim_indices"] == []


def test_verified_relation_cannot_count_when_endpoint_was_rejected():
    chapter = str(uuid4())
    row = block("甲和乙的关系有原文。", chapter=chapter)

    def items(data):
        parts = [{"text": data["facts"][0]["text"], "facts": ["F1"]}]
        return {
            "items": [
                {"id": "S1", "kind": "summary", "title": "概要", "chapter": None, "parts": parts},
                *[
                    {
                        "id": f"P{i}",
                        "kind": "point",
                        "title": f"概念{i}",
                        "chapter": None,
                        "parts": parts,
                    }
                    for i in range(1, 5)
                ],
            ]
        }

    def relations(data):
        return {
            "relations": [
                {
                    "title": "关系",
                    "from": "P1",
                    "to": "P2",
                    "type": "related",
                    "parts": [{"text": data["facts"][0]["text"], "facts": ["F1"]}],
                }
            ]
        }

    def verify(data):
        return {"supported": {item["id"]: item["claim"] != "概念1" for item in data["items"]}}

    mimo = Mimo(synthesize=items, relations=relations, verify=verify)
    data = {
        "blocks": [row],
        "chapters": [{"id": chapter, "available": True}],
        "chapter_id": chapter,
    }
    # Even a separately-supported relation is not usable with an unverified endpoint:
    # 4 valid of 6 candidates is below 80%.
    with pytest.raises(DemoError, match="不足 80%"):
        asyncio.run(generate(mimo, data))


def test_unverified_extracted_fact_cannot_be_excluded_from_candidate_denominator():
    row = block("这是可靠原文。")
    mimo = Mimo(extract_verify=lambda data: {"supported": {i["id"]: False for i in data["items"]}})
    with pytest.raises(DemoError, match="抽取事实未通过原文核对"):
        asyncio.run(generate(mimo, {"blocks": [row], "chapters": [], "chapter_id": None}))
    assert not any(call["stage"] == "synthesize" for call in mimo.calls)


def test_duplicate_candidates_cannot_inflate_pass_count_and_failure_is_conservative():
    from app.knowledge.organization_generation import _deduplicate_candidates

    source = {"block_id": str(uuid4()), "locator": {"block": 1}, "claim_indices": [0]}
    base = {
        "kind": "point",
        "chapter_id": None,
        "title": "机密题目",
        "body": "机密内容",
        "sources": [source],
    }
    candidates = [{**base, "key": f"p{i}"} for i in range(6)]
    # One of six identical candidates failed: the single unique item is unverified.
    unique = _deduplicate_candidates(candidates, {"p5"})
    assert len(unique) == 1 and unique[0][1] is True
    digest = unique[0][0]["candidate_fingerprint"]
    assert len(digest) == 64 and "机密" not in digest


def test_duplicate_endpoint_rejection_propagates_to_relation():
    from app.knowledge.organization_generation import _deduplicate_candidates

    source = {"block_id": str(uuid4()), "locator": {"block": 1}, "claim_indices": [0]}
    base = {"kind": "point", "chapter_id": None, "title": "一", "body": "甲", "sources": [source]}
    suggestions = [
        {**base, "key": "p1"},
        {**base, "key": "p2"},
        {**base, "key": "p3", "title": "二", "body": "乙"},
        {
            **base,
            "key": "r1",
            "kind": "relation",
            "title": "关系",
            "relation": {"from": "p1", "to": "p3", "type": "related"},
        },
    ]
    unique = _deduplicate_candidates(suggestions, {"p2"})
    states = {item["key"]: rejected for item, rejected in unique}
    assert states == {"p1": True, "p3": False, "r1": True}


def test_fallback_merge_retains_each_assertion_for_candidate_verification():
    from app.knowledge.organization_generation import _merge_fallback_suggestions

    first = {
        "key": "batch0:P1",
        "kind": "point",
        "chapter_id": "c",
        "title": "主题",
        "body": "原文甲",
        "sources": [{"block_id": "b1", "claim_indices": [0]}],
        "_assertions": [("原文甲", ["原文甲"])],
    }
    second = {
        "key": "batch1:P1",
        "kind": "point",
        "chapter_id": "c",
        "title": "主题",
        "body": "未经支持的乙",
        "sources": [{"block_id": "b2", "claim_indices": [0]}],
        "_assertions": [("未经支持的乙", ["原文乙"])],
    }
    merged, _ = _merge_fallback_suggestions([first, second])
    assert len(merged) == 1
    assert merged[0]["body"] == "原文甲\n未经支持的乙"
    assert merged[0]["sources"][1]["claim_indices"] == [1]
    mimo = Mimo(
        verify=lambda data: {
            "supported": {item["id"]: item["claim"] != "未经支持的乙" for item in data["items"]}
        }
    )
    rejected = asyncio.run(_verify(mimo, None, [], {merged[0]["key"]: merged[0]["_assertions"]}))
    assert rejected == {"batch0:P1"}


@pytest.mark.parametrize("mode", ["exact", "unknown", "ambiguous"])
def test_classification_fact_text_is_usable_only_when_exact_and_unique(mode):
    text = "梯度下降用于求函数极值。"
    rows = [block(text)]
    if mode == "ambiguous":
        rows.append(block(text, ordinal=2))
    reference = "梯度下降可用于函数寻优。" if mode == "unknown" else text
    mimo = Mimo(classification=lambda _: {"subject": "数学", "facts": [reference]})
    if mode != "exact":
        with pytest.raises(DemoError, match="缺少有效来源"):
            asyncio.run(generate(mimo, {"blocks": rows, "chapters": [], "chapter_id": None}))
        return
    result = asyncio.run(generate(mimo, {"blocks": rows, "chapters": [], "chapter_id": None}))
    classification = [item for item in result if item["kind"] == "classification"]
    assert any(item["kind"] == "point" for item in result)
    if mode == "exact":
        (suggestion,) = classification
        assert suggestion["sources"][0]["block_id"] == str(rows[0]["id"])


def test_long_range_visits_each_block_and_last_fragment_with_bounded_requests():
    rows = [block(f"标记{index:03d}" + "甲" * 1250, ordinal=index) for index in range(55)]
    rows.append(block("长块开头" + "乙" * 8800 + "最后一段原文"))
    mimo = Mimo()
    asyncio.run(generate(mimo, {"blocks": rows, "chapters": [], "chapter_id": None}))
    extract_calls = [call for call in mimo.calls if call["stage"] == "extract"]
    assert all(
        len(json.dumps(call["passages"], ensure_ascii=False)) <= 7200 for call in extract_calls
    )
    all_passages = "".join(item["text"] for call in extract_calls for item in call["passages"])
    assert all(row["text"][:5] in all_passages for row in rows)
    assert "最后一段原文" in all_passages
    assert any(call["stage"] == "condense" for call in mimo.calls)


@pytest.mark.parametrize("relation_supported", [True, False])
def test_relations_require_grounded_endpoints_and_semantic_support(relation_supported):
    def two_points(data):
        result = synthesize(data)
        result["items"][-1]["parts"] = result["items"][-1]["parts"][:1]
        result["items"].append(
            {
                "id": "P2",
                "kind": "point",
                "title": "学习率",
                "chapter": "C1",
                "parts": [{"text": "学习率控制更新幅度。", "facts": ["F2"]}],
            }
        )
        return result

    def suggest_relationship(data):
        points = {point["title"]: point["id"] for point in data["points"]}
        fact = next(item for item in data["facts"] if "使用学习率" in item["text"])
        return {
            "relations": [
                {
                    "title": "更新规则",
                    "from": points["梯度下降"],
                    "to": points["学习率"],
                    "type": "contains",
                    "parts": [{"text": "梯度下降使用学习率调整更新幅度。", "facts": [fact["id"]]}],
                }
            ]
        }

    relation_source = block("梯度下降使用学习率调整更新幅度。")
    rows = [
        block("梯度下降通过持续更新参数寻优。"),
        block("学习率控制更新幅度。"),
        relation_source,
    ]

    def verify(data):
        return {
            "supported": {
                item["id"]: relation_supported or item["claim"] != "梯度下降包含学习率"
                for item in data["items"]
            }
        }

    mimo = Mimo(synthesize=two_points, relations=suggest_relationship, verify=verify)
    result = asyncio.run(generate(mimo, {"blocks": rows, "chapters": [], "chapter_id": None}))
    by_title = {item["title"]: item for item in result}
    assert {"梯度下降", "学习率", "概要"} <= by_title.keys()
    if not relation_supported:
        assert "更新规则" not in by_title
        return
    relation = by_title["更新规则"]
    assert relation["relation"] == {
        "type": "contains",
        "from": by_title["梯度下降"]["key"],
        "to": by_title["学习率"]["key"],
    }
    assert {source["block_id"] for source in relation["sources"]} == {str(relation_source["id"])}


@pytest.mark.parametrize("count", [5, 6])
def test_relation_accepts_up_to_six_facts_without_losing_any_evidence(count):
    from app.knowledge.organization_generation import _catalogue, _relations_batch, _source_claims

    facts = [
        Fact(f"主题{i}", f"事实{i}", (Evidence(str(i), {"block": i + 1}, f"原文{i}"),))
        for i in range(count)
    ]
    points = {
        "P1": {"key": "p1", "title": "甲"},
        "P2": {"key": "p2", "title": "乙"},
    }

    def relation(_):
        return {
            "relations": [
                {
                    "title": "联系",
                    "from": "P1",
                    "to": "P2",
                    "type": "related",
                    "parts": [
                        {"text": "关系表述", "facts": [f"F{i}" for i in range(1, count + 1)]}
                    ],
                }
            ]
        }

    ((_, _, _, _, statements),) = asyncio.run(
        _relations_batch(Mimo(relations=relation), None, points, _catalogue(facts))
    )
    assert _source_claims(statements)[0][1] == [f"原文{i}" for i in range(count)]

    def forged(data):
        output = relation(data)
        output["relations"][0]["parts"][0]["facts"][-1] = "F999"
        return output

    with pytest.raises(DemoError, match="范围外内容"):
        asyncio.run(_relations_batch(Mimo(relations=forged), None, points, _catalogue(facts)))


def test_relation_rejects_seven_facts_instead_of_truncating():
    from app.knowledge.organization_generation import _catalogue, _relations_batch

    facts = [Fact("主题", "事实", (Evidence(str(i), {}, f"原文{i}"),)) for i in range(7)]
    points = {"P1": {"key": "p1", "title": "甲"}, "P2": {"key": "p2", "title": "乙"}}
    response = {
        "relations": [
            {
                "title": "联系",
                "from": "P1",
                "to": "P2",
                "type": "related",
                "parts": [{"text": "关系表述", "facts": [f"F{i}" for i in range(1, 8)]}],
            }
        ]
    }
    with pytest.raises(DemoError, match="缺少有效来源"):
        asyncio.run(
            _relations_batch(Mimo(relations=lambda _: response), None, points, _catalogue(facts))
        )


def test_relation_six_facts_remain_within_verification_budget():
    from app.knowledge.organization_generation import _catalogue, _relations_batch, _source_claims

    facts = [
        Fact(
            f"主题{i}",
            f"事实{i}",
            tuple(Evidence(f"{i}-{j}", {}, f"{i}-{j}" + "文" * 176) for j in range(6)),
        )
        for i in range(6)
    ]
    points = {"P1": {"key": "p1", "title": "甲"}, "P2": {"key": "p2", "title": "乙"}}
    response = {
        "relations": [
            {
                "title": "联系",
                "from": "P1",
                "to": "P2",
                "type": "related",
                "parts": [{"text": "关系表述", "facts": [f"F{i}" for i in range(1, 7)]}],
            }
        ]
    }
    mimo = Mimo(relations=lambda _: response)
    ((_, _, _, _, statements),) = asyncio.run(
        _relations_batch(mimo, None, points, _catalogue(facts))
    )
    assertions = _source_claims(statements)
    assert len(assertions[0][1]) == 36
    assert asyncio.run(_verify(mimo, None, [], {"relation": assertions})) == set()
    verify = [call for call in mimo.calls if call["stage"] == "verify"]
    assert len(verify) == 1 and len(verify[0]["items"][0]["quotes"]) == 36


@pytest.mark.parametrize("points_count,should_pass", [(3, True), (2, False)])
def test_empty_relation_facts_count_as_unverified_candidate(points_count, should_pass):
    chapter = str(uuid4())
    row = block("这是可以核对的原始文字。", chapter=chapter)

    def items(data):
        parts = [{"text": data["facts"][0]["text"], "facts": ["F1"]}]
        return {
            "items": [
                {
                    "id": "S1",
                    "kind": "summary",
                    "title": "章节概要",
                    "chapter": None,
                    "parts": parts,
                },
                *[
                    {
                        "id": f"P{i}",
                        "kind": "point",
                        "title": f"知识{i}",
                        "chapter": None,
                        "parts": parts,
                    }
                    for i in range(points_count)
                ],
            ]
        }

    def relations(data):
        return {
            "relations": [
                {
                    "title": "未经证明的关系",
                    "from": "P1",
                    "to": "P2",
                    "type": "related",
                    "parts": [{"text": "未经证明的结论", "facts": []}],
                }
            ]
        }

    mimo = Mimo(synthesize=items, relations=relations)
    data = {
        "blocks": [row],
        "chapters": [{"id": chapter, "available": True}],
        "chapter_id": chapter,
    }
    if not should_pass:
        with pytest.raises(DemoError, match="不足 80%"):
            asyncio.run(generate(mimo, data))
        return
    result = asyncio.run(generate(mimo, data))
    assert len(result) == 5 and sum(x["verification_status"] == "verified" for x in result) == 4
    (relation,) = [x for x in result if x["kind"] == "relation"]
    assert relation["verification_status"] == "unverified"
    assert relation["title"] == "待核对的知识建议" and relation["body"] == ""
    assert all(
        s["context_type"] == "relation_endpoint" and not s["claim_indices"]
        for s in relation["sources"]
    )
    assert "未经证明" not in json.dumps(result, ensure_ascii=False)


def test_empty_relation_facts_must_not_hide_unknown_reference_or_invalid_shape():
    from app.knowledge.organization_generation import _catalogue, _relations_batch

    fact = Fact("主题", "事实", (Evidence("b1", {}, "原文"),))
    source = {"block_id": "b1", "locator": {"block": 1}, "claim_indices": [0]}
    points = {
        "P1": {"key": "p1", "title": "甲", "sources": [source]},
        "P2": {"key": "p2", "title": "乙", "sources": [source]},
    }

    def request(parts):
        return {
            "relations": [
                {"title": "关系", "from": "P1", "to": "P2", "type": "related", "parts": parts}
            ]
        }

    for parts in [
        [{"text": "甲", "facts": []}, {"text": "乙", "facts": ["F999"]}],
        [{"text": "甲", "facts": None}],
        [{"text": "甲"}],
    ]:
        with pytest.raises(DemoError):
            asyncio.run(
                _relations_batch(
                    Mimo(relations=lambda _: request(parts)), None, points, _catalogue([fact])
                )
            )
    no_sources = {**points, "P2": {"key": "p2", "title": "乙", "sources": []}}
    with pytest.raises(DemoError, match="缺少有效来源"):
        asyncio.run(
            _relations_batch(
                Mimo(relations=lambda _: request([{"text": "甲", "facts": []}])),
                None,
                no_sources,
                _catalogue([fact]),
            )
        )


def test_duplicate_relation_with_missing_facts_is_conservatively_unverified():
    source = {"block_id": "b1", "locator": {"block": 1}, "claim_indices": [0]}
    points = [
        {"key": "p1", "title": "甲", "chapter_id": "c", "sources": [source]},
        {"key": "p2", "title": "乙", "chapter_id": "c", "sources": [source]},
    ]
    fact = Fact("主题", "事实", (Evidence("b1", {"block": 1}, "原文"),))

    def relations(_):
        base = {"title": "关系", "from": "P1", "to": "P2", "type": "related"}
        return {
            "relations": [
                {**base, "parts": [{"text": "关系说明", "facts": ["F1"]}]},
                {**base, "parts": [{"text": "未经核对的说明", "facts": []}]},
            ]
        }

    suggestions, _ = asyncio.run(_relations(Mimo(relations=relations), None, points, [fact]))
    assert len(suggestions) == 1 and suggestions[0]["_force_unverified"] is True
    assert suggestions[0]["sources"][0]["context_type"] == "relation_endpoint"


@pytest.mark.parametrize(
    "source", [{"id": "B9", "quote": "梯度"}, {"id": "B1", "quote": "错误摘录"}]
)
def test_invalid_source_fails_before_synthesis(source):
    mimo = Mimo(
        extract=lambda _: {"facts": [{"topic": "梯度", "text": "梯度", "sources": [source]}]}
    )
    with pytest.raises(DemoError, match="范围外内容或错误摘录"):
        asyncio.run(
            generate(mimo, {"blocks": [block("梯度下降")], "chapters": [], "chapter_id": None})
        )
    assert [call["stage"] for call in mimo.calls] == ["extract", "extract"]


@pytest.mark.parametrize(
    ("source", "reason"),
    [
        ({"id": "private-id", "quote": "私密摘录"}, "unknown_source"),
        ({"id": "B1", "quote": "私密摘录"}, "quote_mismatch"),
    ],
)
def test_invalid_source_diagnostic_excludes_private_data(source, reason, caplog):
    mimo = Mimo(
        extract=lambda _: {"facts": [{"topic": "主题", "text": "正文", "sources": [source]}]}
    )
    with pytest.raises(DemoError, match="范围外内容或错误摘录"):
        asyncio.run(_extract(mimo, None, [block("私密原文")]))
    assert f"organization_invalid_source stage=extract reason={reason}" in caplog.text
    assert "private-id" not in caplog.text
    assert "私密摘录" not in caplog.text
    assert "私密原文" not in caplog.text


def test_invalid_quote_retries_only_the_failed_batch():
    attempts = 0

    def first_invalid(data):
        nonlocal attempts
        attempts += 1
        if attempts == 2:
            return {
                "facts": [
                    {
                        "topic": "梯度",
                        "text": "梯度",
                        "sources": [{"id": "B1", "quote": "错误摘录"}],
                    }
                ]
            }
        return extract(data)

    mimo = Mimo(extract=first_invalid)
    rows = [block(f"{index}号" + "梯度下降" * 600) for index in range(3)]
    result = asyncio.run(_extract(mimo, None, rows))
    assert len(result) == 3
    assert attempts == 3
    extract_calls = [call for call in mimo.calls if call["stage"] == "extract"]
    assert len(extract_calls[0]["passages"]) == 2
    assert extract_calls[1]["passages"] == extract_calls[2]["passages"]


def test_unsupported_extracted_fact_retries_only_its_batch():
    attempts = []

    def one_bad_attempt(data):
        marker = data["passages"][0]["text"][0]
        attempts.append(marker)
        result = extract(data)
        if marker == "丙" and attempts.count("丙") == 1:
            result["facts"][0]["text"] += "多出来的事实"
        return result

    def fact_check(data):
        return {
            "supported": {item["id"]: "多出来的事实" not in item["claim"] for item in data["items"]}
        }

    rows = [block(char * 3200) for char in ("甲", "乙", "丙")]
    mimo = Mimo(extract=one_bad_attempt, extract_verify=fact_check)
    facts = asyncio.run(_extract(mimo, None, rows))
    assert attempts == ["甲", "丙", "丙"]
    assert len(facts) == 3
    assert all("多出来的事实" not in fact.text for fact in facts)


def test_persistently_unsupported_extracted_fact_fails_without_returning_partial_results():
    def bad_fact(data):
        result = extract(data)
        result["facts"][0]["text"] += "多出来的事实"
        return result

    mimo = Mimo(
        extract=bad_fact,
        extract_verify=lambda data: {"supported": {item["id"]: False for item in data["items"]}},
    )
    with pytest.raises(DemoError, match="抽取事实未通过原文核对"):
        asyncio.run(_extract(mimo, None, [block("这是可靠原文。")]))
    assert [call["stage"] for call in mimo.calls] == [
        "extract",
        "extract_verify",
        "extract",
        "extract_verify",
    ]


def test_cancellation_during_extracted_fact_verification_propagates():
    class CancelledMimo(Mimo):
        async def call(self, body):
            request = json.loads(body["messages"][1]["content"])
            if request["stage"] == "extract_verify":
                raise asyncio.CancelledError()
            return await super().call(body)

    with pytest.raises(asyncio.CancelledError):
        asyncio.run(_extract(CancelledMimo(), None, [block("这是可靠原文。")]))


def test_invented_synthesis_reference_and_unsupported_claim_fail():
    def invented_reference(data):
        result = synthesize(data)
        result["items"][-1]["parts"][0]["facts"] = ["F999"]
        return result

    def unsupported(data):
        assert data["items"]
        return {"supported": {item["id"]: False for item in data["items"]}}

    data = {"blocks": [block("梯度下降使用原文公式更新。")], "chapters": [], "chapter_id": None}
    with pytest.raises(DemoError, match="范围外内容"):
        asyncio.run(generate(Mimo(synthesize=invented_reference), data))
    with pytest.raises(DemoError, match="未通过原文核对"):
        asyncio.run(generate(Mimo(verify=unsupported), data))


def test_verifier_retries_positional_shape_with_wrong_count():
    attempts = 0

    def verify(data):
        nonlocal attempts
        attempts += 1
        ids = [item["id"] for item in data["items"]]
        assert len(ids) == len(set(ids))
        if attempts == 1:
            return {"supported": [True] * (len(ids) + 1)}
        return {"supported": dict.fromkeys(reversed(ids), True)}

    data = {"blocks": [block("梯度下降")], "chapters": [], "chapter_id": None}
    result = asyncio.run(generate(Mimo(verify=verify), data))
    assert any(item["kind"] == "point" for item in result)
    assert attempts == 3  # malformed chapter verification, retry, final verification


@pytest.mark.parametrize("invalid", ["unknown key", "string value"])
def test_verifier_rejects_wrong_key_or_non_boolean(invalid):
    def verify(data):
        verdicts = {item["id"]: True for item in data["items"]}
        identity = next(iter(verdicts))
        if invalid == "unknown key":
            verdicts["other"] = verdicts.pop(identity)
        else:
            verdicts[identity] = "true"
        return {"supported": verdicts}

    mimo = Mimo(verify=verify)
    data = {"blocks": [block("梯度下降")], "chapters": [], "chapter_id": None}
    with pytest.raises(DemoError, match="原文核对响应无效"):
        asyncio.run(generate(mimo, data))
    assert [call["stage"] for call in mimo.calls].count("verify") == 2


@pytest.mark.parametrize("include_flat_overview", [True, False])
def test_missing_structured_overview_is_repaired_using_grounded_parts(include_flat_overview):
    def flat_overview(data):
        result = {"items": [item for item in synthesize(data)["items"] if item["kind"] == "point"]}
        if include_flat_overview:
            result["summary"] = "从定义和公差推导通项公式。"
        return result

    def repair(data):
        assert data.get("overview") == (
            "从定义和公差推导通项公式。" if include_flat_overview else None
        )
        assert [fact["text"] for fact in data["facts"]] == [row["text"]]
        return {
            "title": "章节概要",
            "parts": [{"text": "等差数列各相邻两项差为常数。", "facts": ["F1"]}],
        }

    chapter = title("等差数列")
    row = block("等差数列各相邻两项差为常数。", chapter=chapter["id"])
    data = {"blocks": [row], "chapters": [chapter], "chapter_id": chapter["id"]}
    mimo = Mimo(synthesize=flat_overview, summary=repair)
    result = asyncio.run(generate(mimo, data))
    assert [call["stage"] for call in mimo.calls] == [
        "extract",
        "extract_verify",
        "synthesize",
        "summary",
        "verify",
        "verify",
    ]
    summary = next(item for item in result if item["kind"] == "summary")
    assert summary["body"] == row["text"]
    assert summary["sources"][0]["block_id"] == str(row["id"])
    assert summary["chapter_id"] == str(chapter["id"])

    invalid = Mimo(
        synthesize=flat_overview,
        summary=lambda _: {"title": "章节概要", "parts": [{"text": "补写", "facts": ["F9"]}]},
    )
    with pytest.raises(DemoError, match="范围外内容"):
        asyncio.run(generate(invalid, data))


def test_original_chapter_overview_without_point_gets_one_grounded_repair():
    chapter = title("等差数列")
    row = block("等差数列各相邻两项差为常数。", chapter=chapter["id"])
    data = {"blocks": [row], "chapters": [chapter], "chapter_id": chapter["id"]}

    def only_summary(data):
        return {"items": [synthesize(data)["items"][0]]}

    def repair(data):
        (fact,) = data["facts"]
        assert fact["text"] == row["text"]
        return {
            "title": "等差数列定义",
            "parts": [{"text": fact["text"], "facts": [fact["id"]]}],
        }

    mimo = Mimo(synthesize=only_summary, point=repair)
    result = asyncio.run(generate(mimo, data))
    assert [call["stage"] for call in mimo.calls] == [
        "extract",
        "extract_verify",
        "synthesize",
        "point",
        "verify",
        "verify",
    ]
    assert [item["kind"] for item in result] == ["summary", "point"]
    assert result[1]["chapter_id"] == str(chapter["id"])
    assert result[1]["sources"][0]["block_id"] == str(row["id"])

    absent = Mimo(synthesize=only_summary, point=lambda _: {})
    with pytest.raises(DemoError, match="缺少知识点"):
        asyncio.run(generate(absent, data))

    invalid = Mimo(
        synthesize=only_summary,
        point=lambda _: {"title": "补写", "parts": [{"text": "补写", "facts": ["F9"]}]},
    )
    with pytest.raises(DemoError, match="范围外内容"):
        asyncio.run(generate(invalid, data))


def test_revocation_stops_further_provider_requests():
    mimo = Mimo()

    async def heartbeat():
        if mimo.calls:
            raise DemoError("JOB_REVOKED", "资料已删除", 409)

    data = {"blocks": [block("梯度下降")], "chapters": [], "chapter_id": None}
    with pytest.raises(DemoError, match="资料已删除"):
        asyncio.run(generate(mimo, data, before_call=heartbeat))
    assert [call["stage"] for call in mimo.calls] == ["extract"]
