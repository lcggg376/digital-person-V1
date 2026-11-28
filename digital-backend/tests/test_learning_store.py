from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Barrier
from uuid import uuid4

import pytest
from psycopg.types.json import Jsonb

from app.knowledge.learning_store import LearningStore
from app.knowledge.repository import KnowledgeError, KnowledgeRepository, project_connection


@pytest.fixture
def repository():
    repository = KnowledgeRepository(project_connection(), schema="knowledge_test_" + uuid4().hex)
    repository.migrate()
    try:
        yield repository
    finally:
        repository.drop_test_schema()


def _scope(repository, *, headings=(), file_format="markdown"):
    filename = "Excel 入门.pdf" if file_format == "pdf" else "Excel 入门.md"
    document = repository.import_document(uuid4(), filename, file_format, 100, "a" * 64)["id"]
    version = uuid4()
    blocks = [*[("heading", title) for title in headings], ("paragraph", "了解如何分类汇总。")]
    identities = [uuid4() for _ in blocks]
    with repository.transaction() as connection:
        connection.execute(
            "UPDATE documents SET status='ready',active_parse_version=%s WHERE id=%s",
            [version, document],
        )
        for ordinal, ((kind, text), identity) in enumerate(zip(blocks, identities, strict=True)):
            connection.execute(
                """INSERT INTO document_blocks
                    (id,document_id,parse_version,ordinal,text,kind,heading_level,locator)
                    VALUES (%s,%s,%s,%s,%s,%s,%s,%s)""",
                [
                    identity,
                    document,
                    version,
                    ordinal,
                    text,
                    kind,
                    1 if kind == "heading" else None,
                    Jsonb({"page": 1, "block": ordinal + 1}),
                ],
            )
    return {"documents": [{"document_id": document, "parse_version": version}]}, identities


def test_object_resolves_by_identity_and_accurate_chapter_boundary(repository):
    store = LearningStore(repository)
    plain, _ = _scope(repository)
    first, (first_heading, _, _) = _scope(repository, headings=("分类汇总", "分类汇总"))
    second, (second_heading, _) = _scope(repository, headings=("分类汇总",))
    pdf, (invalid_heading, _, _) = _scope(
        repository, headings=("第一章", "第二章"), file_format="pdf"
    )
    assert store.resolve_scope(plain)["chapter_id"] is None
    with pytest.raises(KnowledgeError, match="原文章节"):
        store.resolve_scope(first)

    first["documents"][0]["chapter_id"] = first_heading
    second["documents"][0]["chapter_id"] = second_heading
    pdf["documents"][0]["chapter_id"] = invalid_heading
    with pytest.raises(KnowledgeError, match="章节范围已失效"):
        store.resolve_scope(pdf)
    with pytest.raises(KnowledgeError, match="请选择一份"):
        store.resolve_scope({"documents": first["documents"] + second["documents"]})

    record = store.confirm(first, uuid4(), {"target": "分类汇总"})
    assert record["chapter_name"] == "分类汇总"
    assert store.current(second) is None
    assert store.list_records(document_id=second["documents"][0]["document_id"])["total"] == 0
    repository.update_metadata(record["document_id"], {"display_name": "学习讲义.md"})
    assert store.current(first)["id"] == record["id"]
    assert store.get(record["id"])["document_name"] == "学习讲义.md"


def test_confirm_repeat_competing_replan_and_revision_race(repository):
    store = LearningStore(repository)
    scope, _ = _scope(repository)
    plan = {"stages": [{"label": "用 SUMIF"}]}
    first = store.confirm(scope, uuid4(), plan, replaces=None)
    assert store.confirm(scope, first["id"], plan, replaces=None) == first
    with pytest.raises(KnowledgeError, match="已更新"):
        store.confirm(scope, uuid4(), plan, replaces=None)

    state = {"questions": [f"题{i}" for i in range(1, 6)], "answers": [], "index": 0}
    record = store.confirm(scope, uuid4(), state, replaces=first["id"])
    assert store.get(first["id"])["status"] == "superseded"
    assert store.get(first["id"])["state"] == plan
    assert store.current(scope)["id"] == record["id"]

    start = Barrier(2)
    operation = uuid4()

    def submit():
        start.wait(timeout=5)

        def apply(value):
            value["answers"].append({"answer": "等于 42", "feedback": "答对"})
            value["index"] += 1

        return store.mutate(record["id"], record["revision"], operation, apply)

    with ThreadPoolExecutor(max_workers=2) as executor:
        first_submit = executor.submit(submit)
        second_submit = executor.submit(submit)
        assert first_submit.result(timeout=10) == second_submit.result(timeout=10)
    assert store.operation_applied(record["id"], operation)["state"]["index"] == 1
    with pytest.raises(KnowledgeError, match="已更新"):
        store.mutate(record["id"], record["revision"], uuid4(), lambda value: {})

    reopened = LearningStore(KnowledgeRepository(project_connection(), schema=repository.schema))
    saved = reopened.get(record["id"])
    assert saved["state"]["questions"] == state["questions"]
    assert saved["state"]["answers"] == [{"answer": "等于 42", "feedback": "答对"}]
    assert saved["revision"] == record["revision"] + 1


