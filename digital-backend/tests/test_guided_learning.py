import asyncio
from concurrent.futures import ThreadPoolExecutor
from threading import Event
from types import SimpleNamespace
from uuid import uuid4

import pytest
from fastapi.testclient import TestClient
from test_learning_store import _scope
from test_organization_store import _claim, _document, _item, _suggestions

from app.core.config import Settings
from app.demo import DemoError
from app.knowledge.organization_store import OrganizationStore
from app.knowledge.repository import KnowledgeRepository, project_connection
from app.learning import generation
from app.learning.service import LearningService, _previous_target, _result_message
from app.main import create_app


@pytest.fixture
def repository():
    current = KnowledgeRepository(project_connection(), schema="knowledge_test_" + uuid4().hex)
    current.migrate()
    try:
        yield current
    finally:
        current.drop_test_schema()


def _stage(title):
    return {
        "id": str(uuid4()),
        "title": title,
        "goal": title,
        "readings": [{"text": "阅读练习", "supplemental": True, "source": None}],
        "points": [{"id": str(uuid4()), "title": title}],
        "point_ratings": {},
        "started": False,
    }


def _mock_app(repository, monkeypatch, *, fail_first_grade=False):
    app = create_app(Settings(_env_file=None))
    app.state.knowledge_service = SimpleNamespace(repository=repository)
    calls = []

    async def planning(
        mimo, repo, scope, target, baseline, records, previous, instruction, *, stage_only=False
    ):
        calls.append(("plan", baseline, records))
        return {
            "title": "练习分类汇总",
            "baseline": baseline,
            "stages": (
                [_stage("按条件单元格汇总")]
                if stage_only
                else [_stage("函数回顾"), _stage("SUMIF 分类求和")]
            ),
        }

    async def narrative(mimo, repository, scope, stage, instruction, context=None):
        calls.append(("narrative", instruction, context))
        return {"assistant_text": r"看这里的 $x=1$。", "citations": []}

    async def assessment(mimo, repository, scope, stage):
        calls.append(("assessment", stage["id"]))
        return [
            {
                "id": str(uuid4()),
                "text": f"示例问题 {index + 1}",
                "criterion": "示例判定要点",
                "point_ids": [stage["points"][0]["id"]],
                "basis": "general",
                "source": None,
                "quote": "",
            }
            for index in range(5)
        ]

    async def feedback(mimo, question, answer):
        calls.append(("feedback", question["id"], answer))
        if fail_first_grade and [row[0] for row in calls].count("feedback") == 1:
            raise DemoError("UPSTREAM_UNAVAILABLE", "暂时无法判题", 502, True)
        return {
            "status": "answered",
            "rating": "部分答对",
            "feedback": "还需解释先筛选再求和",
            "basis": "general",
            "source": None,
        }

    async def summary_recommendation(mimo, title, progress):
        calls.append(("summary", title, progress))
        return "下次练习按指定类别求和，并手工筛选核对结果。"

    monkeypatch.setattr(generation, "planning", planning)

    async def followup(provider, key, repository, question, scope, turn, *, mode, locked):
        assert turn.study_context["intro"] and turn.title
        calls.append(("agent_followup", question, turn.study_context))
        return {"assistant_text": "举个例子。", "speech_text": "举个例子。", "citations": []}

    monkeypatch.setattr("app.agent_harness.runtime.answer", followup)
    monkeypatch.setattr(generation, "narrative", narrative)
    monkeypatch.setattr(generation, "assessment", assessment)
    monkeypatch.setattr(generation, "feedback", feedback)
    monkeypatch.setattr(generation, "summary_recommendation", summary_recommendation)
    return app, calls


def _post(client, route, payload, *, status=200):
    response = client.post(f"/api/v1/learning/{route}", json=payload)
    assert response.status_code == status, response.text
    return response.json()


