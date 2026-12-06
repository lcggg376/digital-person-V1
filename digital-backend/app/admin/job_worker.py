"""The management Worker, with one shared heavy-job slot per project database."""

import json
import logging
import threading
from datetime import UTC, datetime
from functools import partial

from app.admin.common import AdminError, migrate_common
from app.admin.job_store import EVALUATION, JobStore, migrate_jobs
from app.demo import DemoError
from app.knowledge.embedding import LocalEmbedding
from app.knowledge.reindex import rebuild
from app.knowledge.repository import PROJECT_ROOT, KnowledgeError

REPORT_ROOT = PROJECT_ROOT / ".data/admin-evaluation"
_LOG = logging.getLogger("admin.worker")


def _error(error, stage):
    public = isinstance(error, (AdminError, KnowledgeError))
    return {
        "code": error.code if public else "ADMIN_JOB_EXECUTION_FAILED",
        "stage": stage,
        "message": error.message if public else "执行失败，请查看任务明细",
    }


class AdminJobWorker:
    def __init__(
        self,
        store,
        settings,
        evaluator=None,
        *,
        report_root=REPORT_ROOT,
        embedding_factory=LocalEmbedding,
    ):
        self.store = store
        self.settings = settings
        self.evaluator = evaluator
        self.report_root = report_root
        self.embedding_factory = embedding_factory

    def _renew(self, job, stop):
        while not stop.wait(5):
            try:
                if not self.store.renew(job):
                    return
            except KnowledgeError:
                _LOG.warning("Unable to renew admin job %s", job["id"])

    def run_once(self):
        job = self.store.claim()
        if job is None:
            return False
        stop = threading.Event()
        heartbeat = threading.Thread(target=self._renew, args=(job, stop), daemon=True)
        heartbeat.start()
        try:
            if job["type"] == EVALUATION:
                self._evaluate(job)
            else:
                self._rebuild(job)
        except Exception as error:
            if not isinstance(error, KnowledgeError) or error.code != "ADMIN_JOB_LEASE_LOST":
                _LOG.warning("Admin job %s failed (%s)", job["id"], type(error).__name__)
                try:
                    self.store.finish(job, error=_error(error, "execution"))
                except KnowledgeError:
                    _LOG.warning("Unable to finalize admin job %s", job["id"])
        finally:
            stop.set()
        return True

    def _rebuild(self, job):
        items = self.store.remaining(job)
        if items:
            embed = self.embedding_factory().embed
            for item in items:
                self.store.begin_item(job, item, "rebuilding")
                self._rebuild_item(job, item, embed)
        self.store.finish(job)

    def _rebuild_item(self, job, item, embed):
        def save(connection, count):
            self.store.finish_item_in(
                connection,
                job,
                item,
                result={
                    "document_id": str(item["document_id"]),
                    "parse_version": str(item["parse_version"]),
                    "chunk_count": count,
                },
            )

        try:
            rebuild(
                self.store.repository,
                item["document_id"],
                embed,
                parse_version=item["parse_version"],
                check_publish=lambda connection: self.store._owned(connection, job),
                record_publish=save,
            )
        except Exception as error:
            if isinstance(error, KnowledgeError) and error.code == "ADMIN_JOB_LEASE_LOST":
                raise
            self.store.finish_item(job, item, error=_error(error, "rebuilding"))

    def _evaluate(self, job):
        evaluator = self.evaluator
        if evaluator is None:
            from app.admin.evaluation import evaluate_module

            evaluator = partial(
                evaluate_module, self.settings, connection=self.store.repository.connection
            )
        attempt = self.report_root / str(job["id"]) / str(job["lease_token"])
        attempt.mkdir(parents=True, exist_ok=False)
        mode = job["target"]["model_mode"]
        for item in self.store.remaining(job):
            module = item["module"]
            self.store.begin_item(job, item, module)
            workspace = attempt / module
            workspace.mkdir()
            try:
                result = evaluator(module, mode, workspace)
                if not isinstance(result, dict):
                    raise ValueError("Invalid evaluation result")
                json.dumps(result, allow_nan=False)
            except Exception as error:
                self.store.finish_item(job, item, error=_error(error, module))
            else:
                error = None
                if result.get("execution_status") == "failed":
                    detail = result.get("error_detail")
                    error = {
                        "code": "EVALUATION_MODULE_FAILED",
                        "stage": module,
                        "message": "评测模块执行失败",
                    }
                    if isinstance(detail, dict):
                        for field in ("code", "message"):
                            if isinstance(detail.get(field), str):
                                error[field] = detail[field]
                self.store.finish_item(job, item, result=result, error=error)

        items = self.store.evaluation_items(job)
        if not any(row["result"] for row in items):
            self.store.finish(job)
            return
        report = {
            "id": str(job["id"]),
            "job_id": str(job["id"]),
            "model_mode": mode,
            "created_at": datetime.now(UTC).isoformat(),
            "modules": [
                {
                    **(row["result"] or {}),
                    "module": row["module"],
                    "execution_status": row["status"],
                    "error": row["error"],
                }
                for row in items
            ],
        }
        staged = attempt / "report.tmp"
        with staged.open("x", encoding="utf-8") as handle:
            json.dump(report, handle, ensure_ascii=False, allow_nan=False)
        staged.replace(attempt / "report.json")
        self.store.finish(job, has_report=True)


def run_admin_jobs(repository, settings, stop):
    worker = AdminJobWorker(JobStore(repository), settings)
    initialized = False
    while not stop.is_set():
        try:
            if not initialized:
                migrate_common(repository)
                migrate_jobs(repository)
                initialized = True
            if not worker.run_once():
                stop.wait(1)
        except DemoError as error:
            _LOG.warning("Admin queue unavailable (%s)", error.code)
            stop.wait(3)