def test_source_deletion_retains_history_and_record_deletion_cannot_resurrect(repository):
    store = LearningStore(repository)
    scope, _ = _scope(repository)
    first = store.confirm(scope, uuid4(), {"summary": "复习精确匹配"})
    current = store.confirm(scope, uuid4(), {"progress": 2}, replaces=first["id"])
    operation = uuid4()
    current = store.mutate(current["id"], current["revision"], operation, lambda value: None)
    assert store.get(current["id"])["source_available"]

    repository.delete(current["document_id"])
    history = store.list_records(document_id=current["document_id"], chapter_id=None)
    assert history["total"] == 2
    assert all(not item["source_available"] for item in history["items"])
    assert store.get(first["id"])["state"]["summary"] == "复习精确匹配"
    with pytest.raises(KnowledgeError, match="资料已失效"):
        store.mutate(current["id"], current["revision"], uuid4(), lambda value: {})
    assert store.mutate(current["id"], 0, operation, lambda value: {})["state"] == {"progress": 2}

    store.delete(current["id"])
    store.delete(current["id"])
    assert store.list_records()["total"] == 1
    assert store.operation_applied(current["id"], operation) is None
    with pytest.raises(KnowledgeError, match="已删除"):
        store.mutate(current["id"], current["revision"], uuid4(), lambda value: {})
    with pytest.raises(KnowledgeError, match="已删除"):
        store.confirm(scope, current["id"], {"progress": 0})
    assert store.get(first["id"])["state"]["summary"] == "复习精确匹配"
    with repository.transaction() as connection:
        deleted = connection.execute(
            "SELECT state,document_id,document_name FROM learning_records WHERE id=%s",
            [current["id"]],
        ).fetchone()
    assert deleted == {"state": {}, "document_id": None, "document_name": None}


def test_recent_learning_record_follows_saved_activity(repository):
    store = LearningStore(repository)
    first_scope, _ = _scope(repository)
    second_scope, _ = _scope(repository)
    first = store.open_whole_document(first_scope, rules_version="2.8")
    second = store.open_whole_document(second_scope, rules_version="2.8")
    store.mutate(first["id"], first["revision"], uuid4(), lambda state: None)
    legacy = store.open_whole_document(first_scope)

    default = store.list_records(workflow="whole_document", rules_version="2.8", limit=1)
    recent = store.list_records(
        workflow="whole_document", rules_version="2.8", limit=1, recent=True
    )
    unfiltered = store.list_records(workflow="whole_document", limit=1, recent=True)
    assert default["items"][0]["id"] == second["id"]
    assert recent["items"][0]["id"] == first["id"]
    assert unfiltered["items"][0]["id"] == legacy["id"]


def test_concurrent_document_opens_resume_the_same_record_per_parse_version(repository):
    store = LearningStore(repository)
    scope, _ = _scope(repository)
    other, _ = _scope(repository)
    simultaneous = Barrier(4)

    def begin(_):
        simultaneous.wait(timeout=10)
        return store.open_whole_document(scope, rules_version="2.8")

    with ThreadPoolExecutor(max_workers=4) as workers:
        results = list(workers.map(begin, range(4)))
    first = results[0]["id"]
    assert all(row["id"] == first and row["state"] == {"phase": "summary"} for row in results)
    assert store.list_records(workflow="whole_document")["total"] == 1
    plan = {"phase": "study", "plan": {"readings": [{"title": "上次的计划"}]}}
    previous = store.mutate(first, 0, uuid4(), lambda _: plan)
    assert store.open_whole_document(scope, rules_version="2.8") == previous
    assert store.open_whole_document(other, rules_version="2.8")["id"] != first
    doc = scope["documents"][0]["document_id"]
    next_version = uuid4()
    with repository.transaction() as connection:
        connection.execute(
            "UPDATE documents SET active_parse_version=%s WHERE id=%s", [next_version, doc]
        )
    with pytest.raises(KnowledgeError, match="已失效"):
        store.open_whole_document(scope, rules_version="2.8")
    updated_scope = {"documents": [{"document_id": doc, "parse_version": next_version}]}
    next_record = store.open_whole_document(updated_scope, rules_version="2.8")
    assert next_record["id"] != first and next_record["state"] == {"phase": "summary"}
    assert store.get(first)["state"] == previous["state"]


