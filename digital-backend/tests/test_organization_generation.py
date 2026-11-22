import asyncio
import json
from types import SimpleNamespace
from uuid import uuid4

import pytest

from app.demo import DemoError
from app.knowledge.organization_generation import generate


class Mimo:
    settings = SimpleNamespace(mimo_chat_model="test")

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


def test_classification_with_unsubstantiated_label_is_omitted():
    row = block("梯度下降用于求函数极值。")

    def verify(data):
        labels = [item for item in data["items"] if "可归类" in item["claim"]]
        assert len(labels) == 2
        assert all(item["quotes"] == [row["text"]] for item in labels)
        return {
            "supported": {item["id"]: "优化方法" not in item["claim"] for item in data["items"]}
        }

    data = {"blocks": [row], "chapters": [], "chapter_id": None}
    result = asyncio.run(generate(Mimo(verify=verify), data))
    assert {item["kind"] for item in result} == {"chapter", "summary", "point"}


@pytest.mark.parametrize("mode", ["exact", "unknown", "ambiguous"])
def test_classification_fact_text_is_usable_only_when_exact_and_unique(mode):
    text = "梯度下降用于求函数极值。"
    rows = [block(text)]
    if mode == "ambiguous":
        rows.append(block(text, ordinal=2))
    reference = "梯度下降可用于函数寻优。" if mode == "unknown" else text
    mimo = Mimo(classification=lambda _: {"subject": "数学", "facts": [reference]})
    result = asyncio.run(generate(mimo, {"blocks": rows, "chapters": [], "chapter_id": None}))
    classification = [item for item in result if item["kind"] == "classification"]
    assert any(item["kind"] == "point" for item in result)
    if mode == "exact":
        (suggestion,) = classification
        assert suggestion["sources"][0]["block_id"] == str(rows[0]["id"])
    else:
        assert not classification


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
    assert [call["stage"] for call in mimo.calls] == ["extract"]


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
    assert attempts == 2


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
    assert [call["stage"] for call in mimo.calls] == ["extract", "synthesize", "summary", "verify"]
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
    assert [call["stage"] for call in mimo.calls] == ["extract", "synthesize", "point", "verify"]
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
