"""Run the fixed knowledge evaluation against an isolated local PostgreSQL schema."""

import argparse
import asyncio
import hashlib
import json
import math
import shutil
import statistics
import subprocess
import sys
import time
from contextlib import contextmanager
from io import BytesIO
from itertools import zip_longest
from pathlib import Path
from uuid import uuid4
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "scripts/fixtures/knowledge-evaluation"
CACHE = ROOT / ".cache/knowledge-evaluation"
MODES = ("vector", "keyword", "hybrid")


@contextmanager
def backend_root(baseline):
    revision = subprocess.check_output(
        ["git", "rev-parse", "--verify", f"{baseline or 'HEAD'}^{{commit}}"],
        cwd=ROOT,
        text=True,
    ).strip()
    if not baseline:
        yield ROOT / "digital-backend", revision
        return
    paths = subprocess.check_output(
        [
            "git",
            "ls-tree",
            "--name-only",
            revision,
            "digital-backend/app",
            "digital-backend/evaluation",
        ],
        cwd=ROOT,
        text=True,
    ).splitlines()
    archive = subprocess.check_output(
        ["git", "archive", "--format=zip", revision, *paths], cwd=ROOT
    )
    folder = CACHE / f"baseline-{uuid4().hex}"
    folder.mkdir()
    try:
        with ZipFile(BytesIO(archive)) as files:
            files.extractall(folder)
        yield folder / "digital-backend", revision
    finally:
        if folder.resolve().parent == CACHE.resolve():
            shutil.rmtree(folder)


def app_fingerprint(app):
    digest = hashlib.sha256()
    for path in sorted(app.rglob("*")):
        if path.suffix in {".py", ".sql"}:
            digest.update(path.relative_to(app).as_posix().encode())
            digest.update(hashlib.sha256(path.read_bytes()).digest())
    evaluator = app.parent / "evaluation/fixed_answer.py"
    if evaluator.exists():
        digest.update(evaluator.read_bytes())
    return digest.hexdigest()


def fixed_answer():
    from app.knowledge import answer as shared

    if hasattr(shared, "answer"):
        return shared.answer  # Older archived revisions.
    from evaluation.fixed_answer import answer

    return answer


def text_provider(settings):
    from app import demo

    if hasattr(demo, "DeepSeekText"):
        return demo.DeepSeekText(settings), settings.deepseek_model
    return demo.MiMo(settings), settings.mimo_chat_model


def import_samples(repository, model, samples):
    from app.knowledge.embedding import make_chunks
    from app.knowledge.parsing import parse_document

    published = {}
    for name, sample in samples.items():
        path = FIXTURES / sample["file"]
        contents = path.read_bytes()
        digest = hashlib.sha256(contents).hexdigest()
        if digest != sample["sha256"]:
            raise ValueError(f"样本校验值改变: {name}")
        doc = repository.import_document(
            uuid4(), path.name, sample["format"], len(contents), digest
        )
        owner = uuid4()
        job = repository.claim(owner)
        if job["document_id"] != doc["id"]:
            raise ValueError(f"处理任务与本次导入不符: {name}")
        parsed = parse_document(path, sample["format"], doc["id"], uuid4())
        chunks = make_chunks(parsed.blocks)
        vectors = model.embed([chunk.text for chunk in chunks])
        repository.publish(job["id"], owner, parsed, chunks, vectors)
        chapters = repository.chapters(doc["id"])
        blocks = repository.content(doc["id"], limit=100)
        if len(blocks["items"]) != blocks["total"]:
            raise ValueError(f"小型评测样本超过一个正文页: {name}")
        published[name] = {
            "sha256": digest,
            "document_id": doc["id"],
            "parse_version": chapters["parse_version"],
            "chapters": chapters["items"],
            "blocks": blocks["items"],
        }
    return published


def source_identity(row):
    return tuple(str(row[field]) for field in ("document_id", "parse_version", "block_id"))


def locator_matches(original, expected):
    return all(original.get(field) == value for field, value in expected.items())


def resolve_anchors(manifest, published):
    anchors = {}
    for name, anchor in manifest.items():
        sample = published[anchor["sample"]]
        matches = [
            block
            for block in sample["blocks"]
            if locator_matches(block["locator"], anchor["locator"])
            and anchor["quote"] in block["text"]
        ]
        if len(matches) != 1:
            raise ValueError(f"找不到唯一原文锚点: {name}")
        block = matches[0]
        anchors[name] = {
            **anchor,
            "identity": source_identity({**block, "block_id": block["id"]}),
        }
    return anchors


