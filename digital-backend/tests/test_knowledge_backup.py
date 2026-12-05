from datetime import UTC, datetime
from uuid import uuid4

import psycopg
from psycopg import sql
from test_knowledge_repository import repository as repository

from app.knowledge.backup import backup, restore
from app.knowledge.files import KnowledgeFiles
from app.knowledge.repository import PROJECT_ROOT, KnowledgeRepository
from app.knowledge.user_memory import memory_schema


def test_backup_restore_uses_fresh_database_and_preserves_originals(repository, tmp_path):
    files = KnowledgeFiles(tmp_path)
    upload = files.upload_path()
    upload.write_text("# Backup sample", encoding="utf-8")
    doc = repository.import_document(
        uuid4(),
        "backup.md",
        "markdown",
        15,
        "d" * 64,
        commit_file=lambda identity: files.commit(upload, identity, "markdown"),
    )
    enabled_at = datetime(2026, 12, 4, tzinfo=UTC)
    activation_table = sql.Identifier(memory_schema(repository), "memory_activation")
    with repository.transaction() as connection:
        connection.execute(
            sql.SQL("UPDATE {} SET enabled_at=%s").format(activation_table), [enabled_at]
        )
    target = PROJECT_ROOT / ".data/backups" / ("test-" + uuid4().hex)
    backup(repository, files, target)
    restored, root, schema = restore(target, repository.connection)
    try:
        new_repository = KnowledgeRepository(restored, schema=schema)
        assert new_repository.get_document(doc["id"])["display_name"] == "backup.md"
        assert KnowledgeFiles(root).original(doc["id"], "markdown").read_text() == "# Backup sample"
        assert repository.get_document(doc["id"])["status"] == "queued"
        with new_repository.transaction() as connection:
            assert (
                connection.execute(
                    sql.SQL("SELECT enabled_at FROM {}").format(activation_table)
                ).fetchone()["enabled_at"]
                == enabled_at
            )
    finally:
        assert restored["dbname"].startswith("learning_companion_restore_")
        with psycopg.connect(**{**restored, "dbname": "postgres"}, autocommit=True) as connection:
            connection.execute(
                sql.SQL("DROP DATABASE {}").format(sql.Identifier(restored["dbname"]))
            )
