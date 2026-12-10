import json
import sqlite3
from datetime import UTC, datetime
from types import SimpleNamespace
from uuid import uuid4

from fastapi.testclient import TestClient
from psycopg import sql
from psycopg.types.json import Jsonb
from test_knowledge_repository import repository as repository_fixture
from test_learning_catalog import document, save_round, topic
from test_organization_store import _claim, _document, _item

from app.admin import resources
from app.agent_harness import diagnostics
from app.companion_mood import LOCAL_USER, Mood
from app.core.config import Settings
from app.knowledge.api import KnowledgeService
from app.knowledge.files import KnowledgeFiles
from app.knowledge.organization_store import OrganizationStore
from app.knowledge.repository import KnowledgeError
from app.knowledge.user_memory import memory_schema
from app.main import create_app
from app.personality import PersonalityStore

repository = repository_fixture

ORIGIN = "http://127.0.0.1:8000"
ADMIN_HEADERS = {"Origin": ORIGIN, "X-Admin-Request": "1"}
ADMIN = "/api/v1/admin"
KNOWLEDGE = "/api/v1/knowledge"
LEARNING = "/api/v1/learning"
PERSONALITY = "/api/v1/personality"


def _client(repository, tmp_path, **settings):
    app = create_app(Settings(_env_file=None, **settings))
    app.state.knowledge_service = KnowledgeService(repository, KnowledgeFiles(tmp_path))
    app.state.personality_store = PersonalityStore(tmp_path / "personality.sqlite3")
    return TestClient(app, base_url=ORIGIN, headers=ADMIN_HEADERS)


def _upload(client, name):
    response = client.post(
        f"{KNOWLEDGE}/documents",
        data={"requestId": str(uuid4())},
        files={"file": (name, b"# Lesson\n\nThis is a test.", "text/markdown")},
    )
    assert response.status_code == 201, response.text
    return response.json()["id"]


def test_document_page_and_batch_reads_share_identity_and_filters(repository, tmp_path):
    with _client(repository, tmp_path) as client:
        first = _upload(client, "a.md")
        second = _upload(client, "b.md")
        assert client.patch(f"{ADMIN}/documents/{first}", json={"subject": "数学"}).is_success
        assert client.patch(f"{ADMIN}/documents/{second}", json={"subject": "数学"}).is_success

        page = client.get(
            f"{ADMIN}/documents",
            params={"page": 2, "per_page": 1, "sort": "display_name", "order": "ASC"},
        )
        assert page.status_code == 200, page.text
        assert page.json()["total"] == 2
        assert [row["id"] for row in page.json()["items"]] == [second]
        detail = client.get(f"{ADMIN}/documents/{first}").json()
        batch = client.get(f"{ADMIN}/documents", params={"subject": "数学", "ids": first}).json()
        assert batch["total"] == 1
        assert batch["items"][0]["id"] == detail["id"] == first
        assert batch["items"][0]["subject"] == detail["subject"] == "数学"

        deleted = client.delete(f"{ADMIN}/documents/{first}")
        assert deleted.status_code == 200, deleted.text
        assert client.get(f"{ADMIN}/documents/{first}").status_code == 404
        cleanup = client.get(f"{ADMIN}/deletion-cleanups/{first}").json()
        assert cleanup["id"] == first
        assert not cleanup["cleanup_pending"]


def test_document_name_search_combines_filters_and_pagination(repository, tmp_path):
    with _client(repository, tmp_path) as client:
        first = _upload(client, "Lesson_100%.md")
        second = _upload(client, "lesson-notes.md")
        third = _upload(client, "lesson-other.md")
        for identity in (first, second):
            assert client.patch(
                f"{ADMIN}/documents/{identity}", json={"subject": "数学"}
            ).is_success

        page = client.get(f"{ADMIN}/documents", params={
            "q": "  LESSON  ", "subject": "数学", "page": 2, "per_page": 1,
            "sort": "display_name", "order": "ASC",
        })
        assert page.status_code == 200, page.text
        assert page.json()["total"] == 2
        assert len(page.json()["items"]) == 1
        assert page.json()["items"][0]["id"] in (first, second)
        assert page.json()["items"][0]["id"] != third

        literal = client.get(f"{ADMIN}/documents", params={"q": "_100%"}).json()
        assert literal["total"] == 1
        assert literal["items"][0]["id"] == first
        assert client.get(f"{ADMIN}/documents", params={"q": "' OR TRUE--"}).json() == {
            "items": [], "total": 0,
        }
        assert client.get(f"{ADMIN}/documents", params={"q": "   "}).json()["total"] == 3
        assert client.get(f"{ADMIN}/documents", params={"q": "x" * 256}).status_code == 422


