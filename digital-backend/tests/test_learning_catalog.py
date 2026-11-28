from datetime import UTC, datetime
from uuid import uuid4

from fastapi.testclient import TestClient
from psycopg.types.json import Jsonb
from test_whole_document_learning import _app, _document
from test_whole_document_learning import repository as repository

from app.demo import DemoError
from app.learning.deepseek import DeepSeekGrader

BASE = "/api/v1/learning"


def topic(client, document, name):
    response = client.post(f"{BASE}/topics", json={"document_id": document, "name": name})
    assert response.status_code == 201, response.text
    return response.json()


def document(repository):
    return _document(repository, [(None, "若订单资料不完整，先请客户补全。")])["documents"][0]


def test_topics_keep_identity_and_unavailable_documents_leave_recommendation(repository):
    first, second = document(repository), document(repository)
    with TestClient(_app(repository)) as client:
        first_topic = topic(client, first["document_id"], "材料核对")
        second_topic = topic(client, second["document_id"], "材料核对")
        assert first_topic["id"] != second_topic["id"]
        listing = client.get(f"{BASE}/topics", params={"document_id": first["document_id"]})
        assert listing.json()["items"] == [first_topic]
        updated = client.patch(
            f"{BASE}/topics/{first_topic['id']}", json={"name": "资料检查", "enabled": False}
        )
        assert updated.status_code == 200
        assert updated.json() == {**first_topic, "name": "资料检查", "enabled": False}
        assert (
            client.get(f"{BASE}/recommendation").json()["suggestion"]["topic_id"]
            == second_topic["id"]
        )
        repository.delete(second["document_id"])
        assert client.get(f"{BASE}/recommendation").json()["suggestion"] is None


def save_round(
    repository, source, topics_and_ratings, *, status="finished", version="2.8", quote="资料不完整"
):
    questions, results = [], {}
    with repository.transaction() as connection:
        block = connection.execute(
            "SELECT id,text,locator FROM document_blocks WHERE document_id=%s",
            [source["document_id"]],
        ).fetchone()
        start = block["text"].index("资料不完整")
        anchor = {
            **source,
            "block_id": str(block["id"]),
            "locator": block["locator"],
            "start_offset": start,
            "end_offset": start + len("资料不完整"),
        }
        for item_topic, rating, hour in topics_and_ratings:
            identity = str(uuid4())
            questions.append(
                {
                    "id": identity,
                    "topic_id": item_topic["id"],
                    "topic": item_topic["name"],
                    "type": "概念",
                    "number": len(questions) + 1,
                    "type_order": len(questions) + 1,
                    "text": "怎么补齐资料？",
                    "sources": [{**anchor, "quote": quote}],
                }
            )
            if rating is not None:
                results[identity] = {
                    "question_id": identity,
                    "topic_id": item_topic["id"],
                    "rating": rating,
                    "graded_at": datetime(2026, 11, 25, hour, tzinfo=UTC).isoformat(),
                    "answer": "请客户补全",
                    "reason": "涵盖处理动作",
                    "reference_answer": "请客户补齐资料",
                    "sources": [anchor],
                }
        record = connection.execute(
            """INSERT INTO learning_records(
              id,document_id,parse_version,document_name,status,state,workflow,rules_version
            ) VALUES (%s,%s,%s,'讲义.md',%s,%s,'whole_document',%s) RETURNING id""",
            [
                uuid4(),
                source["document_id"],
                source["parse_version"],
                status,
                Jsonb(
                    {
                        "phase": "results" if status == "finished" else "types",
                        "assessment": {"questions": questions, "results": results},
                    }
                    if questions
                    else {"phase": "summary"}
                ),
                version,
            ],
        ).fetchone()
    return str(record["id"])