def resolve_scope(case, published):
    documents = []
    allowed = {}
    for choice in case["scope"]:
        sample = published[choice["sample"]]
        entry = {field: sample[field] for field in ("document_id", "parse_version")}
        blocks = sample["blocks"]
        if chapter := choice.get("chapter"):
            matches = [
                row for row in sample["chapters"] if row["available"] and row["title"] == chapter
            ]
            if len(matches) != 1:
                raise ValueError(f"找不到唯一可选章节: {case['id']}, {chapter}")
            entry["chapter_id"] = matches[0]["id"]
            blocks = blocks[matches[0]["start"] : matches[0]["end"]]
        documents.append(entry)
        allowed.update(
            {source_identity({**block, "block_id": block["id"]}): block for block in blocks}
        )
    return {"documents": documents}, allowed


class SearchTrace:
    def __init__(self, repository):
        self.repository = repository
        self.searches = []

    def __getattr__(self, name):
        return getattr(self.repository, name)

    def search_hybrid(self, *args, **kwargs):
        rows = self.repository.search_hybrid(*args, **kwargs)
        self.searches.append(rows)
        return rows

    def ranking(self):
        return [row for batch in zip_longest(*self.searches) for row in batch if row is not None]


class FixtureModel:
    def __init__(self, case, anchors, behavior):
        self.case, self.anchors, self.behavior = case, anchors, behavior

    async def call(self, body):
        from app.demo import DemoError

        if self.behavior == "timeout":
            raise DemoError("UPSTREAM_TIMEOUT", "评测注入的模型超时", 504)
        payload = json.loads(body["messages"][1]["content"])
        if "items" in payload:
            result = {"supported": [item["claim"] == item["quote"] for item in payload["items"]]}
        else:
            evidence = payload["evidence"]
            claims = []
            for group in self.case["required"]:
                matches = (
                    (self.anchors[name]["quote"], row["id"])
                    for name in group
                    for row in evidence
                    if self.anchors[name]["quote"] in row["text"]
                )
                if matched := next(matches, None):
                    quote, identity = matched
                    claims.append({"evidence_id": identity, "quote": quote, "text": quote})
            if self.behavior == "forged_quote":
                claims = [
                    {
                        "evidence_id": evidence[0]["id"],
                        "quote": "虚构原文",
                        "text": "虚构原文",
                    }
                ]
            if self.behavior == "forged_id":
                claims = [
                    {
                        "evidence_id": "E9999",
                        "quote": evidence[0]["text"],
                        "text": "虚构结论",
                    }
                ]
            result = {
                "claims": claims,
                "insufficient": self.case["expected"] in ("partial", "uncovered")
                or len(claims) < len(self.case["required"]),
                "general": "",
            }
        return {"choices": [{"message": {"content": json.dumps(result, ensure_ascii=False)}}]}


class ObservedModel:
    def __init__(self, settings, model, started):
        self.settings, self.model, self.started = settings, model, started
        self.message = lambda result: result["choices"][0]["message"]
        self.evidence, self.checks = [], []
        self.retrieval_ms = None

    async def call(self, body):
        payload = json.loads(body["messages"][1]["content"])
        if "evidence" in payload:
            self.retrieval_ms = (time.perf_counter() - self.started) * 1000
            self.evidence.extend(payload["evidence"])
        result = await self.model.call(body)
        if "items" in payload:
            try:
                verdicts = json.loads(
                    self.message(result)["content"]
                    .strip()
                    .removeprefix("```json")
                    .removesuffix("```")
                )["supported"]
                self.checks.extend(
                    {**item, "supported": supported}
                    for item, supported in zip(payload["items"], verdicts, strict=True)
                )
            except (KeyError, TypeError, ValueError, AttributeError):
                pass  # The application's response validation owns malformed results.
        return result


def valid_origin(row, allowed):
    block = allowed.get(source_identity(row))
    if not block or not locator_matches(
        row["locator"],
        {key: value for key, value in block["locator"].items() if value is not None},
    ):
        return False
    start = row.get("start_offset", 0)
    end = row.get("end_offset", len(block["text"]))
    if (
        not isinstance(start, int)
        or not isinstance(end, int)
        or not 0 <= start < end <= len(block["text"])
    ):
        return False
    return "text" not in row or row["text"] == block["text"][start:end]


def anchor_ranks(rows, groups, anchors):
    positions = []
    for group in groups:
        positions.append(
            next(
                (
                    rank
                    for rank, (identity, text) in enumerate(rows, 1)
                    if any(
                        identity == anchors[name]["identity"] and anchors[name]["quote"] in text
                        for name in group
                    )
                ),
                None,
            )
        )
    return positions


