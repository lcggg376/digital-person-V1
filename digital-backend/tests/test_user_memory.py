import asyncio
import json
from datetime import UTC, datetime, timedelta
from uuid import uuid4

from psycopg.types.json import Jsonb
from test_knowledge_repository import repository as repository

from app.knowledge.user_memory import LOCAL_USER, MemoryStore, MemoryWorker, recall_requested


class MemoryModel:
    def __init__(self, outputs):
        self.outputs = iter(outputs)
        self.settings = type("Settings", (), {"deepseek_model": "fixture"})()
        self.inputs = []

    async def call(self, request):
        self.inputs.append(json.loads(request["messages"][1]["content"]))
        return {"choices": [{"message": {"content": json.dumps(next(self.outputs))}}]}

    @staticmethod
    def message(response):
        return response["choices"][0]["message"]


def _learning_record(repository):
    document = repository.import_document(uuid4(), "记忆讲义.md", "markdown", 100, "a" * 64)
    record = uuid4()
    with repository.transaction() as connection:
        connection.execute(
            """INSERT INTO learning_records(id,document_id,parse_version,document_name,status,
                   state,workflow,rules_version) VALUES(%s,%s,%s,%s,'active','{}',
                   'whole_document','2.8')""",
            [record, document["id"], uuid4(), "记忆讲义.md"],
        )
    return record


def _finish(repository, record, completed_at):
    results = {
        str(number): {
            "submission_operation_id": str(uuid4()),
            "graded_at": completed_at.isoformat(),
            "answer": f"题目的正式作答{number}",
        }
        for number in range(5)
    }
    with repository.transaction() as connection:
        connection.execute(
            "UPDATE learning_records SET status='finished',state=%s WHERE id=%s",
            [Jsonb({"assessment": {"results": results}}), record],
        )


def test_material_questions_do_not_enter_personal_recall(monkeypatch):
    store = MemoryStore(None)
    monkeypatch.setattr(store, "_search", lambda *args, **kwargs: [])
    material_question = "你还记得这份资料里写的 SUMIF 参数吗？"
    assert store.explicit(LOCAL_USER, material_question) is None
    assert not recall_requested(material_question, scoped=True)
    assert not recall_requested("你还记得 SUMIF 参数吗？", scoped=True)
    assert recall_requested("你还记得我学习公式时喜欢的类比例子吗？", scoped=True)
    assert recall_requested("你还记得我说过这份资料太长吗？", scoped=True)
    assert recall_requested("你还记得吗？", scoped=True)


def test_multiple_qualifying_memories_require_clarification_even_with_unequal_scores(monkeypatch):
    store = MemoryStore(None)
    rows = [
        {
            "id": uuid4(),
            "kind": "quote",
            "body": statement,
            "summarized": False,
            "scope": "",
            "half_life_days": 14,
        }
        for statement in ("我想用 Excel 做汇总练习。", "我想练习用 Excel 汇总销量。")
    ]
    monkeypatch.setattr(store, "_search", lambda *args, **kwargs: rows)

    recall = store.explicit(LOCAL_USER, "你还记得我说过 Excel 汇总练习吗？")

    assert recall is not None
    assert recall.ids == ()
    assert "具体词" in recall.text


def test_worker_filters_processed_records_before_expanding_their_results(repository):
    now = datetime.now(UTC) + timedelta(seconds=1)
    store = MemoryStore(repository, clock=lambda: now)
    processed = _learning_record(repository)
    _finish(repository, processed, now)
    job = store.claim()
    assert job["record_id"] == processed
    assert store.finish(job, [])
    with repository.transaction() as connection:
        connection.execute(
            """UPDATE learning_records SET state=jsonb_set(state,
                   '{assessment,results,0,graded_at}', '"invalid timestamp"') WHERE id=%s""",
            [processed],
        )
    unprocessed = _learning_record(repository)
    _finish(repository, unprocessed, now)

    next_job = store.claim()

    assert next_job["record_id"] == unprocessed
    assert next_job["completed_at"] == now


