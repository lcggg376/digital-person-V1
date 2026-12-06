"""Exercise the actual archived API and Worker against a migrated fixture schema."""

import argparse
import io
import json
import os
import re
import subprocess
import sys
from datetime import UTC, datetime
from pathlib import Path
from uuid import uuid4
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[1]
RUNS = ROOT / ".cache" / "admin-rollback-probe"
DEFAULT_CONNECTION = ROOT / ".data" / "knowledge-connection.json"
ORIGIN = "http://127.0.0.1:8000"
ADMIN = "/api/v1/admin"
LIBRARY = "/api/v1/knowledge"
HISTORY = "Regression fixture for the already published reading."
PENDING = "Regression fixture for a queued import processed after rollback."


def _check(condition, message):
    if not condition:
        raise RuntimeError(message)


def _git(*arguments):
    return subprocess.check_output(["git", *arguments], cwd=ROOT)


def _archive(commit, directory):
    archive = _git("archive", "--format=zip", commit, "digital-backend/app")
    with ZipFile(io.BytesIO(archive)) as files:
        if any(
            not (directory / member).resolve().is_relative_to(directory)
            for member in files.namelist()
        ):
            raise RuntimeError("旧版源码压缩包包含越界路径")
        files.extractall(directory)
    backend = directory / "digital-backend"
    _check((backend / "app" / "main.py").is_file(), "指定提交缺少上一版 API")
    _check(not (backend / "app" / "admin").exists(), "请选择管理后台上线前的提交")
    return backend


def _loopback_connection(path):
    if not path.resolve().is_relative_to(ROOT):
        raise RuntimeError("连接配置须位于项目目录内")
    contents = path.read_text(encoding="utf-8-sig")
    values = json.loads(contents)
    if values.get("host") not in {"127.0.0.1", "localhost", "::1"}:
        raise RuntimeError("回退验证要求项目 PostgreSQL 绑定回环地址")
    return {
        key: values[key]
        for key in ("host", "port", "dbname", "user", "password")
        if key in values
    }


def _application(repository, files, workspace):
    from app.core.config import Settings
    from app.knowledge import repository as knowledge
    from app.knowledge.api import KnowledgeService
    from app.personality import PersonalityStore

    def no_default_repository():
        raise knowledge.KnowledgeError(
            "FIXTURE_ONLY", "回退验证必须使用专用测试资料库", 503
        )

    # The app module also creates a normal module-level instance when imported.
    previous = knowledge.project_connection
    knowledge.project_connection = no_default_repository
    Settings.model_config["env_file"] = None
    try:
        from app.main import create_app
    finally:
        knowledge.project_connection = previous

    application = create_app(Settings(_env_file=None))
    application.state.knowledge_service = KnowledgeService(repository, files)
    application.state.personality_store = PersonalityStore(
        workspace / "personality.sqlite3"
    )
    application.state.admin_report_root = workspace / "reports"
    return application


def _run_document_worker(repository, files):
    import numpy as np
    from app.knowledge.embedding import DIMENSIONS, make_chunks
    from app.knowledge.parsing import ParseResult
    from app.knowledge.worker import DocumentWorker

    class FixedVectorWorker(DocumentWorker):
        def _run_stage(self, job_id, stage, seconds, request_path):
            if stage != "embedding":
                return super()._run_stage(job_id, stage, seconds, request_path)
            # Keep the version's real parse subprocess, claim, heartbeat, and publication.
            content = request_path.with_name("content.json").read_text(encoding="utf-8")
            chunks = make_chunks(ParseResult.model_validate_json(content).blocks)
            vectors = np.zeros((len(chunks), DIMENSIONS), dtype=np.float32)
            vectors[:, 0] = 1
            np.save(request_path.with_name("vectors.npy"), vectors, allow_pickle=False)
            self.repository.heartbeat(job_id, self.owner)

    return FixedVectorWorker(repository, files).run_once()


def _client(app):
    from fastapi.testclient import TestClient

    return TestClient(app, base_url=ORIGIN, headers={"Origin": ORIGIN})


def _expect(response, code):
    _check(
        response.status_code == code,
        f"{response.request.url.path} 返回 HTTP {response.status_code}",
    )
    return response.json()


def _accepted(client, resource, *, key=None, **kwargs):
    response = client.post(
        f"{ADMIN}/jobs/{resource}",
        headers={"Idempotency-Key": key or str(uuid4())},
        **kwargs,
    )
    result = _expect(response, 202)
    _check(
        response.headers.get("location") == f"{ADMIN}/jobs/{result['id']}",
        "任务回执缺少正确查询地址",
    )
    return result


def _ingest(client, name, body):
    return _accepted(
        client,
        "ingestion",
        files={"file": (name, f"# Rollback\n\n{body}".encode(), "text/markdown")},
    )