def _action(client, record, name, *, operation_id=None, status=200, **inputs):
    return _post(
        client,
        f"records/{record['id']}/actions",
        {
            "revision": record["revision"],
            "operation_id": operation_id or str(uuid4()),
            "action": name,
            **inputs,
        },
        status=status,
    )


def _plan(client, repository, *, headings=()):
    scope, blocks = _scope(repository, headings=headings)
    if headings:
        scope["documents"][0]["chapter_id"] = blocks[0]
    scope = {"documents": [{key: str(value) for key, value in scope["documents"][0].items()}]}
    prepared = _post(client, "prepare", {"scope": scope, "conversation_id": str(uuid4())})
    assert prepared["active_record"] is None
    assert "已经会什么" in prepared["prompt"]
    _post(client, "plan", {"scope": scope, "baseline": "  "}, status=422)
    draft = _post(client, "plan", {"scope": scope, "baseline": "会求和，想学分类汇总"})
    record = _post(client, "confirm", {"draft_id": draft["id"]})
    assert record["state"]["phase"] == "planned"
    return scope, record


@pytest.mark.parametrize(
    "command", ["考第 2 阶段", "考第二阶段。", "请直接考核第2阶段", "我想测试第二阶段"]
)
def test_direct_stage_exam_command(command):
    state = {"phase": "study", "stages": [{"id": "one"}, {"id": "two"}]}
    assert LearningService._interpret(state, command) == ("assessment", {"stage_id": "two"})
    assert LearningService._interpret(state, "为什么要考第二阶段？") == ("ask", {})


def test_full_learning_flow_and_early_summary(repository, monkeypatch):
    app, calls = _mock_app(repository, monkeypatch)
    with TestClient(app) as client:
        scope, record = _plan(client, repository, headings=("月度支出表",))
        assert [entry[0] for entry in calls] == ["plan"]
        started = _action(client, record, "start")
        assert started["record"]["state"]["phase"] == "study"
        assert "$x=1$" in started["message"]["assistant_text"]
        assert "屏幕上的公式" in started["message"]["speech_text"]
        ask = _action(client, started["record"], "text", text="请举例子")
        assert ask["record"]["state"]["phase"] == "study"
        assert calls[-1][:2] == ("agent_followup", "请举例子")
        jump = _action(client, ask["record"], "text", text="考第 2 阶段")
        assert "第 1 阶段" in jump["notice"]
        assert jump["record"]["state"]["stages"][0].get("assessment") is None
        quiz = jump["record"]["state"]["stages"][1]["assessment"]
        assert len(quiz["questions"]) == 1
        assert "criterion" not in quiz["questions"][0]
        skipped = _action(client, jump["record"], "skip", question_id=quiz["questions"][0]["id"])
        quiz = skipped["record"]["state"]["stages"][1]["assessment"]
        choice = _action(
            client,
            skipped["record"],
            "answer",
            question_id=quiz["questions"][1]["id"],
            text="先筛选",
        )
        assert "通用知识" in choice["message"]["assistant_text"]
        resumed = _post(client, "prepare", {"scope": scope, "conversation_id": str(uuid4())})
        quiz = resumed["active_record"]["state"]["stages"][1]["assessment"]
        assert quiz["position"] == 2
        assert quiz["results"][quiz["questions"][0]["id"]]["status"] == "skipped"
        assert len(quiz["questions"]) == 3
        ended = _action(client, resumed["active_record"], "end")
        assert ended["record"]["status"] == "finished"
        summary = ended["record"]["state"]["summary"]
        assert "尚未开始考核" in summary["assistant_text"]
        assert "作答 1 题、跳过 1 题、未处理 3 题" in summary["assistant_text"]
        assert "已进入考核" in summary["assistant_text"]
        assert summary["next_suggestion"] in summary["assistant_text"]
        assert len(ended["record"]["state"]["stages"][1]["assessment"]["results"]) == 2
        assert len(ended["record"]["state"]["stages"][1]["assessment"]["questions"]) == 5
        draft = _post(client, "plan", {"scope": scope, "baseline": "继续练习 SUMIF"})
        assert str(calls[-1][2][0]["id"]) == record["id"]
        assert calls[-1][2][0]["state"]["summary"]
        assert draft["id"] != record["id"]
        assert [entry[0] for entry in calls].count("assessment") == 1