def assembled_rows(evidence, ranking):
    resolved, ambiguous = [], []
    for item in evidence:
        identities = {
            source_identity(row) for row in ranking if row["text"].startswith(item["text"])
        }
        resolved.append((next(iter(identities)) if len(identities) == 1 else None, item["text"]))
        if len(identities) > 1:
            ambiguous.extend((identity, item["text"]) for identity in identities)
    return resolved, ambiguous


def cited_rows(response, allowed, checks):
    rows = []
    citations = response["citations"]
    for segment in response["segments"]:
        if segment["kind"] != "grounded":
            continue
        for index in segment["citations"]:
            if not 0 <= index < len(citations) or not valid_origin(citations[index], allowed):
                continue
            row = citations[index]
            identity = source_identity(row)
            original = allowed[identity]["text"]
            start = row.get("start_offset", 0)
            end = row.get("end_offset", len(original))
            for check in checks:
                if (
                    check["supported"] is True
                    and check["claim"].strip() == segment["text"]
                    and check["quote"] in original[start:end]
                ):
                    rows.append((identity, check["quote"]))
    return rows


def outcome(answer):
    kinds = {segment["kind"] for segment in answer["segments"]}
    if "clarification" in kinds:
        return "clarification"
    if "grounded" in kinds:
        return "partial" if "insufficient" in kinds else "answered"
    return "uncovered" if "insufficient" in kinds else "unclassified"


def first_failure(result, k):
    if result["observed"] == "service_error":
        return "service_error"
    if not result["retrieval_positions_valid"] or any(
        rank is None or rank > k for rank in result["required_ranks"]
    ):
        return "recall"
    if (
        not result["citation_positions_valid"]
        or any(rank is None for rank in result["cited_ranks"])
        or result["observed"] != result["expected"]
    ):
        missing_from_payload = [
            ambiguous
            for rank, ambiguous, cited in zip(
                result["assembled_ranks"],
                result["assembly_ambiguous"],
                result["cited_ranks"],
                strict=True,
            )
            if rank is None and cited is None
        ]
        if False in missing_from_payload:
            return "assembly"
        if missing_from_payload:
            return "assembly_unverified"
        return "answer_or_citation"
    return None


async def evaluate(
    repository,
    settings,
    case,
    mode,
    anchors,
    published,
    k,
    *,
    model=None,
    behavior=None,
):
    from app.demo import DemoError

    answer = fixed_answer()

    scope, allowed = resolve_scope(case, published)
    groups = case["required"]
    for group in groups:
        if not all(anchors[name]["identity"] in allowed for name in group):
            raise ValueError(f"预期原文超出固定范围: {case['id']}")
    trace = SearchTrace(repository)
    started = time.perf_counter()
    observer = ObservedModel(settings, model or FixtureModel(case, anchors, behavior), started)
    error = None
    try:
        response = await answer(
            observer, trace, case["question"], case.get("history", []), scope, mode
        )
        observed = outcome(response)
    except DemoError as exc:
        error = exc.code
        observed = (
            "scope_invalid" if error in ("SCOPE_INVALID", "DOCUMENT_NOT_FOUND") else "service_error"
        )
        response = {"citations": [], "segments": []}
    round_ms = (time.perf_counter() - started) * 1000
    ranking = trace.ranking()
    citations = response["citations"]
    retrieval_ranks = anchor_ranks(
        [(source_identity(row), row["text"]) for row in ranking], groups, anchors
    )
    assembled, ambiguous = assembled_rows(observer.evidence, ranking)
    result = {
        "id": case["id"],
        "group": case["group"],
        "mode": mode,
        "expected": case["expected"],
        "observed": observed,
        "error_code": error,
        "required_ranks": retrieval_ranks,
        "assembled_ranks": anchor_ranks(assembled, groups, anchors),
        "assembly_ambiguous": [
            rank is not None for rank in anchor_ranks(ambiguous, groups, anchors)
        ],
        "cited_ranks": anchor_ranks(
            cited_rows(response, allowed, observer.checks), groups, anchors
        ),
        "first_valid_rank": min(
            (rank for rank in retrieval_ranks if rank is not None), default=None
        ),
        "candidate_count": len(ranking),
        "model_evidence_count": len(observer.evidence),
        "retrieval_positions_valid": all(valid_origin(row, allowed) for row in ranking),
        "citation_positions_valid": all(valid_origin(row, allowed) for row in citations),
        "retrieval_ms": observer.retrieval_ms,
        "round_ms": round_ms,
        "support_checks": observer.checks,
        "segments": response["segments"],
        "citations": [
            {
                "locator": row["locator"],
                "sample": next(
                    (
                        name
                        for name, doc in published.items()
                        if str(doc["document_id"]) == str(row["document_id"])
                    ),
                    None,
                ),
            }
            for row in citations
        ],
    }
    failure = first_failure(result, k)
    result["first_failure"] = failure
    return result