def _expect_document(client, identity, status, body=None):
    document = _expect(client.get(f"{LIBRARY}/documents/{identity}"), 200)
    _check(
        document["status"] == status,
        f"资料 {identity} 预期 {status}，实际为 {document['status']}",
    )
    if body:
        original = _expect(client.get(f"{LIBRARY}/documents/{identity}/content"), 200)
        _check(
            any(item.get("text") == body for item in original["items"]),
            "正文与固定样例不一致",
        )
    return document


def _legacy(workspace, connection_file):
    archive = workspace / "previous"
    backend = archive / "digital-backend"
    sys.path.insert(0, str(backend))
    from app.knowledge.files import KnowledgeFiles
    from app.knowledge.repository import KnowledgeRepository
    from app.knowledge.worker import DocumentWorker

    _check(
        Path(sys.modules[DocumentWorker.__module__].__file__).is_relative_to(backend),
        "Worker 未从归档加载",
    )
    inputs = json.load(sys.stdin)
    schema = inputs["schema"]
    _check(
        re.fullmatch(r"knowledge_test_[a-f0-9]{32}", schema) is not None,
        "拒绝访问非测试 schema",
    )
    repository = KnowledgeRepository(
        _loopback_connection(connection_file), schema=schema
    )
    repository.migrate()
    files = KnowledgeFiles(archive / "fixture-files")
    app = _application(repository, files, workspace)
    _check(
        Path(sys.modules["app.main"].__file__).is_relative_to(backend),
        "API 未从归档加载",
    )
    with _client(app) as client:
        _expect(client.get(f"{ADMIN}/jobs"), 404)
        history = _expect_document(client, inputs["history_id"], "ready", HISTORY)
        _check(history["display_name"] == "管理端已编辑", "旧版未读到新版提交的元数据")
        _expect_document(client, inputs["pending_id"], "queued")
        _check(
            _run_document_worker(repository, files), "旧版 Worker 未领取原有入库任务"
        )
        pending = _expect_document(client, inputs["pending_id"], "ready", PENDING)
        _expect(
            client.patch(
                f"{LIBRARY}/documents/{pending['id']}", json={"subject": "旧版已处理"}
            ),
            200,
        )
    return {
        "previous_api_path": "digital-backend/app/main.py",
        "previous_worker_path": "digital-backend/app/knowledge/worker.py",
        "read_history": history["id"],
        "published_document": pending["id"],
        "published_parse_version": pending["active_parse_version"],
    }


def _evaluation_fixture(module, mode, _workspace):
    _check((module, mode) == ("personality", "controlled"), "回退评测收到意外输入")
    return {
        "execution_status": "completed",
        "cases": [{"id": "rollback-fixture", "passed": True}],
        "models": [
            {"stage": "fixture", "model": "rollback-probe", "mode": "controlled"}
        ],
    }


def _prepare(repository, files, workspace):
    from app.admin.job_store import JobStore
    from app.admin.job_worker import AdminJobWorker

    app = _application(repository, files, workspace)
    with _client(app) as client:
        first = _ingest(client, "rollback-history.md", HISTORY)
        history_id = first["target"]["document_id"]
        _check(_run_document_worker(repository, files), "新版 Worker 未发布历史资料")
        _expect(
            client.patch(
                f"{ADMIN}/documents/{history_id}", json={"display_name": "管理端已编辑"}
            ),
            200,
        )
        _expect_document(client, history_id, "ready", HISTORY)

        evaluation = _accepted(
            client,
            "evaluation",
            json={"modules": ["personality"], "model_mode": "controlled"},
        )
        worker = AdminJobWorker(
            JobStore(repository),
            app.state.settings,
            evaluator=_evaluation_fixture,
            report_root=workspace / "reports",
        )
        _check(worker.run_once(), "新版管理 Worker 未处理评测任务")
        evaluation = _expect(client.get(f"{ADMIN}/jobs/{evaluation['id']}"), 200)
        _check(evaluation["status"] == "succeeded", "回退基线评测未成功")
        report_id = evaluation["result"]["report_id"]
        report = _expect(client.get(f"{ADMIN}/evaluation-reports/{report_id}"), 200)
        _check(
            report["modules"][0]["cases"][0]["id"] == "rollback-fixture",
            "评测报告缺少固定结果",
        )

        rebuild = _accepted(client, "rebuild", json={"document_ids": [history_id]})
        second = _ingest(client, "rollback-pending.md", PENDING)
        pending_id = second["target"]["document_id"]
        _expect_document(client, pending_id, "queued")
        audit = _expect(client.get(f"{ADMIN}/audit-events"), 200)["items"]
        _check(
            any(event.get("task_id") == evaluation["id"] for event in audit),
            "缺少评测受理审计",
        )
    return {
        "history_id": history_id,
        "pending_id": pending_id,
        "ingestion_id": second["id"],
        "rebuild": rebuild,
        "evaluation": evaluation,
        "report": report,
        "audit": audit,
    }


