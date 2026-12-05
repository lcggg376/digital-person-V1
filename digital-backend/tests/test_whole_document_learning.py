import asyncio
import json
import logging
from concurrent.futures import ThreadPoolExecutor
from datetime import date
from hashlib import sha256
from threading import Event
from types import SimpleNamespace
from uuid import UUID, uuid4

import httpx2 as httpx
import pytest
from fastapi.testclient import TestClient
from psycopg.types.json import Jsonb
from teaching_tool_fixture import material_tool_reply, teaching_input
from test_knowledge_reindex import vectors

from app.core.config import Settings
from app.demo import DemoError
from app.knowledge.embedding import make_chunks
from app.knowledge.learning_store import LearningStore
from app.knowledge.parsing import parse_document
from app.knowledge.reindex import rebuild
from app.knowledge.repository import KnowledgeRepository, project_connection
from app.knowledge.user_memory import MemoryItem, MemoryStore
from app.learning import generation, opening, whole_document
from app.learning.deepseek import DeepSeekGrader
from app.learning.service import LearningService
from app.main import create_app
from app.personality import DEFAULT_PERSONALITY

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


def _start(client, scope, **options):
    response = client.post(f"{BASE}/whole-documents", json={"scope": scope, **options})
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


def test_v28_open_keeps_prototype_round_and_recovers_the_same_v28_record(repository):
    scope = _document(repository, [(None, "汇总客户反馈的规则。")])
    with TestClient(_app(repository)) as client:
        legacy = _start(client, scope)
        current = _start(client, scope, rules_version="2.8")
        assert current["id"] != legacy["id"]
        assert current["rules_version"] == "2.8"
        assert current["state"]["phase"] == "summary"
        assert _start(client, scope, rules_version="2.8") == current
        assert client.get(f"{BASE}/records/{legacy['id']}").json() == legacy
        assert repository.migrate() is None
        records = client.get(f"{BASE}/records?workflow=whole_document").json()["items"]
        assert {item["id"]: item["rules_version"] for item in records} == {
            legacy["id"]: "1",
            current["id"]: "2.8",
        }


def test_v28_intro_personalizes_summary_and_rewrites_only_authored_plan_fields(monkeypatch):
    source = "每周核对一次旧档汇总。"
    boundary = next(row for row in DEFAULT_PERSONALITY.entries if row.id == "boundary-respect")
    personality = DEFAULT_PERSONALITY.model_copy(
        update={
            "entries": (
                *DEFAULT_PERSONALITY.entries,
                boundary.model_copy(
                    update={
                        "id": "test-ban",
                        "banned_phrases": ("旧档",),
                    }
                ),
            ),
        }
    )
    rows = [
        {
            "document_id": uuid4(),
            "parse_version": uuid4(),
            "block_id": uuid4(),
            "display_name": "旧档.md",
            "locator": {"kind": "markdown", "block": 1},
            "text": source,
            "start_offset": 0,
        }
    ]
    prompts, support_checks = [], []

    async def request(grader, instructions, context, evidence, **options):
        assert "拿到新资料，她喜欢先聊这份东西" in instructions
        prompts.append(instructions)
        repaired = "上一版正文触及表达边界" in instructions
        if "用一小段话介绍这份资料" in instructions:
            assert context["material"] == source
            return {"summary": "这份资料讲每周核对汇总。" if repaired else source}
        assert "text 和 check" in instructions
        return {
            "readings": [
                {
                    "title": "核对汇总",
                    "goal": "掌握核对频率",
                    "text": "每周固定核对一次。" if repaired else source,
                    "evidence_id": "E1",
                    "quote": source,
                }
            ]
        }

    async def verify(grader, pairs):
        support_checks.extend(pairs)

    monkeypatch.setattr(generation, "request", request)
    monkeypatch.setattr(generation, "verify", verify)

    async def run():
        batches = [("正文", rows)]
        summary = await whole_document.summarize(
            None, batches, {}, overview=True, personality=personality
        )
        assert summary["text"] == "这份资料讲每周核对汇总。"
        plan, anchors = await whole_document.plan(
            None,
            batches,
            {},
            "汇总练习",
            flexible=True,
            summary=summary["text"],
            personality=personality,
        )
        assert plan["readings"][0]["text"] == "每周固定核对一次。"
        assert plan["readings"][0]["source"]["display_name"] == "旧档.md"
        assert anchors[0]["quote"] == source

    asyncio.run(run())
    assert len(prompts) == 4
    assert support_checks == [
        ("这份资料讲每周核对汇总。", source),
        ("核对汇总：每周固定核对一次。", source),
    ]


