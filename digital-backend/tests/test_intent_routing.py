import asyncio
from time import perf_counter
from uuid import UUID, uuid4

import pytest
from fastapi.testclient import TestClient
from test_demo import wav_bytes
from test_realtime import command

from app.core.config import Settings
from app.intent_routing import classify, decide
from app.main import create_app
from app.realtime import HEADER


def test_text_route_keeps_explicit_learning_target(monkeypatch):
    seen = []

    def candidates(request, action, target, scope, learning, task_kind):
        seen.append((action, target))
        return [{"id": "new", "label": "Excel 样例"}]

    monkeypatch.setattr("app.intent_routing.resolve_candidates", candidates)
    with TestClient(create_app(Settings())) as client:
        result = client.post("/api/v1/chat/intent", json={
            "user_text": "小七，麻烦带我学一下 Excel 样例",
        }).json()

    assert seen == [("teach.start", "Excel 样例")]
    assert result["decision"] == "show_candidates"
    assert result["options"] == [{"id": "new", "label": "Excel 样例"}]


def test_quoted_and_negated_commands_do_not_open_assessment():
    assert classify("说说『带我学习』是什么意思")["action"] == "chat.explain"
    result = classify("先别考我，给我讲讲这段", learning={"record_id": "lesson"})
    assert (result["action"], result["decision"]) == ("teach.ask", "open_entry")


@pytest.mark.parametrize("text", [
    '把"重建索引"翻译成英文',
    "帮我整理一下资料，但我不想重建索引",
    "我们不重建这份资料的索引",
    "同事说可以重建索引，但我不想重建索引",
])
def test_quoted_or_declined_rebuild_stays_in_conversation(text):
    result = classify(text)
    assert result["route"] == "chat"
    assert result["decision"] == "reply"


@pytest.mark.parametrize(("text", "kind", "target"), [
    ("导入《评测规划.md》", "ingestion", "评测规划.md"),
    ("重建《失败重试设计手册》的索引", "rebuild", "失败重试设计手册"),
    ("查《存储索引规范.md》的导入任务进度", "ingestion", "存储索引规范.md"),
    ("重建这份资料的索引，但我不想重建《旧资料》的索引", "rebuild", None),
])
def test_task_kind_and_target_come_from_the_affirmative_request(text, kind, target):
    result = classify(text)
    assert result["constraints"]["task_kind"] == kind
    assert result["target_text"] == target


@pytest.mark.parametrize("text", [
    "这次不用查资料，直接解释一下",
    "这轮不查资料",
    "本轮不引用我导入的资料",
    "不用资料，直接答",
])
def test_explicit_no_materials_only_overrides_this_turn(text):
    scope = {"documents": [{"document_id": "scope"}]}
    result = classify(text, scope=scope)
    assert result["constraints"]["source_mode"] == "general_only"
    assert result["decision"] == "reply"
    assert scope == {"documents": [{"document_id": "scope"}]}


def test_general_only_http_reply_omits_scoped_history():
    app = create_app(Settings(_env_file=None))

    async def chat(question, history):
        assert question == "这轮不查资料"
        assert history == []
        return "本轮使用普通问答。"

    app.state.text_model.chat = chat
    with TestClient(app) as client:
        response = client.post("/api/v1/chat/respond", json={
            "conversation_id": str(uuid4()),
            "turn_id": str(uuid4()),
            "user_text": "这轮不查资料",
            "scope": {"documents": [{"document_id": "previous"}]},
            "history": [{"role": "assistant", "content": "前一轮资料内容"}],
            "source_mode": "general_only",
        })
    assert response.status_code == 200
    assert response.json()["assistant_text"] == "本轮使用普通问答。"


@pytest.mark.parametrize(("text", "target", "material_only"), [
    ("请按 B.txt 回答", "B.txt", False),
    ("请以星漩报告回答", "星漩报告", False),
    ("仅按《新项目》回答", "新项目", True),
    ("请基于《星漩报告》回答", "星漩报告", False),
    ("请基于星漩报告回答", "星漩报告", False),
    ("请基于星漩报告，列出结论", "星漩报告", False),
    ('请基于"星漩报告"回答', "星漩报告", False),
    ("用《星漩报告》回答", "星漩报告", False),
    ("请使用《星漩报告》回答", "星漩报告", False),
    ("请用 B.md 回答", "B.md", False),
])
def test_explicit_title_with_no_material_keyword_requires_selection(text, target, material_only):
    result = classify(text, scope={"documents": [{"document_id": "scope"}]})
    assert result["action"] == "chat.ask_material"
    assert result["decision"] == "show_candidates"
    assert result["target_text"] == target
    assert (result["constraints"].get("source_mode") == "material_only") is material_only


