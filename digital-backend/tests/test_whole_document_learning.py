from hashlib import sha256
from types import SimpleNamespace
from uuid import UUID, uuid4

import pytest
from fastapi.testclient import TestClient
from psycopg.types.json import Jsonb
from test_knowledge_reindex import vectors

from app.core.config import Settings
from app.demo import DemoError
from app.knowledge import answer as question_answering
from app.knowledge.embedding import make_chunks
from app.knowledge.learning_store import LearningStore
from app.knowledge.parsing import parse_document
from app.knowledge.reindex import rebuild
from app.knowledge.repository import KnowledgeRepository, project_connection
from app.learning import generation
from app.main import create_app

BASE = "/api/v1/learning"


@pytest.fixture
def repository():
    repository = KnowledgeRepository(project_connection(), schema="knowledge_test_" + uuid4().hex)
    repository.migrate()
    try:
        yield repository
    finally:
        repository.drop_test_schema()


def _document(repository, blocks, *, file_format="markdown", partial=False):
    suffix = "md" if file_format == "markdown" else file_format
    identity = repository.import_document(uuid4(), f"讲义.{suffix}", file_format, 100, "b" * 64)[
        "id"
    ]
    version = uuid4()
    with repository.transaction() as connection:
        connection.execute(
            """UPDATE documents SET status='ready',active_parse_version=%s,quality=%s,warnings=%s
               WHERE id=%s""",
            [
                version,
                "partial" if partial else "reliable",
                Jsonb(["第 3 页无法提取文字"] if partial else []),
                identity,
            ],
        )
        for index, (level, body) in enumerate(blocks):
            locator = {"kind": file_format, "block": index + 1}
            if file_format == "pdf":
                locator["page"] = 1
            connection.execute(
                """INSERT INTO document_blocks
                   (id,document_id,parse_version,ordinal,text,kind,heading_level,locator)
                   VALUES (%s,%s,%s,%s,%s,%s,%s,%s)""",
                [
                    uuid4(),
                    identity,
                    version,
                    index,
                    body,
                    "heading" if level else "paragraph",
                    level,
                    Jsonb(locator),
                ],
            )
    return {"documents": [{"document_id": str(identity), "parse_version": str(version)}]}


def _app(repository):
    app = create_app(Settings(_env_file=None))
    app.state.knowledge_service = SimpleNamespace(repository=repository)
    return app


def _start(client, scope):
    response = client.post(f"{BASE}/whole-documents", json={"scope": scope})
    assert response.status_code == 200, response.text
    return response.json()["record"]


def _act(client, record, action, *, expect=200, operation=None, **payload):
    response = client.post(
        f"{BASE}/records/{record['id']}/actions",
        json={
            "action": action,
            "revision": record["revision"],
            "operation_id": str(operation or uuid4()),
            **payload,
        },
    )
    assert response.status_code == expect, response.text
    return response.json()


def test_summary_and_planning_retry_separately_for_whole_source(repository, monkeypatch):
    scope = _document(
        repository,
        [
            (None, "章前介绍：分类汇总的目标是核对月度支出。"),
            (1, "汇总与复核"),
            (None, "SUMIF 按条件匹配类别后求和。"),
            (2, "更改条件"),
            (None, "D2 的类别决定参与求和的项目。"),
        ],
        partial=True,
    )
    received = []
    attempts = 0

    async def request(mimo, instructions, context, evidence):
        nonlocal attempts
        if "当前一批" in instructions:
            received.extend(item["text"] for item in evidence.payload())
            return {"summary": "概述本批的分类汇总。"}
        if "合并" in instructions:
            return {"summary": "资料说明分类汇总的步骤。"}
        attempts += 1
        if attempts == 1:
            raise DemoError("UPSTREAM_TIMEOUT", "模型超时", 504, True)
        item = next(item for item in evidence.payload() if "D2" in item["text"])
        return {
            "readings": [
                {
                    "title": "更改条件",
                    "goal": "理解可变条件",
                    "check": "说明条件单元格的作用",
                    "text": "查看 D2 如何决定参与求和的项目",
                    "evidence_id": item["id"],
                    "quote": "D2 的类别决定参与求和的项目。",
                }
            ]
        }

    async def verify(mimo, pairs):
        assert pairs == [
            ("更改条件：查看 D2 如何决定参与求和的项目", "D2 的类别决定参与求和的项目。")
        ]

    monkeypatch.setattr(generation, "request", request)
    monkeypatch.setattr(generation, "verify", verify)
    with TestClient(_app(repository)) as client:
        record = _start(client, scope)
        assert _start(client, scope)["id"] == record["id"]
        summary = _act(client, record, "document-summary")["record"]
        assert summary["state"]["summary"]["coverage"]["warnings"] == ["第 3 页无法提取文字"]
        assert received == [
            "章前介绍：分类汇总的目标是核对月度支出。",
            "汇总与复核",
            "SUMIF 按条件匹配类别后求和。",
            "更改条件",
            "D2 的类别决定参与求和的项目。",
        ]
        _act(client, summary, "document-plan", expect=504)
        assert client.get(f"{BASE}/records/{record['id']}").json() == summary
        plan = _act(client, summary, "document-plan")["record"]
        assert plan["state"]["summary"] == summary["state"]["summary"]
        assert plan["state"]["plan"]["readings"][0]["title"] == "更改条件"
        assert "source" not in plan["state"]["plan"]["readings"][0]