def quantiles(values):
    ordered = sorted(values)
    return {
        "p50": statistics.median(ordered) if ordered else None,
        "p95": ordered[math.ceil(0.95 * len(ordered)) - 1] if ordered else None,
        "sample_count": len(ordered),
    }


def summarize(results, k):
    summary = {}
    for mode in MODES:
        rows = [row for row in results if row["mode"] == mode]
        anchored = [row for row in rows if row["required_ranks"]]
        multi = [row for row in anchored if len(row["required_ranks"]) > 1]
        summary[mode] = {
            "cases": len(rows),
            "top_k_hits": sum(
                row["first_valid_rank"] is not None and row["first_valid_rank"] <= k
                for row in anchored
            ),
            "anchored_cases": len(anchored),
            "multi_groups_found": sum(
                rank is not None and rank <= k for row in multi for rank in row["required_ranks"]
            ),
            "multi_groups_required": sum(len(row["required_ranks"]) for row in multi),
            "complete_multi_group_cases": sum(
                all(rank is not None and rank <= k for rank in row["required_ranks"])
                for row in multi
            ),
            "multi_group_cases": len(multi),
            "expected_answer_outcomes": sum(row["first_failure"] is None for row in rows),
            "timeouts": sum(
                bool(row["error_code"]) and row["error_code"].endswith("TIMEOUT") for row in rows
            ),
            "retrieval_ms": quantiles(
                row["retrieval_ms"] for row in rows if row["retrieval_ms"] is not None
            ),
            "round_ms": quantiles(
                row["round_ms"] for row in rows if row["observed"] != "service_error"
            ),
        }
    return summary


def verify_history_anchors(repository, anchor, *, deleted=False):
    from app.knowledge.sources import source_statuses

    document_id, parse_version, block_id = anchor["identity"]
    recorded = {
        "document_id": document_id,
        "parse_version": parse_version,
        "block_id": block_id,
        "locator": anchor["locator"],
        "quote": anchor["quote"],
    }
    references = {
        "recorded": recorded,
        "old_version": {**recorded, "parse_version": str(uuid4())},
        "changed_offsets": {**recorded, "start_offset": 0, "end_offset": 1},
    }
    with repository.transaction() as connection:
        items = source_statuses(connection, references.values())
    expected = ("deleted",) * 3 if deleted else ("available", "version_changed", "invalid_location")
    observed = tuple(item["status"] for item in items)
    return {
        "expected": dict(zip(references, expected, strict=True)),
        "observed": dict(zip(references, observed, strict=True)),
        "passed": observed == expected,
    }