def test_feedback_recovers_from_failure_without_advancing_twice(repository, monkeypatch):
    app, calls = _mock_app(repository, monkeypatch, fail_first_grade=True)
    with TestClient(app) as client:
        _, record = _plan(client, repository)
        record = _action(client, record, "start")["record"]
        record = _action(client, record, "assessment")["record"]
        question = record["state"]["stages"][0]["assessment"]["questions"][0]
        operation_id = str(uuid4())
        payload = {"question_id": question["id"], "text": "先筛选", "operation_id": operation_id}
        _action(client, record, "answer", status=502, **payload)
        pending = client.get(f"/api/v1/learning/records/{record['id']}").json()
        paused = pending["state"]["stages"][0]["assessment"]
        assert paused["position"] == 0
        assert paused["pending_answer"]["answer"] == "先筛选"
        answer = _action(client, record, "answer", **payload)
        duplicate = _action(client, record, "answer", **payload)
        assert answer == duplicate
        assert duplicate["record"]["state"]["stages"][0]["assessment"]["position"] == 1
        assert [entry[0] for entry in calls].count("feedback") == 2


def test_later_stage_results_keep_earlier_progress_and_user_ratings_separate(
    repository, monkeypatch
):
    app, _ = _mock_app(repository, monkeypatch)
    with TestClient(app) as client:
        _, record = _plan(client, repository)
        record = _action(client, record, "start")["record"]
        earlier_id, later_id = [stage["id"] for stage in record["state"]["stages"]]
        record = _action(client, record, "assessment", stage_id=later_id)["record"]
        for position in range(5):
            stage = record["state"]["stages"][1]
            question = stage["assessment"]["questions"][position]
            record = _action(client, record, "skip", question_id=question["id"])["record"]
        assert record["state"]["phase"] == "results"
        assert record["state"]["current_stage_id"] == later_id
        assert record["state"]["stages"][0].get("assessment") is None
        later = _action(client, record, "stage-self-rating", stage_id=earlier_id, rating="later")[
            "record"
        ]
        assert later["state"]["stages"][0]["stage_rating"] == "later"
        mastered = _action(
            client, later, "stage-self-rating", stage_id=earlier_id, rating="mastered"
        )["record"]
        assert mastered["state"]["stages"][0]["stage_rating"] == "mastered"
        assert mastered["state"]["stages"][0].get("assessment") is None
        point = mastered["state"]["stages"][1]["points"][0]["id"]
        rated = _action(
            client,
            mastered,
            "point-self-rating",
            stage_id=later_id,
            point_id=point,
            rating="unclear",
        )["record"]
        assert rated["state"]["stages"][1]["point_ratings"][point] == "unclear"
        assert rated["state"]["stages"][1]["assessment"]["position"] == 5


def test_voice_scope_must_match_the_single_selected_learning_object():
    target = {"document_id": uuid4(), "parse_version": uuid4(), "chapter_id": uuid4()}
    expected = {key: str(identity) for key, identity in target.items()}
    assert _previous_target({"documents": [expected]}, target)
    assert not _previous_target(None, target)
    assert not _previous_target({"documents": None}, target)
    assert not _previous_target({"documents": [expected, expected]}, target)
    assert not _previous_target({"documents": [{**expected, "chapter_id": None}]}, target)
    assert not _previous_target({"documents": [{**expected, "parse_version": uuid4()}]}, target)


