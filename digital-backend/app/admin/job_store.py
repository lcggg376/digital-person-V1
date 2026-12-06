"""PostgreSQL view and transactional actions for the local management queue."""

from uuid import UUID, uuid4

from psycopg import sql
from psycopg.types.json import Jsonb

from app.admin.common import find_receipt, input_fingerprint, record_audit, save_receipt
from app.knowledge.repository import KnowledgeError

INGESTION = "knowledge_ingestion"
REBUILD = "knowledge_rebuild"
EVALUATION = "overall_evaluation"
INGEST_SUBMIT = "ingestion.submit"
INGEST_RETRY = "ingestion.retry"
REBUILD_SUBMIT = "rebuild.submit"
EVALUATION_SUBMIT = "evaluation.submit"

_JOBS_VIEW = """
    WITH jobs AS (
        SELECT j.id, 'knowledge_ingestion'::text AS type,
               CASE j.status WHEN 'ready' THEN 'succeeded'
                             WHEN 'interrupted' THEN 'failed' ELSE j.status END AS status,
               j.stage, j.created_at,
               coalesce(j.finished_at, j.stage_started_at, j.started_at, j.created_at)
                   AS updated_at,
               jsonb_build_object('document_id', j.document_id, 'attempt', j.attempt) AS target,
               jsonb_build_object('block_count', j.block_count, 'chunk_count', j.chunk_count,
                                  'warning_count', j.warning_count) AS progress,
               CASE WHEN j.status = 'ready' AND d.deleted_at IS NULL AND d.generation = j.generation
                    THEN jsonb_build_object('document_id', j.document_id,
                                            'parse_version', d.active_parse_version) END AS result,
               CASE WHEN j.status IN ('failed', 'interrupted', 'cancelled')
                    THEN jsonb_build_object('code', coalesce(j.diagnostic_code, j.status),
                                            'stage', j.stage,
                                            'message', coalesce(j.error, '资料已删除，入库已取消'))
                    END AS error,
               j.status IN ('failed', 'interrupted') AND d.deleted_at IS NULL
                   AND d.status IN ('failed', 'queued', 'running') AS can_retry
        FROM ingestion_jobs j JOIN documents d ON d.id = j.document_id
        UNION ALL
        SELECT id, type, status, stage, created_at, updated_at, target, progress, result, error,
               false AS can_retry
        FROM admin_jobs
    )
"""

_SCHEMA = """
    CREATE TABLE IF NOT EXISTS admin_jobs (
        id uuid PRIMARY KEY,
        type text NOT NULL CHECK (type IN ('knowledge_rebuild', 'overall_evaluation')),
        status text NOT NULL DEFAULT 'queued'
            CHECK (status IN ('queued', 'running', 'succeeded', 'partially_succeeded', 'failed')),
        stage text NOT NULL DEFAULT 'queued',
        target jsonb NOT NULL,
        progress jsonb NOT NULL,
        result jsonb,
        error jsonb,
        lease_token uuid,
        lease_until timestamptz,
        created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
        updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
    );
    CREATE INDEX IF NOT EXISTS admin_jobs_claim ON admin_jobs(status, created_at, id);
    CREATE TABLE IF NOT EXISTS admin_job_items (
        id uuid PRIMARY KEY,
        job_id uuid NOT NULL REFERENCES admin_jobs(id),
        position integer NOT NULL,
        status text NOT NULL DEFAULT 'queued'
            CHECK (status IN ('queued', 'running', 'succeeded', 'failed')),
        document_id uuid,
        parse_version uuid,
        module text,
        result jsonb,
        error jsonb,
        UNIQUE (job_id, position)
    );
    CREATE TABLE IF NOT EXISTS admin_evaluation_reports (
        id uuid PRIMARY KEY,
        job_id uuid NOT NULL UNIQUE REFERENCES admin_jobs(id),
        attempt_token uuid NOT NULL,
        created_at timestamptz NOT NULL DEFAULT clock_timestamp()
    );
"""