def _check_reenabled(repository, files, workspace, before, previous):
    from app.admin.common import migrate_common
    from app.admin.job_store import migrate_jobs

    repository.migrate()
    migrate_common(repository)
    migrate_jobs(repository)
    app = _application(repository, files, workspace)
    with _client(app) as client:
        readback = _expect(client.get(f"{ADMIN}/documents/{before['pending_id']}"), 200)
        _check(
            readback["subject"] == "旧版已处理", "恢复新版后未读到旧版提交的资料字段"
        )
        ingestion = _expect(client.get(f"{ADMIN}/jobs/{before['ingestion_id']}"), 200)
        _check(ingestion["status"] == "succeeded", "恢复新版后未读到旧版入库终态")
        _check(
            ingestion["result"]["parse_version"] == previous["published_parse_version"],
            "已发布解析版本不一致",
        )
        for name in ("rebuild", "evaluation"):
            job = before[name]
            _check(
                _expect(client.get(f"{ADMIN}/jobs/{job['id']}"), 200) == job,
                f"{name} 任务在回退后改变",
            )
        report = before["report"]
        _check(
            _expect(client.get(f"{ADMIN}/evaluation-reports/{report['id']}"), 200)
            == report,
            "回退后评测报告不一致",
        )
        _check(
            _expect(client.get(f"{ADMIN}/audit-events"), 200)["items"]
            == before["audit"],
            "回退后审计记录不一致",
        )


def _probe(commit, connection_file):
    import psycopg

    RUNS.mkdir(parents=True, exist_ok=True)
    workspace = (RUNS / uuid4().hex).resolve()
    workspace.mkdir()
    archive = workspace / "previous"
    previous_backend = _archive(commit, archive)
    sys.path.insert(0, str(ROOT / "digital-backend"))
    from app.knowledge.files import KnowledgeFiles
    from app.knowledge.repository import KnowledgeRepository

    connection = _loopback_connection(connection_file)
    with psycopg.connect(**connection, connect_timeout=3) as database:
        installed = database.execute(
            "SELECT to_regtype('public.vector') IS NOT NULL"
        ).fetchone()
        _check(installed[0], "项目 PostgreSQL 需预先安装向量扩展")
    schema = "knowledge_test_" + uuid4().hex
    repository = KnowledgeRepository(connection, schema=schema)
    files = KnowledgeFiles(archive / "fixture-files")
    repository.migrate()
    try:
        before = _prepare(repository, files, workspace)
        previous = subprocess.run(
            [
                sys.executable,
                str(Path(__file__).resolve()),
                "--_legacy",
                str(workspace),
                "--connection-file",
                str(connection_file),
            ],
            input=json.dumps(
                {
                    "schema": schema,
                    "history_id": before["history_id"],
                    "pending_id": before["pending_id"],
                }
            ),
            text=True,
            capture_output=True,
            encoding="utf-8",
            cwd=previous_backend,
            env={**os.environ, "PYTHONPATH": str(previous_backend)},
            timeout=180,
            check=False,
        )
        safe_error = next(
            (
                line
                for line in reversed(previous.stderr.splitlines())
                if line.startswith("回退验证未通过：")
            ),
            f"退出状态 {previous.returncode}",
        )
        _check(previous.returncode == 0, f"上一版验证失败：{safe_error}")
        evidence = json.loads(previous.stdout)
        _check_reenabled(repository, files, workspace, before, evidence)
        report = {
            "checked_at": datetime.now(UTC).isoformat(),
            "baseline_commit": commit,
            "schema": schema,
            "embedding": "deterministic fixture vectors",
            "previous_version": evidence,
            "reenabled": {
                "ingestion_job": before["ingestion_id"],
                "queued_rebuild": before["rebuild"]["id"],
                "evaluation_job": before["evaluation"]["id"],
                "evaluation_report": before["report"]["id"],
                "audit_event_count": len(before["audit"]),
            },
        }
    finally:
        repository.drop_test_schema()
    destination = workspace / "report.json"
    destination.write_text(
        json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", help="管理后台上线前的 Git commit")
    parser.add_argument(
        "--connection-file",
        type=Path,
        default=DEFAULT_CONNECTION,
        help="项目目录内的本机 PostgreSQL 连接配置",
    )
    parser.add_argument("--_legacy", type=Path, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args._legacy:
        workspace = args._legacy.resolve()
        if workspace.parent != RUNS.resolve() or not re.fullmatch(
            r"[a-f0-9]{32}", workspace.name
        ):
            parser.error("旧版验证目录必须由本脚本创建")
        print(
            json.dumps(
                _legacy(workspace, args.connection_file.resolve()), ensure_ascii=False
            )
        )
    elif args.baseline:
        commit = (
            _git(
                "rev-parse",
                "--verify",
                "--end-of-options",
                f"{args.baseline}^{{commit}}",
            )
            .decode()
            .strip()
        )
        print(_probe(commit, args.connection_file.resolve()))
    else:
        parser.error("请通过 --baseline 指定上一版本提交")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:  # noqa: BLE001
        # The driver's exception may include connection parameters. Only show probe-owned text.
        explanation = (
            str(error) if type(error) is RuntimeError else type(error).__name__
        )
        print(f"回退验证未通过：{explanation}", file=sys.stderr)
        raise SystemExit(1) from None