def test_memory_worker_recovers_completion_and_recalls_only_after_actual_delivery(repository):
    now = datetime.now(UTC) + timedelta(seconds=1)
    clock = [now]
    store = MemoryStore(repository, clock=lambda: clock[0], next_half_life=lambda: 7)
    record = _learning_record(repository)
    quote = "我想用每周销售汇总练习 SUMIF 和 v2.8。"
    turn = str(uuid4())
    assert store.capture(LOCAL_USER, record, turn, quote)
    assert not store.capture(LOCAL_USER, record, turn, "重传的其他内容")
    model = MemoryModel(
        [
            {"memories": [{"source_id": f"turn:{turn}", "kind": "quote", "quote": quote}]},
            {"supported": [0]},
        ]
    )
    worker = MemoryWorker(store, model)
    assert not asyncio.run(worker.run_once())
    _finish(repository, record, now + timedelta(seconds=1))
    clock[0] += timedelta(seconds=2)
    assert not store.capture(LOCAL_USER, record, str(uuid4()), "结束后才说")
    assert asyncio.run(worker.run_once())
    assert not asyncio.run(MemoryWorker(store, model).run_once())
    assert len(model.inputs) == 2
    assert [item.text for item in store.opening(LOCAL_USER, "销售汇总 SUMIF v2.8")] == [quote]
    assert [item.text for item in store.opening(LOCAL_USER, "v2.8")] == [quote]
    assert not store.opening("another-user", "销售汇总 SUMIF")
    clock[0] += timedelta(days=42)
    assert not store.opening(LOCAL_USER, "销售汇总 SUMIF v2.8")
    assert store.explicit(LOCAL_USER, "记得用 SUMIF 汇总每周销售。") is None
    assert not store.explicit(LOCAL_USER, "你还记得吗？").ids
    recalled = store.explicit(LOCAL_USER, "你记得我说过想用每周销售汇总练习 SUMIF 吗？")
    assert len(recalled.ids) == 1
    assert quote in recalled.text
    assert not store.opening(LOCAL_USER, "SUMIF")
    recall_turn = uuid4()
    receipt = store.stage_explicit(LOCAL_USER, recall_turn, recalled.ids[0])
    assert store.stage_explicit(LOCAL_USER, recall_turn, recalled.ids[0]) == receipt
    assert store.stage_explicit(LOCAL_USER, recall_turn, uuid4()) is None
    assert not store.opening(LOCAL_USER, "SUMIF")
    assert not store.confirm_explicit("another-user", receipt)
    assert store.confirm_explicit(LOCAL_USER, receipt)
    assert store.opening(LOCAL_USER, "SUMIF")[0].half_life_days == 7
    clock[0] += timedelta(days=20)
    assert not store.confirm_explicit(LOCAL_USER, receipt)
    assert store.opening(LOCAL_USER, "SUMIF")
    clock[0] += timedelta(days=1)
    assert not store.opening(LOCAL_USER, "SUMIF")


def test_finished_job_reclaims_expired_lease_and_skips_unattributable_memories(repository):
    clock = [datetime.now(UTC) + timedelta(seconds=1)]
    store = MemoryStore(repository, clock=lambda: clock[0])
    old = _learning_record(repository)
    _finish(repository, old, clock[0] - timedelta(days=1))
    assert store.claim() is None
    current = _learning_record(repository)
    quote = "我今后想先看例子再听概念。"
    turn = str(uuid4())
    store.capture(LOCAL_USER, current, turn, quote)
    _finish(repository, current, clock[0])
    expired = store.claim()
    assert expired["record_id"] == current
    assert store.claim() is None
    clock[0] += timedelta(minutes=3)
    source = f"turn:{turn}"
    model = MemoryModel(
        [
            {
                "memories": [
                    {
                        "source_id": source,
                        "quote": quote,
                        "kind": "preference",
                        "text": "用户希望今后先看例子再听概念。",
                        "preference_key": "讲解顺序",
                    },
                    {
                        "source_id": source,
                        "quote": quote,
                        "kind": "feeling",
                        "text": "用户有数学焦虑。",
                    },
                    {"source_id": "missing-source", "quote": quote, "kind": "quote"},
                ]
            },
            {"supported": [0, 1, 2]},
        ]
    )
    assert asyncio.run(MemoryWorker(store, model).run_once())
    assert not store.finish(expired, [], failed=True)
    assert store.claim() is None
    assert [item.text for item in store.opening(LOCAL_USER, "科目")] == [
        "用户希望今后先看例子再听概念。"
    ]
    assert not store.explicit(LOCAL_USER, "记得先保存这句话")


def test_opening_returns_at_most_three_complete_prompt_lines_within_budget(repository):
    clock = [datetime.now(UTC) + timedelta(seconds=1)]
    store = MemoryStore(repository, clock=lambda: clock[0])
    record = _learning_record(repository)
    statements = []
    for index in range(5):
        quote = f"我想学 Excel，但以前觉得{'这个具体需求比较困难' * 9}，这是第{index}种情境。"
        turn = str(uuid4())
        store.capture(LOCAL_USER, record, turn, quote)
        statements.append(
            {
                "source_id": f"turn:{turn}",
                "quote": quote,
                "kind": "feeling",
                "text": f"用户曾说做 Excel 第{index}类练习时，" + "很难理解数据" * 17 + "。",
            }
        )
    _finish(repository, record, clock[0])
    model = MemoryModel([{"memories": statements}, {"supported": list(range(5))}])
    assert asyncio.run(MemoryWorker(store, model).run_once())
    selected = store.opening(LOCAL_USER, "Excel")
    assert len(selected) == 2
    assert len("\n".join(item.prompt_line for item in selected)) <= 300
    assert all(item.text.endswith("。") for item in selected)
    assert not store.explicit(LOCAL_USER, "你记得我说过 Excel 吗？").ids
