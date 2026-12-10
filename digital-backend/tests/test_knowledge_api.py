from dataclasses import replace
from io import BytesIO
from uuid import UUID, uuid4

import numpy as np
from fastapi.testclient import TestClient
from test_knowledge_repository import repository as repository

from app.knowledge import api
from app.knowledge.api import KnowledgeService
from app.knowledge.embedding import DIMENSIONS, make_chunks
from app.knowledge.files import KnowledgeFiles
from app.knowledge.parsing import parse_document
from app.knowledge.worker import DocumentWorker
from app.main import create_app


def test_document_search_and_study_filter_apply_before_pagination(repository, tmp_path):
    first = repository.import_document(uuid4(), "Lesson_100%.md", "markdown", 10, "a" * 64)
    second = repository.import_document(uuid4(), "lesson-notes.md", "markdown", 10, "b" * 64)
    repository.import_document(uuid4(), "lesson-other.md", "markdown", 10, "c" * 64)
    for row in (first, second):
        repository.update_metadata(row["id"], {"learning_status": "in_progress", "course": "基础"})
    app = create_app()
    app.state.knowledge_service = KnowledgeService(repository, KnowledgeFiles(tmp_path))
    client = TestClient(app)
    endpoint = "/api/v1/knowledge/documents"
    query = {"q": " LESSON ", "learning_status": "in_progress", "course": "基础", "limit": 1}
    page_one = client.get(endpoint, params=query).json()
    page_two = client.get(endpoint, params={**query, "offset": 1}).json()
    assert page_one["total"] == page_two["total"] == 2
    assert {page_one["items"][0]["id"], page_two["items"][0]["id"]} == {
        str(first["id"]), str(second["id"]),
    }
    literal = client.get(endpoint, params={"q": "_100%"}).json()
    assert literal["total"] == 1
    assert literal["items"][0]["id"] == str(first["id"])
    assert client.get(endpoint, params={"q": "' OR TRUE--"}).json()["total"] == 0
    assert client.get(endpoint, params={"q": "  "}).json()["total"] == 3
    assert client.get(endpoint, params={"q": "x" * 256}).status_code == 422
    assert client.get(endpoint, params={"learning_status": "invalid"}).status_code == 422


def test_upload_query_preview_metadata_and_confirmed_deletion(repository, tmp_path):
    application = create_app()
    files = KnowledgeFiles(tmp_path)
    application.state.knowledge_service = KnowledgeService(repository, files)
    client = TestClient(application)
    base = "/api/v1/knowledge"
    capability = client.get(base + "/capabilities")
    assert capability.status_code == 200
    assert capability.headers["cache-control"] == "no-store"
    assert capability.json()["limits"]["file_bytes"] == 5 * 1024 * 1024
    key = str(uuid4())
    payload = "# 生物\n\n细胞膜控制物质进出细胞。".encode()
    response = client.post(
        base + "/documents",
        data={
            "requestId": key,
            "tags": '[" 复习 ", "复习", "细胞"]',
            "learning_status": "in_progress",
        },
        files={"file": ("生物.md", BytesIO(payload), "text/markdown")},
    )
    assert response.status_code == 201, response.text
    document = response.json()
    assert document["status"] == "queued"
    assert document["file_size"] == len(payload)
    assert document["tags"] == ["复习", "细胞"]
    assert document["learning_status"] == "in_progress"
    assert client.get(base + "/imports/" + key).json()["id"] == document["id"]
    again = client.post(
        base + "/documents",
        data={"requestId": key},
        files={"file": ("生物.md", payload, "text/markdown")},
    )
    assert again.json()["id"] == document["id"]
    assert again.json()["tags"] == document["tags"]
    queued = client.get(base + "/documents").json()["items"][0]
    assert queued["chunk_count"] == 0
    assert queued["original_name"] == "生物.md"
    assert DocumentWorker(repository, files).run_once()
    detail = client.get(base + "/documents/" + document["id"]).json()
    assert detail["status"] == "ready"
    assert detail["stage"] == "ready"
    assert detail["job_id"] == document["job_id"]
    assert detail["active_parse_version"]
    assert detail["chunk_count"] > 0
    assert (
        client.patch(
            base + "/documents/" + document["id"],
            json={
                "display_name": "细胞结构",
                "subject": "生物",
                "tags": [],
                "learning_status": "completed",
            },
        ).status_code
        == 200
    )
    listing = client.get(base + "/documents", params={"subject": "生物"}).json()
    assert listing["total"] == 1
    material = listing["items"][0]
    assert material["display_name"] == "细胞结构"
    assert material["original_name"] == "生物.md"
    assert material["learning_status"] == "completed"
    assert material["tags"] == []
    assert material["updated_at"] > detail["updated_at"]
    assert material["chunk_count"] == detail["chunk_count"]
    content = client.get(base + "/documents/" + document["id"] + "/content").json()
    assert content["items"][1]["locator"]["heading_path"] == ["生物"]
    assert "text" not in listing["items"][0]
    assert "sha256" not in listing["items"][0]
    missing = str(uuid4())
    status = client.post(
        base + "/sources/status", json={"document_ids": [document["id"], missing]}
    ).json()["items"]
    assert status == [
        {
            "document_id": document["id"],
            "status": "available",
            "display_name": "细胞结构",
            "name_collision": False,
        },
        {
            "document_id": missing,
            "status": "missing",
            "display_name": None,
            "name_collision": False,
        },
    ]
    assert client.delete(base + "/documents/" + document["id"]).status_code == 200
    status = client.post(base + "/sources/status", json={"document_ids": [document["id"]]}).json()[
        "items"
    ]
    assert status[0]["status"] == "deleted"
    assert client.get(base + "/documents/" + document["id"] + "/content").status_code == 404
    assert (
        client.get(base + "/documents/" + document["id"] + "/deletion").json()["cleanup_pending"]
        is False
    )