def test_v28_summary_rejects_unfounded_facts_after_rewording(monkeypatch):
    source = "这份资料只记录二月的数据。"
    candidates = iter(["你连这都不会，资料只记录二月的数据。", "资料只记录三月的数据。"])

    async def request(grader, instructions, context, evidence, **options):
        assert context["material"] == source
        return {"summary": next(candidates)}

    async def support_results(grader, pairs):
        assert pairs == [("资料只记录三月的数据。", source)]
        return [False]

    monkeypatch.setattr(generation, "request", request)
    monkeypatch.setattr(generation, "_support_results", support_results)
    with pytest.raises(DemoError, match="教学结果的格式或原文依据无效"):
        asyncio.run(
            whole_document.summarize(
                None,
                [("正文", [{"text": source}])],
                {},
                overview=True,
                personality=DEFAULT_PERSONALITY,
            )
        )


def test_v28_opening_is_recoverable_without_replaying_the_summary(repository, monkeypatch):
    scope = _document(repository, [(None, "汇总客户反馈的规则。")])
    next_scope = _document(repository, [(None, "练习复核月度累计的步骤。")])
    day = date(2026, 12, 31)
    candidates = (
        MemoryItem(uuid4(), "quote", "我想练习核对表格。", False, 14),
        MemoryItem(uuid4(), "feeling", "当时看公式有点紧张。", False, 14),
    )
    summary_text = "资料介绍在 Excel 中练习公式复核。"
    goal = "核对月度流水"
    searches, selections = [], []
    confirmed = []
    monkeypatch.setattr(opening, "date", SimpleNamespace(today=lambda: day))
    monkeypatch.setattr("app.personality.load_personality", lambda store: DEFAULT_PERSONALITY)

    def opening_memories(store, user_id, topic):
        searches.append(topic)
        return candidates if "Excel" in topic else ()

    async def summarize(grader, batches, coverage, *, overview, personality):
        assert personality is DEFAULT_PERSONALITY
        return {"text": summary_text}

    async def select(grader, prompt, payload, **options):
        selections.append(payload)
        assert "当时的感受：当时看公式有点紧张。" in payload["memories"]
        assert "阅读室" not in json.dumps(payload, ensure_ascii=False)
        return {"indices": [2]}

    def confirm_memories(store, user, delivery, ids, *, connection):
        assert connection is not None
        confirmed.append((delivery, ids))

    monkeypatch.setattr(whole_document, "summarize", summarize)
    monkeypatch.setattr(DeepSeekGrader, "request_json", select)
    monkeypatch.setattr(MemoryStore, "opening", opening_memories)
    monkeypatch.setattr(MemoryStore, "confirm", confirm_memories)
    with TestClient(_app(repository)) as client:
        record = _start(client, scope, rules_version="2.8")
        path = f"{BASE}/records/{record['id']}"
        first = _act(client, record, "document-summary", text=goal)
        snapshot = first["opening"]
        assert snapshot["daily_material"]
        assert snapshot["selected_date"] == "2026-12-31"
        assert snapshot["personalization"] == "我记得你之前提到过：当时看公式有点紧张。"
        assert "memory_ids" not in snapshot
        assert first["record"]["state"]["summary"]["text"] == summary_text
        assert "opening" not in client.get(path).json()
        assert "opening_pending" not in client.get(path, params={"history": True}).json()

    day = date(2027, 1, 1)
    with TestClient(_app(repository)) as client:
        assert client.get(path).json()["opening_pending"]
        assert client.post(f"{path}/opening/resume").json()["opening"] == snapshot
        assert client.post(f"{path}/opening/resume").json()["opening"] == snapshot
        new = _start(client, next_scope, rules_version="2.8")
        new_snapshot = _act(client, new, "document-summary")["opening"]
        assert new_snapshot["selected_date"] == "2027-01-01"
        assert new_snapshot["daily_material"] != snapshot["daily_material"]
        confirm = f"{path}/opening/{snapshot['id']}/confirm"
        assert confirmed == []
        assert client.post(confirm).status_code == 204
        assert client.post(confirm).status_code == 204
        assert confirmed == [(snapshot["id"], [candidates[1].id])]
        assert client.post(f"{path}/opening/resume").json() == {"opening": None}
        assert "opening_pending" not in client.get(path).json()

    assert len(searches) == len(selections) == 2
    assert all(summary_text in topic for topic in searches)
    assert goal in searches[0] and goal not in searches[1]
    assert [selection["goal"] for selection in selections] == [goal, ""]
    assert [selection["summary"] for selection in selections] == [summary_text, summary_text]


