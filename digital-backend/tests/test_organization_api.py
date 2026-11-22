import asyncio
from uuid import uuid4

import numpy as np
from fastapi.testclient import TestClient
from test_knowledge_repository import repository as repository

from app.demo import DemoError
from app.knowledge import organization_worker
from app.knowledge.api import KnowledgeService
from app.knowledge.embedding import make_chunks
from app.knowledge.files import KnowledgeFiles
from app.knowledge.organization_store import OrganizationStore
from app.knowledge.organization_worker import OrganizationWorker
from app.knowledge.parsing import parse_document
from app.main import create_app

BASE = "/api/v1/knowledge"


def test_organization_generation_review_retry_and_deleted_source(repository, tmp_path, monkeypatch):
    files = KnowledgeFiles(tmp_path / "files")
    app = create_app()
    app.state.knowledge_service = KnowledgeService(repository, files)
    client = TestClient(app)
    path = tmp_path / "复习讲义.md"
    path.write_text(
        "# 一元方程\n\n移项后合并同类项。\n\n# 概率\n\n概率位于零与一之间。",
        encoding="utf-8",
    )
    document = repository.import_document(
        uuid4(), path.name, "markdown", path.stat().st_size, "a" * 64
    )
    identity = document["id"]
    owner = uuid4()
    ingestion = repository.claim(owner)
    result = parse_document(path, "markdown", identity, uuid4())
    chunks = make_chunks(result.blocks)
    vectors = np.zeros((len(chunks), 512), dtype=np.float32)
    vectors[:, 0] = 1
    repository.publish(ingestion["id"], owner, result, chunks, vectors)

    organize = f"{BASE}/organization/{identity}"
    overview = client.get(organize)
    assert overview.status_code == 200, overview.text
    assert overview.json()["jobs"] == []
    first_chapter = overview.json()["chapters"][0]["id"]
    selection = {"request_id": str(uuid4()), "chapter_id": first_chapter}
    response = client.post(f"{organize}/jobs", json=selection)
    assert response.status_code == 202, response.text
    assert client.post(f"{organize}/jobs", json=selection).json()["id"] == response.json()["id"]
    job_url = f"{organize}/jobs/{response.json()['id']}"
    assert client.get(job_url).json()["status"] == "queued"
    assert (
        client.get(f"{BASE}/organization/{uuid4()}/jobs/{response.json()['id']}").status_code == 404
    )

    async def generate(_mimo, data, *, before_call):
        await before_call()
        assert str(data["chapter_id"]) == first_chapter
        selected = " ".join(block["text"] for block in data["blocks"])
        assert "移项后合并" in selected
        assert "概率" not in selected
        source = next(item for item in data["blocks"] if "移项后合并" in item["text"])
        return [
            {
                "key": "equation",
                "kind": "point",
                "title": "解一元方程",
                "body": "移项后合并同类项。",
                "chapter_id": first_chapter,
                "sources": [{"block_id": str(source["id"]), "locator": source["locator"]}],
            }
        ]

    monkeypatch.setattr(organization_worker, "generate", generate)
    worker = OrganizationWorker(OrganizationStore(repository), app.state.mimo)
    assert asyncio.run(worker.run_once())
    assert client.get(job_url).json()["status"] == "succeeded"
    overview = client.get(organize).json()
    assert overview["jobs"][0]["status"] == "succeeded"
    assert len(overview["suggestions"]) == 1
    point = overview["suggestions"][0]
    assert point["chapter_id"] == first_chapter
    source = point["sources"][0]
    assert source["available"]
    original = client.get(
        f"{BASE}/documents/{identity}/content", params={"blockId": source["block_id"]}
    ).json()["items"][0]
    assert original["text"] == "移项后合并同类项。"
    reviewed = client.patch(
        f"{organize}/suggestions/{point['id']}",
        json={
            "action": "edit",
            "body": "完成移项之后合并同类项。",
            "personal_note": "用一道题检验。",
            "evidence_ids": [source["block_id"]],
        },
    )
    assert reviewed.status_code == 200, reviewed.text
    point = client.get(organize).json()["suggestions"][0]
    assert point["status"] == "accepted"
    assert point["sources"][0]["supports_content"]
    assert point["personal_note"] == "用一道题检验。"

    async def fail(_mimo, _data, *, before_call):
        await before_call()
        raise DemoError("UPSTREAM_ERROR", "MiMo 请求失败", retryable=True)

    monkeypatch.setattr(organization_worker, "generate", fail)
    response = client.post(f"{organize}/jobs", json={**selection, "request_id": str(uuid4())})
    assert response.status_code == 202, response.text
    assert asyncio.run(worker.run_once())
    assert client.get(organize).json()["suggestions"] == [point]
    assert any(job["status"] == "failed" for job in client.get(organize).json()["jobs"])

    assert client.delete(f"{BASE}/documents/{identity}").status_code == 200
    assert client.get(f"{BASE}/documents/{identity}/content").status_code == 404
    assert client.get(f"{BASE}/organization").json()["items"][0]["deleted"]
    retained = client.get(organize).json()["suggestions"][0]
    assert retained["body"] == point["body"]
    assert retained["personal_note"] == point["personal_note"]
    assert not retained["sources"][0]["available"]
    assert not retained["sources"][0]["supports_content"]