def test_ending_cancels_an_inflight_grade_and_preserves_unprocessed_question(
    repository, monkeypatch
):
    app, _ = _mock_app(repository, monkeypatch)
    grading = Event()

    async def feedback(mimo, question, answer):
        grading.set()
        await asyncio.Event().wait()

    monkeypatch.setattr(generation, "feedback", feedback)
    with TestClient(app) as client, ThreadPoolExecutor(max_workers=1) as executor:
        _, record = _plan(client, repository)
        record = _action(client, record, "start")["record"]
        record = _action(client, record, "assessment")["record"]
        question = record["state"]["stages"][0]["assessment"]["questions"][0]
        pending = executor.submit(
            _action, client, record, "answer", question_id=question["id"], text="先筛选", status=409
        )
        assert grading.wait(timeout=8)
        ended = _action(client, record, "end")["record"]
        assert pending.result(timeout=8)["error"]["code"] == "LEARNING_CANCELLED"
        assert ended["status"] == "finished"
        assessment = ended["state"]["stages"][0]["assessment"]
        assert assessment["position"] == 0
        assert assessment["results"] == {}


def test_editing_future_stage_and_confirming_replan_preserve_learning_history(
    repository, monkeypatch
):
    app, _ = _mock_app(repository, monkeypatch)
    with TestClient(app) as client:
        scope, record = _plan(client, repository)
        record = _action(client, record, "start")["record"]
        record = _action(client, record, "assessment")["record"]
        first, future = record["state"]["stages"]
        question = first["assessment"]["questions"][0]
        record = _action(client, record, "answer", question_id=question["id"], text="理解先筛选")[
            "record"
        ]
        for position in range(1, 5):
            step = record["state"]["stages"][0]["assessment"]["questions"][position]
            record = _action(client, record, "skip", question_id=step["id"])["record"]
        record = _action(
            client,
            record,
            "point-self-rating",
            point_id=first["points"][0]["id"],
            rating="unclear",
        )["record"]
        _action(
            client,
            record,
            "propose-stage-edit",
            stage_id=first["id"],
            text="更改已经学过的阶段",
            status=409,
        )
        proposed = _action(
            client,
            record,
            "propose-stage-edit",
            stage_id=future["id"],
            text="用单元格作为分类条件",
        )
        assert proposed["record"] == record
        draft = proposed["stage_draft"]
        assert draft["stage"]["id"] == future["id"]
        assert draft["stage"]["title"] == "按条件单元格汇总"
        revised = _action(client, record, "confirm-stage-edit", draft_id=draft["id"])["record"]
        assert revised["state"]["stages"][0] == record["state"]["stages"][0]
        assert revised["state"]["stages"][1] == draft["stage"]

        replan = _post(client, "plan", {"scope": scope, "baseline": "想继续按类别汇总"})
        assert _post(client, "prepare", {"scope": scope})["active_record"] == revised
        new = _post(client, "confirm", {"draft_id": replan["id"]})
        assert new["id"] != revised["id"]
        assert new["state"]["phase"] == "planned"
        assert _post(client, "prepare", {"scope": scope})["active_record"] == new
        old = client.get(f"/api/v1/learning/records/{revised['id']}").json()
        assert old["status"] == "superseded"
        assert old["state"] == revised["state"]


