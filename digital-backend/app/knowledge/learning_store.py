"""Durable learning records and atomic, replay-safe revision updates."""

import asyncio
from collections.abc import Callable
from contextlib import asynccontextmanager
from uuid import UUID, uuid4

import psycopg
from psycopg.types.json import Jsonb
from starlette.concurrency import run_in_threadpool as background

from app.knowledge.repository import KnowledgeError, KnowledgeRepository

UNSET = object()

_PUBLIC_RECORD = """
    SELECT r.id, r.document_id, r.chapter_id, r.parse_version,
        COALESCE(d.display_name, r.document_name) AS document_name,
        r.chapter_name, r.status, r.revision, r.state, r.created_at, r.updated_at, r.workflow,
        r.rules_version,
        EXISTS(SELECT 1 FROM learning_openings o
            WHERE o.record_id=r.id AND o.confirmed_at IS NULL) AS opening_pending,
        COALESCE(d.deleted_at IS NULL AND d.status='ready'
            AND d.active_parse_version=r.parse_version, FALSE) AS source_available
    FROM learning_records r LEFT JOIN documents d ON d.id=r.document_id
"""


def _missing():
    return KnowledgeError("LEARNING_NOT_FOUND", "学习记录不存在或已删除", 404)


def _conflict():
    return KnowledgeError("LEARNING_CONFLICT", "学习记录已更新，请刷新后重试", 409, True)


