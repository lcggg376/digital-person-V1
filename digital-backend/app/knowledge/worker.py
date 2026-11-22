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
from app.demo import MiMo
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
                raise ValueError("处理超时，已停止该次任务，请检查文档后主动重试")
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
            for phase, seconds in [
                ("parsing", LIMITS.parse_seconds),
                ("embedding", LIMITS.embedding_seconds),
            ]:

                def heartbeat(phase=phase):
                    return repo.heartbeat(job["id"], self.owner, stage=phase)

                code = run_limited(
                    [sys.executable, "-m", "app.knowledge.job_task", phase, str(request_path)],
                    seconds=seconds,
                    heartbeat=heartbeat,
                )
                if code:
                    reason = "处理子进程退出，可能超过内存限制或文件无法解析"
                    if (stage / "error.json").is_file():
                        reason = json.loads((stage / "error.json").read_text(encoding="utf-8"))[
                            "message"
                        ]
                    raise ValueError(f"{'解析' if phase == 'parsing' else '向量化'}失败：{reason}")
            import numpy as np

            from app.knowledge.embedding import make_chunks
            from app.knowledge.parsing import ParseResult

            if (stage / "content.json").stat().st_size > LIMITS.staging_bytes or (
                stage / "vectors.npy"
            ).stat().st_size > LIMITS.chunks * 512 * 4 + 1024:
                raise ValueError("处理输出超过暂存限制")
            result = ParseResult.model_validate_json(
                (stage / "content.json").read_text(encoding="utf-8")
            )
            values = np.load(stage / "vectors.npy", allow_pickle=False)
            repo.heartbeat(job["id"], self.owner, stage="publishing")
            repo.publish(job["id"], self.owner, result, make_chunks(result.blocks), values)
        except (Exception, KeyboardInterrupt) as error:
            try:
                reason = (
                    str(error)
                    if isinstance(error, (ValueError, KnowledgeError))
                    else "处理进程已中断或组件不可用，请主动重试"
                )
                repo.fail(job["id"], self.owner, reason)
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
    repository = KnowledgeRepository(project_connection())
    repository.migrate()
    worker = DocumentWorker(repository, KnowledgeFiles())
    stop = threading.Event()
    organization = OrganizationWorker(OrganizationStore(repository), MiMo(Settings()))
    organizer = threading.Thread(
        target=lambda: asyncio.run(organization.run(stop)),
        name="knowledge-organization",
        daemon=True,
    )
    organizer.start()
    print("资料 Worker 已启动（本机解析、向量化及按需整理）", flush=True)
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
