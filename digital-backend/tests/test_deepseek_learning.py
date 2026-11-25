import asyncio
import json

import httpx2 as httpx
import pytest

from app.core.config import Settings
from app.demo import DemoError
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


def _response(content):
    return httpx.Response(
        200, json={"choices": [{"finish_reason": "stop", "message": {"content": content}}]}
    )


def test_formal_grading_sends_only_question_answer_criteria_and_checked_evidence():
    def respond(request):
        assert str(request.url) == "https://grader.test/chat/completions"
        assert request.headers["authorization"] == "Bearer unit-test-only"
        body = json.loads(request.content)
        assert body["model"] == "test-deepseek"
        assert body["response_format"] == {"type": "json_object"}
        assert body["stream"] is False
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
    assert asyncio.run(grader.grade(QUESTION, "暂停扩张，并找出耗时异常。"))["rating"] == "答对"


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
    assert asyncio.run(grader.grade(QUESTION, "", calibration_skip=True))["rating"] == "未作答"
    assert calls[-1]["event"] == "skip"
    with pytest.raises(DemoError, match="无效"):
        asyncio.run(grader.grade(QUESTION, "暂时不知道。"))
    assert "event" not in calls[-1]


@pytest.mark.parametrize("content", ["", "[]", "{}", '{"rating":"答对","reason":""}'])
def test_invalid_provider_response_cannot_produce_a_formal_grade(content):
    settings = Settings(_env_file=None, deepseek_api_key="unit-test-only")
    grader = DeepSeekGrader(settings, transport=httpx.MockTransport(lambda _: _response(content)))
    with pytest.raises(DemoError) as problem:
        asyncio.run(grader.grade(QUESTION, "先暂停。"))
    assert problem.value.code == "LEARNING_GRADING_INVALID"


def test_missing_deepseek_credentials_is_an_actionable_error_without_network():
    def respond(_):
        raise AssertionError("unconfigured requests must not reach the provider")

    grader = DeepSeekGrader(
        Settings(_env_file=None, deepseek_api_key=""), transport=httpx.MockTransport(respond)
    )
    with pytest.raises(DemoError) as problem:
        asyncio.run(grader.grade(QUESTION, "先暂停。"))
    assert problem.value.code == "LEARNING_GRADING_UNCONFIGURED"
