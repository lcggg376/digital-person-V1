import asyncio

from app.learning import generation, whole_document


def _rows(texts):
    return [
        {
            "document_id": "lesson",
            "parse_version": "version",
            "block_id": str(number),
            "display_name": "材料",
            "locator": {"kind": "markdown", "paragraph": number},
            "start_offset": 0,
            "text": text,
        }
        for number, text in enumerate(texts, 1)
    ]


def test_plan_reads_many_short_blocks_once_and_treats_sources_as_optional(monkeypatch):
    rows = _rows(f"检查记录第 {index} 项。" for index in range(166))
    calls = []

    async def request(mimo, instructions, context, evidence, *, read_material):
        assert read_material
        calls.append(context)
        assert list(evidence.rows.values()) == rows
        return {
            "readings": [
                {
                    "title": "阅读第一项",
                    "text": "找出首条记录的处理方式。",
                    "evidence_id": "E1",
                    "quote": rows[0]["text"],
                },
                {
                    "title": "归纳整体",
                    "text": "归纳各条记录的共同做法。",
                    "evidence_id": "E2",
                    "quote": "跨段合并而成的引文",
                },
                {"title": "自行检查", "goal": "回顾易误读的记录。"},
            ]
        }

    monkeypatch.setattr(generation, "request", request)
    batches = [("正文", rows[index : index + 20]) for index in range(0, len(rows), 20)]
    plan, anchors = asyncio.run(
        whole_document.plan(
            None, batches, {"block_count": 166}, "", flexible=True, summary="检查记录"
        )
    )
    assert calls == [
        {"learning_goal": "", "document_summary": "检查记录", "partial_material": False}
    ]
    first, second, third = plan["readings"]
    assert first["source"]["locator"]["paragraph"] == 1
    assert "source" not in second
    assert "source" not in third
    assert third["text"] == "回顾易误读的记录。"
    assert len(anchors) == 1


def test_plan_retries_a_structure_error_then_accepts_a_single_reading(monkeypatch):
    attempts = []

    async def request(mimo, instructions, context, evidence, *, read_material):
        assert read_material
        attempts.append(instructions)
        if len(attempts) == 1:
            return {"readings": [None, {"title": "只有标题"}]}
        assert "请至少给出一项可执行内容" in instructions
        return {"readings": [{"text": "阅读这一条规则。"}]}

    monkeypatch.setattr(generation, "request", request)
    plan, anchors = asyncio.run(
        whole_document.plan(None, [("正文", _rows(["一条规则"]))], {}, "", flexible=True)
    )
    assert plan["readings"] == [
        {"title": "阅读这一条规则。", "text": "阅读这一条规则。", "goal": "", "check": ""}
    ]
    assert anchors == []
    assert len(attempts) == 2


def test_plan_keeps_ordered_bounded_context_for_a_long_document(monkeypatch):
    goal = "校准压力阀"
    rows = _rows(
        f"{index} " + "阅读内容" * 270 + (goal if index == 24 else "") for index in range(64)
    )

    async def request(mimo, instructions, context, evidence, *, read_material):
        assert read_material
        assert context["partial_material"] is True
        selection = list(evidence.rows.values())
        assert selection[0] == rows[0]
        assert selection[-1] == rows[-1]
        assert rows[24] in selection
        numbering = [int(row["block_id"]) for row in selection]
        assert numbering == sorted(set(numbering))
        assert sum(len(row["text"]) + 32 for row in selection) <= 32_000
        return {"readings": [{"title": "校准", "text": "学习压力阀的校准顺序。"}]}

    monkeypatch.setattr(generation, "request", request)
    plan, _ = asyncio.run(whole_document.plan(None, [("正文", rows)], {}, goal, flexible=True))
    assert len(plan["readings"]) == 1
