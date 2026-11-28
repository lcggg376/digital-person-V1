import asyncio
import json

import httpx2 as httpx
import pytest

from app.core.config import Settings
from app.demo import DemoError
from app.learning import generation
from app.learning.deepseek import DeepSeekGrader

QUESTION = {
    "text": "怎样应对积压？",
    "criterion": "先暂停扩大，再核查异常样本。",
    "sources": [
        {
            "document_id": "private",
            "quote": "持续超限会造成积压。先暂停扩大范围，复盘耗时高的异常样本。",
            "locator": {"page": 4, "page_paragraph": 2, "heading_path": ["private"]},
        }
    ],
}


def _response(content, *, finish_reason="stop"):
    return httpx.Response(
        200,
        json={"choices": [{"finish_reason": finish_reason, "message": {"content": content}}]},
    )


def test_teaching_material_tool_rejects_an_attempt_to_read_another_document():
    requests = []

    def respond(request):
        body = json.loads(request.content)
        requests.append(body)
        call = {
            "id": "read-1",
            "type": "function",
            "function": {
                "name": "read_learning_material",
                "arguments": '{"document_id":"elsewhere"}',
            },
        }
        return httpx.Response(
            200,
            json={"choices": [{"finish_reason": "tool_calls", "message": {"tool_calls": [call]}}]},
        )

    grader = DeepSeekGrader(
        Settings(_env_file=None, deepseek_api_key="test-only"),
        transport=httpx.MockTransport(respond),
    )
    with pytest.raises(DemoError) as error:
        asyncio.run(grader.request_json("概括资料", {"material": "本轮正文"}, read_material=True))
    assert error.value.code == "LEARNING_GRADING_INVALID"
    assert len(requests) == 1
    assert "本轮正文" not in requests[0]["messages"][1]["content"]


def test_formal_grading_sends_only_question_answer_criteria_and_checked_evidence():
    def respond(request):
        assert str(request.url) == "https://grader.test/chat/completions"
        assert request.headers["authorization"] == "Bearer unit-test-only"
        body = json.loads(request.content)
        assert body["model"] == "test-deepseek"
        assert body["response_format"] == {"type": "json_object"}
        assert body["stream"] is False
        assert "review_advice" in body["messages"][0]["content"]
        assert json.loads(body["messages"][1]["content"]) == {
            "question": QUESTION["text"],
            "criterion": QUESTION["criterion"],
            "answer": "暂停扩张，并找出耗时异常。",
            "sources": [
                {
                    "locator": {"page": 4, "page_paragraph": 2},
                    "quote": QUESTION["sources"][0]["quote"],
                }
            ],
        }
        return _response(
            json.dumps(
                {
                    "rating": "答对",
                    "reason": "核心措施齐全。",
                    "reference_answer": QUESTION["criterion"],
                    "review_advice": "再比较两个积压案例，练习选择暂停时机。",
                }
            )
        )

    settings = Settings(
        _env_file=None,
        deepseek_api_key="unit-test-only",
        deepseek_model="test-deepseek",
        deepseek_base_url="https://grader.test",
    )
    grader = DeepSeekGrader(settings, transport=httpx.MockTransport(respond))
    assert asyncio.run(grader.grade(QUESTION, "暂停扩张，并找出耗时异常。")) == {
        "rating": "答对",
        "reason": "核心措施齐全。",
        "reference_answer": QUESTION["criterion"],
        "review_advice": "再比较两个积压案例，练习选择暂停时机。",
    }


def test_calibration_skip_remains_in_a_separate_provider_payload():
    calls = []

    def respond(request):
        calls.append(json.loads(json.loads(request.content)["messages"][1]["content"]))
        return _response(
            json.dumps(
                {
                    "rating": "未作答",
                    "reason": "没有提交答案。",
                    "reference_answer": QUESTION["criterion"],
                }
            )
        )

    settings = Settings(_env_file=None, deepseek_api_key="unit-test-only")
    grader = DeepSeekGrader(settings, transport=httpx.MockTransport(respond))
    skipped = asyncio.run(grader.grade(QUESTION, "", calibration_skip=True))
    assert skipped["rating"] == "未作答"
    assert "review_advice" not in skipped
    assert calls[-1]["event"] == "skip"
    with pytest.raises(DemoError, match="无效"):
        asyncio.run(grader.grade(QUESTION, "暂时不知道。"))
    assert "event" not in calls[-1]