def test_document_metadata_reports_field_errors_from_the_shared_validation(repository, tmp_path):
    with _client(repository, tmp_path) as client:
        identity = _upload(client, "lesson.md")
        payload = {"subject": "长" * 101}
        admin = client.patch(f"{ADMIN}/documents/{identity}", json=payload)
        legacy = client.patch(f"{KNOWLEDGE}/documents/{identity}", json=payload)
        assert admin.status_code == legacy.status_code == 422
        legacy_error = legacy.json()["error"]
        assert admin.json()["error"] == {
            **legacy_error,
            "field_errors": {"subject": legacy_error["message"]},
        }
        assert client.get(f"{ADMIN}/documents/{identity}").json()["subject"] == ""


def test_suggestion_review_returns_the_committed_result_without_a_second_read(
    repository, tmp_path, monkeypatch
):
    store = OrganizationStore(repository)
    identity, (heading, block) = _document(
        repository, ("heading", "主题"), ("paragraph", "有原文依据。")
    )
    job, owner = _claim(store, identity)
    store.publish(job, owner, [_item("point", "point", "已核对建议", block, chapter=heading)])
    suggestion = store.detail(identity)["suggestions"][0]["id"]
    endpoint = f"{ADMIN}/organization-suggestions/{suggestion}"
    original_review = OrganizationStore.review

    def unavailable():
        raise KnowledgeError("KNOWLEDGE_STORAGE", "数据库暂时不可读", 503, True)

    with _client(repository, tmp_path) as client:
        with monkeypatch.context() as patch:
            def disconnect_after_commit(store, *args, **kwargs):
                result = original_review(store, *args, **kwargs)
                patch.setattr(repository, "transaction", unavailable)
                return result

            patch.setattr(OrganizationStore, "review", disconnect_after_commit)
            reviewed = client.patch(endpoint, json={"action": "accept"})
        assert reviewed.status_code == 200, reviewed.text
        assert reviewed.json()["status"] == "accepted"
        assert reviewed.json() == client.get(endpoint).json()
        assert reviewed.json() == client.patch(endpoint, json={"action": "accept"}).json()
        audit = client.get(f"{ADMIN}/audit-events", params={"object_id": suggestion}).json()
        assert [event["status"] for event in audit["items"]] == ["succeeded"]


def test_topic_create_replays_receipt_after_rename_and_accepts_a_new_duplicate_key(
    repository, tmp_path
):
    with _client(repository, tmp_path) as client:
        document = _upload(client, "lesson.md")
        headers = {"Idempotency-Key": str(uuid4())}
        target = f"{ADMIN}/learning-topics"
        response = client.post(
            target, json={"document_id": document, "name": " 公式 "}, headers=headers
        )
        assert response.status_code == 201, response.text
        created = response.json()
        assert created["name"] == "公式"
        assert client.patch(
            f"{target}/{created['id']}", json={"name": "函数", "enabled": False}
        ).is_success

        replay = client.post(
            target, json={"document_id": document, "name": "公式"}, headers=headers
        )
        assert replay.status_code == 201
        assert replay.json() == created
        current = client.get(f"{target}/{created['id']}").json()
        assert current["name"] == "函数"
        assert current["enabled"] is False
        conflict = client.post(
            target, json={"document_id": document, "name": "函数"}, headers=headers
        )
        assert conflict.status_code == 409

        duplicate = client.post(
            target,
            json={"document_id": document, "name": "函数"},
            headers={"Idempotency-Key": str(uuid4())},
        )
        assert duplicate.status_code == 201
        assert duplicate.json()["id"] != created["id"]
        assert client.get(target, params={"document_id": document}).json()["total"] == 2
        audit = client.get(
            f"{ADMIN}/audit-events",
            params={"request_id": headers["Idempotency-Key"], "status": "accepted"},
        ).json()["items"]
        assert [event["object_id"] for event in audit] == [created["id"]]