def test_daily_material_selection_is_stable_and_respects_bans():
    unfiltered = SimpleNamespace(blocked=lambda _: False)
    last = date(2026, 12, 31)
    first = date(2027, 1, 1)
    sentence = opening.daily_material(last, unfiltered)
    assert opening.daily_material(last, unfiltered) == sentence
    assert opening.daily_material(first, unfiltered) != sentence
    ban = SimpleNamespace(blocked=lambda text: sentence == text)
    assert opening.daily_material(last, ban) == ""
    assert opening.daily_material(first, ban) == opening.daily_material(first, unfiltered)


def test_v31_retry_keeps_original_operation_after_restart_and_never_replays_autoplay(
    repository, caplog
):
    quote = "发现异常先暂停导入，并核对证据后再恢复。"
    scope = _document(repository, [(None, quote)])
    topic_id, question_id, submission = str(uuid4()), str(uuid4()), str(uuid4())
    store = LearningStore(repository)
    calls = []
    reviewing, finish = Event(), Event()
    caplog.set_level(logging.INFO, logger="uvicorn.error.learning")

    class Grader(DeepSeekGrader):
        async def grade(self, question, answer):
            calls.append((question["id"], answer))
            if len(calls) == 1:
                raise DemoError("UPSTREAM_TIMEOUT", "评阅超时", 504, True)
            reviewing.set()
            assert await asyncio.to_thread(finish.wait, 20)
            return {"rating": "答对", "reason": "覆盖了暂停和核对。", "reference_answer": quote}

        async def request_json(self, *args, **kwargs):
            return {"supported": [True]}

    def app():
        application = _app(repository)
        application.state.learning_service = LearningService(
            store,
            application.state.mimo,
            application.state.qa_registry,
            grader=Grader(application.state.mimo.settings),
        )
        return application

    with TestClient(app()) as client:
        record = _start(client, scope, rules_version="2.8")
        source = repository.content(UUID(record["document_id"]))["items"][0]
        question = {
            "id": question_id,
            "type": "业务运用",
            "topic": "导入",
            "topic_id": topic_id,
            "text": "发现异常应怎样处理？",
            "criterion": quote,
            "number": 4,
            "type_order": 1,
            "sources": [
                {
                    **scope["documents"][0],
                    "block_id": str(source["id"]),
                    "locator": source["locator"],
                    "display_name": record["document_name"],
                    "start_offset": 0,
                    "end_offset": len(quote),
                    "quote": quote,
                }
            ],
        }
        earlier = [
            {**question, "id": str(uuid4()), "number": number, "type": kind}
            for number, kind in enumerate(("概念", "取舍权衡", "成本风险"), 1)
        ]
        last = {**question, "id": str(uuid4()), "number": 5, "type_order": 2}
        prior_feedback = {
            item["id"]: {
                "rating": "答对",
                "topic_id": topic_id,
                "answer": quote,
                "reference_answer": quote,
                "reason": "能按规则处置异常。",
                "sources": item["sources"],
                "graded_at": "2026-11-25T02:00:00+00:00",
            }
            for item in earlier
        }
        with repository.transaction() as connection:
            connection.execute(
                "UPDATE learning_records SET state=%s WHERE id=%s",
                [
                    Jsonb(
                        {
                            "phase": "question",
                            "assessment": {
                                "current_question_id": question_id,
                                "questions": [*earlier, question, last],
                                "results": prior_feedback,
                            },
                        }
                    ),
                    UUID(record["id"]),
                ],
            )
        request = {"operation": submission, "question_id": question_id, "text": quote}
        _act(client, record, "document-answer", expect=504, **request)
        pending_response = _act(client, record, "document-answer", **request)
        assert pending_response["assessment_receipt"]["auto_play"] is False
        assert len(calls) == 1

    with TestClient(app()) as restarted, TestClient(app()) as other:
        path = f"{BASE}/records/{record['id']}"
        pending = restarted.get(path).json()
        assert pending["state"]["assessment"]["pending_answer"]["operation_id"] == submission
        assert pending["state"]["assessment"]["completed"] == 3
        assert pending["state"]["assessment"]["total"] == 5
        with ThreadPoolExecutor() as requests:
            retry = requests.submit(
                _act, restarted, pending, "document-answer", retry_pending=True, **request
            )
            try:
                assert reviewing.wait(15)
                parallel = other.get(path).json()
                duplicate = _act(
                    other, parallel, "document-answer", question_id=question_id, text=quote
                )["assessment_receipt"]
                assert duplicate["status"] == "pending"
                assert duplicate["operation_id"] == submission
                assert duplicate["auto_play"] is False
                parallel_retry = _act(
                    other, parallel, "document-answer", retry_pending=True, **request
                )["assessment_receipt"]
                assert parallel_retry["status"] == "pending"
                assert parallel_retry["auto_play"] is False
                assert (
                    _act(
                        other,
                        parallel,
                        "document-answer",
                        question_id=question_id,
                        text="不同的同时提交",
                        expect=409,
                    )["error"]["code"]
                    == "LEARNING_CONFLICT"
                )
                assert len(calls) == 2
            finally:
                finish.set()
            response = retry.result()
        receipt = response["assessment_receipt"]
        assert receipt["status"] == "saved"
        assert receipt["operation_id"] == submission
        assert receipt["auto_play"] is True
        assert len(calls) == 2
        saved = restarted.get(path).json()
        assert saved["state"]["assessment"]["completed"] == 4
        assert saved["state"]["assessment"]["feedback"]["feedback_id"] == receipt["feedback_id"]
        assert "assessment_receipt" not in saved
        replay = _act(restarted, record, "document-answer", **request)
        assert replay["assessment_receipt"]["status"] == "replayed"
        assert replay["assessment_receipt"]["auto_play"] is False
        assert replay["assessment_receipt"]["feedback_id"] == receipt["feedback_id"]
        assert (
            _act(
                restarted,
                pending,
                "document-answer",
                expect=409,
                retry_pending=True,
                **{**request, "text": "使用不同答案"},
            )["error"]["code"]
            == "LEARNING_CONFLICT"
        )
        assert len(calls) == 2
    diagnostics = [
        entry.getMessage() for entry in caplog.records if entry.name == "uvicorn.error.learning"
    ]
    assert any(
        f"operation_id={submission} step=attempt" in entry
        and "elapsed_ms=" in entry
        and "outcome=saved" in entry
        for entry in diagnostics
    )
    assert all(
        any(f"outcome={outcome}" in entry for entry in diagnostics)
        for outcome in ("pending", "replayed", "UPSTREAM_TIMEOUT", "LEARNING_CONFLICT")
    )
    assert all(
        not any(secret in entry for secret in (quote, "不同的同时提交", "评阅超时"))
        for entry in diagnostics
    )