def test_original_search_returns_only_versioned_matches(repository, tmp_path, monkeypatch):
    app = create_app()
    app.state.knowledge_service = KnowledgeService(repository, KnowledgeFiles(tmp_path / "files"))
    client = TestClient(app)
    base = "/api/v1/knowledge"
    payload = "# 条件\n\nBUDGET42 可计算期初余额。".encode()
    created = client.post(
        base + "/documents",
        data={"requestId": str(uuid4())},
        files={"file": ("预算.md", payload, "text/markdown")},
    ).json()
    source = tmp_path / "budget.md"
    source.write_bytes(payload)
    owner = uuid4()
    job = repository.claim(owner)
    parsed = parse_document(source, "markdown", UUID(created["id"]), uuid4())
    chunks = make_chunks(parsed.blocks)
    vectors = np.zeros((len(chunks), DIMENSIONS), dtype=np.float32)
    vectors[:, 0] = 1
    repository.publish(job["id"], owner, parsed, chunks, vectors)
    version = client.get(base + "/documents/" + created["id"]).json()["active_parse_version"]
    scope = {"documents": [{"document_id": created["id"], "parse_version": version}]}
    search_vector = np.zeros(DIMENSIONS, dtype=np.float32)
    search_vector[1] = 1
    calls = []

    def vectorize(query):
        calls.append(query)
        return search_vector

    monkeypatch.setattr(api, "_vectorize", vectorize)
    response = client.post(base + "/search", json={"query": " BUDGET42 ", "scope": scope})
    assert response.status_code == 200, response.text
    assert response.headers["cache-control"] == "no-store"
    assert calls == ["BUDGET42"]
    hits = response.json()["items"]
    assert hits and "BUDGET42" in hits[0]["quote"]
    for hit in hits:
        assert hit["document_id"] == created["id"]
        assert hit["parse_version"] == version
        response = client.get(
            f"{base}/documents/{created['id']}/content",
            params={"blockId": hit["block_id"], "parseVersion": version},
        )
        item = response.json()["items"][0]
        assert item["text"][hit["start_offset"] : hit["end_offset"]] == hit["quote"]
        assert item["locator"]["block"] == hit["locator"]["block"]
    anchors = [{key: value for key, value in hit.items() if key != "display_name"} for hit in hits]
    statuses = client.post(base + "/sources/status", json={"sources": anchors}).json()["items"]
    assert [row["status"] for row in statuses] == ["available"] * len(hits)
    assert client.post(
        base + "/search", json={"query": "exampleNotFound", "scope": scope}
    ).json() == {"items": []}
    debug = client.post(base + "/search/debug", json={"query": "BUDGET42"})
    assert debug.status_code == 200, debug.text
    [hit] = debug.json()["items"]
    expected = next(chunk for chunk in chunks if "BUDGET42" in chunk.text)
    assert hit["chunk_id"] == str(expected.id)
    assert hit["text"] == expected.text
    assert hit["score"] > 0
    assert hit["display_name"] == hit["original_name"] == "预算.md"
    assert hit["chapter_path"] == ["条件"]
    assert client.delete(base + "/documents/" + created["id"]).status_code == 200
    stale = client.post(base + "/search", json={"query": "BUDGET42", "scope": scope})
    assert stale.status_code == 404
    assert client.post(
        base + "/search/debug", json={"query": "BUDGET42"}
    ).json() == {"items": []}
    assert calls == ["BUDGET42", "exampleNotFound", "BUDGET42"]