def test_delete_audit_and_document_status_commit_together(repository, tmp_path, monkeypatch):
    with _client(repository, tmp_path) as client:
        document = _upload(client, "lesson.md")
        original_audit = resources.record_audit

        def fail_delete_audit(connection, **event):
            if event["action"] == "document.delete" and event["status"] == "succeeded":
                raise KnowledgeError("KNOWLEDGE_STORAGE", "审计记录未提交", 503, True)
            return original_audit(connection, **event)

        monkeypatch.setattr(resources, "record_audit", fail_delete_audit)
        failed = client.delete(f"{ADMIN}/documents/{document}")
        assert failed.status_code == 503, failed.text
        assert client.get(f"{KNOWLEDGE}/documents/{document}").is_success
        assert client.get(f"{ADMIN}/deletion-cleanups/{document}").status_code == 409

        monkeypatch.setattr(resources, "record_audit", original_audit)
        assert client.delete(f"{ADMIN}/documents/{document}").is_success
        audit = client.get(f"{ADMIN}/audit-events", params={"object_id": document}).json()["items"]
        assert {event["status"] for event in audit if event["action"] == "document.delete"} == {
            "failed",
            "succeeded",
        }
        assert client.get(f"{KNOWLEDGE}/documents/{document}").status_code == 404


def test_cleanup_error_does_not_report_an_already_committed_deletion_as_failed(
    repository, tmp_path, monkeypatch
):
    with _client(repository, tmp_path) as client:
        document = _upload(client, "lesson.md")

        def fail_cleanup(self, identity):
            assert str(identity) == document
            raise KnowledgeError("KNOWLEDGE_STORAGE", "暂时无法更新清理状态", 503, True)

        monkeypatch.setattr(KnowledgeService, "cleanup", fail_cleanup)
        deleted = client.delete(f"{ADMIN}/documents/{document}")
        assert deleted.status_code == 200, deleted.text
        assert deleted.json()["status"] == "pending"
        assert client.get(f"{KNOWLEDGE}/documents/{document}").status_code == 404
        audit = client.get(f"{ADMIN}/audit-events", params={"object_id": document}).json()["items"]
        assert [event["status"] for event in audit if event["action"] == "document.delete"] == [
            "succeeded"
        ]


def test_cleanup_views_agree_on_existing_waiting_and_failed_records(repository, tmp_path):
    with _client(repository, tmp_path) as client:
        waiting = _upload(client, "waiting.md")
        failed = _upload(client, "failed.md")
        for identity, message in (
            (waiting, "已移出资料库，等待旧处理任务停止后清理文件"),
            (failed, "已移出资料库，文件清理待重试；请关闭占用该文件的程序"),
        ):
            assert client.delete(f"{ADMIN}/documents/{identity}").is_success
            with repository.transaction() as connection:
                connection.execute(
                    "UPDATE documents SET cleanup_pending=TRUE,cleanup_error=%s WHERE id=%s",
                    [message, identity],
                )

        for status, identity in (("pending", waiting), ("failed", failed)):
            record = client.get(f"{ADMIN}/deletion-cleanups/{identity}").json()
            group = client.get(f"{ADMIN}/deletion-cleanups", params={"status": status}).json()
            assert record["status"] == status
            assert group == {"items": [record], "total": 1}

        dashboard = client.get(f"{ADMIN}/dashboard/current").json()
        failures = next(
            row for row in dashboard["sections"] if row["resource"] == "deletion-cleanups"
        )
        assert failures["filter"] == {"status": "failed"}
        assert failures["count"] == 1
        assert client.get(f"{KNOWLEDGE}/documents/{waiting}/deletion").json() == {
            key: value
            for key, value in client.get(f"{ADMIN}/deletion-cleanups/{waiting}").json().items()
            if key not in {"document_id", "status"}
        }


def test_companion_assets_support_read_only_reference_queries():
    app = create_app(Settings(_env_file=None))
    with TestClient(app, base_url=ORIGIN, headers=ADMIN_HEADERS) as client:
        target = f"{ADMIN}/companion-assets"
        items = client.get(target, params={"kind": "daily_material"}).json()["items"]
        assert items
        item = items[0]
        assert client.get(f"{target}/{item['id']}").json() == item
        assert client.get(target, params={"ids": item["id"]}).json() == {
            "items": [item], "total": 1
        }
        assert client.patch(f"{target}/{item['id']}", json={"name": "修改"}).status_code == 405
        assert client.get(f"{target}/{item['id']}").json() == item