@pytest.mark.parametrize("with_topic", [False, True], ids=["material", "registered-topic"])
def test_v28_routes_pedagogy_to_deepseek_and_recovers_quiz_by_persisted_question(
    repository, with_topic
):
    original = "发生库存差异时，先暂停出库，核对批次后再恢复。"
    scope = _document(repository, [(None, original)])
    record_id = None
    grading, calls = [], []
    quiz_budgets = []
    fail_grade = fail_review = reject_questions = True
    explanation = "发现库存差异时，用暂停出库和核对批次来控制影响范围。"
    kinds = (
        ("取舍权衡", "概念", "成本风险", "概念", "业务运用")
        if with_topic
        else ("概念", "业务运用", "概念", "概念", "业务运用")
    )
    prompts = (
        "发现库存差异后，第一步应做什么？",
        "核对批次之前，下游希望继续出库。你会怎么处理？",
        "没有核对批次就恢复出库，会给定位差异带来什么问题？",
        "什么条件满足后可以恢复出库？",
        "模拟一个班次中的差异事件，写出从发现到恢复的处理顺序。",
    )
    settings = Settings(_env_file=None, deepseek_api_key="fake-deepseek")
    app = create_app(settings)
    app.state.personality_store = SimpleNamespace(load=lambda: DEFAULT_PERSONALITY)
    app.state.knowledge_service = SimpleNamespace(repository=repository)
    store = LearningStore(repository)

    def mimo(_):
        raise AssertionError("V2.8 study and assessment must not use MiMo")

    def deepseek(request):
        nonlocal fail_grade, fail_review
        body = json.loads(request.content)
        assert body["model"] == settings.deepseek_model
        if reply := material_tool_reply(body):
            return reply
        system, payload = teaching_input(body)
        if "用一小段话介绍这份资料" in system["content"]:
            calls.append("summary")
            assert "拿到新资料，她喜欢先聊这份东西" in system["content"]
            assert body["messages"][-1]["role"] == "tool"
            assert original in payload["material"]
            result = {"summary": "库存差异处置。" + original * 12}
        elif "按学习目标给出" in system["content"]:
            calls.append("plan")
            assert "角色措辞仅用于 text 和 check" in system["content"]
            assert body["messages"][-1]["role"] == "tool"
            result = {
                "readings": [
                    {
                        "title": "差异处置",
                        "goal": "理解暂停时机",
                        "check": "解释如何处置",
                        "text": original,
                        "evidence_id": "E1",
                        "quote": original if with_topic else "找不到的引文",
                    }
                ]
            }
        elif "出恰好五道不同的考核题" in system["content"]:
            calls.append("quiz")
            assert "角色描述" not in system["content"]
            assert payload["topics"] == {"T1": "库存管理" if with_topic else "差异处置"}
            assert body["thinking"] == {"type": "disabled"}
            quiz_budgets.append(body["max_tokens"])
            if len(quiz_budgets) == 1:
                return httpx.Response(
                    200,
                    json={
                        "choices": [
                            {"finish_reason": "length", "message": {"content": '{"questions":['}}
                        ]
                    },
                )
            result = {
                "questions": [
                    {
                        "type": question_type,
                        "topic_id": "T1",
                        "text": prompt,
                        "criterion": original,
                        **(
                            {"sources": [{"evidence_id": "E1", "quote": original}]}
                            if with_topic
                            else {}
                        ),
                    }
                    for question_type, prompt in zip(kinds, prompts, strict=True)
                ]
            }
        elif "独立复核考核题" in system["content"]:
            calls.append("knowledge_check")
            result = {
                "verdicts": [
                    {
                        "matches_knowledge": not reject_questions,
                        "matching_quote_indices": [1] if with_topic else [],
                        "material_explanation": explanation,
                    }
                ]
                * 5
            }
        elif "参考答案的核心结论" in system["content"]:
            calls.append("grade")
            pending = store.get(UUID(record_id))["state"]["assessment"]["pending_answer"]
            assert pending["answer"] == payload["answer"]
            grading.append(payload["answer"])
            if with_topic:
                assert payload["sources"][0]["quote"] == original
            else:
                assert payload["sources"] == []
                assert payload["knowledge_point"] == "差异处置"
                assert payload["material_explanation"] == explanation
            if fail_grade:
                fail_grade = False
                raise httpx.ReadTimeout("test timeout", request=request)
            result = {
                "rating": "答对",
                "reason": "说明了停用和核对。",
                "reference_answer": (
                    "增大出库范围。" if with_topic and len(grading) == 2 else original
                ),
                "review_advice": "试着用另一个批次的差异练习判断暂停时机。",
            }
        elif "简短复习建议" in system["content"]:
            calls.append("review")
            assert len(payload["results"]) == 5
            if fail_review:
                fail_review = False
                raise httpx.ReadTimeout("test timeout", request=request)
            result = {
                "text": "回顾发生差异时的处置步骤。",
                "sources": [{"evidence_id": "E1", "quote": "不存在的引文"}],
            }
        else:
            calls.append("support")
            assert with_topic, "missing plan citations should not need a support check"
            if len(grading) == 2:
                assert payload["items"][0]["claim"] == "增大出库范围。"
            result = {"supported": [len(grading) != 2] * len(payload["items"])}
        return httpx.Response(
            200,
            json={
                "choices": [
                    {
                        "finish_reason": "stop",
                        "message": {"content": json.dumps(result)},
                    }
                ]
            },
        )

    app.state.mimo.transport = httpx.MockTransport(mimo)
    app.state.learning_service = LearningService(
        store,
        app.state.mimo,
        app.state.qa_registry,
        grader=DeepSeekGrader(settings, transport=httpx.MockTransport(deepseek)),
    )
    with TestClient(app) as client:
        record = _start(client, scope, rules_version="2.8")
        record_id = record["id"]
        record = _act(client, record, "document-summary")["record"]
        assert record["state"]["phase"] == "plan"
        assert record["state"]["summary"]["coverage"]["ranges"] == [{"title": "正文"}]
        assert len(record["state"]["summary"]["text"]) > 280
        record = _act(client, record, "document-plan")["record"]
        assert record["state"]["phase"] == "study"
        assert "source" not in record["state"]["plan"]["readings"][0]
        topic = None
        document_id = scope["documents"][0]["document_id"]
        if with_topic:
            topic = str(uuid4())
            with repository.transaction() as connection:
                connection.execute(
                    "INSERT INTO learning_topics(id,document_id,name) VALUES (%s,%s,%s)",
                    [topic, document_id, "库存管理"],
                )
        assert _act(client, record, "document-assessment", expect=409)["error"]["code"] == (
            "LEARNING_UNSUITABLE_QUESTIONS"
        )
        reject_questions = False
        record = _act(client, record, "document-assessment")["record"]
        assert record["state"]["phase"] == "types"
        type_counts = record["state"]["assessment"]["type_counts"]
        assert type_counts == {
            kind: {"total": kinds.count(kind), "completed": 0}
            for kind in whole_document.QUESTION_TYPES
        }
        if not with_topic:
            _act(client, record, "document-select", question_type="成本风险", expect=409)
        assert "questions" not in record["state"]["assessment"]
        assert (
            client.get(f"{BASE}/records/{record_id}?history=true").json()["state"]["assessment"][
                "questions"
            ]
            == []
        )
        assert (
            _act(
                client,
                record,
                "document-answer",
                question_id=str(uuid4()),
                text="先暂停。",
                expect=409,
            )["error"]["code"]
            == "LEARNING_INVALID_ACTION"
        )

        question_ids = []
        for index, kind in enumerate(kinds):
            record = _act(client, record, "document-select", question_type=kind)["record"]
            assessment = record["state"]["assessment"]
            current = assessment["current_question"]
            question_id = current["id"]
            question_ids.append(question_id)
            assert assessment["feedback"] is None
            assert {"criterion", "sources", "material_explanation"}.isdisjoint(current)
            assert current["topic_id"] == topic
            if index == 3:
                assert current["type_order"] == kinds[: index + 1].count(kind)
            operation = uuid4()
            text = "先停出库并复核批次。"
            request = {"question_id": question_id, "text": text, "operation": operation}
            if index == 0:
                history = client.get(f"{BASE}/records/{record_id}?history=true").json()
                assert history["state"]["assessment"]["current_question"] is None
                _act(client, record, "document-answer", expect=504, **request)
                with TestClient(_app(repository)) as restarted:
                    pending = restarted.get(f"{BASE}/records/{record_id}").json()
                assert pending["state"]["phase"] == "pending_review"
                assert pending["state"]["assessment"]["pending_answer"]["answer"] == text
                assert pending["state"]["assessment"]["completed"] == 0
                assert _act(client, record, "document-answer", **request)["record"] == pending
                assert (
                    _act(
                        client, record, "document-answer", expect=409, **{**request, "text": "改写"}
                    )["error"]["code"]
                    == "LEARNING_CONFLICT"
                )
                record = _act(client, pending, "document-retry", question_id=question_id)["record"]
            else:
                record = _act(client, record, "document-answer", **request)["record"]
            assert record["state"]["phase"] == "feedback"
            feedback = record["state"]["assessment"]["feedback"]
            assert feedback["question_id"] == question_id
            assert feedback["reference_answer"] == original
            assert feedback["review_advice"] == "试着用另一个批次的差异练习判断暂停时机。"
            assert feedback["graded_at"].endswith("+00:00")
            if with_topic and index != 0:
                assert "quote" not in feedback["sources"][0]
                assert feedback["sources"][0]["locator"]["paragraph"] == 1
                assert feedback["sources"][0]["available"]
            else:
                assert feedback["sources"] == []
                if not with_topic:
                    assert feedback["material_explanation"] == explanation
            assert record["state"]["assessment"]["completed"] == index + 1
            if index == 0:
                history = client.get(f"{BASE}/records/{record_id}?history=true").json()
                assert [row["id"] for row in history["state"]["assessment"]["questions"]] == [
                    question_id
                ]
            assert record["status"] == ("finished" if index == 4 else "active")
            if index == 1:
                record = _act(client, record, "document-continue")["record"]
                assert record["state"]["phase"] == "types"
        assert len(set(question_ids)) == 5 and len(grading) == 6
        marked = client.patch(f"{BASE}/progress/{document_id}/mastery", json={"mark": "部分掌握"})
        assert marked.status_code == 200, marked.text
        assert marked.json() == {"document_id": document_id, "mark": "部分掌握"}
        assert _act(client, record, "document-results", expect=504)["error"]["code"] == (
            "UPSTREAM_TIMEOUT"
        )
        saved = client.get(f"{BASE}/records/{record_id}").json()
        assert saved["status"] == "finished" and saved["state"]["phase"] == "results"
        assert saved["state"]["assessment"]["distribution"] == {"答对": 5, "部分答对": 0, "答错": 0}
        reviewed = _act(client, saved, "document-results")["record"]
        assert reviewed["state"]["review"]["text"] == "回顾发生差异时的处置步骤。"
        assert reviewed["state"]["review"]["sources"] == []
        history = client.get(f"{BASE}/records/{record_id}?history=true").json()["state"][
            "assessment"
        ]
        assert len(history["questions"]) == len(history["results"]) == 5
        assert quiz_budgets == [8192, 16384, 8192, 8192]
        assert set(calls) == {
            "summary",
            "plan",
            "quiz",
            "knowledge_check",
            "grade",
            "review",
            *(["support"] if with_topic else []),
        }
        for options in ({}, {"round_id": str(uuid4())}):
            reopened = _start(client, scope, rules_version="2.8", **options)
            assert reopened == reviewed
            assert calls.count("summary") == calls.count("plan") == 1
        assert (
            client.get(f"{BASE}/records/{record_id}?history=true").json()["state"]["assessment"]
            == history
        )


