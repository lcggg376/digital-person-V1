"""Durable learning records and atomic, replay-safe revision updates."""

from collections.abc import Callable
from uuid import UUID

from psycopg.types.json import Jsonb

from app.knowledge.repository import KnowledgeError, KnowledgeRepository

UNSET = object()

_PUBLIC_RECORD = """
    SELECT r.id, r.document_id, r.chapter_id, r.parse_version,
        COALESCE(d.display_name, r.document_name) AS document_name,
        r.chapter_name, r.status, r.revision, r.state, r.created_at, r.updated_at,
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

    def _resolve_scope(self, connection, identity):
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

    def resolve_scope(self, scope):
        with self.repository.transaction() as connection:
            return self._resolve_scope(connection, self._scope_identity(scope))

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
        return row

    def get(self, record_id):
        with self.repository.transaction() as connection:
            return self._public_record(connection, record_id)

    def list_records(self, document_id=None, chapter_id=UNSET, *, limit=20, offset=0):
        conditions = ["r.status<>'deleted'"]
        args = []
        if document_id is not None:
            conditions.append("r.document_id=%s")
            args.append(document_id)
        if chapter_id is not UNSET:
            conditions.append("r.chapter_id IS NOT DISTINCT FROM %s")
            args.append(chapter_id)
        where = " WHERE " + " AND ".join(conditions)
        with self.repository.transaction() as connection:
            connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
            total = connection.execute(
                "SELECT count(*) FROM learning_records r" + where, args
            ).fetchone()["count"]
            items = connection.execute(
                _PUBLIC_RECORD + where + " ORDER BY r.created_at DESC,r.id DESC LIMIT %s OFFSET %s",
                [*args, limit, offset],
            ).fetchall()
        return {"items": items, "total": total}

    def current(self, scope):
        with self.repository.transaction() as connection:
            identity = self._resolve_scope(connection, self._scope_identity(scope))
            return connection.execute(
                _PUBLIC_RECORD
                + """ WHERE r.status='active' AND r.document_id=%s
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
                """SELECT status,document_id,chapter_id,parse_version FROM learning_records
                    WHERE id=%s FOR UPDATE""",
                [record_id],
            ).fetchone()
            if existing:
                if existing["status"] == "deleted":
                    raise _missing()
                if any(existing[key] != value for key, value in identity.items()):
                    raise _conflict()
                return self._public_record(connection, record_id)

            source = self._resolve_scope(connection, identity)
            active = connection.execute(
                """SELECT id,parse_version FROM learning_records WHERE status='active'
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

    def operation_applied(self, record_id, operation_id):
        with self.repository.transaction() as connection:
            applied = connection.execute(
                "SELECT 1 FROM learning_operations WHERE record_id=%s AND operation_id=%s",
                [record_id, operation_id],
            ).fetchone()
            return self._public_record(connection, record_id) if applied else None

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
            if connection.execute(
                "SELECT 1 FROM learning_operations WHERE record_id=%s AND operation_id=%s",
                [record_id, operation_id],
            ).fetchone():
                return self._public_record(connection, record_id)

            if row["revision"] != expected_revision or (
                row["status"] != "active" and not (allow_finished and row["status"] == "finished")
            ):
                raise _conflict()
            if validate_source and (
                document["deleted_at"] is not None
                or document["status"] != "ready"
                or document["active_parse_version"] != row["parse_version"]
            ):
                raise KnowledgeError("SCOPE_INVALID", "所选资料已失效，请重新选择", 409)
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
                "INSERT INTO learning_operations (record_id,operation_id) VALUES (%s,%s)",
                [record_id, operation_id],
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
                connection.execute(
                    "DELETE FROM learning_operations WHERE record_id=%s", [record_id]
                )
