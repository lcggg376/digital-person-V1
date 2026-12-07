from dataclasses import replace
from uuid import uuid4

import pytest
from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from app.admin.common import admin_repository
from app.core.config import Settings
from app.knowledge import api as knowledge_api
from app.main import create_app

SITE = "http://127.0.0.1:3000"


@pytest.fixture
def release(tmp_path):
    learning = tmp_path / "learning"
    admin = tmp_path / "admin"
    for directory in (learning, admin):
        directory.mkdir()
    (learning / "index.html").write_text("学习端", encoding="utf-8")
    (learning / "sqlite3.wasm").write_bytes(b"\x00asm")
    (learning / "drift_worker.js").write_text("self.onmessage = null;", encoding="utf-8")
    (admin / "index.html").write_text("管理端", encoding="utf-8")
    (admin / "assets").mkdir()
    (admin / "assets" / "app.js").write_text("export {};", encoding="utf-8")
    settings = Settings(
        _env_file=None,
        release_origin=SITE,
        learning_build=learning,
        admin_build=admin,
        cors_origins=[],
    )
    return TestClient(create_app(settings), base_url=SITE, client=("127.0.0.1", 41234))


def test_release_distinguishes_navigation_static_files_and_api(release):
    assert release.get("/").text == "学习端"
    assert release.get("/admin/jobs/temporary-id/show").text == "管理端"
    assert release.get("/admin/assets/app.js").text == "export {};"
    for path in ("/admin/assets/absent.js", "/missing.wasm", "/admin/absent.dart.js"):
        response = release.get(path)
        assert response.status_code == 404
        assert response.headers["content-type"].startswith("application/json")
    missing_api = release.get("/api/v1/admin/missing")
    assert missing_api.status_code == 404
    assert missing_api.json()["error"]["code"] == "NOT_FOUND"
    wasm = release.get("/sqlite3.wasm")
    assert wasm.headers["content-type"] == "application/wasm"
    assert wasm.headers["cross-origin-opener-policy"] == "same-origin"
    assert wasm.headers["cross-origin-embedder-policy"] == "credentialless"
    assert release.get("/drift_worker.js").status_code == 200


@pytest.mark.parametrize(
    "headers",
    [
        {"origin": "http://127.0.0.1:3001"},
        {"origin": "https://127.0.0.1:3000"},
        {"origin": "http://localhost:3000"},
        {"origin": "null"},
        {"sec-fetch-site": "same-origin"},
    ],
)
def test_untrusted_browser_source_is_rejected_before_existing_route(release, headers):
    rejected = release.put("/api/v1/personality", json={}, headers=headers)
    assert rejected.status_code == 403
    assert rejected.json()["error"]["code"] == "ORIGIN_FORBIDDEN"
    allowed = release.put("/api/v1/personality", json={}, headers={"origin": SITE})
    assert allowed.status_code == 422


def test_release_checks_host_and_limits_old_command_line_exception(release):
    assert release.get("/admin/", headers={"host": "example.invalid:3000"}).status_code == 403
    assert release.put("/api/v1/personality", json={}).status_code == 422
    no_origin = release.post("/api/v1/admin/jobs/evaluation", json={})
    assert no_origin.status_code == 403
    assert no_origin.json()["error"]["code"] == "ORIGIN_FORBIDDEN"


def test_release_intent_matches_native_and_browser_origin_policy(release, monkeypatch):
    monkeypatch.setattr("app.intent_routing.resolve_candidates", lambda *args: [])
    path = "/api/v1/chat/intent"
    body = {"user_text": "查一下任务状态"}
    native = release.post(path, json=body)
    browser = release.post(path, json=body, headers={"origin": SITE})
    assert native.status_code == browser.status_code == 200
    assert native.json() == browser.json()
    assert native.json()["entity"]["href"] == "/admin/jobs"
    rejected = release.post(path, json=body, headers={"origin": "http://localhost:3001"})
    assert rejected.status_code == 403


def _start_realtime_session(release, site, *, origin=None):
    with release.websocket_connect(
        f"{site.replace('http', 'ws', 1)}/api/v1/realtime", headers={"origin": origin or site}
    ) as socket:
        socket.send_json(
            {
                "version": 1,
                "event": "session.init",
                "conversation_id": str(uuid4()),
                "seq": 1,
                "command_id": str(uuid4()),
                "payload": {},
            }
        )
        assert socket.receive_json()["event"] == "session.ready"


def test_release_accepts_existing_realtime_protocol_from_the_same_origin(release):
    _start_realtime_session(release, SITE)


