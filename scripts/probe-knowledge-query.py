"""Run the fixed knowledge evaluation against an isolated local PostgreSQL schema."""

import argparse
import asyncio
import hashlib
import json
import shutil
import subprocess
import sys
from contextlib import contextmanager
from io import BytesIO
from pathlib import Path
from uuid import uuid4
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "scripts/fixtures/knowledge-evaluation"
CACHE = ROOT / ".cache/knowledge-evaluation"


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
    sys.path.append(str(ROOT / "digital-backend"))
    from evaluation_suites.knowledge import run, text_provider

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
