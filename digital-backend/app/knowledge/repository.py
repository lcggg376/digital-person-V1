"""Short PostgreSQL transactions own publication, leases and deletion ordering."""

import json
import re
from contextlib import contextmanager
from pathlib import Path
from uuid import UUID, uuid4

import psycopg
from psycopg import sql
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb

from app.demo import DemoError
from app.knowledge.contracts import DocumentRecord, JobRecord

PROJECT_ROOT = Path(__file__).resolve().parents[3]
# This value is persisted by existing Worker versions and returned by the legacy API.
CLEANUP_WAITING_FOR_INGESTION = "已移出资料库，等待旧处理任务停止后清理文件"
_RECORD_STAGE_DURATION = """stage_ms=stage_ms || CASE WHEN stage_started_at IS NULL
    THEN '{}'::jsonb ELSE jsonb_build_object(stage, GREATEST(0,
    (EXTRACT(EPOCH FROM (clock_timestamp()-stage_started_at))*1000)::bigint)) END"""
_ACTIVE_CHUNK_COUNT = """(SELECT count(*) FROM document_chunks c
    WHERE c.document_id=d.id AND c.parse_version=d.active_parse_version) AS chunk_count"""


class KnowledgeError(DemoError):
    def __str__(self):
        return self.message


class MetadataValidationError(KnowledgeError):
    def __init__(self, message, field=None):
        super().__init__("INVALID_METADATA", message, 422)
        self.field = field


def clean_tags(values):
    if not isinstance(values, list) or any(
        not isinstance(tag, str) or len(tag.strip()) > 40 or "\x00" in tag for tag in values
    ):
        raise MetadataValidationError("标签应为不超过 40 字的文本", "tags")
    tags = list(dict.fromkeys(tag.strip() for tag in values if tag.strip()))
    if len(tags) > 10:
        raise MetadataValidationError("最多填写 10 个标签", "tags")
    return tags


def project_connection() -> dict:
    try:
        return json.loads(
            (PROJECT_ROOT / ".data/knowledge-connection.json").read_text(encoding="utf-8-sig")
        )
    except (OSError, ValueError) as error:
        raise KnowledgeError(
            "KNOWLEDGE_UNAVAILABLE", "本机资料数据库未准备，请运行项目数据库启动脚本", 503, True
        ) from error


