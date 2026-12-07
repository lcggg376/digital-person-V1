"""Isolated fixture host for the Chromium admin release acceptance probe."""

import argparse
import json
import os
import socket
import sys
import threading
from contextlib import contextmanager
from pathlib import Path
from uuid import UUID, uuid4

import uvicorn
from starlette.responses import JSONResponse

from app.admin.common import migrate_common
from app.admin.deployment import ReleaseFiles
from app.admin.job_store import JobStore, migrate_jobs
from app.admin.job_worker import AdminJobWorker
from app.core.config import Settings
from app.knowledge import repository as knowledge
from app.knowledge.api import KnowledgeService
from app.knowledge.files import KnowledgeFiles
from app.knowledge.organization_store import OrganizationStore
from app.knowledge.worker import DocumentWorker, ProcessingFailure
from app.personality import PersonalityStore

ROOT = Path(__file__).resolve().parents[1]
PRIMARY = "admin-probe-primary.md"
RETRY = "admin-probe-retry.md"
OLD_REPLY = "这条回复用于验证旧站会话保留。"
REVIEW_TITLE = "验收知识点：索引后的原文"


def peak_working_set_bytes():
    if sys.platform != "win32":
        import resource

        peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        return peak if sys.platform == "darwin" else peak * 1024

    import ctypes
    from ctypes import wintypes

    class ProcessMemoryCounters(ctypes.Structure):
        _fields_ = [
            ("cb", wintypes.DWORD),
            ("page_faults", wintypes.DWORD),
            ("peak_working_set", ctypes.c_size_t),
            ("working_set", ctypes.c_size_t),
            ("peak_paged_pool", ctypes.c_size_t),
            ("paged_pool", ctypes.c_size_t),
            ("peak_nonpaged_pool", ctypes.c_size_t),
            ("nonpaged_pool", ctypes.c_size_t),
            ("pagefile", ctypes.c_size_t),
            ("peak_pagefile", ctypes.c_size_t),
        ]

    process_handle = ctypes.windll.kernel32.GetCurrentProcess
    process_handle.restype = wintypes.HANDLE
    counters = ProcessMemoryCounters()
    counters.cb = ctypes.sizeof(counters)
    memory_info = ctypes.windll.psapi.GetProcessMemoryInfo
    memory_info.argtypes = [
        wintypes.HANDLE,
        ctypes.POINTER(ProcessMemoryCounters),
        wintypes.DWORD,
    ]
    if not memory_info(process_handle(), ctypes.byref(counters), counters.cb):
        return None
    return counters.peak_working_set


class FixedText:
    async def chat(self, question, history):
        return OLD_REPLY


def allow_slow_fixture_connections(connection):
    connect = knowledge.psycopg.connect
    identity_fields = ("host", "hostaddr", "port", "dbname", "user")

    def connect_with_fixture_budget(*args, **kwargs):
        same_connection = all(
            kwargs.get(key) == connection.get(key) for key in identity_fields
        )
        if not args and same_connection:
            kwargs["connect_timeout"] = 15
        return connect(*args, **kwargs)

    knowledge.psycopg.connect = connect_with_fixture_budget


class FixtureRepository(knowledge.KnowledgeRepository):
    @contextmanager
    def transaction(self):
        try:
            with super().transaction() as connection:
                yield connection
        except knowledge.KnowledgeError as error:
            if error.code == "KNOWLEDGE_STORAGE":
                cause = error.__cause__
                print(
                    f"Fixture database failure: {type(cause).__name__}, "
                    f"SQLSTATE {getattr(cause, 'sqlstate', None)}",
                    file=sys.stderr,
                    flush=True,
                )
            raise


class FixtureDocumentWorker(DocumentWorker):
    def __init__(self, repository, files, stop):
        super().__init__(repository, files)
        self.stop = stop
        self.injected = False

    def _run_stage(self, job_id, stage, seconds, request_path):
        request = json.loads(request_path.read_text(encoding="utf-8"))
        document = self.repository.get_document(UUID(request["document_id"]))
        name = document["display_name"]
        if name == PRIMARY and stage == "parsing":
            # Keep the first task active while the browser exercises poll loss.
            self.stop.wait(12)
        if name == RETRY and stage == "embedding" and not self.injected:
            self.injected = True
            raise ProcessingFailure("受控的索引阶段故障")
        return super()._run_stage(job_id, stage, seconds, request_path)