@pytest.mark.parametrize(
    ("invalid_stage", "recoverable"),
    [
        pytest.param("question_structure", True, id="corrected-invalid-type"),
        pytest.param("question_structure", False, id="still-invalid-type"),
        pytest.param("knowledge_verdict", True, id="corrected-knowledge-verdicts"),
        pytest.param("knowledge_fit", True, id="replaced-off-topic-questions"),
    ],
)
def test_v28_corrects_model_output_before_saving_the_whole_assessment(
    repository, caplog, invalid_stage, recoverable
):
    formula = '=SUMIF($A$2:$A$6,"食品",$B$2:$B$6)'
    original = f"汇总食品支出时，使用 {formula}。绝对引用可以固定范围。"
    scope = _document(repository, [(None, original)])
    store = LearningStore(repository)
    record = store.open_whole_document(scope, rules_version="2.8")
    with repository.transaction() as connection:
        connection.execute(
            "UPDATE learning_records SET state=%s WHERE id=%s",
            [
                Jsonb(
                    {
                        "phase": "study",
                        "plan": {
                            "readings": [{"title": "按条件求和", "goal": "理解公式和引用范围"}]
                        },
                    }
                ),
                record["id"],
            ],
        )
    calls = []

    def deepseek(request):
        body = json.loads(request.content)
        if reply := material_tool_reply(body):
            return reply
        system, payload = teaching_input(body)
        if "出恰好五道不同的考核题" in system["content"]:
            calls.append("generate")
            attempt = calls.count("generate")
            assert store.get(record["id"])["state"]["phase"] == "study"
            assert "assessment" not in store.get(record["id"])["state"]
            assert payload["evidence"] == [{"id": "E1", "text": original}]
            if attempt == 1:
                assert "repair" not in payload
            else:
                assert payload["repair"]["stage"] == invalid_stage
            result = {
                "questions": [
                    {
                        "type": (
                            "填空"
                            if invalid_stage == "question_structure"
                            and index == 1
                            and (attempt == 1 or not recoverable)
                            else "概念"
                        ),
                        "topic_id": "T1",
                        "text": f"第 {index} 组表格改动后，怎样重新核对食品支出？",
                        "criterion": "固定原数据范围并用类别条件判断金额。",
                        "sources": [
                            {
                                "evidence_id": "E1",
                                "quote": f"${formula}$" if index == 1 else formula,
                            }
                        ],
                    }
                    for index in range(1, 6)
                ]
            }
        elif "独立复核考核题" in system["content"]:
            calls.append("knowledge")
            assert payload["questions"][0]["quotes"] == []
            assert payload["questions"][1]["quotes"] == [formula]
            verdicts = [
                {"matches_knowledge": True, "material_explanation": "绝对引用用于固定范围。"},
                {"matches_knowledge": True, "matching_quote_indices": []},
                *[{"matches_knowledge": True, "matching_quote_indices": [1]}] * 3,
            ]
            if invalid_stage == "knowledge_verdict" and calls.count("generate") == 1:
                verdicts = verdicts[:-1]
            if invalid_stage == "knowledge_fit" and calls.count("generate") == 1:
                verdicts[1] = {"matches_knowledge": False}
            result = {"verdicts": verdicts}
        else:
            raise AssertionError("Unexpected model call during formal question generation")
        return httpx.Response(
            200,
            json={
                "choices": [{"finish_reason": "stop", "message": {"content": json.dumps(result)}}]
            },
        )

    app = _app(repository)
    grader = DeepSeekGrader(
        Settings(_env_file=None, deepseek_api_key="fake-deepseek"),
        transport=httpx.MockTransport(deepseek),
    )
    app.state.learning_service = LearningService(
        store, app.state.mimo, app.state.qa_registry, grader=grader
    )
    with TestClient(app) as client:
        path = f"{BASE}/records/{record['id']}"
        before = client.get(path).json()
        outcome = _act(client, before, "document-assessment", expect=200 if recoverable else 502)
        if recoverable:
            after = outcome["record"]
            assert after["state"]["phase"] == "types"
            assert after["state"]["assessment"]["total"] == 5
            assert after["revision"] == before["revision"] + 1
            assert calls == [
                "generate",
                *(["knowledge"] if invalid_stage != "question_structure" else []),
                "generate",
                "knowledge",
            ]
            questions = store.get(record["id"])["state"]["assessment"]["questions"]
            assert {question["type"] for question in questions} == {"概念"}
            assert not questions[0]["sources"]
            assert questions[0]["material_explanation"] == "绝对引用用于固定范围。"
            assert not questions[1]["sources"]
            for question in questions[2:]:
                (source,) = question["sources"]
                assert source["quote"] == formula
                assert source["start_offset"] == original.index(formula)
                assert source["end_offset"] == original.index(formula) + len(formula)
        else:
            assert outcome["error"]["code"] == "LEARNING_INVALID_RESULT"
            assert client.get(path).json() == before
            assert calls == ["generate", "generate"]
    assert "assessment_validation" in caplog.text and f"stage={invalid_stage}" in caplog.text
    assert original not in caplog.text and formula not in caplog.text