def test_source_name_collision_reflects_rename_outside_requested_batch(repository, tmp_path):
    application = create_app()
    application.state.knowledge_service = KnowledgeService(repository, KnowledgeFiles(tmp_path))
    client = TestClient(application)
    first = repository.import_document(uuid4(), "first.md", "markdown", 1, "a" * 64)["id"]
    second = repository.import_document(uuid4(), "second.md", "markdown", 1, "b" * 64)["id"]
    endpoint = "/api/v1/knowledge/sources/status"

    def status(identity):
        response = client.post(endpoint, json={"document_ids": [str(identity)]})
        assert response.status_code == 200
        return response.json()["items"][0]

    assert status(first)["name_collision"] is False
    repository.update_metadata(second, {"display_name": "first.md"})
    assert status(first)["name_collision"] is True
    assert status(second)["name_collision"] is True
    repository.update_metadata(first, {"display_name": "renamed.md"})
    assert status(first)["display_name"] == "renamed.md"
    assert status(second)["name_collision"] is False
    repository.update_metadata(first, {"display_name": "first.md"})
    repository.delete(first)
    assert status(second)["name_collision"] is False
    assert status(first)["status"] == "deleted"


def test_exact_source_status_checks_each_original_position_and_guards_preview(repository, tmp_path):
    application = create_app()
    application.state.knowledge_service = KnowledgeService(repository, KnowledgeFiles(tmp_path))
    client = TestClient(application)
    base = "/api/v1/knowledge"
    first = repository.import_document(uuid4(), "讲义.md", "markdown", 10, "a" * 64)["id"]
    path = tmp_path / "讲义.md"
    path.write_text("# 范围\n\n保留正文。", encoding="utf-8")
    owner, version = uuid4(), uuid4()
    job = repository.claim(owner)
    result = parse_document(path, "markdown", first, version)
    chunks = make_chunks(result.blocks)
    vectors = np.zeros((len(chunks), DIMENSIONS), dtype=np.float32)
    vectors[:, 0] = 1
    repository.publish(job["id"], owner, result, chunks, vectors)
    block = result.blocks[-1]
    repository.update_metadata(first, {"display_name": "改名讲义"})
    second = repository.import_document(uuid4(), "讲义.md", "markdown", 10, "b" * 64)["id"]
    repository.update_metadata(second, {"display_name": "改名讲义"})
    deleted = repository.import_document(uuid4(), "删.md", "markdown", 10, "c" * 64)["id"]
    repository.delete(deleted)
    source = {
        "document_id": str(first),
        "parse_version": str(version),
        "block_id": str(block.id),
        "locator": block.locator.model_dump(mode="json", exclude_none=True),
        "start_offset": 0,
        "end_offset": 2,
        "quote": "保留",
    }
    payload = [
        source,
        {**source, "quote": "正文"},
        {**source, "locator": {"block": 3}},
        {**source, "parse_version": str(uuid4())},
        {**source, "block_id": str(uuid4())},
        {**source, "document_id": str(second)},
        {**source, "document_id": str(deleted)},
        {**source, "document_id": str(uuid4())},
    ]
    response = client.post(base + "/sources/status", json={"sources": payload})
    assert response.status_code == 200, response.text
    items = response.json()["items"]
    assert [item["status"] for item in items] == [
        "available",
        "invalid_location",
        "invalid_location",
        "version_changed",
        "invalid_location",
        "not_ready",
        "deleted",
        "missing",
    ]
    assert items[0]["display_name"] == "改名讲义"
    assert items[0]["name_collision"] is True
    for item, expected in zip(items, payload, strict=True):
        fields = ("document_id", "parse_version", "block_id")
        assert [item[key] for key in fields] == [expected[key] for key in fields]
        assert "text" not in item and "quote" not in item

    preview = base + f"/documents/{first}/content"
    params = {"blockId": str(block.id), "parseVersion": str(version)}
    assert client.get(preview, params=params).json()["items"][0]["text"] == "保留正文。"
    assert client.get(preview, params={**params, "parseVersion": str(uuid4())}).status_code == 409
    repository.delete(first)
    assert client.get(preview, params=params).status_code == 404