@pytest.mark.parametrize("text", [
    "请按步骤回答",
    "以 Markdown 回答",
    "以中文回答",
    "用中文回答",
    "用 Python 写出该函数",
])
def test_reply_style_is_not_a_named_source(text):
    assert classify(text)["action"] == "chat.explain"


@pytest.mark.parametrize("prefix", ["按", "基于", "用"])
def test_named_file_in_a_deliverable_requires_its_scope(prefix):
    scope = {"documents": [{"document_id": "old"}]}
    result = classify(f"{prefix} B.md 做对照表", scope=scope)
    assert result["action"] == "task.deliver"
    assert result["decision"] == "show_candidates"
    assert result["target_text"] == "B.md"


def test_candidate_lookup_timeout_has_safe_result(monkeypatch):
    import time

    def candidates(*args):
        time.sleep(0.025)
        return [{"id": "late", "label": "迟到"}]

    monkeypatch.setattr("app.intent_routing.resolve_candidates", candidates)
    result = asyncio.run(decide(None, "按我的概念手册回答", timeout=0.005))
    assert result["decision"] == "ask"
    assert result["reason_code"] == "intent_timeout"
    assert not result.get("options")


def test_named_part_of_scope_requires_confirmation(monkeypatch):
    part = {"document_id": "a", "parse_version": "v"}
    scope = {"documents": [part, {"document_id": "b", "parse_version": "v"}]}
    monkeypatch.setattr(
        "app.intent_routing.resolve_candidates",
        lambda *args: [{"id": "a", "label": "概念手册", "scope": {"documents": [part]}}],
    )
    result = asyncio.run(decide(None, "按我的概念手册回答", scope=scope))
    assert result["decision"] == "show_candidates"
    assert result["options"][0]["scope"]["documents"] == [part]


def test_fuzzy_match_to_current_scope_still_requires_confirmation(monkeypatch):
    scope = {"documents": [{"document_id": "a", "parse_version": "v"}]}
    monkeypatch.setattr("app.intent_routing.resolve_candidates", lambda *args: [
        {"id": "a", "label": "星漩报告附录", "scope": scope, "_exact_target": False},
    ])
    result = asyncio.run(decide(None, "请仅依据《星漩报告》回答", scope=scope))
    assert result["decision"] == "show_candidates"
    assert result["options"] == [{"id": "a", "label": "星漩报告附录", "scope": scope}]


def test_ordered_task_waits_until_the_requested_material_is_confirmed(monkeypatch):
    prior = {"documents": [{"document_id": "a", "parse_version": "1"}]}
    requested = {"documents": [{"document_id": "b", "parse_version": "1"}]}

    def candidates(request, action, target, scope, learning, task_kind):
        if action == "task.deliver":
            return [{"id": "b", "label": "新资料", "scope": requested, "_exact_target": True}]
        assert scope == requested, "The follow-up lookup must wait for the new scope"
        return [{"id": "b", "label": "新资料", "scope": requested}]

    monkeypatch.setattr("app.intent_routing.resolve_candidates", candidates)
    first = asyncio.run(decide(None, "先按《新资料》做对照表，再重建这份资料的索引", scope=prior))
    assert first["decision"] == "show_candidates"
    continuation = first["next"]
    assert continuation["reason_code"] == "after_scope_selection"
    assert "options" not in continuation
    second = asyncio.run(decide(None, continuation["reply_text"], scope=requested))
    assert second["decision"] == "preview"
    assert second["entity"]["id"] == "b"


@pytest.mark.parametrize("cancelled", ["然后别重建索引", "再不要重建索引"])
def test_ordered_delivery_keeps_first_action_after_declining_rebuild(cancelled):
    result = classify(f"先帮我做一份清单，{cancelled}")
    assert result["action"] == "task.deliver"
    assert result["decision"] == "reply"
    assert result["reply_text"] == "帮我做一份清单"
    assert "next" not in result


def test_missing_task_target_prompts_user_to_supply_it(monkeypatch):
    monkeypatch.setattr("app.intent_routing.resolve_candidates", lambda *args: [])
    result = asyncio.run(decide(None, "重建《不存在的资料》的索引"))
    assert result["decision"] == "ask"
    assert result["reason_code"] == "no_task_target"
    assert result["target_text"] == "不存在的资料"
    assert "资料名称" in result["message"]