def test_invalid_quiz_structure_or_sources_do_not_publish_and_allow_retry(repository, monkeypatch):
    real_assessment = generation.assessment
    app, _ = _mock_app(repository, monkeypatch)
    monkeypatch.setattr(generation, "assessment", real_assessment)
    case = "too-few"
    calls = []

    async def retrieval(repo, scope, query):
        return generation.Evidence(
            [
                {
                    **scope["documents"][0],
                    "block_id": str(uuid4()),
                    "display_name": "Excel 入门.md",
                    "locator": {"kind": "markdown", "block": 1, "paragraph": 1},
                    "text": "按类别筛选后求和。",
                }
            ]
        )

    async def request(mimo, instructions, context, evidence):
        return {
            "questions": [
                {
                    "text": f"应用题 {index + 1}",
                    "criterion": "按类别筛选后求和",
                    "basis": "source",
                    "points": [context["points"][0]["id"]],
                    "evidence_id": "E99" if case == "unknown-source" else "E1",
                    "quote": "不在原文的引用" if case == "forged-quote" else "按类别筛选后求和。",
                }
                for index in range(4 if case == "too-few" else 5)
            ]
        }

    async def verify_response(mimo, instructions, payload, **options):
        calls.append(case)
        return {"supported": [case == "valid"] * len(payload["items"])}

    monkeypatch.setattr(generation, "retrieval", retrieval)
    monkeypatch.setattr(generation, "request", request)
    monkeypatch.setattr(generation, "_call_json", verify_response)
    with TestClient(app) as client:
        _, record = _plan(client, repository)
        record = _action(client, record, "start")["record"]
        operation_id = str(uuid4())
        for case in ("too-few", "unknown-source", "forged-quote", "unsupported"):
            reply = _action(client, record, "assessment", operation_id=operation_id, status=502)
            assert reply["error"]["code"] == "LEARNING_INVALID_RESULT"
            unchanged = client.get(f"/api/v1/learning/records/{record['id']}").json()
            assert unchanged == record
            assert "assessment" not in unchanged["state"]["stages"][0]
        case = "valid"
        retry = _action(client, record, "assessment", operation_id=operation_id)["record"]
        assert calls == ["unsupported", "unsupported", "valid"]
        assert retry["revision"] == record["revision"] + 1
        assert retry["state"]["stages"][0]["assessment"]["position"] == 0


def test_deleting_record_during_generation_cancels_and_rejects_late_result(repository, monkeypatch):
    app, _ = _mock_app(repository, monkeypatch)
    original_assessment = generation.assessment
    entered, cancelled = Event(), Event()
    signal = {}

    async def late_assessment(*args):
        release = asyncio.Event()
        signal.update(loop=asyncio.get_running_loop(), release=release)
        entered.set()
        try:
            await release.wait()
        except asyncio.CancelledError:
            cancelled.set()
            await asyncio.wait_for(release.wait(), timeout=10)
        return await original_assessment(*args)

    monkeypatch.setattr(generation, "assessment", late_assessment)
    with TestClient(app) as client, ThreadPoolExecutor(max_workers=1) as executor:
        scope, record = _plan(client, repository)
        record = _action(client, record, "start")["record"]
        operation_id = str(uuid4())
        pending = executor.submit(
            _action, client, record, "assessment", operation_id=operation_id, status=404
        )
        try:
            assert entered.wait(timeout=8)
            path = f"/api/v1/learning/records/{record['id']}"
            assert client.delete(path).status_code == 204
            assert cancelled.wait(timeout=8)
        finally:
            if signal:
                signal["loop"].call_soon_threadsafe(signal["release"].set)
        assert pending.result(timeout=8)["error"]["code"] == "LEARNING_NOT_FOUND"
        assert client.get(path).status_code == 404
        assert _post(client, "prepare", {"scope": scope})["active_record"] is None
        assert client.get("/api/v1/learning/records").json()["total"] == 0
        _action(client, record, "assessment", operation_id=operation_id, status=404)