def test_invalid_file_and_body_budget_are_rejected_with_safe_errors(repository, tmp_path):
    application = create_app()
    application.state.knowledge_service = KnowledgeService(repository, KnowledgeFiles(tmp_path))
    client = TestClient(application)
    base = "/api/v1/knowledge"
    response = client.post(
        base + "/documents",
        data={"requestId": str(uuid4())},
        files={"file": ("fake.pdf", b"not a pdf", "application/pdf")},
    )
    assert response.status_code == 400
    assert "error" in response.json()
    assert response.headers["cache-control"] == "no-store"
    assert client.get(base + "/documents").json()["total"] == 0
    response = client.post(
        base + "/documents",
        content=b"x",
        headers={"content-length": "999999999", "content-type": "application/octet-stream"},
    )
    assert response.status_code == 413
    response = client.post(
        base + "/documents",
        data={"requestId": str(uuid4())},
        files={"file": ("oversized.md", b"x" * (5 * 1024 * 1024 + 1), "text/markdown")},
    )
    assert response.status_code == 413
    assert response.json()["error"]["code"] == "FILE_TOO_LARGE"
    assert client.get(base + "/documents").json()["total"] == 0


def test_chunked_upload_limit_uses_same_error_contract_without_accepting_file(
    repository, tmp_path, monkeypatch
):
    monkeypatch.setattr(api, "LIMITS", replace(api.LIMITS, file_bytes=64))
    application = create_app()
    application.state.knowledge_service = KnowledgeService(repository, KnowledgeFiles(tmp_path))
    client = TestClient(application)
    boundary = "testboundary"

    def chunks():
        yield (
            f'--{boundary}\r\nContent-Disposition: form-data; name="file"; '
            'filename="sample.md"\r\n\r\n'
        ).encode()
        yield b"a" * 70000
        yield f"\r\n--{boundary}--\r\n".encode()

    response = client.post(
        "/api/v1/knowledge/documents",
        content=chunks(),
        headers={"content-type": f"multipart/form-data; boundary={boundary}"},
    )
    assert response.status_code == 413
    assert response.json()["error"]["code"] == "FILE_TOO_LARGE"
    assert repository.list_documents()["total"] == 0


def test_knowledge_unavailable_does_not_block_chat_or_websocket(monkeypatch):
    import httpx2 as httpx
    from test_demo import client_with, question
    from test_realtime import command

    from app.knowledge.repository import KnowledgeError

    def unavailable():
        raise KnowledgeError("KNOWLEDGE_STORAGE", "本机资料数据库暂不可用", 503)

    monkeypatch.setattr(api, "project_connection", unavailable)
    with client_with(
        lambda request: httpx.Response(
            200, json={"choices": [{"message": {"content": "普通聊天正常"}}]}
        )
    ) as client:
        assert not client.get("/api/v1/knowledge/capabilities").json()["status"]["database"]
        assert client.post("/api/v1/chat/respond", json=question()).status_code == 200
        with client.websocket_connect("/api/v1/realtime") as socket:
            socket.send_json(command("session.init", str(uuid4())))
            assert socket.receive_json()["event"] == "session.ready"