def test_resume_uses_paused_record_only_for_contextual_reference(monkeypatch):
    paused = uuid4()
    seen = []

    def candidates(request, action, target, scope, learning, task_kind):
        seen.append((action, target, learning))
        return [{"id": "matching", "record_id": str(paused), "revision": 3}]

    monkeypatch.setattr("app.intent_routing.resolve_candidates", candidates)
    with TestClient(create_app(Settings(_env_file=None))) as client:
        for text in ("接着刚才学", "继续学习《另一本手册》", "恢复学习", "我学到哪了"):
            result = client.post("/api/v1/chat/intent", json={
                "user_text": text, "paused_record_id": str(paused),
            }).json()
            assert result["decision"] == "open_entry"
            assert result["entity"]["revision"] == 3
    assert seen == [
        ("teach.resume", None, {"record_id": paused}),
        ("teach.resume", "另一本手册", None),
        ("teach.resume", None, None),
        ("teach.progress", None, None),
    ]

    monkeypatch.setattr("app.intent_routing.resolve_candidates", lambda *args: [])
    missing = asyncio.run(decide(None, "接着学", paused_record_id=paused))
    assert missing["decision"] == "ask"
    assert missing["reason_code"] == "no_resumable_learning"


@pytest.mark.parametrize("capabilities,event", [
    (["guided_learning"], "learning.requested"),
    (["guided_learning", "intent_routing"], "intent.result"),
])
def test_voice_only_emits_new_decision_when_negotiated(monkeypatch, capabilities, event):
    text = "带我学 Excel 样例"
    app = create_app(Settings(_env_file=None))
    monkeypatch.setattr(
        "app.intent_routing.resolve_candidates",
        lambda *args: [{"id": "excel", "label": "Excel 样例"}],
    )

    class Endpoint:
        def push(self, data):
            return "end", b"audio"

    async def transcribe(_):
        return text

    async def unexpected_chat(*args):
        raise AssertionError("候选尚未确认，不应调用模型")

    app.state.voice_factory = Endpoint
    app.state.mimo.transcribe = transcribe
    app.state.text_model.chat = unexpected_chat
    conversation, turn = str(uuid4()), str(uuid4())
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation, capabilities=capabilities))
        ready = socket.receive_json()
        assert ready["payload"]["capabilities"] == capabilities
        socket.send_json(command("voice.start", conversation, ready["session_id"], turn, 2))
        assert socket.receive_json()["event"] == "capture.resume"
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + bytes(1024))
        events = [socket.receive_json() for _ in range(5)]
        assert [value["event"] for value in events] == [
            "vad.speech_end", "turn.input_committed", "capture.pause", event, "turn.completed",
        ]
        if event == "intent.result":
            http = client.post("/api/v1/chat/intent", json={"user_text": text}).json()
            assert events[3]["payload"] == {"text": text, **http}


def test_model_advice_has_no_submission_or_unknown_identifier():
    calls = []

    async def bad_model(prompt, payload):
        calls.append(payload)
        return {"action": "task.prepare", "target_text": "invented", "entity": "invented"}

    result = asyncio.run(decide(None, "课程已经走了多少？", model=bad_model))
    assert len(calls) == 1
    assert result["action"] not in {"task.prepare", "teach.answer"}


def test_learning_voice_timeout_emits_retry_instead_of_retrieving(monkeypatch):
    app = create_app(Settings(_env_file=None, intent_model_enabled=True))

    class Endpoint:
        def push(self, data):
            return "end", b"audio"

    async def transcribe(_):
        return "课程已经走了多少"

    async def slow_model(*args):
        await asyncio.sleep(1)

    async def quick_budget(*args, **kwargs):
        return await decide(*args, **kwargs, timeout=0.005)

    async def unexpected_service(*args):
        pytest.fail("语音判定超时不应调用学习问答")

    monkeypatch.setattr("app.realtime.decide", quick_budget)
    monkeypatch.setattr("app.learning.api.learning_service_for", unexpected_service)
    app.state.voice_factory = Endpoint
    app.state.mimo.transcribe = transcribe
    app.state.text_model.complete_intent = slow_model
    conversation, turn = str(uuid4()), str(uuid4())
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation, capabilities=["intent_routing"]))
        ready = socket.receive_json()
        socket.send_json(command(
            "voice.start", conversation, ready["session_id"], turn, 2,
            learning={"record_id": str(uuid4()), "revision": 0},
        ))
        assert socket.receive_json()["event"] == "capture.resume"
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + bytes(1024))
        events = [socket.receive_json() for _ in range(5)]
        assert events[-2]["event"] == "intent.result"
        assert events[-2]["payload"]["decision"] == "ask"
        assert events[-2]["payload"]["reason_code"] == "intent_timeout"
        assert events[-1]["event"] == "turn.completed"