def test_planning_rejects_semantically_unsupported_reading_with_real_quote(monkeypatch):
    target = {
        "document_id": str(uuid4()),
        "chapter_id": None,
        "document_name": "月度支出.md",
    }
    quote = "SUMIF 按指定类别汇总支出。"
    evidence = generation.Evidence(
        [
            {
                "document_id": target["document_id"],
                "parse_version": str(uuid4()),
                "block_id": str(uuid4()),
                "display_name": "月度支出.md",
                "locator": {"kind": "markdown", "block": 1, "paragraph": 1},
                "text": quote,
            }
        ]
    )
    checks = []

    async def retrieval(*args):
        return evidence

    async def request(*args):
        return {
            "title": "月度支出",
            "stages": [
                {
                    "title": "分类汇总",
                    "goal": "按类别求和",
                    "points": ["SUMIF"],
                    "readings": [
                        {"text": "阅读原文中的利息计算公式", "evidence_id": "E1", "quote": quote}
                    ],
                }
            ],
        }

    async def verify_response(mimo, instructions, payload, **options):
        checks.extend(payload["items"])
        return {"supported": [False]}

    monkeypatch.setattr(generation, "retrieval", retrieval)
    monkeypatch.setattr(generation, "_organization", lambda *args: [])
    monkeypatch.setattr(generation, "request", request)
    monkeypatch.setattr(generation, "_call_json", verify_response)
    with pytest.raises(DemoError) as error:
        asyncio.run(generation.planning(None, None, {}, target, "了解求和", [], None, None))
    assert error.value.code == "LEARNING_INVALID_RESULT"
    assert checks == [
        {"claim": "这段资料讲述了以下阅读内容：阅读原文中的利息计算公式", "quote": quote}
    ]


def test_feedback_verifies_only_source_explanation_and_keeps_personal_evaluation_separate(
    monkeypatch,
):
    source = {"block_id": "原文位置"}
    quote = "SUMIF 的第三个参数是求和区域。"
    first_explanation = "SUMIF 的第三个参数是平均值区域。"
    valid_explanation = "SUMIF 的第三个参数指定求和区域。"
    model_answer = {
        "rating": "部分答对",
        "feedback": "你指出了筛选条件，但没有说出第三个参数。",
        "source_explanation": first_explanation,
    }
    checks = []

    async def request(*args):
        return model_answer

    async def verify_response(mimo, instructions, payload, **options):
        checks.extend(payload["items"])
        return {"supported": [item["claim"] == valid_explanation for item in payload["items"]]}

    monkeypatch.setattr(generation, "request", request)
    monkeypatch.setattr(generation, "_call_json", verify_response)
    question = {
        "text": "解释 SUMIF 的参数。",
        "criterion": "第三个参数是求和区域。",
        "basis": "source",
        "source": source,
        "quote": quote,
    }
    with pytest.raises(DemoError) as error:
        asyncio.run(generation.feedback(None, question, "先筛选"))
    assert error.value.code == "LEARNING_INVALID_RESULT"
    model_answer["source_explanation"] = valid_explanation
    result = asyncio.run(generation.feedback(None, question, "先筛选"))
    assert result["feedback"] == model_answer["feedback"]
    assert result["source_explanation"] == valid_explanation
    assert result["source"] == source
    final = _result_message(result)
    assert final["assistant_text"].splitlines() == [
        f"部分答对。{model_answer['feedback']}",
        f"原文依据：{valid_explanation}",
    ]
    assert final["citations"] == [source]
    general = asyncio.run(generation.feedback(None, {**question, "basis": "general"}, "回答"))
    assert general["source"] is None
    assert not general["source_explanation"]
    assert checks == [
        {"claim": first_explanation, "quote": quote},
        {"claim": valid_explanation, "quote": quote},
    ]


def test_teaching_narrative_keeps_grounded_parts_when_other_citations_fail(monkeypatch):
    doc, version = str(uuid4()), str(uuid4())
    paragraphs = ["SUMIF 按类别筛选。", "总额表有两个列。"]
    evidence = generation.Evidence(
        [
            {
                "document_id": doc,
                "parse_version": version,
                "block_id": str(uuid4()),
                "display_name": "示例.md",
                "locator": {"kind": "markdown", "block": index + 1},
                "text": paragraph,
            }
            for index, paragraph in enumerate(paragraphs)
        ]
    )

    async def retrieval(*args):
        return evidence

    async def request(*args):
        return {
            "parts": [
                {"text": "SUMIF 可按类别筛选。", "evidence_id": "E1", "quote": paragraphs[0]},
                {"text": "总额表有三列。", "evidence_id": "E2", "quote": paragraphs[1]},
                {"text": "虚构出处内容。", "evidence_id": "E9", "quote": paragraphs[1]},
                {"text": "可用少量样例练习。", "evidence_id": "", "quote": ""},
            ]
        }

    async def verify_response(mimo, instructions, payload, **options):
        assert len(payload["items"]) == 2
        return {"supported": [True, False]}

    monkeypatch.setattr(generation, "retrieval", retrieval)
    monkeypatch.setattr(generation, "request", request)
    monkeypatch.setattr(generation, "_call_json", verify_response)
    result = asyncio.run(generation.narrative(None, None, {}, {"goal": "学习 SUMIF"}, "先简讲"))
    assert result["assistant_text"].splitlines() == [
        "SUMIF 可按类别筛选。",
        "补充说明：可用少量样例练习。",
        "部分资料说法缺少可核对的原文依据。",
    ]
    assert len(result["citations"]) == 1
    assert result["citations"][0]["block_id"] == evidence.rows["E1"]["block_id"]


