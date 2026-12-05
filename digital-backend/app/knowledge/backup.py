"""Consistent project-only backups; restoration always creates a fresh database."""

import argparse
import hashlib
import json
import os
import shutil
import subprocess
from datetime import UTC, datetime
from pathlib import Path
from uuid import uuid4

import psycopg
from psycopg import sql

from app.knowledge.files import KnowledgeFiles
from app.knowledge.repository import PROJECT_ROOT, KnowledgeRepository, project_connection
from app.knowledge.user_memory import memory_schema

BIN = PROJECT_ROOT / ".tools/knowledge-postgres/Library/bin"


def command(tool, connection, *args):
    env = {**os.environ, "PGPASSWORD": connection["password"]}
    env["PATH"] = str(BIN) + os.pathsep + env["PATH"]
    result = subprocess.run(
        [
            str(BIN / (tool + ".exe")),
            "-h",
            connection["host"],
            "-p",
            str(connection["port"]),
            "-U",
            connection["user"],
            "-d",
            connection["dbname"],
            *map(str, args),
        ],
        env=env,
        capture_output=True,
        timeout=120,
        check=False,
    )
    if result.returncode:
        raise RuntimeError(f"{tool} failed; source data remains unchanged")


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def backup(repository, files, destination):
    destination = destination.resolve()
    if not destination.is_relative_to(PROJECT_ROOT / ".data/backups"):
        raise ValueError("Backups must stay under project .data/backups")
    destination.mkdir(parents=True, exist_ok=False)
    with repository.transaction() as connection:
        connection.execute(
            "SELECT pg_advisory_xact_lock(hashtextextended(%s,0))",
            [repository.schema + ":files"],
        )
        # All writes, original moves and deletes wait while pg_dump and copy agree.
        connection.execute("""LOCK TABLE documents,ingestion_jobs,import_requests,
            document_blocks,document_chunks,knowledge_schema,worker_runs IN SHARE MODE""")
        companion_schemas = [
            memory_schema(repository),
            "companion_state" + repository.schema.removeprefix("knowledge"),
        ]
        schemas = [repository.schema]
        for name in companion_schemas:
            if connection.execute("SELECT to_regnamespace(%s) AS name", [name]).fetchone()["name"]:
                schemas.append(name)
        command(
            "pg_dump",
            repository.connection,
            "--format=custom",
            *("--schema=" + name for name in schemas),
            "--file=" + str(destination / "database.dump"),
        )
        shutil.copytree(files.path("originals"), destination / "originals")
        manifest = {
            "version": 1,
            "schema": repository.schema,
            "schemas": schemas,
            "created_at": datetime.now(UTC).isoformat(),
            "files": {
                str(path.relative_to(destination).as_posix()): digest(path)
                for path in destination.rglob("*")
                if path.is_file()
            },
        }
        (destination / "manifest.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")
    return destination


def restore(source, base_connection):
    source = source.resolve()
    if not source.is_relative_to(PROJECT_ROOT / ".data/backups"):
        raise ValueError("Restore source must be a project backup")
    manifest = json.loads((source / "manifest.json").read_text(encoding="utf-8"))
    if manifest["version"] != 1:
        raise ValueError("Unsupported backup version")
    for name, expected in manifest["files"].items():
        path = (source / name).resolve()
        if not path.is_relative_to(source) or digest(path) != expected:
            raise ValueError("Backup checksum mismatch")
    database = "learning_companion_restore_" + uuid4().hex
    admin = {**base_connection, "dbname": "postgres"}
    with psycopg.connect(**admin, autocommit=True) as connection:
        connection.execute(sql.SQL("CREATE DATABASE {}").format(sql.Identifier(database)))
    restored = {**base_connection, "dbname": database}
    with psycopg.connect(**restored) as connection:
        connection.execute("CREATE EXTENSION vector")
    command("pg_restore", restored, "--exit-on-error", "--no-owner", source / "database.dump")
    files_root = PROJECT_ROOT / ".data/restores" / database
    files_root.mkdir(parents=True, exist_ok=False)
    shutil.copytree(source / "originals", files_root / "originals")
    KnowledgeRepository(restored, schema=manifest["schema"]).migrate()
    (files_root / "connection.json").write_text(json.dumps(restored), encoding="utf-8")
    return restored, files_root, manifest["schema"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["backup", "restore"])
    parser.add_argument("--source", type=Path)
    args = parser.parse_args()
    connection = project_connection()
    if args.action == "backup":
        destination = PROJECT_ROOT / ".data/backups" / datetime.now().strftime("%Y%m%d-%H%M%S")
        print(backup(KnowledgeRepository(connection), KnowledgeFiles(), destination))
    else:
        if not args.source:
            parser.error("restore requires --source")
        restored, root, _ = restore(args.source, connection)
        print("Restored to fresh database:", restored["dbname"])
        print("Files and private connection configuration:", root)
        print("Active database and originals were not replaced.")


if __name__ == "__main__":
    main()