def test_learning_history_projects_only_graded_questions_across_saved_rules(repository, tmp_path):
    source = document(repository)
    document_id = source["document_id"]
    with _client(repository, tmp_path) as client:
        subject = topic(client, document_id, "材料检查")
        completed = save_round(
            repository, source, [(subject, "答对", hour) for hour in range(1, 6)]
        )
        current = save_round(
            repository, source, [(subject, "答对", 1), (subject, None, 2)], status="active"
        )
        with repository.transaction() as connection:
            saved = connection.execute(
                "SELECT state FROM learning_records WHERE id=%s", [current]
            ).fetchone()["state"]
            assessment = saved["assessment"]
            graded, pending = assessment["questions"]
            hidden = ("PENDING_QUESTION", "PENDING_REFERENCE", "SKIPPED_QUESTION")
            pending.update(text=hidden[0], criterion=hidden[1])
            assessment["questions"].append({"id": "skipped", "text": hidden[2], "type": "概念"})
            assessment["results"]["skipped"] = {"rating": "未作答"}
            connection.execute(
                "UPDATE learning_records SET state=%s WHERE id=%s", [Jsonb(saved), current]
            )
            legacy = str(uuid4())
            anchor = {
                **assessment["results"][graded["id"]]["sources"][0],
                "display_name": "讲义.md",
            }
            legacy_stage = {
                "id": "stage-1",
                "title": "资料核对",
                "assessment": {
                    "questions": [
                        {"id": "old-1", "text": "需要先确认什么？", "criterion": "校验完整度"},
                        {"id": "old-2", "text": hidden[0], "criterion": hidden[1]},
                    ],
                    "results": {
                        "old-1": {
                            "answer": "完整度",
                            "rating": "答对",
                            "feedback": "正确",
                            "source": anchor,
                        },
                    },
                },
            }
            connection.execute(
                """INSERT INTO learning_records
                   (id,document_id,parse_version,document_name,status,state,workflow,rules_version)
                   VALUES (%s,%s,%s,'讲义.md','finished',%s,'guided','1')""",
                [legacy, document_id, source["parse_version"], Jsonb({"stages": [legacy_stage]})],
            )

        history = f"{ADMIN}/learning-records"
        batch = client.get(
            history, params={"ids": f"{legacy},{current}", "document_id": document_id}
        )
        assert batch.is_success, batch.text
        assert {(row["id"], row["rules_version"]) for row in batch.json()["items"]} == {
            (legacy, "1"),
            (current, "2.8"),
        }
        new = client.get(f"{history}/{current}")
        old = client.get(f"{history}/{legacy}")
        assert new.is_success and old.is_success, (new.text, old.text)
        assert all(
            marker not in response.text for marker in hidden for response in (batch, new, old)
        )
        result = new.json()["state"]["assessment"]
        assert result["graded_count"] == 1
        assert [question["id"] for question in result["questions"]] == [graded["id"]]
        feedback = result["results"][graded["id"]]
        assert feedback["answer"] == "请客户补全"
        assert feedback["reason"] == "涵盖处理动作"
        assert feedback["sources"][0]["available"] is True
        old_result = old.json()["state"]["stages"][0]["assessment"]["results"]["old-1"]
        assert old_result["feedback"] == "正确" and old_result["reference_answer"] == "校验完整度"
        assert old_result["source"]["available"] is True

        progress = f"{ADMIN}/learning-progress/{document_id}"
        resumed = client.post(
            f"{LEARNING}/whole-documents",
            json={"scope": {"documents": [source]}, "rules_version": "2.8"},
        )
        assert resumed.is_success, resumed.text
        assert resumed.json()["record"]["id"] == current
        marked = client.patch(
            f"{LEARNING}/progress/{document_id}/mastery",
            json={"mark": "部分掌握", "record_id": completed},
        )
        assert marked.is_success, marked.text
        public_progress = client.get(progress).json()
        assert public_progress["id"] == document_id and public_progress["record_id"] == current
        assert public_progress["graded_count"] == 1 and public_progress["mark"] == "部分掌握"
        assert client.delete(f"{history}/{legacy}").status_code == 405
        assert client.delete(f"{LEARNING}/records/{legacy}").status_code == 204
        assert client.get(f"{history}/{legacy}").status_code == 404
        assert client.get(progress).json() == public_progress

        assert client.delete(f"{ADMIN}/documents/{document_id}").is_success
        retained = client.get(f"{history}/{current}").json()
        assert retained["source_available"] is False
        source = retained["state"]["assessment"]["results"][graded["id"]]["sources"][0]
        assert source["status"] == "deleted" and source["available"] is False