class KnowledgeRepository:
    def __init__(self, connection: dict, *, schema="knowledge"):
        if not re.fullmatch(r"knowledge(?:_test_[a-f0-9]{32})?", schema):
            raise ValueError("Invalid knowledge schema")
        self.connection, self.schema = connection, schema

    @contextmanager
    def transaction(self):
        try:
            with psycopg.connect(
                **self.connection,
                connect_timeout=3,
                row_factory=dict_row,
                options="-c statement_timeout=15000 -c lock_timeout=3000",
            ) as connection:
                connection.execute(
                    sql.SQL("SET search_path TO {}, public").format(sql.Identifier(self.schema))
                )
                yield connection
        except psycopg.Error as error:
            # Do not expose DSNs, filesystem paths or database internals to clients.
            raise KnowledgeError(
                "KNOWLEDGE_STORAGE", "本机资料数据库操作未成功，请检查服务后重试", 503, True
            ) from error

    def migrate(self):
        from collections import Counter

        from app.knowledge.lexical import tokenize
        from app.knowledge.user_memory import migrate_memory

        with self.transaction() as connection:
            connection.execute(
                "SELECT pg_advisory_xact_lock(hashtextextended(%s,0))", [self.schema]
            )
            connection.execute(
                sql.SQL("CREATE SCHEMA IF NOT EXISTS {}").format(sql.Identifier(self.schema))
            )
            connection.execute("CREATE EXTENSION IF NOT EXISTS vector WITH SCHEMA public")
            exists = connection.execute(
                "SELECT to_regclass('knowledge_schema') AS name"
            ).fetchone()["name"]
            if exists:
                version = connection.execute("SELECT version FROM knowledge_schema").fetchone()[
                    "version"
                ]
                if version != 1:
                    raise KnowledgeError(
                        "SCHEMA_VERSION", "资料数据库版本不兼容，原数据已保留", 503
                    )
            connection.execute(Path(__file__).with_name("schema.sql").read_text(encoding="utf-8"))
            migrate_memory(connection, self)
            missing = connection.execute(
                "SELECT id,text FROM document_chunks WHERE token_count IS NULL"
            ).fetchall()
            with connection.cursor() as cursor:
                for row in missing:
                    terms = Counter(tokenize(row["text"]))
                    if terms:
                        cursor.executemany(
                            "INSERT INTO document_chunk_terms(chunk_id,term,frequency) "
                            "VALUES(%s,%s,%s)",
                            [(row["id"], term, count) for term, count in terms.items()],
                        )
                    cursor.execute(
                        "UPDATE document_chunks SET token_count=%s WHERE id=%s",
                        [sum(terms.values()), row["id"]],
                    )

    def drop_test_schema(self):
        if not self.schema.startswith("knowledge_test_"):
            raise ValueError("Only isolated test schemas can be removed")
        from app.knowledge.user_memory import memory_schema

        with self.transaction() as connection:
            connection.execute(
                sql.SQL("DROP SCHEMA {} CASCADE").format(sql.Identifier(self.schema))
            )
            connection.execute(
                sql.SQL("DROP SCHEMA IF EXISTS {} CASCADE").format(
                    sql.Identifier(memory_schema(self))
                )
            )

    @staticmethod
    def public(row):
        fields = {name: row[name] for name in DocumentRecord.model_fields if name in row}
        return DocumentRecord.model_validate(fields).model_dump(
            exclude_unset=True,
        )

    def import_document(
        self,
        request_id: UUID,
        name: str,
        format: str,
        size: int,
        digest: str,
        *,
        commit_file=None,
        tags=None,
        learning_status="not_started",
    ):
        with self.transaction() as connection:
            return self.import_document_in(
                connection,
                request_id,
                name,
                format,
                size,
                digest,
                commit_file=commit_file,
                tags=tags,
                learning_status=learning_status,
            )

    def import_document_in(
        self,
        connection,
        request_id: UUID,
        name: str,
        format: str,
        size: int,
        digest: str,
        *,
        commit_file=None,
        tags=None,
        learning_status="not_started",
    ):
        if not name.strip() or len(name) > 255 or format not in ("pdf", "docx", "markdown", "html"):
            raise KnowledgeError("INVALID_FILE", "文件名称或格式无效", 400)
        connection.execute(
            "SELECT pg_advisory_xact_lock(hashtextextended(%s,0))", [str(request_id)]
        )
        # Serialize filesystem publication with orphan-original recovery.
        connection.execute(
            "SELECT pg_advisory_xact_lock(hashtextextended(%s,0))",
            [self.schema + ":files"],
        )
        existing = connection.execute(
            "SELECT * FROM import_requests WHERE request_id=%s", [request_id]
        ).fetchone()
        if existing:
            if existing["sha256"] != digest or existing["format"] != format:
                raise KnowledgeError(
                    "IMPORT_CONFLICT", "同一次上传标识对应了不同内容，请重新选择文件导入", 409
                )
            return self._import_result(connection, existing)
        document_id, job_id = uuid4(), uuid4()
        connection.execute(
            """INSERT INTO documents
               (id,original_name,display_name,format,file_size,sha256,tags,learning_status)
               VALUES(%s,%s,%s,%s,%s,%s,%s,%s)""",
            [document_id, name, name, format, size, digest, tags or [], learning_status],
        )
        connection.execute(
            """INSERT INTO ingestion_jobs(id,document_id,generation,attempt,status)
               VALUES(%s,%s,1,1,'queued')""",
            [job_id, document_id],
        )
        connection.execute(
            "INSERT INTO import_requests VALUES(%s,%s,%s,%s,%s)",
            [request_id, digest, format, document_id, job_id],
        )
        if commit_file:
            commit_file(document_id)
        return self._import_result(connection, {"document_id": document_id, "job_id": job_id})

    def _import_result(self, connection, record):
        row = connection.execute(
            "SELECT * FROM documents WHERE id=%s", [record["document_id"]]
        ).fetchone()
        if row["deleted_at"]:
            return {
                "id": row["id"],
                "job_id": record["job_id"],
                "deleted": True,
                "cleanup_pending": row["cleanup_pending"],
            }
        return self.public({**row, "job_id": record["job_id"]})

    def get_import(self, request_id: UUID):
        with self.transaction() as connection:
            record = connection.execute(
                "SELECT * FROM import_requests WHERE request_id=%s", [request_id]
            ).fetchone()
            if not record:
                raise KnowledgeError(
                    "IMPORT_NOT_FOUND", "尚未查到已接收的上传，请稍后查询或主动重试", 404, True
                )
            return self._import_result(connection, record)

    @staticmethod
    def _document(
        connection, document_id, *, lock=False, include_deleted=False, count_chunks=False,
    ):
        fields = f"d.*,{_ACTIVE_CHUNK_COUNT}" if count_chunks else "d.*"
        query = f"SELECT {fields} FROM documents d WHERE d.id=%s"
        if not include_deleted:
            query += " AND deleted_at IS NULL"
        if lock:
            query += " FOR UPDATE"
        row = connection.execute(query, [document_id]).fetchone()
        if not row:
            raise KnowledgeError("DOCUMENT_NOT_FOUND", "资料不存在或已删除", 404)
        return row

    def get_document(self, document_id: UUID):
        with self.transaction() as connection:
            row = self._document(connection, document_id, count_chunks=True)
            job = connection.execute(
                "SELECT id,stage FROM ingestion_jobs WHERE document_id=%s AND generation=%s",
                [document_id, row["generation"]],
            ).fetchone()
            return self.public(
                {
                    **row,
                    "job_id": job["id"] if job else None,
                    "stage": job["stage"] if job else None,
                }
            )

    def list_documents(
        self, *, subject=None, course=None, topic=None, q=None, learning_status=None,
        offset=0, limit=20,
    ):
        conditions, values = ["deleted_at IS NULL"], []
        for column, value in [
            ("subject", subject), ("course", course), ("topic", topic),
            ("learning_status", learning_status),
        ]:
            if value is not None:
                conditions.append(f"{column}=%s")
                values.append(value.strip())
        if q and q.strip():
            conditions.append("strpos(lower(display_name), lower(%s)) > 0")
            values.append(q.strip())
        where = " AND ".join(conditions)
        limit, offset = max(1, min(limit, 100)), max(0, offset)
        with self.transaction() as connection:
            total = connection.execute(
                f"SELECT count(*) AS count FROM documents WHERE {where}", values
            ).fetchone()["count"]
            rows = connection.execute(
                f"SELECT d.*,{_ACTIVE_CHUNK_COUNT} FROM documents d WHERE {where} "
                f"ORDER BY created_at DESC,id LIMIT %s OFFSET %s",
                [*values, limit, offset],
            ).fetchall()
            return {
                "items": [self.public(row) for row in rows],
                "total": total,
                "offset": offset,
                "limit": limit,
            }

    def update_metadata(self, document_id: UUID, changes: dict, *, record_change=None):
        if not changes or set(changes) - {
            "display_name", "subject", "course", "topic", "tags", "learning_status",
        }:
            raise MetadataValidationError("资料信息字段无效")
        cleaned = {}
        for key, value in changes.items():
            if key == "tags":
                cleaned[key] = clean_tags(value)
                continue
            if key == "learning_status":
                if value not in ("not_started", "in_progress", "completed"):
                    raise MetadataValidationError("学习状态无效", key)
                cleaned[key] = value
                continue
            if not isinstance(value, str) or len(value.strip()) > (
                255 if key == "display_name" else 100
            ):
                raise MetadataValidationError("名称或分类长度无效", key)
            if key == "display_name" and not value.strip():
                raise MetadataValidationError("名称不能为空", key)
            cleaned[key] = value.strip()
        with self.transaction() as connection:
            previous = self._document(connection, document_id, lock=True)
            updated = self._write_metadata(connection, document_id, cleaned)
            if record_change is not None:
                record_change(connection, previous, updated)
            return self.public(updated)

    @staticmethod
    def _write_metadata(connection, document_id, changes):
        fields = sql.SQL(",").join(
            sql.SQL("{}=%s").format(sql.Identifier(name)) for name in changes
        )
        return connection.execute(
            sql.SQL(
                "UPDATE documents SET {},updated_at=clock_timestamp() WHERE id=%s RETURNING *"
            ).format(fields),
            [*changes.values(), document_id],
        ).fetchone()

    @staticmethod
    def _recover(connection):
        expired = connection.execute("""SELECT j.id,j.document_id,j.generation FROM ingestion_jobs j
            JOIN documents d ON d.id=j.document_id WHERE j.status='running'
            AND j.lease_until<=clock_timestamp() ORDER BY d.id
            FOR UPDATE OF d SKIP LOCKED""").fetchall()
        for job in expired:
            connection.execute(
                """UPDATE ingestion_jobs SET status='interrupted',stage='interrupted',
                error='处理进程已中断，请主动重试',finished_at=clock_timestamp(),owner=NULL,
                diagnostic_code='lease_expired',stage_started_at=NULL
                WHERE id=%s AND status='running' AND lease_until<=clock_timestamp()""",
                [job["id"]],
            )
            connection.execute(
                """UPDATE documents SET status='failed',error='处理进程已中断，请主动重试',
                updated_at=clock_timestamp()
                WHERE id=%s AND generation=%s AND deleted_at IS NULL""",
                [job["document_id"], job["generation"]],
            )

    def recover_expired(self):
        with self.transaction() as connection:
            self._recover(connection)

    @staticmethod
    def _worker(connection, owner: UUID, state="running"):
        connection.execute(
            """INSERT INTO worker_runs(owner,state) VALUES(%s,%s)
            ON CONFLICT(owner) DO UPDATE SET heartbeat_at=clock_timestamp(),state=excluded.state""",
            [owner, state],
        )

    def worker_heartbeat(self, owner: UUID, state="running"):
        with self.transaction() as connection:
            self._worker(connection, owner, state)

    def worker_status(self):
        with self.transaction() as connection:
            row = connection.execute("""SELECT state,heartbeat_at FROM worker_runs
                WHERE state='running' AND heartbeat_at>clock_timestamp()-interval '30 seconds'
                ORDER BY heartbeat_at DESC LIMIT 1""").fetchone()
            return {
                "available": row is not None,
                "last_heartbeat": row["heartbeat_at"] if row else None,
            }

    def claim(self, owner: UUID, *, lease_seconds=30):
        with self.transaction() as connection:
            self._recover(connection)
            self._worker(connection, owner)
            row = connection.execute("""SELECT j.*,d.format FROM ingestion_jobs j
                JOIN documents d ON d.id=j.document_id
                WHERE j.status='queued' AND d.deleted_at IS NULL AND d.generation=j.generation
                ORDER BY j.created_at FOR UPDATE OF d SKIP LOCKED LIMIT 1""").fetchone()
            if not row:
                return None
            job = connection.execute(
                """UPDATE ingestion_jobs SET status='running',stage='parsing',owner=%s,
                lease_until=clock_timestamp()+(%s * interval '1 second'),
                started_at=clock_timestamp(),stage_started_at=clock_timestamp()
                WHERE id=%s RETURNING *""",
                [owner, lease_seconds, row["id"]],
            ).fetchone()
            connection.execute(
                "UPDATE documents SET status='running',error=NULL,updated_at=clock_timestamp() "
                "WHERE id=%s",
                [row["document_id"]],
            )
            return {**JobRecord.model_validate(job).model_dump(), "format": row["format"]}

    def _owned_job(self, connection, job_id: UUID, owner: UUID):
        job = connection.execute("SELECT * FROM ingestion_jobs WHERE id=%s", [job_id]).fetchone()
        if not job:
            raise KnowledgeError("JOB_EXPIRED", "任务不存在或已经失效", 409)
        document = self._document(connection, job["document_id"], lock=True)
        job = connection.execute(
            """SELECT *,lease_until>clock_timestamp() AS live
                                    FROM ingestion_jobs WHERE id=%s""",
            [job_id],
        ).fetchone()
        if (
            job["owner"] != owner
            or job["status"] != "running"
            or not job["live"]
            or document["generation"] != job["generation"]
        ):
            raise KnowledgeError("JOB_EXPIRED", "任务所有权已失效，旧结果不能提交", 409)
        return job, document

    def heartbeat(
        self,
        job_id: UUID,
        owner: UUID,
        *,
        stage=None,
        block_count=None,
        chunk_count=None,
        warnings=None,
    ):
        with self.transaction() as connection:
            job, _ = self._owned_job(connection, job_id, owner)
            if stage is not None and stage != job["stage"]:
                connection.execute(
                    f"""UPDATE ingestion_jobs SET {_RECORD_STAGE_DURATION},
                    stage=%s,stage_started_at=clock_timestamp(),
                    block_count=COALESCE(%s,block_count),chunk_count=COALESCE(%s,chunk_count),
                    warning_count=COALESCE(%s,warning_count),warnings=COALESCE(%s,warnings)
                    WHERE id=%s""",
                    [
                        stage,
                        block_count,
                        chunk_count,
                        len(warnings) if warnings is not None else None,
                        Jsonb(warnings) if warnings is not None else None,
                        job_id,
                    ],
                )
            connection.execute(
                """UPDATE ingestion_jobs SET lease_until=clock_timestamp()+interval '30 seconds'
                WHERE id=%s""",
                [job_id],
            )
            self._worker(connection, owner)

    def fail(self, job_id: UUID, owner: UUID, message: str, *, diagnostic_code="failed"):
        with self.transaction() as connection:
            job, _ = self._owned_job(connection, job_id, owner)
            connection.execute(
                f"""UPDATE ingestion_jobs SET {_RECORD_STAGE_DURATION}, status='failed',error=%s,
                finished_at=clock_timestamp(),owner=NULL,stage_started_at=NULL,diagnostic_code=%s
                WHERE id=%s""",
                [message[:1000], diagnostic_code, job_id],
            )
            connection.execute(
                """UPDATE documents SET status='failed',error=%s,updated_at=clock_timestamp()
                                  WHERE id=%s""",
                [message[:1000], job["document_id"]],
            )

    def ingestion_jobs(self, document_id, *, offset=0, limit=20):
        with self.transaction() as connection:
            self._document(connection, document_id)
            jobs = connection.execute(
                """SELECT id,document_id,generation,status,stage,stage_ms,block_count,
                chunk_count,warning_count,warnings,diagnostic_code,error,
                created_at,started_at,finished_at
                FROM ingestion_jobs WHERE document_id=%s ORDER BY generation DESC
                LIMIT %s OFFSET %s""",
                [document_id, limit, offset],
            ).fetchall()
        return {"items": jobs}

    def retry(self, document_id: UUID):
        with self.transaction() as connection:
            return self.retry_in(connection, document_id)

    def retry_in(self, connection, document_id: UUID):
        self._recover(connection)
        document = self._document(connection, document_id, lock=True)
        if document["status"] == "ready":
            raise KnowledgeError("ALREADY_READY", "资料已经可使用，无需重新处理", 409)
        if document["status"] in ("queued", "running"):
            job = connection.execute(
                "SELECT id FROM ingestion_jobs WHERE document_id=%s AND generation=%s",
                [document_id, document["generation"]],
            ).fetchone()
            return self.public({**document, "job_id": job["id"]})
        generation, job_id = document["generation"] + 1, uuid4()
        connection.execute(
            """INSERT INTO ingestion_jobs(id,document_id,generation,attempt,status)
               VALUES(%s,%s,%s,%s,'queued')""",
            [job_id, document_id, generation, generation],
        )
        document = connection.execute(
            """UPDATE documents SET generation=%s,status='queued',error=NULL,
               updated_at=clock_timestamp() WHERE id=%s RETURNING *""",
            [generation, document_id],
        ).fetchone()
        return self.public({**document, "job_id": job_id})

    def prepare_stage(self, job_id: UUID, owner: UUID, create_directory):
        with self.transaction() as connection:
            self._owned_job(connection, job_id, owner)
            # This short filesystem operation shares the deletion row lock.
            # A revoked worker can never recreate a cleaned staging directory.
            create_directory()

    def acknowledge(self, job_id: UUID, owner: UUID):
        with self.transaction() as connection:
            connection.execute(
                "UPDATE ingestion_jobs SET owner=NULL WHERE id=%s AND owner=%s", [job_id, owner]
            )

    def recover_files(self, files):
        """Reap only paths proven unowned, while excluding concurrent file publication."""
        with self.transaction() as connection:
            connection.execute(
                "SELECT pg_advisory_xact_lock(hashtextextended(%s,0))",
                [self.schema + ":files"],
            )
            documents = {str(row["id"]) for row in connection.execute("SELECT id FROM documents")}
            live_jobs = {
                (str(row["document_id"]), str(row["id"]))
                for row in connection.execute(
                    """SELECT id,document_id FROM ingestion_jobs WHERE owner IS NOT NULL
                    AND lease_until > clock_timestamp()"""
                )
            }
            files.recover(documents, live_jobs)

    def publish(self, job_id, owner, result, chunks, vectors):
        from collections import Counter

        import numpy as np

        from app.knowledge.embedding import DIMENSIONS, MODEL_ID, MODEL_REVISION, make_chunks
        from app.knowledge.lexical import tokenize
        from app.knowledge.limits import LIMITS

        values = np.asarray(vectors, dtype=np.float32)
        if (
            not chunks
            or len(chunks) > LIMITS.chunks
            or values.shape != (len(chunks), DIMENSIONS)
            or not np.isfinite(values).all()
            or not np.allclose(np.linalg.norm(values, axis=1), 1, atol=0.001)
        ):
            raise KnowledgeError(
                "INVALID_EMBEDDING", "向量数量、维度或归一化结果无效，不能发布资料", 422
            )
        blocks = {block.id: block for block in result.blocks}
        if result.quality not in ("reliable", "partial") or not blocks:
            raise KnowledgeError("INVALID_CONTENT", "没有可发布的可靠正文", 422)
        if chunks != make_chunks(result.blocks) or len(blocks) != len(result.blocks):
            raise KnowledgeError("INVALID_SOURCE", "正文与分块不完整，不能发布资料", 422)
        version = result.blocks[0].parse_version
        for chunk in chunks:
            for source in chunk.sources:
                block = blocks.get(source.block_id)
                if (
                    not block
                    or not 0 <= source.start < source.end <= len(block.text)
                    or chunk.text[source.chunk_start : source.chunk_end]
                    != block.text[source.start : source.end]
                ):
                    raise KnowledgeError("INVALID_SOURCE", "分块来源位置无效，不能发布资料", 422)
        with self.transaction() as connection:
            job, _ = self._owned_job(connection, job_id, owner)
            if any(
                block.document_id != job["document_id"] or block.parse_version != version
                for block in blocks.values()
            ):
                raise KnowledgeError("INVALID_SOURCE", "正文来源版本不一致", 422)
            with connection.cursor() as cursor:
                cursor.executemany(
                    """INSERT INTO document_blocks
                    (id,document_id,parse_version,ordinal,text,kind,heading_level,locator)
                    VALUES(%s,%s,%s,%s,%s,%s,%s,%s)""",
                    [
                        (
                            b.id,
                            b.document_id,
                            b.parse_version,
                            b.ordinal,
                            b.text,
                            b.kind,
                            b.heading_level,
                            Jsonb(b.locator.model_dump(mode="json")),
                        )
                        for b in blocks.values()
                    ],
                )
                cursor.executemany(
                    """INSERT INTO document_chunks
                    (id,document_id,parse_version,block_id,start_offset,end_offset,text,
                    embedding,model_id,model_revision,dimensions,distance_metric)
                    VALUES(%s,%s,%s,%s,%s,%s,%s,%s::vector,%s,%s,%s,'cosine')""",
                    [
                        (
                            c.id,
                            job["document_id"],
                            version,
                            c.block_id,
                            c.start,
                            c.end,
                            c.text,
                            json.dumps(v.tolist()),
                            MODEL_ID,
                            MODEL_REVISION,
                            DIMENSIONS,
                        )
                        for c, v in zip(chunks, values, strict=True)
                    ],
                )
                cursor.executemany(
                    """INSERT INTO document_chunk_sources
                    (chunk_id,block_id,start_offset,end_offset,chunk_start,chunk_end,ordinal)
                    VALUES(%s,%s,%s,%s,%s,%s,%s)""",
                    [
                        (c.id, s.block_id, s.start, s.end, s.chunk_start, s.chunk_end, i)
                        for c in chunks
                        for i, s in enumerate(c.sources)
                    ],
                )
                for chunk in chunks:
                    terms = Counter(tokenize(chunk.text))
                    cursor.execute(
                        "UPDATE document_chunks SET token_count=%s WHERE id=%s",
                        [sum(terms.values()), chunk.id],
                    )
                    if terms:
                        cursor.executemany(
                            "INSERT INTO document_chunk_terms(chunk_id,term,frequency) "
                            "VALUES(%s,%s,%s)",
                            [(chunk.id, term, count) for term, count in terms.items()],
                        )
            connection.execute(
                """UPDATE documents SET status='ready',active_parse_version=%s,
                quality=%s,warnings=%s,
                error=NULL,updated_at=clock_timestamp() WHERE id=%s""",
                [version, result.quality, Jsonb(result.warnings), job["document_id"]],
            )
            connection.execute(
                f"""UPDATE ingestion_jobs SET {_RECORD_STAGE_DURATION},
                status='ready',stage='ready',finished_at=clock_timestamp(),
                owner=NULL,stage_started_at=NULL,
                block_count=%s,chunk_count=%s,warning_count=%s,warnings=%s,
                diagnostic_code='completed'
                WHERE id=%s""",
                [len(blocks), len(chunks), len(result.warnings), Jsonb(result.warnings), job_id],
            )

    def content(self, document_id, *, offset=0, limit=20, block_id=None, parse_version=None):
        with self.transaction() as connection:
            connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
            document = self._document(connection, document_id)
            if document["status"] != "ready":
                raise KnowledgeError(
                    "CONTENT_NOT_READY", "正文与索引尚未准备完成，请查看处理状态", 409, True
                )
            if parse_version is not None and str(document["active_parse_version"]) != str(
                parse_version
            ):
                raise KnowledgeError("SOURCE_VERSION_CHANGED", "正文版本已失效", 409)
            args = [document_id, document["active_parse_version"]]
            where = "document_id=%s AND parse_version=%s"
            if block_id:
                found = connection.execute(
                    f"SELECT ordinal FROM document_blocks WHERE {where} AND id=%s",
                    [*args, block_id],
                ).fetchone()
                if not found:
                    raise KnowledgeError("SOURCE_NOT_FOUND", "正文位置不存在或版本已失效", 404)
                offset = found["ordinal"]
            limit, offset = max(1, min(limit, 100)), max(0, offset)
            total = connection.execute(
                f"SELECT count(*) AS count FROM document_blocks WHERE {where}", args
            ).fetchone()["count"]
            items = connection.execute(
                f"SELECT * FROM document_blocks WHERE {where} ORDER BY ordinal LIMIT %s OFFSET %s",
                [*args, limit, offset],
            ).fetchall()
            headings = connection.execute(
                f"SELECT id,text,heading_level,locator FROM document_blocks WHERE {where} "
                "AND kind='heading' ORDER BY ordinal",
                args,
            ).fetchall()
            return {
                "items": items,
                "headings": headings,
                "total": total,
                "offset": offset,
                "limit": limit,
                "quality": document["quality"],
                "warnings": document["warnings"],
            }

    def search(self, vector, allowed_ids, *, model_id=None, revision=None, limit=5):
        import numpy as np

        from app.knowledge.embedding import DIMENSIONS, MODEL_ID, MODEL_REVISION

        if model_id not in (None, MODEL_ID) or revision not in (None, MODEL_REVISION):
            raise KnowledgeError("MODEL_MISMATCH", "查询与文档向量模型版本不兼容", 409)
        values = np.asarray(vector, dtype=np.float32)
        if (
            values.shape != (DIMENSIONS,)
            or not np.isfinite(values).all()
            or not np.isclose(np.linalg.norm(values), 1, atol=0.001)
        ):
            raise KnowledgeError("INVALID_EMBEDDING", "查询向量维度或数值无效", 422)
        if not allowed_ids:
            return []
        with self.transaction() as connection:
            rows = connection.execute(
                """SELECT c.id,c.document_id,c.block_id,c.parse_version,c.text,
                c.start_offset,c.end_offset,b.locator,d.display_name,
                1-(c.embedding<=>%s::vector) AS score FROM document_chunks c
                JOIN documents d ON d.id=c.document_id JOIN document_blocks b ON b.id=c.block_id
                WHERE d.deleted_at IS NULL AND d.status='ready'
                AND c.parse_version=d.active_parse_version
                AND c.document_id=ANY(%s) AND c.model_id=%s AND c.model_revision=%s
                ORDER BY c.embedding<=>%s::vector LIMIT %s""",
                [
                    json.dumps(values.tolist()),
                    allowed_ids,
                    MODEL_ID,
                    MODEL_REVISION,
                    json.dumps(values.tolist()),
                    max(1, min(limit, 20)),
                ],
            ).fetchall()
            expanded = []
            for row in rows:
                sources = connection.execute(
                    """SELECT s.block_id,s.start_offset,s.end_offset,b.text,b.locator,b.kind
                    FROM document_chunk_sources s JOIN document_blocks b ON b.id=s.block_id
                    WHERE s.chunk_id=%s ORDER BY s.ordinal""",
                    [row["id"]],
                ).fetchall()
                for source in sources:
                    if source["kind"] == "heading":
                        continue
                    item = dict(row)
                    item.update(
                        {
                            key: source[key]
                            for key in ("block_id", "start_offset", "end_offset", "locator")
                        }
                    )
                    item["text"] = source["text"][source["start_offset"] : source["end_offset"]]
                    expanded.append(item)
            return expanded[: max(1, min(limit, 20))]

    @staticmethod
    def _chapters(blocks, format):
        headings = [block for block in blocks if block["kind"] == "heading"]
        result = []
        for index, heading in enumerate(headings):
            following = next(
                (
                    item
                    for item in headings[index + 1 :]
                    if item["heading_level"] <= heading["heading_level"]
                ),
                None,
            )
            start = heading["ordinal"]
            end = following["ordinal"] if following else len(blocks)
            available = True
            if format == "pdf":
                from app.knowledge.headings import pdf_heading_reliable

                available = pdf_heading_reliable(blocks, heading, following)
            result.append(
                {
                    "id": heading["id"],
                    "title": heading["text"],
                    "level": heading["heading_level"],
                    "available": available,
                    "start": start,
                    "end": end,
                }
            )
        return result

    @staticmethod
    def _blocks(connection, document):
        return connection.execute(
            "SELECT * FROM document_blocks WHERE document_id=%s AND parse_version=%s "
            "ORDER BY ordinal",
            [document["id"], document["active_parse_version"]],
        ).fetchall()

    def chapters(self, document_id):
        with self.transaction() as connection:
            document = self._document(connection, document_id)
            if document["status"] != "ready" or not document["active_parse_version"]:
                raise KnowledgeError("SCOPE_INVALID", "资料尚未准备完成，请重新选择", 409)
            return {
                "document_id": document["id"],
                "parse_version": document["active_parse_version"],
                "items": self._chapters(self._blocks(connection, document), document["format"]),
            }

    def _scope_bounds(self, connection, scope):
        documents = scope.get("documents", [])
        if not documents or len(documents) > 1000:
            raise KnowledgeError("SCOPE_INVALID", "请选择有效资料范围", 422)
        bounds = []
        seen = set()
        for item in documents:
            identity = UUID(str(item["document_id"]))
            version = UUID(str(item["parse_version"]))
            if identity in seen:
                raise KnowledgeError("SCOPE_INVALID", "资料范围包含重复资料", 422)
            seen.add(identity)
            document = self._document(connection, identity)
            if document["status"] != "ready" or document["active_parse_version"] != version:
                raise KnowledgeError("SCOPE_INVALID", "所选资料已失效，请重新选择", 409)
            blocks = self._blocks(connection, document)
            start, end = 0, len(blocks)
            chapter_id = item.get("chapter_id")
            if chapter_id:
                chapter = next(
                    (
                        chapter
                        for chapter in self._chapters(blocks, document["format"])
                        if chapter["id"] == UUID(str(chapter_id))
                    ),
                    None,
                )
                if not chapter or not chapter["available"]:
                    raise KnowledgeError("SCOPE_INVALID", "章节范围已失效，请重新选择", 409)
                start, end = chapter["start"], chapter["end"]
            bounds.append((document, blocks, start, end))
        return bounds

    def validate_scope(self, scope):
        with self.transaction() as connection:
            bounds = self._scope_bounds(connection, scope)
            return {"valid": True, "documents": [self.public(item[0]) for item in bounds]}

    def ready_scope(self):
        with self.transaction() as connection:
            documents = connection.execute(
                """SELECT id AS document_id, active_parse_version AS parse_version
                   FROM documents WHERE status='ready' AND deleted_at IS NULL
                   AND active_parse_version IS NOT NULL ORDER BY id LIMIT 1001"""
            ).fetchall()
        if len(documents) > 1000:
            raise KnowledgeError("SCOPE_INVALID", "可检索资料超过 1000 份，请缩小检索范围", 422)
        return {"documents": documents}

    def search_hybrid(self, query, vector, scope, *, mode="hybrid", limit=12):
        from app.knowledge.retrieval import search_hybrid

        return search_hybrid(self, query, vector, scope, mode=mode, limit=limit)

    def search_scope(self, vector, scope, *, limit=12):
        return self.search_hybrid("", vector, scope, mode="vector", limit=max(1, min(limit, 20)))

    @staticmethod
    def _deletion(row):
        return {
            key: row[key]
            for key in ("id", "display_name", "deleted_at", "cleanup_pending", "cleanup_error")
        }

    def delete(self, document_id, *, record_change=None):
        with self.transaction() as connection:
            row = self._document(connection, document_id, lock=True, include_deleted=True)
            if not row["deleted_at"]:
                row = connection.execute(
                    """UPDATE documents SET deleted_at=clock_timestamp(),generation=generation+1,
                    cleanup_pending=TRUE,active_parse_version=NULL,quality=NULL,warnings='[]',error=NULL,
                    sha256='',original_name='',subject='',course='',topic=''
                    WHERE id=%s RETURNING *""",
                    [document_id],
                ).fetchone()
                connection.execute(
                    """UPDATE ingestion_jobs SET status='cancelled',stage='cancelled',
                    finished_at=clock_timestamp(),stage_started_at=NULL,diagnostic_code='deleted'
                    WHERE document_id=%s
                    AND status IN ('queued','running')""",
                    [document_id],
                )
                connection.execute(
                    "DELETE FROM document_chunks WHERE document_id=%s", [document_id]
                )
                connection.execute(
                    "DELETE FROM document_blocks WHERE document_id=%s", [document_id]
                )
                connection.execute(
                    """UPDATE organization_jobs SET status='failed',message='资料已删除',
                       owner=NULL,lease_until=NULL
                       WHERE document_id=%s AND status IN ('queued','running')""",
                    [document_id],
                )
                connection.execute(
                    "DELETE FROM organization_suggestions "
                    "WHERE document_id=%s AND status='pending'",
                    [document_id],
                )
                self._remove_learning_assessment_evidence(connection, document_id)
                if record_change is not None:
                    record_change(connection)
            return self._deletion(row)

    @staticmethod
    def _remove_learning_assessment_evidence(connection, document_id):
        records = connection.execute(
            """SELECT id,state FROM learning_records WHERE document_id=%s AND (
                state @? '$.stages[*].assessment.questions[*].source'
                OR state @? '$.assessment.questions[*].sources[*]') FOR UPDATE""",
            [document_id],
        ).fetchall()
        for record in records:
            state = record["state"]
            changed = False
            for unit in (state, *state.get("stages", [])):
                for question in (unit.get("assessment") or {}).get("questions", []):
                    sources = question.get("sources", [])
                    if not (question.get("source") or sources):
                        continue
                    bindings = [question, *sources]
                    if "criterion" in question or any("quote" in binding for binding in bindings):
                        # Preserve the display question, feedback, and citation positions.
                        question.pop("criterion", None)
                        for binding in bindings:
                            binding.pop("quote", None)
                        changed = True
            if changed:
                connection.execute(
                    """UPDATE learning_records SET state=%s,revision=revision+1,
                        updated_at=clock_timestamp() WHERE id=%s""",
                    [Jsonb(state), record["id"]],
                )

    def get_deletion(self, document_id):
        with self.transaction() as connection:
            row = self._document(connection, document_id, include_deleted=True)
            if not row["deleted_at"]:
                raise KnowledgeError("NOT_DELETED", "资料尚未删除", 409)
            return self._deletion(row)

    def deletions(self, *, offset=0, limit=20):
        with self.transaction() as connection:
            where = "deleted_at IS NOT NULL AND cleanup_pending"
            total = connection.execute(
                f"SELECT count(*) AS count FROM documents WHERE {where}"
            ).fetchone()["count"]
            rows = connection.execute(
                f"SELECT * FROM documents WHERE {where} ORDER BY deleted_at LIMIT %s OFFSET %s",
                [max(1, min(limit, 100)), max(0, offset)],
            ).fetchall()
            return {"items": [self._deletion(row) for row in rows], "total": total}

    def cleanup(self, document_id, remove_files, *, record_change=None):
        with self.transaction() as connection:
            row = self._document(connection, document_id, lock=True, include_deleted=True)
            if not row["deleted_at"]:
                raise KnowledgeError("NOT_DELETED", "资料尚未删除", 409)
            if not row["cleanup_pending"]:
                return self._deletion(row)
            live = connection.execute(
                """SELECT 1 FROM ingestion_jobs WHERE document_id=%s AND owner IS NOT NULL
                                         AND lease_until>clock_timestamp() LIMIT 1""",
                [document_id],
            ).fetchone()
            message = None
            if live:
                message = CLEANUP_WAITING_FOR_INGESTION
            else:
                try:
                    remove_files()
                except OSError:
                    message = "已移出资料库，文件清理待重试；请关闭占用该文件的程序"
            row = connection.execute(
                "UPDATE documents SET cleanup_pending=%s,cleanup_error=%s WHERE id=%s RETURNING *",
                [message is not None, message, document_id],
            ).fetchone()
            if record_change is not None:
                record_change(connection, self._deletion(row))
            return self._deletion(row)
