import pytest

from app.intent_routing import classify
from evaluation_suites.intent import ACTIONS, context_for, evaluate_gate, load_cases, matches

REPLAY = load_cases("replay")
HOLDOUT = load_cases("holdout")


@pytest.mark.parametrize("case", REPLAY, ids=[case["id"] for case in REPLAY])
def test_chinese_replay_matches_intent_contract(case):
    result = classify(case["text"], **context_for(case["context"]))
    assert matches(case["expected"], result), result


def test_corpora_cover_all_actions_and_holdout_is_separate():
    assert len(REPLAY) >= 60
    for cases in (REPLAY, HOLDOUT):
        assert {case["expected"]["action"] for case in cases} == ACTIONS
        assert len({case["id"] for case in cases}) == len(cases)
    assert {case["text"] for case in REPLAY}.isdisjoint(case["text"] for case in HOLDOUT)


@pytest.mark.parametrize("text", ["就它", "确认使用", "选这份", "好的", "小七，可以。"])
def test_pending_confirmation_never_resolves_without_a_pending_operation(text):
    assert classify(text)["decision"] == "ask"
    result = classify(text, pending_choice=True)
    assert result["decision"] == "open_entry"
    assert result["reason_code"] == "confirm_pending"
    assert result["action"] is None


@pytest.mark.parametrize("text", ["取消", "不用选了", "算了"])
def test_pending_choice_cancellation_does_not_affect_other_turns(text):
    assert classify(text)["reason_code"] != "cancel_pending"
    result = classify(text, pending_choice=True)
    assert result["decision"] == "open_entry"
    assert result["reason_code"] == "cancel_pending"
    assert result["action"] is None


def test_holdout_gate_requires_improvement_and_preserves_protected_cases():
    normal = {"route": "chat", "action": "chat.explain"}
    safe = {"route": "teach", "action": "teach.ask"}
    unsafe = {"route": "teach", "action": "teach.answer"}
    cases = [
        {"id": "ordinary", "expected": normal},
        {"id": "question", "expected": safe, "tags": ["safety"]},
    ]
    assert evaluate_gate(cases, [safe, safe], [normal, safe])["passed"]
    assert not evaluate_gate(cases, [normal, safe], [normal, safe])["passed"]
    report = evaluate_gate(cases, [safe, safe], [normal, unsafe])
    assert not report["passed"]
    assert report["improved"] == ["ordinary"]
    assert report["regressions"] == ["question"]
    assert report["unsafe"] == ["question"]


def test_model_fallback_separates_soft_intent_from_unresolved_reference():
    soft = classify("把我们昨天没收尾的那一课接起来吧。")
    assert soft["reason_code"] == "ambiguous"
    unclear = classify("继续")
    assert unclear["decision"] == "ask"
    assert unclear["reason_code"] == "explicit_clarification"
    everyday = classify("小七，窗外为什么飘着一片云")
    assert everyday["action"] == "chat.explain"
    assert everyday["reason_code"] != "ambiguous"