def test_personality_reconciles_shared_versions_and_audits_confirmed_outcomes(repository, tmp_path):
    with _client(repository, tmp_path) as client:
        current = f"{ADMIN}/personality/current"
        first = client.get(current).json()
        first.pop("id")
        assert client.get(PERSONALITY).json() == first
        payload = {"version": first["version"], "category": "speech", "body": "用户页已保存。"}
        user_saved = client.put(PERSONALITY, json=payload)
        assert user_saved.is_success, user_saved.text

        draft = {**payload, "body": "后台等待确认的输入。"}
        conflict = client.put(current, json=draft)
        assert conflict.status_code == 409
        assert conflict.json()["error"]["code"] == "PERSONALITY_CONFLICT"
        reloaded = client.get(current).json()
        assert reloaded == {"id": "current", **user_saved.json()}
        saved = client.put(current, json={**draft, "version": reloaded["version"]})
        assert saved.is_success, saved.text
        assert saved.json() == {"id": "current", **client.get(PERSONALITY).json()}
        assert any(entry["body"] == draft["body"] for entry in saved.json()["entries"])

        response = client.get(f"{ADMIN}/audit-events", params={"action": "personality.update"})
        events = {}
        for event in response.json()["items"]:
            events.setdefault(event["request_id"], set()).add(event["status"])
            assert event["object_id"] == "current"
        assert {frozenset(outcomes) for outcomes in events.values()} == {
            frozenset({"unknown", "failed"}),
            frozenset({"unknown", "succeeded"}),
        }
        assert len(events) == 2
        assert draft["body"] not in response.text and payload["body"] not in response.text


def test_personality_keeps_an_unconfirmed_outcome_after_storage_error(
    repository, tmp_path, monkeypatch
):
    original_save = PersonalityStore.save

    def lose_confirmation(self, change):
        original_save(self, change)
        raise sqlite3.OperationalError("save acknowledgement lost")

    with _client(repository, tmp_path) as client:
        current = f"{ADMIN}/personality/current"
        snapshot = client.get(current).json()
        monkeypatch.setattr(PersonalityStore, "save", lose_confirmation)
        response = client.put(
            current,
            json={"version": snapshot["version"], "category": "speech", "body": "保存已提交。"},
        )
        assert response.status_code == 503
        assert client.get(current).json()["version"] == snapshot["version"] + 1
        audit = client.get(f"{ADMIN}/audit-events", params={"action": "personality.update"}).json()
        assert [event["status"] for event in audit["items"]] == ["unknown"]


def test_memory_provenance_and_extraction_attempts_remain_readable_after_source_deletion(
    repository, tmp_path
):
    source = document(repository)
    record_id = save_round(repository, source, [])
    memory_id = str(uuid4())
    schema = sql.Identifier(memory_schema(repository))
    with repository.transaction() as connection:
        connection.execute(
            sql.SQL("""INSERT INTO {}.memory_items
                  (id,user_id,record_id,source_id,kind,body,summarized,scope,preference_key,
                   fingerprint,search_terms,recorded_at,anchor_at)
                VALUES (%s,%s,%s,'study-turn','quote','我习惯先画图',FALSE,'learning','',
                        'fixture-item',''::tsvector,clock_timestamp(),clock_timestamp())""").format(
                schema
            ),
            [memory_id, LOCAL_USER, record_id],
        )
        connection.execute(
            sql.SQL("""INSERT INTO {}.memory_deliveries (user_id,delivery_id,memory_id,delivered_at)
                VALUES (%s,'recalled-turn',%s,clock_timestamp())""").format(schema),
            [LOCAL_USER, memory_id],
        )
        connection.execute(
            sql.SQL("""INSERT INTO {}.memory_jobs
                  (user_id,record_id,completed_at,status,attempts,ready_at)
                VALUES (%s,%s,clock_timestamp(),'failed',2,clock_timestamp())""").format(schema),
            [LOCAL_USER, record_id],
        )

    with _client(repository, tmp_path) as client:
        item = f"{ADMIN}/memories/{memory_id}"
        jobs = f"{ADMIN}/memory-jobs"
        job = f"{jobs}/{record_id}"
        memory = client.get(item).json()
        assert memory["id"] == memory_id
        assert memory["record_id"] == record_id and memory["document_id"] == source["document_id"]
        assert memory["source_available"] is True and memory["source_id"] == "study-turn"
        assert [entry["id"] for entry in memory["deliveries"]] == ["recalled-turn"]
        extraction = client.get(jobs, params={"record_id": record_id, "status": "failed"}).json()
        attempt = extraction["items"][0]
        assert extraction["total"] == 1 and attempt == client.get(job).json()
        assert attempt["attempts"] == 2 and attempt["source_available"] is True
        assert client.delete(item).status_code == 405
        assert client.patch(job, json={"status": "queued"}).status_code == 405
        assert client.delete(f"{LEARNING}/records/{record_id}").status_code == 204
        assert client.get(item).json()["source_available"] is False
        assert client.get(job).json()["source_available"] is False


