import base64
import json
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from uuid import UUID, uuid4

import httpx2 as httpx
import pytest
from fastapi.testclient import TestClient
from test_demo import question, wav_bytes
from test_knowledge_repository import repository as repository
from test_realtime import command

from app.core.config import Settings
from app.knowledge.api import KnowledgeService
from app.knowledge.files import KnowledgeFiles
from app.knowledge.process_budget import terminate_with_parent
from app.knowledge.repository import PROJECT_ROOT
from app.knowledge.worker import DocumentWorker, run_limited
from app.main import create_app
from app.realtime import HEADER


def prepare(repository, files):
    path = files.upload_path()
    path.write_text(
        "# 课程\n\n"
        + "\n\n".join(
            f"第{i}段：" + "细胞膜控制物质进出细胞，细胞核储存遗传信息。" * 4 for i in range(300)
        ),
        encoding="utf-8",
    )
    return repository.import_document(
        uuid4(),
        "concurrent.md",
        "markdown",
        path.stat().st_size,
        "1" * 64,
        commit_file=lambda identity: files.commit(path, identity, "markdown"),
    )


def responsive_chat(client, audio):
    start = time.monotonic()
    assert client.post("/api/v1/chat/respond", json=question()).status_code == 200
    conversation, turn = str(uuid4()), str(uuid4())
    with client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation))
        session = socket.receive_json()["session_id"]
        socket.send_json(command("voice.start", conversation, session, turn, 2))
        assert socket.receive_json()["event"] == "capture.resume"
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + b"\0" * 1024)
        events = [socket.receive_json()["event"] for _ in range(6)]
        assert events[-2:] == ["llm.done", "tts.segment_start"]
        assert socket.receive_bytes()[32:] == audio
        assert socket.receive_json()["event"] == "tts.segment_end"
        assert socket.receive_json()["event"] == "tts.done"
        socket.send_json(command("turn.cancel", conversation, session, turn, 3))
        assert socket.receive_json()["event"] == "turn.completed"
    assert time.monotonic() - start < 3


def test_text_voice_protocol_and_cancel_remain_responsive_in_each_worker_stage(
    repository, tmp_path
):
    files = KnowledgeFiles(tmp_path)
    doc = prepare(repository, files)
    # Give publication a visible window; parsing/model inference remain real.
    with repository.transaction() as connection:
        connection.execute("""CREATE FUNCTION slow_publish() RETURNS trigger AS $$
            BEGIN IF NEW.ordinal=0 THEN PERFORM pg_sleep(2); END IF; RETURN NEW; END;
            $$ LANGUAGE plpgsql""")
        connection.execute("""CREATE TRIGGER publication_delay BEFORE INSERT ON document_blocks
            FOR EACH ROW EXECUTE FUNCTION slow_publish()""")
    audio = wav_bytes()

    class Endpoint:
        def push(self, data):
            return "end", audio

    def upstream(request):
        model = json.loads(request.content)["model"]
        message = (
            {"audio": {"data": base64.b64encode(audio).decode()}}
            if model.endswith("tts")
            else {
                "content": "普通聊天正常",
            }
        )
        return httpx.Response(200, json={"choices": [{"message": message}]})

    app = create_app(
        Settings(_env_file=None, mimo_api_key="test-only", deepseek_api_key="test-only")
    )
    app.state.mimo.transport = httpx.MockTransport(upstream)
    app.state.text_model.transport = httpx.MockTransport(upstream)
    app.state.voice_factory = Endpoint
    app.state.knowledge_service = KnowledgeService(repository, files)
    with TestClient(app) as client, ThreadPoolExecutor(1) as pool:
        work = pool.submit(DocumentWorker(repository, files).run_once)
        for phase in ["parsing", "embedding", "publishing"]:
            deadline = time.monotonic() + 30
            while repository.get_document(doc["id"])["stage"] != phase:
                assert time.monotonic() < deadline, phase
                assert not work.done(), repository.get_document(doc["id"])
                time.sleep(0.01)
            responsive_chat(client, audio)
        assert work.result(timeout=20)
    assert repository.get_document(doc["id"])["status"] == "ready"


@pytest.mark.parametrize("phase", ["parsing", "embedding"])
def test_killed_worker_recovers_only_after_lease_expiry_and_never_publishes_late(
    repository, tmp_path, phase
):
    files = KnowledgeFiles(tmp_path)
    doc = prepare(repository, files)
    code = """import sys
from pathlib import Path
from app.knowledge.repository import KnowledgeRepository,project_connection
from app.knowledge.files import KnowledgeFiles
from app.knowledge.worker import DocumentWorker
DocumentWorker(KnowledgeRepository(project_connection(),schema=sys.argv[1]),
               KnowledgeFiles(Path(sys.argv[2]))).run_once()
"""
    process = subprocess.Popen(
        [sys.executable, "-c", code, repository.schema, str(tmp_path)],
        cwd=PROJECT_ROOT / "digital-backend",
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        creationflags=subprocess.CREATE_NO_WINDOW,
    )
    close_job = terminate_with_parent(process)
    try:
        deadline = time.monotonic() + 30
        while repository.get_document(doc["id"])["stage"] != phase:
            assert process.poll() is None
            assert time.monotonic() < deadline
            time.sleep(0.02)
        close_job()
        close_job = None
        process.wait(timeout=5)
        # Real 30-second lease, not forced SQL state. Old child is killed with its parent.
        time.sleep(31)
        restarted = DocumentWorker(repository, files)
        assert not restarted.run_once()
        assert repository.get_document(doc["id"])["status"] == "failed"
        stage = files.stage_root(doc["id"])
        assert not stage.exists() or list(stage.iterdir()) == []
        with repository.transaction() as connection:
            assert (
                connection.execute("SELECT count(*) AS n FROM document_chunks").fetchone()["n"] == 0
            )
        repository.retry(doc["id"])
        assert restarted.run_once()
        assert repository.get_document(doc["id"])["status"] == "ready"
    finally:
        if close_job:
            close_job()
        if process.poll() is None:
            process.kill()
            process.wait(timeout=5)


def test_child_os_memory_budget_is_enforced():
    code = (
        "from app.knowledge.process_budget import limit_memory; "
        "limit_memory(64*1024*1024); x=bytearray(256*1024*1024)"
    )
    assert run_limited([sys.executable, "-c", code], seconds=5, heartbeat=lambda: None) != 0