def test_deleting_material_clears_hidden_assessment_evidence_in_history_and_replay(repository):
    store = LearningStore(repository)
    scope, (block_id,) = _scope(repository)
    other_scope, _ = _scope(repository)
    target = scope["documents"][0]
    source = {
        "document_id": str(target["document_id"]),
        "parse_version": str(target["parse_version"]),
        "block_id": str(block_id),
        "locator": {"kind": "markdown", "block": 1},
    }
    material_question = {
        "id": "material",
        "text": "怎样分类汇总？",
        "source": source,
        "quote": "资料原文中的句子",
        "criterion": "判分内部使用资料原文中的句子",
    }
    general_question = {
        "id": "general",
        "text": "怎样添加筛选条件？",
        "source": None,
        "quote": "",
        "criterion": "检查是否说明筛选条件",
    }
    result = {"answer": "设置条件后求和。", "feedback": "正确", "source": source}
    assessment = {
        "questions": [material_question, general_question],
        "results": {"material": result},
    }
    state = {"stages": [{"assessment": assessment}, {"title": "待开始"}], "summary": "继续练习"}
    record = store.confirm(scope, uuid4(), state)
    other = store.confirm(other_scope, uuid4(), {"title": "另一份讲义"})
    operation = uuid4()
    record = store.mutate(record["id"], record["revision"], operation, lambda state: None)
    repository.delete(target["document_id"])

    reopened = LearningStore(KnowledgeRepository(project_connection(), schema=repository.schema))
    history = reopened.get(record["id"])
    assert history == reopened.operation_applied(record["id"], operation)
    assert history["revision"] == record["revision"] + 1
    assert not history["source_available"]
    saved = history["state"]["stages"][0]["assessment"]
    assert saved["questions"][0] == {
        "id": "material",
        "text": "怎样分类汇总？",
        "source": source,
    }
    assert saved["questions"][1] == general_question
    assert saved["results"]["material"] == result
    assert history["state"]["summary"] == "继续练习"
    assert reopened.get(other["id"]) == other


def test_additive_migration_rolls_back_without_damaging_legacy_documents(monkeypatch):
    repository = KnowledgeRepository(project_connection(), schema="knowledge_test_" + uuid4().hex)
    schema = Path(__file__).parents[1] / "app/knowledge/schema.sql"
    current_sql = schema.read_text(encoding="utf-8")
    previous_sql, marker, _ = current_sql.partition("CREATE TABLE IF NOT EXISTS learning_records")
    assert marker
    actual_read = Path.read_text

    def migrate_with(text):
        def read_migration(path, *args, **kwargs):
            return text if path == schema else actual_read(path, *args, **kwargs)

        with monkeypatch.context() as patch:
            patch.setattr(Path, "read_text", read_migration)
            repository.migrate()

    try:
        migrate_with(previous_sql)
        scope, _ = _scope(repository)
        document = scope["documents"][0]["document_id"]
        with pytest.raises(KnowledgeError, match="数据库操作未成功"):
            migrate_with(current_sql + "\n SELECT missing_learning_migration_test_function();")
        with repository.transaction() as connection:
            tables = connection.execute("SELECT to_regclass('learning_records') AS name").fetchone()
        assert tables["name"] is None
        assert repository.get_document(document)["status"] == "ready"

        repository.migrate()
        store = LearningStore(repository)
        record = store.confirm(scope, uuid4(), {"plan": "改造旧资料"})
        repository.migrate()
        assert store.get(record["id"]) == record
        assert repository.get_document(document)["display_name"] == "Excel 入门.md"
    finally:
        repository.drop_test_schema()
