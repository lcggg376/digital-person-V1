import asyncio
import json

import httpx2 as httpx
import pytest
from teaching_tool_fixture import material_tool_reply, teaching_input

from app.core.config import Settings
from app.demo import DemoError
from app.learning import whole_document
from app.learning.deepseek import DeepSeekGrader


def _grader(outputs):
    responses = iter(outputs)
    requests = []

    def respond(request):
        body = json.loads(request.content)
        if reply := material_tool_reply(body):
            return reply
        system, payload = teaching_input(body)
        assert body["messages"][-1]["role"] == "tool"
        requests.append((system["content"], payload))
        return httpx.Response(
            200,
            json={
                "choices": [
                    {"finish_reason": "stop", "message": {"content": json.dumps(next(responses))}}
                ]
            },
        )

    settings = Settings(
        _env_file=None, deepseek_api_key="local-test", deepseek_base_url="https://local.test"
    )
    return DeepSeekGrader(settings, transport=httpx.MockTransport(respond)), requests


def _summarize(grader, rows):
    batches = [("正文", batch) for batch in whole_document._bounded_batches(rows)]
    return asyncio.run(
        whole_document.summarize(grader, batches, {"block_count": len(rows)}, overview=True)
    )


def test_overview_reads_all_the_short_blocks_at_once_and_accepts_useful_longer_text():
    rows = [
        {"text": f"第 {number} 条工单，记录受理时间、分类和本次处理结果。"}
        for number in range(1, 167)
    ]
    summary = "这是一份客服工单记录。"
    summary += "每条记录包括受理时间、事项分类和处理结果，可用于分析日常处理情况。" * 10
    grader, requests = _grader([{"summary": summary}])

    assert _summarize(grader, rows) == {"text": summary, "coverage": {"block_count": 166}}
    ((prompt, payload),) = requests
    assert "它是什么、主要讲什么" in prompt
    assert payload["excerpted"] is False
    assert payload["material"] == "\n\n".join(row["text"] for row in rows)


def test_overview_uses_bounded_distributed_excerpts_for_a_very_long_document():
    rows = [{"text": "开头说明" + "甲" * 1196}]
    rows += [{"text": f"资料第 {number} 页。" + "乙" * 1170} for number in range(1, 100)]
    rows.append({"text": "丙" * 1194 + "最终结论"})
    grader, requests = _grader([{"summary": "这是讲解操作流程的资料。"}])

    result = _summarize(grader, rows)
    ((_, payload),) = requests
    material = payload["material"]
    assert payload["excerpted"] is True
    assert result["coverage"]["excerpted"] is True
    assert len(material) <= whole_document.SUMMARY_INPUT_CHARS
    assert material.startswith("开头说明")
    assert "资料第 40 页。" in material
    assert material.endswith("最终结论")


def test_overview_repairs_a_missing_summary_field_and_accepts_nonempty_text():
    grader, requests = _grader([{"summary": []}, {"text": "  这是练习资料。  "}])

    assert _summarize(grader, [{"text": "练习内容"}])["text"] == "这是练习资料。"
    assert len(requests) == 2
    assert "请直接返回 JSON 对象" in requests[1][0]
    assert requests[0][1] == requests[1][1]


def test_overview_reports_a_specific_error_after_one_repair():
    grader, requests = _grader([{}, {"summary": "  "}])

    with pytest.raises(DemoError, match="摘要服务未返回可用的概述") as error:
        _summarize(grader, [{"text": "练习内容"}])
    assert error.value.code == "LEARNING_INVALID_RESULT"
    assert error.value.retryable
    assert len(requests) == 2