def test_mood_projects_the_same_current_state_and_disables_cache():
    async def current():
        return Mood(-2, 7)

    app = create_app(Settings(_env_file=None))
    app.state.companion_turns.current = current
    app.state.companion_turns.store = None
    with TestClient(app, base_url=ORIGIN, headers=ADMIN_HEADERS) as client:
        target = f"{ADMIN}/mood/current"
        response = client.get(target)
        mood = {"comfort": -0.2, "energy": 0.7}
        assert response.headers["cache-control"] == "no-store"
        assert response.json() == {"id": "current", **mood, "events": []}
        assert client.get("/api/v1/companion/mood").json() == mood
        assert client.patch(target, json={"comfort": 1}).status_code == 405


def test_personality_preview_tracks_saved_entry_and_confirmed_reset(repository, tmp_path):
    with _client(repository, tmp_path) as client:
        path = f"{ADMIN}/personality/current"
        old = client.get(path).json()
        entry = next(entry for entry in old["entries"] if entry["category"] == "speech")
        marker = "先提示一个可核对的简单例子。"
        updated = client.put(path, json={
            "id": entry["id"], "body": marker, "version": old["version"],
            "category": "speech", "enabled": True,
        })
        assert updated.status_code == 200
        preview = client.get(f"{ADMIN}/personality-preview/current").json()
        assert marker in preview["chat"] and marker in preview["teaching"]
        assert preview["version"] == updated.json()["version"]
        assert client.post(path + "/reset", json={"version": preview["version"]}).status_code == 422
        assert client.post(path + "/reset", json={"confirmed": True,
                           "version": old["version"]}).status_code == 409
        reset = client.post(
            path + "/reset", json={"confirmed": True, "version": preview["version"]}
        )
        assert reset.status_code == 200
        assert marker not in client.get(f"{ADMIN}/personality-preview/current").json()["chat"]
        audit = client.get(f"{ADMIN}/audit-events", params={"action": "personality.reset"}).json()
        assert {event["status"] for event in audit["items"]} == {"failed", "unknown", "succeeded"}


def test_memory_reset_is_confirmed_audited_and_idempotent(repository, tmp_path):
    identity = uuid4()
    schema = sql.Identifier(memory_schema(repository))
    with repository.transaction() as connection:
        connection.execute(sql.SQL("""INSERT INTO {}.memory_items
            (id,user_id,record_id,source_id,kind,body,summarized,scope,preference_key,
            fingerprint,search_terms,recorded_at,anchor_at)
            VALUES (%s,%s,%s,'source','quote','先画图',FALSE,'','',
            'reset-fixture',''::tsvector,clock_timestamp(),clock_timestamp())""").format(schema),
            [identity, LOCAL_USER, uuid4()])
    with _client(repository, tmp_path) as client:
        target = f"{ADMIN}/memories/reset"
        headers = {"Idempotency-Key": str(uuid4())}
        assert client.post(target, json={}, headers=headers).status_code == 422
        first = client.post(target, json={"confirmed": True}, headers=headers)
        assert first.json()["removed"] == 1
        assert client.post(target, json={"confirmed": True}, headers=headers).json() == first.json()
        assert client.get(f"{ADMIN}/memories/{identity}").status_code == 404
        audit = client.get(f"{ADMIN}/audit-events", params={"action": "memory.reset"}).json()
        assert audit["total"] == 1 and audit["items"][0]["status"] == "succeeded"