def test_review_uses_latest_valid_attempt_and_preserves_active_round(repository, monkeypatch):
    source = document(repository)
    calls = []

    async def advice(self, instructions, payload, *, max_tokens):
        calls.append(payload)
        if len(calls) == 1:
            raise DemoError("UPSTREAM_TIMEOUT", "复习请求超时", 504, True)
        return {"advice": "先看资料检查步骤，再练习解释何时需要客户补齐材料。"}

    monkeypatch.setattr(DeepSeekGrader, "request_json", advice)
    with TestClient(_app(repository)) as client:
        first = topic(client, source["document_id"], "资料核对")
        second = topic(client, source["document_id"], "客户沟通")
        save_round(repository, source, [(first, "答对", 0)], quote="原文没有这句话")
        save_round(repository, source, [(first, "答错", 1), (second, "部分答对", 2)])
        active = save_round(
            repository, source, [(second, "答对", 3), (first, None, 4)], status="active"
        )
        saved = client.get(f"{BASE}/recommendation").json()["suggestion"]
        assert saved["topic_id"] == first["id"]
        assert saved["speech_text"].startswith("今天建议先复习『资料核对』。")
        replacement = client.get(f"{BASE}/recommendation", params={"topic_id": second["id"]})
        assert replacement.json()["suggestion"]["reason"] == "lowest"
        confirmed = client.post(
            f"{BASE}/recommendation/confirm", json={"topic_id": first["id"], "mode": "review"}
        )
        assert confirmed.status_code == 200, confirmed.text
        review = confirmed.json()["review"]
        assert review["resume_record_id"] == active
        assert review["feedback"][0]["rating"] == "答错"
        assert review["feedback"][0]["sources"][0]["available"] is True
        assert "quote" not in review["feedback"][0]["sources"][0]
        assert review["feedback"][1]["sources"][0]["available"] is False
        assert "quote" not in review["feedback"][1]["sources"][0]
        assert review["advice"] is None and review["advice_error"] == "复习请求超时"
        retry = client.post(
            f"{BASE}/recommendation/confirm", json={"topic_id": first["id"], "mode": "review"}
        ).json()["review"]
        assert retry["advice"].startswith("先看资料检查步骤")
        assert retry["advice_error"] is None
        assert retry["resume_record_id"] == active and retry["feedback"] == review["feedback"]
        assert calls[0] == {
            "topic": "资料核对",
            "feedback": [
                {
                    "rating": "答错",
                    "question": "怎么补齐资料？",
                    "reference_answer": "请客户补齐资料",
                    "evidence": ["资料不完整"],
                },
                {"rating": "答对"},
            ],
        }
        client.patch(f"{BASE}/topics/{first['id']}", json={"enabled": False})
        assert (
            client.post(
                f"{BASE}/recommendation/confirm", json={"topic_id": first["id"], "mode": "review"}
            ).status_code
            == 409
        )
        assert client.get(f"{BASE}/recommendation").json()["suggestion"]["topic_id"] == second["id"]
        assert client.delete(f"{BASE}/records/{active}").status_code == 204
        # Removal of the newer correct rating restores the earlier weak result.
        assert client.get(f"{BASE}/recommendation").json()["suggestion"]["reason"] == "weak"