def test_early_summary_failure_can_retry_without_losing_progress(repository, monkeypatch):
    app, _ = _mock_app(repository, monkeypatch)
    attempts = 0

    async def recommendation(mimo, title, progress):
        nonlocal attempts
        attempts += 1
        if attempts == 1:
            raise DemoError("UPSTREAM_UNAVAILABLE", "暂时无法生成建议", 502, True)
        return "下次继续练习分类求和。"

    monkeypatch.setattr(generation, "summary_recommendation", recommendation)
    with TestClient(app) as client:
        _, record = _plan(client, repository)
        record = _action(client, record, "start")["record"]
        record = _action(client, record, "assessment")["record"]
        question = record["state"]["stages"][0]["assessment"]["questions"][0]
        record = _action(client, record, "skip", question_id=question["id"])["record"]
        _action(client, record, "end", status=502)
        saved = client.get(f"/api/v1/learning/records/{record['id']}").json()
        assert saved["status"] == "finished"
        assert saved["state"]["stages"][0]["assessment"]["position"] == 1
        assert saved["state"].get("summary") is None
        completed = _action(client, saved, "summarize")["record"]
        assert completed["state"]["stages"][0]["assessment"]["position"] == 1
        assert completed["state"]["summary"]["next_suggestion"] == "下次继续练习分类求和。"


def test_cross_chat_replanning_excludes_deleted_history_and_old_draft(repository, monkeypatch):
    app, calls = _mock_app(repository, monkeypatch)
    with TestClient(app) as client:
        scope, first = _plan(client, repository)
        draft = _post(client, "plan", {"scope": scope, "baseline": "保留第二次自述"})
        second = _post(client, "confirm", {"draft_id": draft["id"]})
        obsolete = _post(client, "plan", {"scope": scope, "baseline": "保留草稿以验证删除"})
        assert {str(row["id"]) for row in calls[-1][2]} == {first["id"], second["id"]}

        assert client.delete(f"/api/v1/learning/records/{first['id']}").status_code == 204
        from_other_chat = _post(
            client,
            "prepare",
            {"scope": scope, "conversation_id": str(uuid4()), "replan": True},
        )
        assert from_other_chat["active_record"]["id"] == second["id"]
        assert "已经会什么" in from_other_chat["prompt"]
        model_calls = len(calls)
        rejected = _post(
            client,
            "plan",
            {"scope": scope, "draft_id": obsolete["id"], "instruction": "保留原草稿再调整"},
            status=409,
        )
        assert rejected["error"]["code"] == "LEARNING_CONFLICT"
        assert len(calls) == model_calls
        _post(client, "confirm", {"draft_id": obsolete["id"]}, status=409)

        fresh = _post(client, "plan", {"scope": scope, "baseline": "当前正在巩固分类汇总"})
        assert [str(row["id"]) for row in calls[-1][2]] == [second["id"]]
        assert _post(client, "confirm", {"draft_id": fresh["id"]})["id"] == fresh["id"]
        assert client.get(f"/api/v1/learning/records/{first['id']}").status_code == 404


