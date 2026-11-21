"""Two-phase real service restart probe; only creates/deletes its own fixture IDs."""

import json
import sys
import time
from pathlib import Path
from uuid import UUID, uuid4

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "digital-backend"))
from app.knowledge.files import KnowledgeFiles
from app.knowledge.repository import KnowledgeRepository, project_connection

EVIDENCE = ROOT / ".cache/knowledge/service-restart.json"


def snapshot(repository, ids):
    with repository.transaction() as connection:
        return connection.execute(
            """SELECT id,parse_version,embedding::text FROM document_chunks
            WHERE document_id=ANY(%s) ORDER BY id""",
            [[UUID(value) for value in ids]],
        ).fetchall()


def main():
    repo, files = KnowledgeRepository(project_connection()), KnowledgeFiles()
    if sys.argv[1] == "prepare":
        saved = json.loads((ROOT / ".cache/knowledge/browser-library.json").read_text())
        ids = [row["id"] for row in saved["records"]]
        evidence = {
            "ready_ids": ids,
            "vectors_before": snapshot(repo, ids),
            "fixtures": [],
        }
        for name in ["interrupted", "queued", "cleanup"]:
            path = files.upload_path()
            path.write_text("# 重启演练\n\n细胞膜控制物质进出细胞。", encoding="utf-8")
            row = repo.import_document(
                uuid4(),
                name + ".md",
                "markdown",
                path.stat().st_size,
                "f" * 64,
                commit_file=lambda identity, path=path: files.commit(path, identity, "markdown"),
            )
            evidence["fixtures"].append({"kind": name, "id": row["id"]})
            if name == "interrupted":
                job = repo.claim(uuid4(), lease_seconds=1)
                assert job["document_id"] == row["id"]
            if name == "cleanup":
                repo.delete(row["id"])

                def occupied():
                    raise PermissionError("fault injection")

                assert repo.cleanup(row["id"], occupied)["cleanup_pending"]
        EVIDENCE.write_text(
            json.dumps(evidence, default=str, indent=2), encoding="utf-8"
        )
        print(
            "Prepared ready, queued, expired-running and cleanup-pending restart fixtures."
        )
        return
    evidence = json.loads(EVIDENCE.read_text(encoding="utf-8"))
    actual = json.loads(json.dumps(snapshot(repo, evidence["ready_ids"]), default=str))
    assert actual == evidence["vectors_before"], "Ready vectors regenerated or changed"
    deadline = time.monotonic() + 60
    fixtures = {r["kind"]: UUID(r["id"]) for r in evidence["fixtures"]}
    while repo.get_document(fixtures["queued"])["status"] != "ready":
        assert time.monotonic() < deadline
        time.sleep(0.25)
    assert repo.get_document(fixtures["interrupted"])["status"] == "failed"
    assert not repo.get_deletion(fixtures["cleanup"])["cleanup_pending"]
    for identity in fixtures.values():
        repo.delete(identity)
        repo.cleanup(identity, lambda identity=identity: files.remove_document(identity))
    evidence["verified"] = {
        "ready_vectors_identical": True,
        "queued_resumed": True,
        "expired_running_failed_without_retry": True,
        "pending_cleanup_resumed": True,
    }
    # Keep IDs and comparison result, not full vectors, in the final evidence.
    evidence["ready_vector_count"] = len(evidence.pop("vectors_before"))
    EVIDENCE.write_text(json.dumps(evidence, indent=2), encoding="utf-8")
    print(json.dumps(evidence["verified"]))


if __name__ == "__main__":
    main()