def run_worker(worker, stop):
    while not stop.is_set():
        try:
            if not worker.run_once():
                stop.wait(1)
        except knowledge.KnowledgeError as error:
            cause = error.__cause__
            print(
                f"{type(worker).__name__} unavailable ({error.code}, "
                f"{type(cause).__name__}, SQLSTATE {getattr(cause, 'sqlstate', None)})",
                file=sys.stderr,
                flush=True,
            )
            stop.wait(3)


def seed_review(repository, document_id):
    store = OrganizationStore(repository)
    job_id, owner = uuid4(), uuid4()
    store.enqueue(document_id, None, job_id)
    if store.claim(owner)["id"] != job_id:
        raise RuntimeError("Could not claim the acceptance review fixture")
    material = store.read_input(job_id, owner)
    evidence = next(
        (block for block in material["blocks"] if "固定验收资料" in block["text"]),
        None,
    )
    if evidence is None:
        raise RuntimeError("The acceptance source block is missing")
    store.publish(
        job_id,
        owner,
        [
            {
                "key": "admin-probe-point",
                "kind": "point",
                "title": REVIEW_TITLE,
                "body": evidence["text"],
                "verification_status": "verified",
                "sources": [{"block_id": str(evidence["id"]), "claim_indices": [0]}],
            }
        ],
    )
    return next(
        item
        for item in store.detail(document_id)["suggestions"]
        if item["title"] == REVIEW_TITLE
    )