def test_mastery_is_per_document_and_progress_ignores_prototype_rounds(repository):
    source = document(repository)
    doc = source["document_id"]
    with TestClient(_app(repository)) as client:
        key = topic(client, doc, "客户沟通")

        def get_progress():
            return client.get(f"{BASE}/progress", params={"document_id": doc}).json()["items"][0]

        save_round(repository, source, [(key, "答错", 11)], version="1")
        assert get_progress()["phase"] == "not_started"
        assert client.get(f"{BASE}/recommendation").json()["suggestion"]["reason"] == "start"
        assert (
            client.patch(f"{BASE}/progress/{doc}/mastery", json={"mark": "已掌握"}).status_code
            == 409
        )
        completed = save_round(
            repository,
            source,
            [
                (key, "答对", 1),
                (key, "答对", 2),
                (key, "答错", 3),
                (key, "部分答对", 4),
                (key, "答对", 5),
            ],
        )
        with repository.transaction() as connection:
            connection.execute(
                "UPDATE learning_records SET state=state || %s WHERE id=%s",
                [Jsonb({"phase": "feedback"}), completed],
            )
        before = get_progress()
        assert before["phase"] == "completed" and before["graded_count"] == 5
        assert before["distribution"] == {"答对": 3, "部分答对": 1, "答错": 1}
        assert before["mark"] is None
        assert before["can_resume"] and before["record_id"] == completed
        assert (
            client.patch(f"{BASE}/progress/{doc}/mastery", json={"mark": "部分掌握"}).status_code
            == 200
        )
        repository.update_metadata(doc, {"display_name": "新讲义.md"})
        with repository.transaction() as connection:
            connection.execute(
                "UPDATE learning_records SET state=state || %s WHERE id=%s",
                [Jsonb({"phase": "results"}), completed],
            )
        after = get_progress()
        assert after["mark"] == "部分掌握"
        assert after["distribution"] == before["distribution"]
        assert after["document_name"] == "新讲义.md"
        assert after["phase"] == "completed" and after["can_resume"]
        with repository.transaction() as connection:
            connection.execute(
                "UPDATE learning_records SET state=state || %s WHERE id=%s",
                [Jsonb({"review": {"text": "回读客户沟通流程", "sources": []}}), completed],
            )
        assert not get_progress()["can_resume"]
        opened = client.post(
            f"{BASE}/whole-documents",
            json={
                "scope": {"documents": [source]},
                "rules_version": "2.8",
                "round_id": str(uuid4()),
            },
        )
        assert opened.status_code == 200, opened.text
        assert opened.json()["record"]["id"] == completed
        assert get_progress()["record_id"] == completed and get_progress()["mark"] == "部分掌握"
        # Older installations can already have several rounds. Keep their history accessible.
        legacy_round = save_round(repository, source, [], status="active")
        reopened = client.post(
            f"{BASE}/whole-documents",
            json={"scope": {"documents": [source]}, "rules_version": "2.8"},
        )
        assert reopened.json()["record"]["id"] == get_progress()["record_id"] == legacy_round
        assert client.get(f"{BASE}/records/{completed}?history=true").json()["state"]["review"]
        assert (
            client.patch(
                f"{BASE}/progress/{doc}/mastery",
                json={
                    "mark": "部分掌握",
                    "record_id": legacy_round,
                },
            ).status_code
            == 409
        )
        assert (
            client.patch(
                f"{BASE}/progress/{doc}/mastery",
                json={
                    "mark": "部分掌握",
                    "record_id": completed,
                },
            ).status_code
            == 200
        )
        assert client.delete(f"{BASE}/records/{legacy_round}").status_code == 204
        assert client.delete(f"{BASE}/records/{completed}").status_code == 204
        assert get_progress()["mark"] == "部分掌握"
        assert get_progress()["phase"] == "not_started"


def test_lowest_uses_answer_rate_then_oldest_latest_grade_and_stable_topic(repository):
    source = document(repository)
    with TestClient(_app(repository)) as client:
        first = topic(client, source["document_id"], "核对资料")
        second = topic(client, source["document_id"], "提醒客户")
        third = topic(client, source["document_id"], "确认完成")
        save_round(repository, source, [(first, "答错", 1), (first, "答对", 2)])
        save_round(repository, source, [(second, "部分答对", 3), (second, "答对", 4)])
        save_round(repository, source, [(third, "答对", 0)])
        earliest = client.get(f"{BASE}/recommendation").json()["suggestion"]
        assert (earliest["topic_id"], earliest["reason"]) == (first["id"], "lowest")
        save_round(repository, source, [(first, "答错", 3), (first, "答对", 4)])
        tied = client.get(f"{BASE}/recommendation").json()["suggestion"]
        assert tied["topic_id"] == min(first["id"], second["id"])