def migrate_jobs(repository):
    with repository.transaction() as connection:
        connection.execute(
            "SELECT pg_advisory_xact_lock(hashtextextended(%s, 0))",
            [repository.schema + ":admin-job-migration"],
        )
        connection.execute(_SCHEMA)


def job_counts(repository):
    with repository.transaction() as connection:
        present = connection.execute(
            "SELECT to_regclass('admin_jobs') IS NOT NULL AS present"
        ).fetchone()
        source = (
            _JOBS_VIEW
            if present["present"]
            else """
            WITH jobs AS (
                SELECT CASE WHEN status = 'interrupted' THEN 'failed' ELSE status END AS status,
                       coalesce(finished_at, started_at, created_at) AS updated_at
                FROM ingestion_jobs
            )
        """
        )
        return connection.execute(
            source
            + """
            SELECT count(*) FILTER (WHERE status = 'queued') AS queued,
                   count(*) FILTER (WHERE status = 'running') AS running,
                   count(*) FILTER (
                       WHERE status IN ('failed','partially_succeeded')
                         AND updated_at >= clock_timestamp() - interval '7 days'
                   ) AS failed
            FROM jobs
            """
        ).fetchone()


class JobStore:
    def __init__(self, repository):
        self.repository = repository

    @staticmethod
    def _get(connection, job_id):
        job = connection.execute(
            _JOBS_VIEW + "SELECT * FROM jobs WHERE id = %s", [job_id]
        ).fetchone()
        if job is None:
            raise KnowledgeError("ADMIN_JOB_NOT_FOUND", "找不到管理任务", 404)
        return job

    def get(self, job_id):
        with self.repository.transaction() as connection:
            return self._get(connection, job_id)

    def list(
        self,
        *,
        page,
        per_page,
        sort,
        order,
        ids=None,
        job_type=None,
        status=None,
        stage=None,
        recent_failure=False,
    ):
        clauses, values = [], []
        for column, value in (("type", job_type), ("status", status), ("stage", stage)):
            if value is not None:
                clauses.append(sql.SQL("{} = %s").format(sql.Identifier(column)))
                values.append(value)
        if ids is not None:
            clauses.append(sql.SQL("id = ANY(%s::uuid[])"))
            values.append(ids)
        if recent_failure:
            clauses.append(
                sql.SQL(
                    "status IN ('failed','partially_succeeded') "
                    "AND updated_at >= clock_timestamp() - interval '7 days'"
                )
            )
        where = sql.SQL(" WHERE ") + sql.SQL(" AND ").join(clauses) if clauses else sql.SQL("")
        ordering = sql.SQL(" ORDER BY {} {}, id ASC LIMIT %s OFFSET %s").format(
            sql.Identifier(sort), sql.SQL(order)
        )
        with self.repository.transaction() as connection:
            connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
            count = connection.execute(
                sql.SQL(_JOBS_VIEW + "SELECT count(*) AS total FROM jobs") + where, values
            ).fetchone()["total"]
            rows = connection.execute(
                sql.SQL(_JOBS_VIEW + "SELECT * FROM jobs") + where + ordering,
                [*values, per_page, (page - 1) * per_page],
            ).fetchall()
        return {"items": rows, "total": count}

    def items(self, job_id, *, page, per_page):
        with self.repository.transaction() as connection:
            connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
            self._get(connection, job_id)
            total = connection.execute(
                "SELECT count(*) AS total FROM admin_job_items WHERE job_id = %s", [job_id]
            ).fetchone()["total"]
            rows = connection.execute(
                """SELECT i.id, i.status, i.document_id, i.parse_version, i.module,
                          i.result, i.error,
                          COALESCE(i.status='failed' AND d.status='ready' AND d.deleted_at IS NULL
                                   AND d.active_parse_version IS NOT NULL, false) AS retryable
                   FROM admin_job_items i LEFT JOIN documents d ON d.id=i.document_id
                   WHERE i.job_id = %s ORDER BY i.position LIMIT %s OFFSET %s""",
                [job_id, per_page, (page - 1) * per_page],
            ).fetchall()
        return {"items": rows, "total": total}

    def _save_submission(self, connection, *, action, key, fingerprint, job_id, document_id=None):
        save_receipt(
            connection,
            action=action,
            key=key,
            fingerprint=fingerprint,
            response={"job_id": str(job_id)},
        )
        record_audit(
            connection,
            action=action,
            object_type="documents" if document_id else "job",
            object_id=document_id or job_id,
            request_id=key,
            task_id=job_id,
            status="accepted",
        )
        return self._get(connection, job_id)

    def ingest(self, key, request_id, name, format, size, digest, *, commit_file):
        action = INGEST_SUBMIT
        fingerprint = input_fingerprint({"sha256": digest, "format": format})
        with self.repository.transaction() as connection:
            previous = find_receipt(connection, action=action, key=key, fingerprint=fingerprint)
            if previous is not None:
                return self._get(connection, UUID(previous["job_id"]))
            document = self.repository.import_document_in(
                connection, request_id, name, format, size, digest, commit_file=commit_file
            )
            return self._save_submission(
                connection,
                action=action,
                key=key,
                fingerprint=fingerprint,
                job_id=document["job_id"],
                document_id=document["id"],
            )

    def retry(self, key, failed_job_id):
        action = INGEST_RETRY
        fingerprint = input_fingerprint({"job_id": str(failed_job_id)})
        with self.repository.transaction() as connection:
            previous = find_receipt(connection, action=action, key=key, fingerprint=fingerprint)
            if previous is not None:
                return self._get(connection, UUID(previous["job_id"]))
            job = self._get(connection, failed_job_id)
            if job["type"] != INGESTION or job["status"] != "failed":
                raise KnowledgeError("ADMIN_JOB_NOT_RETRYABLE", "仅失败的入库任务可重试", 409)
            document_id = UUID(job["target"]["document_id"])
            document = self.repository.retry_in(connection, document_id)
            return self._save_submission(
                connection,
                action=action,
                key=key,
                fingerprint=fingerprint,
                job_id=document["job_id"],
                document_id=document_id,
            )

    def submit_rebuild(self, key, document_ids):
        action = REBUILD_SUBMIT
        targets = list(dict.fromkeys(document_ids))
        target = {"document_ids": [str(identity) for identity in targets]}
        fingerprint = input_fingerprint(target)
        with self.repository.transaction() as connection:
            previous = find_receipt(connection, action=action, key=key, fingerprint=fingerprint)
            if previous is not None:
                return self._get(connection, UUID(previous["job_id"]))
            ready = {
                row["id"]: row["active_parse_version"]
                for row in connection.execute(
                    """SELECT id, active_parse_version FROM documents WHERE id = ANY(%s::uuid[])
                       AND status = 'ready' AND deleted_at IS NULL
                       AND active_parse_version IS NOT NULL""",
                    [targets],
                )
            }
            if rejected := [str(identity) for identity in targets if identity not in ready]:
                raise KnowledgeError(
                    "REBUILD_DOCUMENT_NOT_READY",
                    f"资料不存在或尚不可使用：{', '.join(rejected)}",
                    409,
                )
            job_id = self._insert(connection, REBUILD, target, len(targets))
            with connection.cursor() as cursor:
                cursor.executemany(
                    """INSERT INTO admin_job_items(id, job_id, position, document_id, parse_version)
                       VALUES (%s, %s, %s, %s, %s)""",
                    [
                        (uuid4(), job_id, index, identity, ready[identity])
                        for index, identity in enumerate(targets)
                    ],
                )
            return self._save_submission(
                connection, action=action, key=key, fingerprint=fingerprint, job_id=job_id
            )

    def submit_evaluation(self, key, modules, mode, *, check_config):
        action = EVALUATION_SUBMIT
        target = {"modules": modules, "model_mode": mode}
        fingerprint = input_fingerprint(target)
        with self.repository.transaction() as connection:
            previous = find_receipt(connection, action=action, key=key, fingerprint=fingerprint)
            if previous is not None:
                return self._get(connection, UUID(previous["job_id"]))
            check_config()
            job_id = self._insert(connection, EVALUATION, target, len(modules))
            with connection.cursor() as cursor:
                cursor.executemany(
                    """INSERT INTO admin_job_items(id, job_id, position, module)
                       VALUES (%s, %s, %s, %s)""",
                    [(uuid4(), job_id, index, module) for index, module in enumerate(modules)],
                )
            return self._save_submission(
                connection, action=action, key=key, fingerprint=fingerprint, job_id=job_id
            )

    @staticmethod
    def _insert(connection, job_type, target, count):
        job_id = uuid4()
        connection.execute(
            "INSERT INTO admin_jobs(id, type, target, progress) VALUES (%s, %s, %s, %s)",
            [job_id, job_type, Jsonb(target), Jsonb({"total": count, "succeeded": 0, "failed": 0})],
        )
        return job_id

    def claim(self):
        with self.repository.transaction() as connection:
            locked = connection.execute(
                "SELECT pg_try_advisory_xact_lock(hashtextextended(%s, 0)) AS acquired",
                [self.repository.schema + ":admin-heavy-slot"],
            ).fetchone()
            if not locked["acquired"]:
                return None
            expired = connection.execute(
                """UPDATE admin_jobs SET status = 'queued', stage = 'queued', lease_token = NULL,
                          lease_until = NULL, updated_at = clock_timestamp()
                   WHERE status = 'running' AND lease_until <= clock_timestamp()
                   RETURNING id, type"""
            ).fetchall()
            for job in expired:
                # Rebuild results already committed with their indexes are durable. Evaluation
                # resumes from fixed inputs so that all report artifacts belong to one attempt.
                connection.execute(
                    """UPDATE admin_job_items SET status = 'queued', result = NULL, error = NULL
                       WHERE job_id = %s AND (status = 'running' OR %s)""",
                    [job["id"], job["type"] == EVALUATION],
                )
                self._update_progress(connection, job["id"])
            return connection.execute(
                """UPDATE admin_jobs SET status = 'running', stage = 'starting', lease_token = %s,
                          lease_until = clock_timestamp() + interval '30 seconds',
                          updated_at = clock_timestamp()
                   WHERE id = (
                       SELECT id FROM admin_jobs WHERE status = 'queued'
                       AND NOT EXISTS (SELECT 1 FROM admin_jobs WHERE status = 'running')
                       ORDER BY created_at, id LIMIT 1 FOR UPDATE SKIP LOCKED
                   ) RETURNING id, type, target, lease_token""",
                [uuid4()],
            ).fetchone()

    def renew(self, job):
        with self.repository.transaction() as connection:
            return (
                connection.execute(
                    """UPDATE admin_jobs SET lease_until = clock_timestamp() + interval '30 seconds'
                   WHERE id = %s AND lease_token = %s AND status = 'running'
                     AND lease_until > clock_timestamp()""",
                    [job["id"], job["lease_token"]],
                ).rowcount
                == 1
            )

    @staticmethod
    def _owned(connection, job):
        row = connection.execute(
            """SELECT id FROM admin_jobs WHERE id = %s AND lease_token = %s AND status = 'running'
                 AND lease_until > clock_timestamp() FOR UPDATE""",
            [job["id"], job["lease_token"]],
        ).fetchone()
        if row is None:
            raise KnowledgeError("ADMIN_JOB_LEASE_LOST", "管理任务执行已中断", 409)

    def remaining(self, job):
        with self.repository.transaction() as connection:
            self._owned(connection, job)
            return connection.execute(
                """SELECT id, document_id, parse_version, module FROM admin_job_items
                   WHERE job_id = %s AND status = 'queued' ORDER BY position""",
                [job["id"]],
            ).fetchall()

    def begin_item(self, job, item, stage):
        with self.repository.transaction() as connection:
            self._owned(connection, job)
            connection.execute(
                "UPDATE admin_job_items SET status = 'running' WHERE job_id = %s AND id = %s",
                [job["id"], item["id"]],
            )
            connection.execute(
                "UPDATE admin_jobs SET stage = %s, updated_at = clock_timestamp() WHERE id = %s",
                [stage, job["id"]],
            )

    def finish_item(self, job, item, *, result=None, error=None):
        with self.repository.transaction() as connection:
            self.finish_item_in(connection, job, item, result=result, error=error)

    def finish_item_in(self, connection, job, item, *, result=None, error=None):
        self._owned(connection, job)
        connection.execute(
            """UPDATE admin_job_items SET status = %s, result = %s, error = %s
               WHERE job_id = %s AND id = %s""",
            [
                "failed" if error else "succeeded",
                Jsonb(result) if result is not None else None,
                Jsonb(error) if error is not None else None,
                job["id"],
                item["id"],
            ],
        )
        self._update_progress(connection, job["id"])

    @staticmethod
    def _update_progress(connection, job_id):
        return connection.execute(
            """UPDATE admin_jobs SET progress = (
                   SELECT jsonb_build_object('total', count(*),
                          'succeeded', count(*) FILTER (WHERE status = 'succeeded'),
                          'failed', count(*) FILTER (WHERE status = 'failed'))
                   FROM admin_job_items WHERE job_id = %s
               ), updated_at = clock_timestamp() WHERE id = %s RETURNING progress""",
            [job_id, job_id],
        ).fetchone()["progress"]

    def evaluation_items(self, job):
        with self.repository.transaction() as connection:
            self._owned(connection, job)
            return connection.execute(
                """SELECT module, status, result, error FROM admin_job_items
                   WHERE job_id = %s ORDER BY position""",
                [job["id"]],
            ).fetchall()

    def finish(self, job, *, has_report=False, error=None):
        with self.repository.transaction() as connection:
            self._owned(connection, job)
            if error:
                connection.execute(
                    """UPDATE admin_job_items SET status = 'failed', error = %s
                       WHERE job_id = %s AND status IN ('queued', 'running')""",
                    [Jsonb(error), job["id"]],
                )
            progress = self._update_progress(connection, job["id"])
            result = None
            if job["type"] == EVALUATION:
                status = (
                    "succeeded"
                    if has_report and progress["succeeded"] == progress["total"]
                    else "failed"
                )
                if has_report:
                    connection.execute(
                        """INSERT INTO admin_evaluation_reports (id, job_id, attempt_token)
                           VALUES (%s, %s, %s)""",
                        [job["id"], job["id"], job["lease_token"]],
                    )
                    result = {"report_id": str(job["id"])}
                if status == "failed" and error is None:
                    error = {
                        "code": "EVALUATION_INCOMPLETE",
                        "stage": "evaluation",
                        "message": "部分评测模块未完成，请查看分项状态",
                    }
            elif progress["succeeded"] == progress["total"]:
                status = "succeeded"
            elif progress["succeeded"]:
                status = "partially_succeeded"
            else:
                status = "failed"
            if job["type"] == REBUILD and status != "succeeded" and error is None:
                error = {
                    "code": "REBUILD_INCOMPLETE",
                    "stage": "rebuilding",
                    "message": "有索引未重建，请查看分项状态",
                }
            self._owned(connection, job)
            connection.execute(
                """UPDATE admin_jobs SET status = %s, stage = %s, result = %s, error = %s,
                          lease_token = NULL, lease_until = NULL, updated_at = clock_timestamp()
                   WHERE id = %s""",
                [
                    status,
                    status,
                    Jsonb(result) if result is not None else None,
                    Jsonb(error) if error is not None else None,
                    job["id"],
                ],
            )

    def report_references(self, report_id=None):
        with self.repository.transaction() as connection:
            if report_id is not None:
                return connection.execute(
                    """SELECT id, job_id, attempt_token, created_at
                       FROM admin_evaluation_reports WHERE id = %s""",
                    [report_id],
                ).fetchone()
            return connection.execute("""
                SELECT id, job_id, created_at FROM admin_evaluation_reports ORDER BY created_at DESC
            """).fetchall()