def test_v28_source_loss_during_grade_keeps_pending_answer_without_committing_a_result(
    repository, monkeypatch
):
    original = "提交前需要核对客户资料。"
    scope = _document(repository, [(None, original)])
    document_id = scope["documents"][0]["document_id"]
    block = repository.content(document_id)["items"][0]
    store = LearningStore(repository)
    record = store.open_whole_document(scope, rules_version="2.8")
    source = {
        "document_id": document_id,
        "parse_version": scope["documents"][0]["parse_version"],
        "block_id": str(block["id"]),
        "locator": block["locator"],
        "display_name": record["document_name"],
        "quote": original,
        "start_offset": 0,
        "end_offset": len(original),
    }
    topic_id = str(uuid4())
    question = {
        "id": str(uuid4()),
        "topic_id": topic_id,
        "topic": "资料核对",
        "type": "概念",
        "text": "提交前怎样防止客户资料错误？",
        "criterion": original,
        "number": 1,
        "type_order": 1,
        "sources": [source],
    }

    def seed(saved):
        saved.update(
            phase="question",
            assessment={
                "questions": [question],
                "current_question_id": question["id"],
                "results": {},
            },
        )

    stored = store.mutate(record["id"], record["revision"], uuid4(), seed)
    app = _app(repository)

    async def grade(question, answer):
        saved = store.get(record["id"])
        assert saved["state"]["assessment"]["pending_answer"]["answer"] == answer
        repository.delete(document_id)
        return {"rating": "答对", "reason": "回答命中。", "reference_answer": original}

    async def verify(provider, pairs):
        assert pairs == [(original, original)]

    monkeypatch.setattr(generation, "verify", verify)
    app.state.learning_service = LearningService(
        store, app.state.mimo, app.state.qa_registry, grader=SimpleNamespace(grade=grade)
    )
    with TestClient(app) as client:
        response = _act(
            client,
            stored,
            "document-answer",
            question_id=question["id"],
            text="先核对客户资料。",
            expect=409,
        )
        assert response["error"]["code"] == "SCOPE_INVALID"
        history = client.get(f"{BASE}/records/{record['id']}?history=true").json()
        assert not history["source_available"]
        assert history["state"]["assessment"]["results"] == {}
        assert history["state"]["assessment"]["pending_answer"]["answer"] == "先核对客户资料。"
    saved = store.get(record["id"])["state"]["assessment"]["questions"][0]
    assert "criterion" not in saved and "quote" not in saved["sources"][0]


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

    class AnswerAgent:
        async def complete(self, messages, *, allow_tools, timeout):
            if messages[-1]["role"] == "tool":
                evidence = next(
                    row
                    for row in json.loads(messages[-1]["content"])["evidence"]
                    if first in row["text"]
                )
                result = {
                    "status": "answered",
                    "claims": [
                        {"text": first, "evidence_id": evidence["evidence_id"], "quote": first}
                    ],
                }
            elif allow_tools:
                return {
                    "role": "assistant",
                    "tool_calls": [
                        {
                            "id": "sumif",
                            "type": "function",
                            "function": {
                                "name": "search_material",
                                "arguments": '{"query":"SUMIF"}',
                            },
                        }
                    ],
                }
            else:
                assert json.loads(messages[-1]["content"])["items"][0]["quote"] == first
                result = {"supported": [True]}
            return {"role": "assistant", "content": json.dumps(result)}

    monkeypatch.setattr(generation, "request", model)
    monkeypatch.setattr(generation, "_support_results", verify)
    app = _app(repository)
    app.state.harness_provider = AnswerAgent()
    with TestClient(app) as client:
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