@pytest.mark.parametrize("file_format", ["markdown", "pdf"])
def test_summary_paginates_without_reliable_chapters(repository, monkeypatch, file_format):
    body = [(None, f"第 {i:02d} 段讨论报表核对。") for i in range(25)]
    if file_format == "pdf":
        body = [(1, "第一章"), (1, "第二章"), *body]
    scope = _document(repository, body, file_format=file_format)
    messages = []

    async def model(mimo, instructions, context, evidence):
        if "当前一批" in instructions:
            messages.append([item["text"] for item in evidence.payload()])
        return {"summary": "归纳报表核对的要求。"}

    monkeypatch.setattr(generation, "request", model)
    with TestClient(_app(repository)) as client:
        record = _start(client, scope)
        result = _act(client, record, "document-summary")["record"]
    coverage = result["state"]["summary"]["coverage"]
    assert coverage["mode"] == "ordered_blocks"
    assert coverage["block_count"] == len(body)
    assert len(messages) > 1
    assert [text for batch in messages for text in batch] == [text for _, text in body]


def test_whole_record_keeps_legacy_chapterless_record_separate(repository):
    scope = _document(repository, [(None, "没有标题的原文")])
    store = LearningStore(repository)
    legacy = store.confirm(scope, uuid4(), {"stages": []})
    with TestClient(_app(repository)) as client:
        record = _start(client, scope)
        assert record["id"] != str(legacy["id"])
        assert [item["id"] for item in client.get(f"{BASE}/records").json()["items"]] == [
            str(legacy["id"])
        ]
        assert [
            item["id"]
            for item in client.get(f"{BASE}/records?workflow=whole_document").json()["items"]
        ] == [record["id"]]
        assert store.current(scope)["id"] == legacy["id"]
        assert repository.migrate() is None
        assert _start(client, scope)["id"] == record["id"]


def test_summary_rejects_a_version_that_changes_during_generation(repository, monkeypatch):
    scope = _document(repository, [(None, "原版资料的正文。")])

    async def model(mimo, instructions, context, evidence):
        assert evidence.payload() == [{"id": "E1", "text": "原版资料的正文。"}]
        with repository.transaction() as connection:
            connection.execute(
                "UPDATE documents SET active_parse_version=%s WHERE id=%s",
                [uuid4(), scope["documents"][0]["document_id"]],
            )
        return {"summary": "原版摘要。"}

    monkeypatch.setattr(generation, "request", model)
    with TestClient(_app(repository)) as client:
        record = _start(client, scope)
        failed = _act(client, record, "document-summary", expect=409)
        assert failed["error"]["code"] == "SCOPE_INVALID"
        history = client.get(f"{BASE}/records/{record['id']}").json()
        assert history["revision"] == record["revision"]
        assert not history["source_available"]
        assert "summary" not in history["state"]