async def run(repository, model, settings, manifest, real_model, *, history_available):
    from app.knowledge.reindex import rebuild

    k = manifest["k"]
    published = import_samples(repository, model, manifest["samples"])
    anchors = resolve_anchors(manifest["anchors"], published)
    cases = [case for case in manifest["cases"] if not case.get("delete_before")]
    controlled = [
        await evaluate(repository, settings, case, mode, anchors, published, k)
        for mode in MODES
        for case in cases
    ]
    real = []
    if real_model:
        limiter = asyncio.Semaphore(2)
        provider, _ = text_provider(settings)

        async def call(case, mode):
            async with limiter:
                return await evaluate(
                    repository, settings, case, mode, anchors, published, k, model=provider
                )

        real = await asyncio.gather(*(call(case, mode) for mode in MODES for case in cases))

    after_rebuild = []
    rebuild(repository, published["expenses"]["document_id"], embed=model.embed)
    actual = repository.chapters(published["expenses"]["document_id"])
    if actual["parse_version"] != published["expenses"]["parse_version"]:
        raise ValueError("同版重建改动了解析版本")
    for mode in MODES:
        for case in cases:
            if case["id"] in {"formula", "two-parts"}:
                after_rebuild.append(
                    await evaluate(repository, settings, case, mode, anchors, published, k)
                )
    history = {}
    if history_available:
        history["same_version_rebuild"] = verify_history_anchors(
            repository, anchors["sumif-formula"]
        )
    negative = {}
    for behavior in ("timeout", "forged_id", "forged_quote"):
        expected = "service_error" if behavior == "timeout" else "uncovered"
        case = {
            **cases[0],
            "id": f"injected-{behavior}",
            "expected": expected,
            "required": [],
        }
        negative[behavior] = await evaluate(
            repository,
            settings,
            case,
            "hybrid",
            anchors,
            published,
            k,
            behavior=behavior,
        )
    no_matches = {
        **cases[0],
        "id": "empty-candidates",
        "question": "ZXQ2468",
        "expected": "uncovered",
        "required": [],
    }
    negative["empty_candidates"] = await evaluate(
        repository, settings, no_matches, "keyword", anchors, published, k
    )
    for case in manifest["cases"]:
        if deleted := case.get("delete_before"):
            repository.delete(published[deleted]["document_id"])
            negative[case["id"]] = [
                await evaluate(repository, settings, case, mode, anchors, published, k)
                for mode in MODES
            ]
            if history_available:
                history["after_deletion"] = verify_history_anchors(
                    repository, anchors["current-threshold"], deleted=True
                )
    rejected = [
        row
        for result in negative.values()
        for row in (result if isinstance(result, list) else [result])
    ]
    hard_failures = [
        row["id"] for row in rejected if row["observed"] != row["expected"] or row["citations"]
    ]
    if negative["empty_candidates"]["candidate_count"] != 0:
        hard_failures.append("empty-candidates")
    hard_failures.extend(name for name, result in history.items() if not result["passed"])
    hard_failures.extend(
        f"{row['id']}/{row['mode']}"
        for row in [*controlled, *real, *after_rebuild]
        if not row["retrieval_positions_valid"] or not row["citation_positions_valid"]
    )
    return {
        "samples": {
            name: {key: doc[key] for key in ("sha256", "document_id", "parse_version")}
            for name, doc in published.items()
        },
        "controlled": {"summary": summarize(controlled, k), "cases": controlled},
        "real_model": {"summary": summarize(real, k), "cases": real} if real else None,
        "same_version_rebuild": after_rebuild,
        "controlled_failures": negative,
        "history_anchors": history,
        "hard_failures": list(dict.fromkeys(hard_failures)),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--baseline", metavar="REV", help="run the backend from an archived Git commit"
    )
    parser.add_argument(
        "--real-model",
        action="store_true",
        help="send the self-authored corpus to the revision's text provider (currently DeepSeek)",
    )
    parser.add_argument(
        "--name",
        default="latest",
        help="report filename prefix under .cache/knowledge-evaluation",
    )
    args = parser.parse_args()
    if not args.name or not all(ch.isascii() and (ch.isalnum() or ch in "-_") for ch in args.name):
        parser.error("--name must contain only ASCII letters, digits, '-' or '_'")
    CACHE.mkdir(parents=True, exist_ok=True)
    manifest = json.loads((FIXTURES / "cases.json").read_text(encoding="utf-8"))
    with backend_root(args.baseline) as (backend, commit):
        sys.path.insert(0, str(backend))
        import app.knowledge.answer as qa
        from app.core.config import Settings
        from app.knowledge.embedding import LocalEmbedding
        from app.knowledge.repository import KnowledgeRepository

        if Path(qa.__file__).resolve().parents[2] != backend.resolve():
            raise ValueError("问答代码和指定版本目录不符")
        fingerprint = app_fingerprint(backend / "app")
        connection = json.loads(
            (ROOT / ".data/knowledge-connection.json").read_text(encoding="utf-8-sig")
        )
        settings = Settings(_env_file=ROOT / "digital-backend/.env")
        model = LocalEmbedding(ROOT / ".cache/embeddings/bge-small-zh-v1.5")
        qa._model = model  # Keep query embeddings on the same pinned model as indexing.
        repository = KnowledgeRepository(connection, schema="knowledge_test_" + uuid4().hex)
        repository.migrate()
        try:
            results = asyncio.run(
                run(
                    repository,
                    model,
                    settings,
                    manifest,
                    args.real_model,
                    history_available=(backend / "app/knowledge/sources.py").is_file(),
                )
            )
        finally:
            repository.drop_test_schema()
    report = {
        "corpus_version": manifest["version"],
        "k": manifest["k"],
        "code_commit": commit,
        "backend": "archive" if args.baseline else "workspace",
        "backend_sha256": fingerprint,
        "dispatch": "fixed",
        "embedding": {
            "id": model.model_id,
            "revision": model.revision,
            "dimensions": model.dimensions,
        },
        "chat_model": text_provider(settings)[1] if args.real_model else None,
        **results,
    }
    path = CACHE / f"{args.name}.json"
    path.write_text(
        json.dumps(report, ensure_ascii=False, indent=2, default=str) + "\n",
        encoding="utf-8",
    )
    print(path)
    if report["hard_failures"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