class LearningStore:
    def __init__(self, repository: KnowledgeRepository):
        self.repository = repository

    @staticmethod
    def _scope_identity(scope):
        try:
            (document,) = scope["documents"]
            return {
                "document_id": UUID(str(document["document_id"])),
                "parse_version": UUID(str(document["parse_version"])),
                "chapter_id": UUID(str(document["chapter_id"]))
                if document.get("chapter_id")
                else None,
            }
        except (AttributeError, KeyError, TypeError, ValueError):
            raise KnowledgeError("SCOPE_INVALID", "请选择一份可用资料中的学习对象", 422) from None

    def _resolve_scope(self, connection, identity, *, workflow="guided"):
        if workflow == "whole_document":
            if identity["chapter_id"] is not None:
                raise KnowledgeError("SCOPE_INVALID", "请选择整份资料", 422)
            document = self.repository._document(
                connection, identity["document_id"], include_deleted=True
            )
            if (
                document["deleted_at"] is not None
                or document["status"] != "ready"
                or document["active_parse_version"] != identity["parse_version"]
            ):
                raise KnowledgeError("SCOPE_INVALID", "所选资料已失效，请重新选择", 409)
            return {**identity, "document_name": document["display_name"], "chapter_name": None}
        ((document, blocks, start, _),) = self.repository._scope_bounds(
            connection, {"documents": [identity]}
        )
        chapter_id = identity["chapter_id"]
        if chapter_id is None and any(block["kind"] == "heading" for block in blocks):
            raise KnowledgeError("SCOPE_INVALID", "请从这份资料选择一个可用的原文章节", 422)
        return {
            **identity,
            "document_name": document["display_name"],
            "chapter_name": blocks[start]["text"] if chapter_id is not None else None,
        }

    def resolve_scope(self, scope, *, workflow="guided"):
        with self.repository.transaction() as connection:
            return self._resolve_scope(connection, self._scope_identity(scope), workflow=workflow)

    def open_whole_document(self, scope, *, rules_version="1"):
        identity = self._scope_identity(scope)
        with self.repository.transaction() as connection:
            self.repository._document(
                connection, identity["document_id"], lock=True, include_deleted=True
            )
            source = self._resolve_scope(connection, identity, workflow="whole_document")
            existing = connection.execute(
                """SELECT id,parse_version FROM learning_records
                   WHERE document_id=%s AND workflow='whole_document' AND rules_version=%s
                   AND chapter_id IS NULL AND (
                       (rules_version='2.8' AND parse_version=%s
                        AND status IN ('active','finished'))
                       OR (rules_version='1' AND status='active')
                   )
                   ORDER BY created_at DESC,id DESC LIMIT 1 FOR UPDATE""",
                [identity["document_id"], rules_version, identity["parse_version"]],
            ).fetchone()
            if existing and existing["parse_version"] == identity["parse_version"]:
                return self._public_record(connection, existing["id"])
            if existing:
                connection.execute(
                    """UPDATE learning_records SET status='superseded',revision=revision+1,
                       updated_at=clock_timestamp() WHERE id=%s""",
                    [existing["id"]],
                )
            record_id = uuid4()
            state = (
                self._initial_whole_state(connection, identity) if rules_version == "2.8" else {}
            )
            connection.execute(
                """INSERT INTO learning_records (
                    id,document_id,parse_version,document_name,status,state,workflow,rules_version
                ) VALUES (%s,%s,%s,%s,'active',%s,'whole_document',%s)""",
                [
                    record_id,
                    identity["document_id"],
                    source["parse_version"],
                    source["document_name"],
                    Jsonb(state),
                    rules_version,
                ],
            )
            return self._public_record(connection, record_id)

    def _initial_whole_state(self, connection, identity):
        previous = connection.execute(
            """SELECT state FROM learning_records WHERE status='active'
               AND workflow='whole_document' AND rules_version='1'
               AND document_id=%s AND parse_version=%s""",
            [identity["document_id"], identity["parse_version"]],
        ).fetchone()
        if not previous:
            return {"phase": "summary"}
        state = previous["state"]
        if "summary" not in state or "assessment" in state:
            return {"phase": "summary"}
        initial = {"phase": "plan", "summary": state["summary"]}
        if plan := state.get("plan"):
            try:
                self.validate_anchors(
                    [item["source"] for item in plan["readings"]], connection=connection
                )
            except KnowledgeError as error:
                if error.code != "SCOPE_INVALID":
                    raise
            else:
                initial.update(phase="study", plan=plan)
        return initial

    @staticmethod
    def _row(connection, record_id, *, lock=False):
        query = "SELECT * FROM learning_records WHERE id=%s AND status<>'deleted'"
        if lock:
            query += " FOR UPDATE"
        row = connection.execute(query, [record_id]).fetchone()
        if row is None:
            raise _missing()
        return row

    @staticmethod
    def _public_record(connection, record_id):
        row = connection.execute(
            _PUBLIC_RECORD + " WHERE r.id=%s AND r.status<>'deleted'", [record_id]
        ).fetchone()
        if row is None:
            raise _missing()
        LearningStore._annotate_whole_document_sources(connection, [row])
        return row

    @staticmethod
    def _annotate_whole_document_sources(connection, records):
        sources = [
            source
            for row in records
            if row["workflow"] == "whole_document"
            for result in [
                *row["state"].get("assessment", {}).get("results", {}).values(),
                row["state"].get("review", {}),
            ]
            for source in result.get("sources", [])
        ]
        if not sources:
            return
        from app.knowledge.sources import source_statuses

        for source, status in zip(sources, source_statuses(connection, sources), strict=True):
            source["status"] = status["status"]
            source["available"] = status["status"] == "available"
            source["display_name"] = status["display_name"] or source["display_name"]

    def get(self, record_id):
        with self.repository.transaction() as connection:
            return self._public_record(connection, record_id)

    def pending_opening(self, record_id):
        with self.repository.transaction() as connection:
            record = self._public_record(connection, record_id)
            if record["status"] != "active" or not record["source_available"]:
                return None
            return connection.execute(
                """SELECT id,selected_date,daily_material,personalization
                   FROM learning_openings WHERE record_id=%s AND confirmed_at IS NULL""",
                [record_id],
            ).fetchone()

    def confirm_opening(self, record_id, opening_id):
        with self.repository.transaction() as connection:
            self._row(connection, record_id, lock=True)
            opening = connection.execute(
                """SELECT memory_ids,confirmed_at FROM learning_openings
                   WHERE record_id=%s AND id=%s""",
                [record_id, opening_id],
            ).fetchone()
            if opening is None:
                raise KnowledgeError("LEARNING_OPENING_NOT_FOUND", "未找到本次学习开场", 404)
            if opening["confirmed_at"] is not None:
                return
            if opening["memory_ids"]:
                from app.knowledge.user_memory import LOCAL_USER, MemoryStore

                MemoryStore(self.repository).confirm(
                    LOCAL_USER, str(opening_id), opening["memory_ids"], connection=connection
                )
            connection.execute(
                "UPDATE learning_openings SET confirmed_at=clock_timestamp() WHERE id=%s",
                [opening_id],
            )

    def list_records(
        self,
        document_id=None,
        chapter_id=UNSET,
        *,
        limit=20,
        offset=0,
        workflow="guided",
        rules_version=None,
        recent=False,
    ):
        conditions = ["r.status<>'deleted'", "r.workflow=%s"]
        args = [workflow]
        if rules_version is not None:
            conditions.append("r.rules_version=%s")
            args.append(rules_version)
        if document_id is not None:
            conditions.append("r.document_id=%s")
            args.append(document_id)
        if chapter_id is not UNSET:
            conditions.append("r.chapter_id IS NOT DISTINCT FROM %s")
            args.append(chapter_id)
        where = " WHERE " + " AND ".join(conditions)
        order = "r.updated_at DESC,r.created_at DESC" if recent else "r.created_at DESC"
        with self.repository.transaction() as connection:
            connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
            total = connection.execute(
                "SELECT count(*) FROM learning_records r" + where, args
            ).fetchone()["count"]
            items = connection.execute(
                _PUBLIC_RECORD + where + f" ORDER BY {order},r.id DESC LIMIT %s OFFSET %s",
                [*args, limit, offset],
            ).fetchall()
            self._annotate_whole_document_sources(connection, items)
        return {"items": items, "total": total}

    def current(self, scope):
        with self.repository.transaction() as connection:
            identity = self._resolve_scope(connection, self._scope_identity(scope))
            return connection.execute(
                _PUBLIC_RECORD
                + """ WHERE r.status='active' AND r.workflow='guided' AND r.document_id=%s
                    AND r.chapter_id IS NOT DISTINCT FROM %s AND r.parse_version=%s
                    AND d.deleted_at IS NULL AND d.active_parse_version=r.parse_version""",
                [identity["document_id"], identity["chapter_id"], identity["parse_version"]],
            ).fetchone()

    def confirm(self, scope, record_id, state, *, replaces=UNSET):
        record_id = UUID(str(record_id))
        identity = self._scope_identity(scope)
        document_id, chapter_id = identity["document_id"], identity["chapter_id"]
        with self.repository.transaction() as connection:
            # Serialize confirmations and source deletion before taking record locks.
            self.repository._document(connection, document_id, lock=True, include_deleted=True)
            existing = connection.execute(
                """SELECT status,document_id,chapter_id,parse_version,workflow FROM learning_records
                    WHERE id=%s FOR UPDATE""",
                [record_id],
            ).fetchone()
            if existing:
                if existing["status"] == "deleted":
                    raise _missing()
                if existing["workflow"] != "guided" or any(
                    existing[key] != value for key, value in identity.items()
                ):
                    raise _conflict()
                return self._public_record(connection, record_id)

            source = self._resolve_scope(connection, identity)
            active = connection.execute(
                """SELECT id,parse_version FROM learning_records
                    WHERE status='active' AND workflow='guided'
                    AND document_id=%s AND chapter_id IS NOT DISTINCT FROM %s FOR UPDATE""",
                [document_id, chapter_id],
            ).fetchone()
            current_id = (
                active["id"]
                if active and active["parse_version"] == source["parse_version"]
                else None
            )
            if replaces is not UNSET:
                expected_id = UUID(str(replaces)) if replaces is not None else None
                if expected_id != current_id:
                    raise _conflict()

            if active:
                connection.execute(
                    """UPDATE learning_records SET status='superseded',revision=revision+1,
                        updated_at=clock_timestamp() WHERE id=%s""",
                    [active["id"]],
                )
            created = connection.execute(
                """INSERT INTO learning_records (
                    id,document_id,chapter_id,parse_version,document_name,chapter_name,status,state
                ) VALUES (%s,%s,%s,%s,%s,%s,'active',%s)
                ON CONFLICT (id) DO NOTHING RETURNING id""",
                [
                    record_id,
                    document_id,
                    chapter_id,
                    source["parse_version"],
                    source["document_name"],
                    source["chapter_name"],
                    Jsonb(state),
                ],
            ).fetchone()
            if created is None:
                raise _conflict()
            return self._public_record(connection, record_id)

    @staticmethod
    def _operation(connection, record_id, operation_id, request_hash):
        row = connection.execute(
            "SELECT request_hash FROM learning_operations WHERE record_id=%s AND operation_id=%s",
            [record_id, operation_id],
        ).fetchone()
        if row and row["request_hash"] is not None and row["request_hash"] != request_hash:
            raise _conflict()
        return row is not None

    def operation_applied(self, record_id, operation_id, request_hash=None):
        with self.repository.transaction() as connection:
            applied = self._operation(connection, record_id, operation_id, request_hash)
            return self._public_record(connection, record_id) if applied else None

    def _claim_assessment_attempt(self, record_id):
        try:
            connection = psycopg.connect(
                **self.repository.connection,
                connect_timeout=3,
                autocommit=True,
                options="-c statement_timeout=3000",
            )
            try:
                (owned,) = connection.execute(
                    "SELECT pg_try_advisory_lock(hashtextextended(%s, 0))",
                    [f"{self.repository.schema}:learning-assessment:{record_id}"],
                ).fetchone()
                return connection, owned
            except BaseException:
                connection.close()
                raise
        except psycopg.Error as error:
            raise KnowledgeError(
                "KNOWLEDGE_STORAGE", "本机资料数据库操作未成功，请检查服务后重试", 503, True
            ) from error

    @asynccontextmanager
    async def own_assessment_attempt(self, record_id):
        """Serialize attempts across processes without an open transaction during grading."""
        claiming = asyncio.create_task(background(self._claim_assessment_attempt, record_id))
        try:
            connection, owned = await asyncio.shield(claiming)
        except asyncio.CancelledError:

            def close_abandoned_claim(task):
                if not task.cancelled() and task.exception() is None:
                    task.result()[0].close()

            claiming.add_done_callback(close_abandoned_claim)
            raise
        try:
            # PostgreSQL frees a session lock when the connection or process exits.
            yield owned
        finally:
            connection.close()

    def enabled_topics(self, document_id):
        with self.repository.transaction() as connection:
            return connection.execute(
                """SELECT id,name FROM learning_topics WHERE document_id=%s AND enabled
                   ORDER BY id""",
                [document_id],
            ).fetchall()

    def validate_anchors(self, anchors, *, connection=None):
        if not anchors:
            return
        from app.knowledge.sources import source_statuses

        if connection is None:
            with self.repository.transaction() as current:
                self.validate_anchors(anchors, connection=current)
            return
        if any(item["status"] != "available" for item in source_statuses(connection, anchors)):
            raise KnowledgeError("SCOPE_INVALID", "原文依据已失效，请重新选择资料", 409)

    def mutate(
        self,
        record_id,
        expected_revision,
        operation_id,
        fn: Callable[[dict], dict | None],
        *,
        allow_finished=False,
        validate_source=True,
        finish=False,
        anchors=(),
        request_hash=None,
        topic_ids=(),
        opening=None,
    ):
        with self.repository.transaction() as connection:
            if validate_source:
                snapshot = self._row(connection, record_id)
                document = connection.execute(
                    """SELECT status,active_parse_version,deleted_at FROM documents
                        WHERE id=%s FOR SHARE""",
                    [snapshot["document_id"]],
                ).fetchone()
            row = self._row(connection, record_id, lock=True)
            if self._operation(connection, record_id, operation_id, request_hash):
                return self._public_record(connection, record_id)

            if validate_source and (
                document is None
                or document["deleted_at"] is not None
                or document["status"] != "ready"
                or document["active_parse_version"] != row["parse_version"]
            ):
                raise KnowledgeError("SCOPE_INVALID", "所选资料已失效，请重新选择", 409)
            if row["revision"] != expected_revision or (
                row["status"] != "active" and not (allow_finished and row["status"] == "finished")
            ):
                raise _conflict()
            self.validate_anchors(anchors, connection=connection)
            if topic_ids:
                requested = {UUID(str(identity)) for identity in topic_ids}
                topics = connection.execute(
                    """SELECT id FROM learning_topics WHERE document_id=%s
                       AND enabled AND id=ANY(%s) FOR SHARE""",
                    [row["document_id"], list(requested)],
                ).fetchall()
                if {topic["id"] for topic in topics} != requested:
                    raise KnowledgeError(
                        "LEARNING_TOPIC_UNAVAILABLE", "资料主题已停用，请重新组卷", 409, True
                    )
            state = row["state"]
            replacement = fn(state)
            if replacement is not None:
                state = replacement
            connection.execute(
                """UPDATE learning_records SET state=%s,status=%s,revision=revision+1,
                    updated_at=clock_timestamp() WHERE id=%s""",
                [Jsonb(state), "finished" if finish else row["status"], record_id],
            )
            connection.execute(
                """INSERT INTO learning_operations (record_id,operation_id,request_hash)
                   VALUES (%s,%s,%s)""",
                [record_id, operation_id, request_hash],
            )
            if opening is not None:
                connection.execute(
                    """INSERT INTO learning_openings
                       (id,record_id,selected_date,daily_material,personalization,memory_ids)
                       VALUES (%s,%s,%s,%s,%s,%s)""",
                    [
                        opening["id"],
                        record_id,
                        opening["selected_date"],
                        opening["daily_material"],
                        opening["personalization"],
                        opening["memory_ids"],
                    ],
                )
            return self._public_record(connection, record_id)

    def delete(self, record_id):
        with self.repository.transaction() as connection:
            # Keep only a reservation for the ID, never the deleted learning contents.
            erased = connection.execute(
                """UPDATE learning_records SET document_id=NULL,chapter_id=NULL,parse_version=NULL,
                    document_name=NULL,chapter_name=NULL,state='{}',status='deleted',revision=0,
                    updated_at=clock_timestamp() WHERE id=%s AND status<>'deleted' RETURNING id""",
                [record_id],
            ).fetchone()
            if erased:
                connection.execute("DELETE FROM learning_openings WHERE record_id=%s", [record_id])
                connection.execute(
                    "DELETE FROM learning_operations WHERE record_id=%s", [record_id]
                )
