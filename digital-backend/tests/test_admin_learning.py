from uuid import uuid4

from psycopg.types.json import Jsonb
from test_admin_resources import ADMIN, _client
from test_knowledge_repository import repository as repository_fixture
from test_learning_catalog import document

from app.learning import whole_document

WRITE = {"X-Admin-Request": "1"}
repository = repository_fixture


def test_questions_expose_issued_cards_and_saved_attempts(repository, tmp_path):
    source = document(repository)
    record_id = str(uuid4())
    cards = [
        {"id": str(uuid4()), "text": f"问题 {number}", "type": "概念", "criterion": "评阅前保密"}
        for number in range(1, 4)
    ]
    first, pending, unseen = [card["id"] for card in cards]
    with repository.transaction() as connection:
        connection.execute(
            """INSERT INTO learning_records (id,document_id,parse_version,document_name,status,
                    state,workflow,rules_version)
               VALUES (%s,%s,%s,'讲义.md','active',%s,'whole_document','2.8')""",
            [
                record_id,
                source["document_id"],
                source["parse_version"],
                Jsonb(
                    {
                        "phase": "pending_review",
                        "assessment": {
                            "questions": cards,
                            "results": {first: {"rating": "答对", "answer": "已评阅的答案"}},
                            "current_question_id": pending,
                            "pending_answer": {"question_id": pending, "answer": "等待评阅的答案"},
                        },
                    }
                ),
            ],
        )
    with _client(repository, tmp_path) as client:
        base = f"{ADMIN}/questions"
        result = client.get(
            base, params={"include_answers": True, "parse_version": source["parse_version"]}
        )
        assert result.status_code == 200, result.text
        responses = {item["question_id"]: item for item in result.json()["items"]}
        assert result.json()["total"] == 2
        assert responses[first]["status"] == "graded"
        assert responses[first]["answer"] == "已评阅的答案"
        assert responses[pending]["answer"] == "等待评阅的答案"
        assert responses[pending]["status"] == "pending_review"
        assert "reference_answer" not in responses[pending]
        assert client.get(f"{base}/{record_id}::{unseen}").status_code == 404
        assert client.get(f"{base}/{record_id}::{first}").json() == responses[first]


def test_plan_draft_is_non_overwriting_and_confirmation_is_revision_checked(
    repository,
    tmp_path,
    monkeypatch,
):
    source = document(repository)
    observed = []

    async def summarize(grader, batches, coverage, **_):
        return {"text": "先核对客户资料。", "coverage": coverage}

    async def plan(grader, batches, coverage, goal, **_):
        observed.append(goal)
        return {"readings": [{"title": "核对", "text": "核对客户资料。"}], "coverage": coverage}, []

    monkeypatch.setattr(whole_document, "summarize", summarize)
    monkeypatch.setattr(whole_document, "plan", plan)
    with _client(repository, tmp_path) as client:
        target = f"{ADMIN}/learning-plans/{source['document_id']}"
        initial = client.get(target).json()
        assert initial["plan"] is None
        original_version = {key: initial[key] for key in ("record_id", "revision", "parse_version")}
        draft_headers = {**WRITE, "Idempotency-Key": str(uuid4())}
        draft_request = {**original_version, "goal": "学习核对客户资料"}
        draft_response = client.post(f"{target}/draft", json=draft_request, headers=draft_headers)
        assert draft_response.status_code == 200, draft_response.text
        draft = draft_response.json()
        assert client.get(target).json() == initial
        assert (
            client.post(f"{target}/draft", json=draft_request, headers=draft_headers).json()
            == draft
        )
        assert observed == [draft_request["goal"]]

        save_request = {
            **draft_request,
            "draft_id": draft["id"],
            "readings": [{"title": "核对", "text": "核对客户提交的材料。"}],
        }
        save_headers = {**WRITE, "Idempotency-Key": str(uuid4())}
        saved = client.put(target, json=save_request, headers=save_headers)
        assert saved.status_code == 200, saved.text
        assert saved.json()["source"] == "manual"
        assert saved.json()["plan"]["readings"][0]["text"] == "核对客户提交的材料。"
        assert client.put(target, json=save_request, headers=save_headers).json() == saved.json()
        competing = client.put(
            target, json=save_request, headers={**WRITE, "Idempotency-Key": str(uuid4())}
        )
        assert competing.status_code == 409
        assert client.get(target).json() == saved.json()

        learner = client.get(f"/api/v1/learning/records/{saved.json()['record_id']}").json()
        assert learner["state"]["phase"] == "study"
        assert learner["state"]["plan"]["readings"] == saved.json()["plan"]["readings"]
        audit = client.get(
            f"{ADMIN}/audit-events", params={"object_id": source["document_id"]}
        ).json()
        assert {(event["action"], event["status"]) for event in audit["items"]} == {
            ("learning-plan.generate", "succeeded"),
            ("learning-plan.save", "succeeded"),
            ("learning-plan.save", "failed"),
        }