def test_general_only_voice_reply_omits_learning_history():
    app = create_app(Settings(_env_file=None))
    text = "这次不用查资料，直接解释一下"

    class Endpoint:
        def push(self, data):
            return "end", b"audio"

    async def transcribe(_):
        return text

    async def chat(question, history):
        assert question == text
        assert history == []
        return "这是普通对话。"

    async def synthesize(_text):
        return wav_bytes()

    app.state.voice_factory = Endpoint
    app.state.mimo.transcribe = transcribe
    app.state.mimo.synthesize = synthesize
    app.state.text_model.chat = chat
    conversation, turn = str(uuid4()), str(uuid4())
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation, capabilities=["intent_routing"]))
        ready = socket.receive_json()
        socket.send_json(command(
            "voice.start", conversation, ready["session_id"], turn, 2,
            learning={"record_id": str(uuid4()), "revision": 0},
            history=[{"role": "assistant", "content": "此前的资料内容"}],
        ))
        assert socket.receive_json()["event"] == "capture.resume"
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + bytes(1024))
        events = [socket.receive_json() for _ in range(5)]
        assert events[-1]["event"] == "llm.done"
        assert events[-1]["payload"] == {"text": "这是普通对话。", "source_mode": "general_only"}


def test_task_preview_timeout_does_not_drop_first_reply(monkeypatch):
    import time

    def candidates(*args):
        time.sleep(0.025)
        return []

    monkeypatch.setattr("app.intent_routing.resolve_candidates", candidates)
    text = "先帮我做一份操作清单，再重建这份资料的索引"
    result = asyncio.run(decide(None, text, timeout=0.005))
    assert result["action"] == "task.deliver"
    assert result["decision"] == "reply"
    assert result["next"]["reason_code"] == "intent_timeout"
    assert result["next"]["decision"] == "ask"


def test_rebuild_reference_with_two_targets_waits_for_selection(monkeypatch):
    monkeypatch.setattr("app.intent_routing.resolve_candidates", lambda *args: [
        {"id": "a", "label": "样例"}, {"id": "b", "label": "样例"},
    ])
    result = asyncio.run(decide(None, "重建那个"))
    assert result["action"] == "task.prepare"
    assert result["constraints"]["task_kind"] == "rebuild"
    assert result["decision"] == "show_candidates"
    assert {option["id"] for option in result["options"]} == {"a", "b"}


@pytest.mark.parametrize("capabilities", [[], ["intent_routing"]])
def test_voice_intent_reply_preserves_first_audio(capabilities):
    app = create_app(Settings(_env_file=None))

    class Endpoint:
        def push(self, data):
            return "end", b"audio"

    async def transcribe(_):
        return "透视表是什么意思"

    async def chat(question, history):
        assert question == "透视表是什么意思"
        return "用于汇总和分析数据。"

    async def synthesize(text):
        assert text == "用于汇总和分析数据。"
        return wav_bytes()

    app.state.voice_factory = Endpoint
    app.state.mimo.transcribe = transcribe
    app.state.mimo.synthesize = synthesize
    app.state.text_model.chat = chat
    conversation, turn = str(uuid4()), str(uuid4())
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation, capabilities=capabilities))
        ready = socket.receive_json()
        socket.send_json(command("voice.start", conversation, ready["session_id"], turn, 2))
        assert socket.receive_json()["event"] == "capture.resume"
        start = perf_counter()
        socket.send_bytes(HEADER.pack(b"DP01", UUID(turn).bytes, 0, 0, 1024) + bytes(1024))
        events = [socket.receive_json() for _ in range(6)]
        assert events[-2]["event"] == "llm.done"
        assert events[-1]["event"] == "tts.segment_start"
        assert socket.receive_bytes().startswith(b"DP01")
        print(f"controlled first voice bytes: {1000 * (perf_counter() - start):.1f}ms "
              f"(shared routing={bool(capabilities)})")
