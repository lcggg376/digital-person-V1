"""Compare intent rules and the optional live model on synthetic utterances."""

import argparse
import asyncio
import json
import sys
from collections import defaultdict
from pathlib import Path
from time import monotonic
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "digital-backend"))

from app.core.config import Settings
from app.demo import DeepSeekText
from app.intent_routing import decide
from evaluation_suites.intent import (
    LEARNING,
    SCOPE,
    context_for,
    counts_by_route,
    evaluate_gate,
    load_cases,
    matches,
)

DOCUMENTS = {
    "木舟统计手册": {"aliases": ("木舟", "木州"), "scope": SCOPE},
    "橙灯数据笔记": {
        "aliases": ("橙灯",),
        "scope": {
            "documents": [{
                "document_id": "00000000-0000-4000-8000-000000000004",
                "parse_version": "00000000-0000-4000-8000-000000000005",
            }],
        },
    },
}


def synthetic_candidates(_request, action, target, scope, learning, task_kind):
    """A catalog fixture. No local database, history, or files are opened."""
    if action == "task.status":
        return [{"id": "synthetic-job", "label": "合成导入任务", "status": "succeeded"}]
    if action in ("teach.resume", "teach.progress", "teach.review"):
        return [{
            "id": LEARNING["record_id"], "label": "合成学习记录",
            "record_id": LEARNING["record_id"], "document_id": SCOPE["documents"][0]["document_id"],
        }]
    selected = {value["document_id"] for value in (scope or {}).get("documents", [])}
    return [
        {
            "id": item["scope"]["documents"][0]["document_id"],
            "label": label,
            "scope": item["scope"],
        }
        for label, item in DOCUMENTS.items()
        if (
            any(alias in target for alias in item["aliases"]) if target
            else not selected or item["scope"]["documents"][0]["document_id"] in selected
        )
    ]


def latency_summary(samples):
    ordered = sorted(samples)
    return {
        "p50_ms": round(ordered[(len(ordered) - 1) // 2], 1),
        "p95_ms": round(ordered[min((len(ordered) * 95 + 99) // 100 - 1, len(ordered) - 1)], 1),
    }


async def replay(cases, model=None):
    results, elapsed = [], []
    slices = {dimension: defaultdict(list) for dimension in ("channel", "action", "reason")}
    with patch("app.intent_routing.resolve_candidates", synthetic_candidates):
        for case in cases:
            channel = "voice" if "asr" in case.get("tags", []) else "text"
            start = monotonic()
            result = await decide(
                SimpleNamespace(), case["text"], model=model, channel=channel,
                **context_for(case["context"]),
            )
            results.append(result)
            duration = 1000 * (monotonic() - start)
            elapsed.append(duration)
            outcome = (duration, matches(case["expected"], result), result["decision"] == "ask")
            slices["channel"][channel].append(outcome)
            slices["action"][case["expected"]["action"]].append(outcome)
            slices["reason"][result["reason_code"]].append(outcome)
    breakdown = {
        dimension: {
            name: {
                "cases": len(rows),
                "accuracy": round(sum(correct for _, correct, _ in rows) / len(rows), 3),
                "clarification_ratio": round(sum(ask for _, _, ask in rows) / len(rows), 3),
                **latency_summary([duration for duration, _, _ in rows]),
            }
            for name, rows in sorted(groups.items())
        }
        for dimension, groups in slices.items()
    }
    return results, latency_summary(elapsed), breakdown


async def run(cases, provider):
    rules, rule_latency, rule_breakdown = await replay(cases)
    if provider is None:
        return {
            "mode": "rules-only",
            "case_count": len(cases),
            "rule_counts": counts_by_route(cases, rules),
            "rule_latency": rule_latency,
            "rule_breakdown": rule_breakdown,
        }

    provider_results = []

    async def model(prompt, payload):
        provider_results.append("started")
        index = len(provider_results) - 1
        try:
            result = await provider(prompt, payload)
        except asyncio.CancelledError:
            provider_results[index] = "timed_out"
            raise
        except Exception:
            provider_results[index] = "provider_error"
            raise
        else:
            provider_results[index] = "responded"
            return result

    combined, model_latency, model_breakdown = await replay(cases, model)
    report = evaluate_gate(cases, rules, combined)
    return {
        "mode": "live-model",
        "case_count": len(cases),
        "provider_calls": len(provider_results),
        "provider_responses": provider_results.count("responded"),
        "provider_timeouts": provider_results.count("timed_out"),
        "provider_errors": provider_results.count("provider_error"),
        "rule_latency": rule_latency,
        "model_latency": model_latency,
        "rule_breakdown": rule_breakdown,
        "model_breakdown": model_breakdown,
        **report,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--corpus", choices=("replay", "holdout"), default="holdout")
    parser.add_argument(
        "--live-model", action="store_true",
        help="用已配置模型评估固定的合成留出集。默认只回放本地规则。",
    )
    args = parser.parse_args()
    provider = None
    if args.live_model:
        if args.corpus != "holdout":
            parser.error("真实模型启用评测仅使用留出集")
        settings = Settings()
        if not settings.deepseek_api_key.get_secret_value().strip():
            parser.error("真实模型评测需要 DIGITAL_DEEPSEEK_API_KEY")
        provider = DeepSeekText(settings).complete_intent
    report = asyncio.run(run(load_cases(args.corpus), provider))
    print(json.dumps(report, ensure_ascii=False, indent=2))
    return int(args.live_model and not report["passed"])


if __name__ == "__main__":
    raise SystemExit(main())