def test_plan_provider_receives_only_confirmed_organization_supported_inside_scope(
    repository, monkeypatch
):
    document, (chapter, within, outside_chapter, outside) = _document(
        repository,
        ("heading", "SUMIF 分类汇总"),
        ("paragraph", "条件区域与求和区域逐行对齐。"),
        ("heading", "动态图表"),
        ("paragraph", "图表图例标明数据类别。"),
    )
    store = OrganizationStore(repository)
    job, owner = _claim(store, document)
    candidates = [
        _item("summary", "summary", "范围内已确认概要", within, chapter=chapter),
        _item("point", "point", "条件区域", within, chapter=chapter),
        _item("next", "point", "求和区域", within, chapter=chapter),
        _item(
            "relation",
            "relation",
            "条件区域是理解求和区域的先修概念",
            within,
            chapter=chapter,
            relation={"type": "prerequisite", "from": "point", "to": "next"},
        ),
        _item("pending", "point", "待审核", within, chapter=chapter),
        _item("rejected", "point", "审核拒绝", within, chapter=chapter),
        _item("different-chapter", "point", "范围外已确认", outside, chapter=outside_chapter),
        _item("unsupported", "point", "修改后无可用支持", within, chapter=chapter),
        _item(
            "mixed",
            "point",
            "同时依赖范围内与范围外原文",
            within,
            chapter=chapter,
            sources=[
                {"block_id": str(within), "claim_indices": [0]},
                {"block_id": str(outside), "claim_indices": [0]},
            ],
        ),
    ]
    store.publish(job, owner, candidates)
    rows = _suggestions(store, document)
    for title in (
        "范围内已确认概要",
        "条件区域",
        "求和区域",
        "条件区域是理解求和区域的先修概念",
        "范围外已确认",
        "同时依赖范围内与范围外原文",
    ):
        store.review(document, rows[title]["id"], {"action": "accept"})
    store.review(document, rows["审核拒绝"]["id"], {"action": "reject"})
    changed = store.review(
        document,
        rows["修改后无可用支持"]["id"],
        {"action": "edit", "body": "新的解释尚未核对原文。"},
    )
    assert changed["status"] == "accepted" and not changed["sources"][0]["supports_content"]

    seen_payloads = []

    async def retrieval(*args):
        return generation.Evidence()

    async def provider(mimo, instructions, payload, **options):
        seen_payloads.append(payload)
        return {
            "title": "分类汇总规划",
            "stages": [
                {
                    "title": "区域逐行对齐",
                    "goal": "核对行数对应关系",
                    "points": ["条件区域", "求和区域"],
                    "readings": [{"text": "补读对齐示例", "evidence_id": "", "quote": ""}],
                }
            ],
        }

    monkeypatch.setattr(generation, "retrieval", retrieval)
    monkeypatch.setattr(generation, "_call_json", provider)
    app = create_app(Settings(_env_file=None))
    app.state.knowledge_service = SimpleNamespace(repository=repository)
    catalog = repository.chapters(document)
    scope = {
        "documents": [
            {
                "document_id": str(document),
                "parse_version": str(catalog["parse_version"]),
                "chapter_id": str(chapter),
            }
        ]
    }
    baseline = "我会总和，还在学习条件区域。"
    with TestClient(app) as client:
        draft = _post(client, "plan", {"scope": scope, "baseline": baseline})
    assert draft["stages"][0]["goal"] == "核对行数对应关系"
    assert len(seen_payloads) == 1
    assert seen_payloads[0]["current_self_report"] == baseline
    assert seen_payloads[0]["target"] == "SUMIF 分类汇总"
    assert {
        (item["kind"], item["title"]) for item in seen_payloads[0]["confirmed_organization"]
    } == {
        ("summary", "范围内已确认概要"),
        ("point", "条件区域"),
        ("point", "求和区域"),
        ("relation", "条件区域是理解求和区域的先修概念"),
    }