def test_publish_and_grade_uses_only_fixed_original_evidence(repository, monkeypatch, tmp_path):
    first = "SUMIF 根据类别匹配项目，再对金额求和。"
    second = "条件变更后，应重新核对匹配项目，以免错算预算。"
    raw = f"# 按类别求和\n\n{first}\n\n# 检查预算\n\n{second}\n".encode()
    path = tmp_path / "budget.md"
    path.write_bytes(raw)
    doc = repository.import_document(
        uuid4(), path.name, "markdown", len(raw), sha256(raw).hexdigest()
    )
    owner, version = uuid4(), uuid4()
    job = repository.claim(owner)
    parsed = parse_document(path, "markdown", doc["id"], version)
    chunks = make_chunks(parsed.blocks)
    repository.publish(job["id"], owner, parsed, chunks, vectors(chunks))
    scope = {"documents": [{"document_id": str(doc["id"]), "parse_version": str(version)}]}
    case = "insufficient"
    grading = []

    async def model(mimo, instructions, context, evidence):
        if "判定要点评阅" in instructions:
            assert evidence.payload() == []
            assert context["quotes"] == [first, second]
            grading.append(context["question"])
            if case == "loses-source":
                repository.delete(doc["id"])
            return {"rating": "答对", "feedback": "先匹配再求和，并核对条件变化。"}
        if "按学习目标给出" in instructions:
            entry = next(item for item in evidence.payload() if item["text"] == first)
            return {
                "readings": [
                    {
                        "title": "按条件汇总支出",
                        "goal": "理解条件求和",
                        "check": "说明求和步骤",
                        "text": first,
                        "evidence_id": entry["id"],
                        "quote": first,
                    }
                ]
            }
        if case == "insufficient":
            return {"missing": ["成本风险"]}
        by_text = {item["text"]: item["id"] for item in evidence.payload()}
        types = [*context["types"], context["types"][0]]
        return {
            "questions": [
                {
                    "text": f"怎样审核第 {index} 类支出？",
                    "type": kind,
                    "topic_id": "T1",
                    "criterion": "先匹配再求和，并核对条件变化。",
                    "sources": [
                        {"evidence_id": by_text[quote], "quote": quote} for quote in (first, second)
                    ],
                }
                for index, kind in enumerate(types, 1)
            ]
        }

    async def verify(mimo, pairs):
        if len(pairs) == 1:
            assert pairs[0] == (f"按条件汇总支出：{first}", first)
            return [True]
        assert len(pairs) == 10
        assert all(quote == first + "\n" + second for _, quote in pairs)
        return [True] * len(pairs)

    async def answer_model(mimo, instructions, payload, **options):
        if "items" in payload:
            assert payload["items"][0]["quote"] == first
            return {"supported": [True]}
        evidence = next(item for item in payload["evidence"] if first in item["text"])
        return {
            "claims": [{"text": first, "evidence_id": evidence["id"], "quote": first}],
            "insufficient": False,
            "general": "",
        }

    monkeypatch.setattr(generation, "request", model)
    monkeypatch.setattr(generation, "_support_results", verify)
    monkeypatch.setattr(question_answering, "_call_json", answer_model)
    with TestClient(_app(repository)) as client:
        chat = client.post(
            "/api/v1/chat/respond",
            json={
                "conversation_id": str(uuid4()),
                "turn_id": str(uuid4()),
                "user_text": "SUMIF 怎样按类别求和？",
                "scope": scope,
                "retrieval_mode": "keyword",
            },
        )
        assert chat.status_code == 200, chat.text
        (citation,) = chat.json()["citations"]
        assert first in chat.json()["assistant_text"]
        citation.pop("display_name")

        def citation_status():
            response = client.post("/api/v1/knowledge/sources/status", json={"sources": [citation]})
            assert response.status_code == 200, response.text
            return response.json()["items"][0]["status"]

        assert citation_status() == "available"
        record = _start(client, scope)
        assert _act(client, record, "document-assessment", expect=409)["error"]["code"] == (
            "LEARNING_PLAN_REQUIRED"
        )
        record = _act(client, record, "document-plan")["record"]
        failed = _act(client, record, "document-assessment", expect=409)
        assert failed["error"]["code"] == "LEARNING_INSUFFICIENT_EVIDENCE"
        assert "成本风险" in failed["error"]["message"]
        assert client.get(f"{BASE}/records/{record['id']}").json() == record
        case = "valid"
        group = _act(client, record, "document-assessment")["record"]
        questions = group["state"]["assessment"]["questions"]
        assert len(questions) == 5
        assert all(item["topic"] == "按条件汇总支出" for item in questions)
        assert {item["type"] for item in questions} == {"概念", "业务运用", "取舍权衡", "成本风险"}
        assert all(set(item) == {"id", "text", "type", "topic"} for item in questions)
        assert _act(client, group, "document-assessment")["record"] == group

        assert rebuild(repository, doc["id"], vectors)
        assert citation_status() == "available"
        operation = uuid4()
        answer = _act(
            client,
            group,
            "document-answer",
            operation=operation,
            question_id=questions[0]["id"],
            text="先筛选匹配类别并求和；改条件时重新核对。",
        )["record"]
        assert answer["state"]["assessment"]["questions"] == questions
        results = answer["state"]["assessment"]["results"]
        anchors = results[questions[0]["id"]]["sources"]
        assert len({item["block_id"] for item in anchors}) == 2
        assert [(item["start_offset"], item["end_offset"]) for item in anchors] == [
            (0, len(first)),
            (0, len(second)),
        ]
        assert all("quote" not in item and item["available"] for item in anchors)
        assert (
            _act(
                client,
                group,
                "document-answer",
                operation=operation,
                question_id=questions[0]["id"],
                text="先筛选匹配类别并求和；改条件时重新核对。",
            )["record"]
            == answer
        )
        assert len(grading) == 1

        case = "loses-source"
        lost = _act(
            client,
            answer,
            "document-answer",
            question_id=questions[1]["id"],
            text="再次检查",
            expect=409,
        )
        assert lost["error"]["code"] == "SCOPE_INVALID"
        assert citation_status() == "deleted"
        history = client.get(f"{BASE}/records/{record['id']}").json()
        assert not history["source_available"]
        saved_results = history["state"]["assessment"]["results"]
        assert list(saved_results) == [questions[0]["id"]]
        assert not any(item["available"] for item in saved_results[questions[0]["id"]]["sources"])
        erased = LearningStore(repository).get(UUID(record["id"]))["state"]["assessment"][
            "questions"
        ]
        assert all("criterion" not in item for item in erased)
        assert all("quote" not in source for item in erased for source in item["sources"])