def test_health_distinguishes_configuration_worker_and_observed_failure(
    repository, tmp_path, monkeypatch
):
    with _client(repository, tmp_path, deepseek_api_key="fake-test-model-key") as client:
        health = f"{ADMIN}/runtime-health/current"
        turns = f"{ADMIN}/runtime-turns"
        first = client.get(health).json()
        services = {service["id"]: service["status"] for service in first["services"]}
        assert (
            services["api"]
            == services["knowledge_database"]
            == services["model_configuration"]
            == "ok"
        )
        assert services["worker"] == "warning"
        assert first["latest_call"] is None
        assert client.get(turns).json() == {"items": [], "total": 0}

        worker_id = uuid4()
        repository.worker_heartbeat(worker_id)
        turn_id = uuid4()
        step = diagnostics.step("model", 0.1, "provider_unavailable")
        diagnostics._insert(
            repository,
            SimpleNamespace(turn_id=turn_id, learning_id=None, conversation_id=None),
            datetime.now(UTC),
            "provider_unavailable",
            0.12,
            [step],
        )
        response = client.get(health)
        report = response.json()
        services = {service["id"]: service["status"] for service in report["services"]}
        assert services["worker"] == services["model_configuration"] == "ok"
        assert report["latest_call"]["status"] == "provider_unavailable"
        assert report["latest_call"]["turn_id"] == str(turn_id)
        assert "fake-test-model-key" not in response.text
        observed = client.get(turns, params={"outcome": "failed", "ids": str(turn_id)}).json()
        assert observed["total"] == 1 and observed["items"][0]["id"] == str(turn_id)
        detail = client.get(f"{turns}/{turn_id}").json()
        assert detail["outcome"] == "failed" and detail["steps"] == [step]
        assert client.get(f"{turns}/{uuid4()}").status_code == 404

        def database_unavailable(_request):
            raise KnowledgeError("KNOWLEDGE_STORAGE", "test-storage-secret", 503)

        monkeypatch.setattr(resources.legacy_health, "_repository", database_unavailable)
        degraded = client.get(health)
        assert degraded.is_success and "test-storage-secret" not in degraded.text
        report = degraded.json()
        services = {service["id"]: service["status"] for service in report["services"]}
        assert services["api"] == "ok"
        assert services["knowledge_database"] == services["worker"] == "unavailable"
        assert report["latest_call"] is None
        assert client.get(turns).status_code == 503


def test_backup_manifest_reports_file_and_schema_coverage(tmp_path, monkeypatch):
    monkeypatch.setattr(resources, "_BACKUPS", tmp_path)
    target = f"{ADMIN}/backups"
    with TestClient(create_app(Settings(_env_file=None)), base_url=ORIGIN) as client:
        assert client.get(target).json() == {"items": [], "total": 0}
        for name, schemas in (
            ("current", ["knowledge", "user_memory", "companion_state"]),
            ("older", None),
        ):
            folder = tmp_path / name
            folder.mkdir()
            manifest = {
                "version": 1,
                "schema": "knowledge",
                "created_at": "2026-11-25T00:00:00+00:00",
                "files": {
                    "database.dump": "example-hash",
                    "originals/sample/source.md": "example-hash",
                },
            }
            if schemas:
                manifest["schemas"] = schemas
            (folder / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            backup = client.get(f"{target}/{name}").json()
            assert backup["id"] == name and backup["created_at"] == manifest["created_at"]
            assert backup["coverage"] == {
                "database": True,
                "originals": 1,
                "memory": bool(schemas),
                "mood": bool(schemas),
                "conversations": False,
                "personality": False,
            }
        batch = client.get(target, params={"ids": "older"}).json()
        assert batch["total"] == 1 and batch["items"][0]["id"] == "older"
        (tmp_path / "current" / "manifest.json").write_text("invalid-json", encoding="utf-8")
        unavailable = client.get(target)
        assert unavailable.status_code == 503
        assert unavailable.json()["error"]["code"] == "BACKUPS_UNAVAILABLE"
