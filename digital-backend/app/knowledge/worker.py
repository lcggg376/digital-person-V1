"""Independent local document worker; API processes never perform inference."""

import asyncio
import json
import shutil
import subprocess
import sys
import threading
import time
from uuid import uuid4

from app.core.config import Settings
from app.demo import DeepSeekText
from app.knowledge.files import KnowledgeFiles
from app.knowledge.limits import LIMITS
from app.knowledge.organization_store import OrganizationStore
from app.knowledge.organization_worker import OrganizationWorker
from app.knowledge.process_budget import terminate_with_parent
from app.knowledge.repository import (
    PROJECT_ROOT,
    KnowledgeError,
    KnowledgeRepository,
    project_connection,
)
from app.knowledge.user_memory import MemoryStore, MemoryWorker

_STAGE_NAMES = {"parsing": "解析正文", "embedding": "向量化", "publishing": "发布索引"}


class ProcessingTimeout(ValueError):
    def __init__(self):
        super().__init__("处理超时，已停止该次任务，请检查文档后主动重试")


class ProcessingFailure(ValueError):
    pass


def run_limited(command, *, seconds, heartbeat):
    process = subprocess.Popen(
        command,
        cwd=PROJECT_ROOT / "digital-backend",
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        creationflags=subprocess.CREATE_NO_WINDOW if sys.platform == "win32" else 0,
    )
    deadline, renewal = time.monotonic() + seconds, 0
    close_job = terminate_with_parent(process)
    try:
        while process.poll() is None:
            now = time.monotonic()
            if now > deadline:
                raise ProcessingTimeout()
            if now >= renewal:
                heartbeat()
                renewal = now + 2
            time.sleep(0.1)
        heartbeat()
        return process.returncode
    finally:
        if process.poll() is None:
            process.kill()
        process.wait(timeout=5)
        close_job()


class DocumentWorker:
    def __init__(self, repository, files):
        self.repository, self.files, self.owner = repository, files, uuid4()

    def _run_stage(self, job_id, stage, seconds, request_path):
        code = run_limited(
            [sys.executable, "-m", "app.knowledge.job_task", stage, str(request_path)],
            seconds=seconds,
            heartbeat=lambda: self.repository.heartbeat(job_id, self.owner),
        )
        if code:
            reason = "处理子进程退出，可能超过内存限制或文件无法解析"
            error_path = request_path.with_name("error.json")
            if error_path.is_file():
                reason = json.loads(error_path.read_text(encoding="utf-8"))["message"]
            raise ProcessingFailure(reason)

    def run_once(self):
        repo = self.repository
        repo.worker_heartbeat(self.owner)
        repo.recover_expired()
        repo.recover_files(self.files)
        for row in repo.deletions(limit=100)["items"]:
            repo.cleanup(row["id"], lambda identity=row["id"]: self.files.remove_document(identity))
        job = repo.claim(self.owner)
        if not job:
            return False
        stage = self.files.stage(job["document_id"], job["id"])
        phase = "parsing"
        try:
            repo.prepare_stage(
                job["id"], self.owner, lambda: stage.mkdir(parents=True, exist_ok=True)
            )
            request = {
                "path": str(self.files.original(job["document_id"], job["format"])),
                "format": job["format"],
                "document_id": str(job["document_id"]),
                "version": str(uuid4()),
            }
            request_path = stage / "request.json"
            request_path.write_text(json.dumps(request), encoding="utf-8")
            self._run_stage(job["id"], phase, LIMITS.parse_seconds, request_path)
            import numpy as np

            from app.knowledge.embedding import make_chunks
            from app.knowledge.parsing import ParseResult

            content_path, vectors_path = stage / "content.json", stage / "vectors.npy"
            if content_path.stat().st_size > LIMITS.staging_bytes:
                raise ProcessingFailure("处理输出超过暂存限制")
            result = ParseResult.model_validate_json(content_path.read_text(encoding="utf-8"))
            repo.heartbeat(
                job["id"],
                self.owner,
                stage="embedding",
                block_count=len(result.blocks),
                warnings=result.warnings,
            )
            phase = "embedding"
            self._run_stage(job["id"], phase, LIMITS.embedding_seconds, request_path)
            if vectors_path.stat().st_size > LIMITS.chunks * 512 * 4 + 1024:
                raise ProcessingFailure("处理输出超过暂存限制")
            values = np.load(vectors_path, allow_pickle=False)
            chunks = make_chunks(result.blocks)
            repo.heartbeat(job["id"], self.owner, stage="publishing", chunk_count=len(chunks))
            phase = "publishing"
            repo.publish(job["id"], self.owner, result, chunks, values)
        except (Exception, KeyboardInterrupt) as error:
            try:
                reason = (
                    str(error)
                    if isinstance(error, (ProcessingTimeout, ProcessingFailure, KnowledgeError))
                    else "处理进程已中断或组件不可用，请主动重试"
                )
                repo.fail(
                    job["id"],
                    self.owner,
                    f"{_STAGE_NAMES[phase]}失败：{reason}",
                    diagnostic_code="timeout" if isinstance(error, ProcessingTimeout) else "failed",
                )
            except KnowledgeError:
                pass  # Revoked/deleted jobs cannot alter a newer generation.
            if isinstance(error, KeyboardInterrupt):
                raise
        finally:
            try:
                if stage.exists():
                    shutil.rmtree(stage)
            except OSError:
                pass  # Retained staging is revisited by cleanup/recovery.
            try:
                repo.acknowledge(job["id"], self.owner)
            except KnowledgeError:
                pass
        return True


def main():
    from app.admin.job_worker import run_admin_jobs

    repository = KnowledgeRepository(project_connection())
    repository.migrate()
    worker = DocumentWorker(repository, KnowledgeFiles())
    stop = threading.Event()
    settings = Settings()
    organization = OrganizationWorker(OrganizationStore(repository), DeepSeekText(settings))
    organizer = threading.Thread(
        target=lambda: asyncio.run(organization.run(stop)),
        name="knowledge-organization",
        daemon=True,
    )
    organizer.start()
    memory = MemoryWorker(MemoryStore(repository), DeepSeekText(settings))
    extractor = threading.Thread(
        target=lambda: asyncio.run(memory.run(stop)),
        name="user-memory-extraction",
        daemon=True,
    )
    extractor.start()
    management = threading.Thread(
        target=run_admin_jobs,
        args=(repository, settings, stop),
        name="admin-jobs",
        daemon=True,
    )
    management.start()
    print("资料 Worker 已启动（解析、向量化、按需整理及用户记忆提炼）", flush=True)
    try:
        while True:
            try:
                if not worker.run_once():
                    time.sleep(1)
            except KnowledgeError as error:
                print(error.message, flush=True)
                time.sleep(3)
    except KeyboardInterrupt:
        pass
    finally:
        stop.set()
        try:
            repository.worker_heartbeat(worker.owner, "stopped")
        except KnowledgeError:
            pass


if __name__ == "__main__":
    main()