def test_formal_grading_can_use_the_reviewed_criterion_without_a_locator():
    explanation = "试点扩大前先确认积压没有恶化。"

    def respond(request):
        system, message = json.loads(request.content)["messages"]
        assert "审核通过的判定要点" in system["content"]
        assert "不编造原文、出处" in system["content"]
        assert json.loads(message["content"]) == {
            "question": QUESTION["text"],
            "criterion": QUESTION["criterion"],
            "answer": "先暂停。",
            "sources": [],
            "knowledge_point": "试点积压处置",
            "material_explanation": explanation,
        }
        return _response(
            json.dumps(
                {
                    "rating": "部分答对",
                    "reason": "还需要核查异常样本。",
                    "reference_answer": QUESTION["criterion"],
                    "review_advice": "练习识别需要核查的异常样本。",
                }
            )
        )

    settings = Settings(_env_file=None, deepseek_api_key="unit-test-only")
    grader = DeepSeekGrader(settings, transport=httpx.MockTransport(respond))
    graded = asyncio.run(
        grader.grade(
            {
                **QUESTION,
                "sources": [],
                "topic": "试点积压处置",
                "material_explanation": explanation,
            },
            "先暂停。",
        )
    )
    assert graded["rating"] == "部分答对"
    assert graded["reference_answer"] == QUESTION["criterion"]
    assert graded["review_advice"]


def test_formal_grade_keeps_a_long_reason_and_fills_in_missing_review_advice():
    reason = "核心结论完整。" * 100
    content = json.dumps(
        {"rating": "答对", "reason": reason, "reference_answer": QUESTION["criterion"]}
    )
    settings = Settings(_env_file=None, deepseek_api_key="unit-test-only")
    grader = DeepSeekGrader(settings, transport=httpx.MockTransport(lambda _: _response(content)))

    graded = asyncio.run(grader.grade(QUESTION, "暂停扩张，并找出耗时异常。"))

    assert len(graded["reason"]) > 650
    assert graded["reference_answer"] == QUESTION["criterion"]
    assert "对照参考答案" in graded["review_advice"]


@pytest.mark.parametrize("content", ["", "[]", "{}", '{"rating":"答对","reason":""}'])
def test_invalid_provider_response_cannot_produce_a_formal_grade(content):
    settings = Settings(_env_file=None, deepseek_api_key="unit-test-only")
    grader = DeepSeekGrader(settings, transport=httpx.MockTransport(lambda _: _response(content)))
    with pytest.raises(DemoError) as problem:
        asyncio.run(grader.grade(QUESTION, "先暂停。"))
    assert problem.value.code == "LEARNING_GRADING_INVALID"


def _request_quiz(grader):
    return asyncio.run(
        generation.request(
            grader, "生成 mock 题组", {}, generation.Evidence(), assessment_generation=True
        )
    )


def test_structured_learning_requests_disable_reasoning_before_the_output_limit():
    def respond(request):
        body = json.loads(request.content)
        if body.get("thinking") != {"type": "disabled"}:
            return _response(None, finish_reason="length")
        return _response('{"questions":[]}')

    settings = Settings(_env_file=None, deepseek_api_key="unit-test-only")
    grader = DeepSeekGrader(settings, transport=httpx.MockTransport(respond))
    assert _request_quiz(grader) == {"questions": []}


@pytest.mark.parametrize(
    ("finish_reason", "content", "expected_budget"),
    [("stop", "    ", 8192), ("length", '{"questions":[', 16384)],
)
def test_structured_learning_requests_retry_unusable_provider_output_once(
    finish_reason, content, expected_budget
):
    requests = []

    def respond(request):
        body = json.loads(request.content)
        requests.append(body["max_tokens"])
        if len(requests) == 1:
            return _response(content, finish_reason=finish_reason)
        return _response('{"questions":[]}')

    settings = Settings(_env_file=None, deepseek_api_key="unit-test-only")
    grader = DeepSeekGrader(settings, transport=httpx.MockTransport(respond))
    assert _request_quiz(grader) == {"questions": []}
    assert requests == [8192, expected_budget]


def test_partial_json_never_publishes_and_reports_the_truncation(caplog):
    calls = 0

    def respond(_):
        nonlocal calls
        calls += 1
        return _response('{"questions":["UNLOGGED_TEXT"', finish_reason="length")

    settings = Settings(_env_file=None, deepseek_api_key="unit-test-only")
    grader = DeepSeekGrader(settings, transport=httpx.MockTransport(respond))
    with pytest.raises(DemoError) as problem:
        _request_quiz(grader)
    assert problem.value.code == "LEARNING_GRADING_TRUNCATED"
    assert calls == 2
    assert "truncated" in caplog.text
    assert "UNLOGGED_TEXT" not in caplog.text


def test_missing_deepseek_credentials_is_an_actionable_error_without_network():
    def respond(_):
        raise AssertionError("unconfigured requests must not reach the provider")

    grader = DeepSeekGrader(
        Settings(_env_file=None, deepseek_api_key=""), transport=httpx.MockTransport(respond)
    )
    with pytest.raises(DemoError) as problem:
        asyncio.run(grader.grade(QUESTION, "先暂停。"))
    assert problem.value.code == "LEARNING_GRADING_UNCONFIGURED"