def isolated_apps(
    repository, files, directory, *, origin, legacy, learning, admin, voice_text=None,
):
    # app.main also creates its normal module-level app on import. Disable its implicit
    # repository and dotenv before importing. Then build two explicitly isolated apps.
    original_factory = knowledge.project_connection

    def refuse_implicit_repository():
        raise knowledge.KnowledgeError("FIXTURE_ONLY", "验收使用独立资料库", 503)

    knowledge.project_connection = refuse_implicit_repository
    Settings.model_config["env_file"] = None
    try:
        from app.main import create_app
    finally:
        knowledge.project_connection = original_factory

    def settings(*, cors=(), **extra):
        return Settings(
            _env_file=None,
            deepseek_api_key="admin-probe-controlled",
            deepseek_base_url="http://127.0.0.1:1",
            mimo_api_key="",
            mimo_base_url="http://127.0.0.1:1",
            admin_api_origin=origin,
            cors_origins=list(cors),
            learning_build=learning,
            admin_build=admin,
            **extra,
        )

    class FixedEndpoint:
        def push(self, data):
            return "end", data

    async def transcribe_fixture(_):
        return voice_text

    old = create_app(settings(cors=(origin,)))
    old.mount("/", ReleaseFiles(legacy), name="legacy-learning")
    release = create_app(settings(release_origin=origin))
    for app in (old, release):
        app.state.knowledge_service = KnowledgeService(repository, files)
        app.state.personality_store = PersonalityStore(
            directory / "fixture-personality.sqlite3"
        )
        app.state.text_model = FixedText()
        app.state.admin_report_root = directory / "reports"
        if voice_text:
            app.state.voice_factory = FixedEndpoint
            app.state.mimo.transcribe = transcribe_fixture
    return old, release


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", required=True, type=Path)
    parser.add_argument("--legacy-build", required=True, type=Path)
    parser.add_argument("--learning-build", required=True, type=Path)
    parser.add_argument("--admin-build", required=True, type=Path)
    parser.add_argument("--voice-text", help="Synthetic ASR output for intent acceptance")
    args = parser.parse_args()
    directory = args.runtime.resolve()
    if not directory.is_relative_to(ROOT / ".cache/admin-release-probe"):
        parser.error("Fixture runtime must stay under .cache/admin-release-probe")

    connection_file = os.environ.get("ADMIN_RELEASE_TEST_CONNECTION_FILE")
    if connection_file:
        path = Path(connection_file).resolve()
        if not path.is_relative_to(ROOT):
            parser.error("Connection file must be inside the project")
        try:
            connection = json.loads(path.read_text(encoding="utf-8-sig"))
        except (OSError, ValueError):
            parser.error("Release acceptance could not read the connection file")
    else:
        connection = knowledge.project_connection()
    if not isinstance(connection, dict):
        parser.error("Release acceptance connection settings must be an object")
    loopback = {"127.0.0.1", "localhost", "::1"}
    if (
        connection.get("host") not in loopback
        or connection.get("hostaddr") not in loopback | {None, ""}
    ):
        parser.error("Release acceptance requires the project's loopback PostgreSQL")
    allow_slow_fixture_connections(connection)
    repository = FixtureRepository(
        connection, schema="knowledge_test_" + uuid4().hex
    )
    files = KnowledgeFiles(directory / "knowledge")
    stop, released = threading.Event(), threading.Event()
    workers = []
    repository.migrate()
    try:
        migrate_common(repository)
        migrate_jobs(repository)
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            port = listener.getsockname()[1]
            origin = f"http://127.0.0.1:{port}"
            old, release = isolated_apps(
                repository,
                files,
                directory,
                origin=origin,
                legacy=args.legacy_build,
                learning=args.learning_build,
                admin=args.admin_build,
                voice_text=args.voice_text,
            )

            async def site(scope, receive, send):
                path = scope.get("path", "")
                if not released.is_set() and (
                    path == "/admin" or path.startswith(("/admin/", "/api/v1/admin"))
                ):
                    await JSONResponse({"error": "legacy site"}, status_code=404)(
                        scope, receive, send
                    )
                    return
                await (release if released.is_set() else old)(scope, receive, send)

            server = uvicorn.Server(
                uvicorn.Config(
                    site,
                    lifespan="off",
                    proxy_headers=False,
                    log_level="warning",
                    access_log=False,
                    timeout_graceful_shutdown=5,
                )
            )

            def control():
                for line in sys.stdin:
                    command, _, argument = line.strip().partition(" ")
                    if command == "release":
                        released.set()
                        print('{"event":"release"}', flush=True)
                    elif command == "sample":
                        print(
                            json.dumps(
                                {
                                    "event": "memory",
                                    "peak_bytes": peak_working_set_bytes(),
                                }
                            ),
                            flush=True,
                        )
                    elif command == "seed-review":
                        message = {"event": "seed-review"}
                        try:
                            suggestion = seed_review(repository, UUID(argument))
                            message["id"] = str(suggestion["id"])
                            message["block_id"] = suggestion["sources"][0]["block_id"]
                        except (
                            knowledge.KnowledgeError,
                            ValueError,
                            RuntimeError,
                            StopIteration,
                        ) as error:
                            message["error"] = str(error)
                        print(json.dumps(message), flush=True)
                    elif command == "stop":
                        break
                stop.set()
                server.should_exit = True

            threading.Thread(target=control, daemon=True).start()
            admin_worker = AdminJobWorker(
                JobStore(repository),
                release.state.settings,
                report_root=directory / "reports",
            )
            for worker in (
                FixtureDocumentWorker(repository, files, stop),
                admin_worker,
            ):
                thread = threading.Thread(
                    target=run_worker, args=(worker, stop), daemon=True
                )
                thread.start()
                workers.append(thread)
            print(json.dumps({"event": "starting", "origin": origin}), flush=True)
            server.run(sockets=[listener])
    finally:
        stop.set()
        for thread in workers:
            thread.join(timeout=10)
        repository.drop_test_schema()


if __name__ == "__main__":
    try:
        main()
    except knowledge.KnowledgeError as error:
        print(
            f"Fixture database unavailable ({error.code}): {error.message}",
            file=sys.stderr,
        )
        raise SystemExit(1) from None
