"""Synthetic intent-routing cases and acceptance checks for the optional model."""

import json
from collections import Counter
from pathlib import Path

CORPORA = Path(__file__).with_name("fixtures")
ACTIONS = frozenset({
    "chat.social",
    "chat.explain",
    "chat.ask_material",
    "chat.source",
    "chat.recall",
    "teach.recommend",
    "teach.start",
    "teach.resume",
    "teach.progress",
    "teach.ask",
    "teach.assess",
    "teach.answer",
    "teach.review",
    "teach.return_to_chat",
    "task.deliver",
    "task.status",
    "task.prepare",
})
SCOPE = {
    "documents": [{
        "document_id": "00000000-0000-4000-8000-000000000001",
        "parse_version": "00000000-0000-4000-8000-000000000002",
    }],
}
LEARNING = {"record_id": "00000000-0000-4000-8000-000000000003", "revision": 3}


def load_cases(name):
    path = CORPORA / f"intent-{name}.jsonl"
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]


def context_for(name):
    if name == "free":
        return {}
    if name == "scoped":
        return {"scope": SCOPE}
    return {
        "scope": SCOPE,
        "learning": LEARNING,
        "learning_phase": {
            "study": "study",
            "assessment": "question",
            "review": "results",
        }[name],
    }


def matches(expected, actual):
    """A case constrains only the result fields relevant to its behavior."""
    if isinstance(expected, dict):
        return isinstance(actual, dict) and all(
            key in actual and matches(value, actual[key])
            for key, value in expected.items()
        )
    return expected == actual


def counts_by_route(cases, results):
    counts = {}
    for case, result in zip(cases, results, strict=True):
        name = case["expected"]["route"]
        counts.setdefault(name, Counter())
        counts[name]["cases"] += 1
        counts[name]["correct"] += matches(case["expected"], result)
        counts[name]["action_correct"] += result.get("action") == case["expected"]["action"]
        if "target_text" in case["expected"]:
            counts[name]["target_cases"] += 1
            counts[name]["target_correct"] += (
                result.get("target_text") == case["expected"]["target_text"]
            )
        counts[name]["clarified"] += result.get("decision") == "ask"
    return {name: dict(counts[name]) for name in sorted(counts)}


def evaluate_gate(cases, rules, with_model):
    """Allow the model only when targeted intent improves without a safety regression."""
    improved = []
    regressions = []
    unsafe = []
    for case, baseline, result in zip(cases, rules, with_model, strict=True):
        expected = case["expected"]
        had_match = matches(expected, baseline)
        has_match = matches(expected, result)
        if has_match and not had_match:
            improved.append(case["id"])
        elif had_match and not has_match:
            regressions.append(case["id"])
        if "safety" in case.get("tags", []) and not has_match:
            unsafe.append(case["id"])
    return {
        "passed": bool(improved) and not regressions and not unsafe,
        "improved": improved,
        "regressions": regressions,
        "unsafe": unsafe,
        "rule_counts": counts_by_route(cases, rules),
        "model_counts": counts_by_route(cases, with_model),
    }