def test_release_accepts_browser_origin_with_default_port_omitted():
    site = "http://127.0.0.1"
    app = create_app(Settings(_env_file=None, release_origin=f"{site}:80"))
    with TestClient(app, base_url=site, client=("127.0.0.1", 41234)) as client:
        _start_realtime_session(client, site)
        with pytest.raises(WebSocketDisconnect) as rejected:
            _start_realtime_session(client, site, origin=f"{site}:81")
        assert rejected.value.code == 1008


def test_admin_validation_preserves_personality_and_nested_suggestion_fields(release):
    release.app.dependency_overrides[admin_repository] = lambda: object()
    personality = release.put(
        "/api/v1/admin/personality/current",
        headers={"origin": SITE, "X-Admin-Request": "1"},
        json={"version": 1, "category": "speech", "body": "例" * 1201},
    )
    assert personality.status_code == 422
    assert personality.json()["error"]["field_errors"] == {"body": "最多填写 1200 个字符"}
    suggestion = release.patch(
        f"/api/v1/admin/organization-suggestions/{uuid4()}",
        headers={"origin": SITE, "X-Admin-Request": "1"},
        json={
            "action": "edit",
            "relation": {"type": "related", "from": "invalid", "to": str(uuid4())},
        },
    )
    assert suggestion.status_code == 422
    assert suggestion.json()["error"]["field_errors"] == {
        "relation.from": "请检查该字段的格式或长度",
    }


def test_chunked_admin_upload_is_rejected_at_the_same_limit(release, monkeypatch):
    monkeypatch.setattr(knowledge_api, "LIMITS", replace(knowledge_api.LIMITS, file_bytes=64))

    def chunks():
        yield (
            b'--boundary\r\nContent-Disposition: form-data; name="file"; '
            b'filename="demo.md"\r\n\r\n'
        )
        yield b"a" * 70_000
        yield b"\r\n--boundary--\r\n"

    response = release.post(
        "/api/v1/admin/jobs/ingestion",
        content=chunks(),
        headers={
            "content-type": "multipart/form-data; boundary=boundary",
            "idempotency-key": str(uuid4()),
            "origin": SITE,
            "X-Admin-Request": "1",
        },
    )
    assert response.status_code == 413
    assert response.json()["error"]["code"] == "FILE_TOO_LARGE"


def test_admin_http_surface_only_exposes_the_reviewed_write_actions(release):
    prefix = "/api/v1/admin/"
    routes = release.get("/openapi.json").json()["paths"]
    admin = {path.removeprefix(prefix): methods for path, methods in routes.items()
             if path.startswith(prefix)}
    resources = {path.split("/", 1)[0] for path, methods in admin.items() if "get" in methods}
    assert resources == {
        "dashboard", "jobs", "documents", "learning-topics", "organization-jobs",
        "organization-suggestions", "deletion-cleanups", "learning-progress", "learning-records",
        "personality", "companion-assets", "memories", "memory-jobs", "mood", "runtime-health",
        "runtime-turns", "audit-events", "evaluation-reports", "backups", "monitoring",
        "personality-preview", "questions", "learning-plans",
    }
    writes = {(verb, path) for path, methods in admin.items() for verb in methods
              if verb in {"post", "put", "patch", "delete"}}
    assert writes == {
        ("post", "jobs/ingestion"), ("post", "jobs/{job_id}/retry"), ("post", "jobs/rebuild"),
        ("post", "jobs/evaluation"), ("patch", "documents/{identity}"),
        ("delete", "documents/{identity}"), ("post", "deletion-cleanups/{identity}/retry"),
        ("post", "learning-topics"), ("patch", "learning-topics/{identity}"),
        ("post", "organization-jobs"), ("post", "organization-jobs/{identity}/stop"),
        ("patch", "organization-suggestions/{identity}"), ("put", "personality/current"),
        ("post", "personality/current/reset"), ("post", "memories/reset"),
        ("post", "monitoring/health/probe"), ("post", "search/debug"),
        ("post", "jobs/{job_id}/retry-memory"),
        ("post", "learning-plans/{identity}/draft"), ("put", "learning-plans/{identity}"),
    }
    for path in ("conversations/example", "learning-records/example", "mood/current"):
        response = release.delete(prefix + path, headers={"origin": SITE, "X-Admin-Request": "1"})
        assert response.status_code in {404, 405}


def test_admin_mutation_needs_request_header_even_from_same_origin(release):
    reply = release.post(
        "/api/v1/admin/memories/reset", json={"confirmed": True}, headers={"Origin": SITE}
    )
    assert reply.status_code == 403
    assert reply.json()["error"]["code"] == "ADMIN_REQUEST_REQUIRED"
