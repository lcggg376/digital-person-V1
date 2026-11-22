from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
from uuid import uuid4

import pytest
from psycopg.types.json import Jsonb

from app.knowledge.organization_store import OrganizationStore
from app.knowledge.repository import KnowledgeError, KnowledgeRepository, project_connection


@pytest.fixture
def repository():
    repository = KnowledgeRepository(project_connection(), schema="knowledge_test_" + uuid4().hex)
    repository.migrate()
    try:
        yield repository
    finally:
        repository.drop_test_schema()


def _document(repository, *blocks, file_format="markdown"):
    name = "讲义.pdf" if file_format == "pdf" else "讲义.md"
    identity = repository.import_document(uuid4(), name, file_format, 100, "a" * 64)["id"]
    version = uuid4()
    ids = [uuid4() for _ in blocks]
    with repository.transaction() as connection:
        connection.execute(
            "UPDATE documents SET status='ready',active_parse_version=%s WHERE id=%s",
            [version, identity],
        )
        for ordinal, ((kind, text), block) in enumerate(zip(blocks, ids, strict=True)):
            connection.execute(
                """INSERT INTO document_blocks
                   (id,document_id,parse_version,ordinal,text,kind,heading_level,locator)
                   VALUES (%s,%s,%s,%s,%s,%s,%s,%s)""",
                [
                    block,
                    identity,
                    version,
                    ordinal,
                    text,
                    kind,
                    1 if kind == "heading" else None,
                    Jsonb({"page": 1, "block": ordinal + 1}),
                ],
            )
    return identity, ids


def _item(key, kind, title, block, *, chapter=None, **extra):
    return {
        "key": key,
        "kind": kind,
        "title": title,
        "body": "原文已有据的说明。",
        "chapter_id": str(chapter) if chapter else None,
        "sources": [{"block_id": str(block), "locator": {"page": 99}, "claim_indices": [0]}],
        **extra,
    }


def _claim(store, document, chapter=None):
    request_id, owner = uuid4(), uuid4()
    assert store.enqueue(document, chapter, request_id)["status"] == "queued"
    assert store.enqueue(document, chapter, request_id)["id"] == request_id
    assert store.claim(owner)["id"] == request_id
    return request_id, owner


def _suggestions(store, document):
    return {row["title"]: row for row in store.detail(document)["suggestions"]}


def test_original_heading_scope_identity_and_unreliable_pdf_boundaries(repository):
    store = OrganizationStore(repository)
    document, (first, source, second, _) = _document(
        repository,
        ("heading", "实验概览"),
        ("paragraph", "原文一"),
        ("heading", "实验概览"),
        ("paragraph", "原文二"),
    )
    job, owner = _claim(store, document, first)
    data = store.read_input(job, owner)
    assert [block["id"] for block in data["blocks"]] == [first, source]
    assert [chapter["id"] for chapter in data["chapters"]] == [first]
    assert [chapter["id"] for chapter in store.detail(document)["chapters"]] == [first, second]
    store.publish(job, owner, [_item("p", "point", "原文一", source, chapter=first)])
    job, owner = _claim(store, document, second)
    with pytest.raises(KnowledgeError, match="来源无效"):
        store.publish(job, owner, [_item("p", "point", "错误跨章", source, chapter=second)])
    store.fail(job, owner, "跨章来源")
    assert "原文一" in _suggestions(store, document)

    pdf, (heading, _, source) = _document(
        repository,
        ("heading", "页内两章"),
        ("heading", "第二章"),
        ("paragraph", "原文正文"),
        file_format="pdf",
    )
    assert all(not chapter["available"] for chapter in store.detail(pdf)["chapters"])
    with pytest.raises(KnowledgeError, match="章节范围已失效"):
        store.enqueue(pdf, heading, uuid4())
    job, owner = _claim(store, pdf)
    assert [block["id"] for block in store.read_input(job, owner)["blocks"]] == [source]
    with pytest.raises(KnowledgeError, match="来源无效"):
        store.publish(job, owner, [_item("c", "chapter", "替代章节", source)])
    with pytest.raises(KnowledgeError, match="来源无效"):
        store.publish(job, owner, [_item("p", "point", "书签不能作为原文", heading)])
    store.publish(job, owner, [_item("p", "point", "保留原有章节", source)])


def test_review_generated_chapter_evidence_relation_and_classification(repository):
    store = OrganizationStore(repository)
    document, (first, second) = _document(
        repository,
        ("paragraph", "原文第一部分"),
        ("paragraph", "原文第二部分"),
    )
    repository.update_metadata(document, {"course": "数学", "topic": "保留原主题"})
    job, owner = _claim(store, document)
    candidates = [
        _item("c", "chapter", "原文的主题", first),
        _item("p1", "point", "概念甲", first, chapter="c"),
        _item("p2", "point", "概念乙", second, chapter="c"),
        _item(
            "r",
            "relation",
            "概念甲和乙",
            first,
            chapter="c",
            relation={"type": "prerequisite", "from": "p1", "to": "p2"},
        ),
        _item(
            "r2",
            "relation",
            "概念的关联",
            first,
            chapter="c",
            relation={"type": "related", "from": "p1", "to": "p2"},
        ),
        _item("f", "classification", "建议分类", first, classification={"subject": "新学科"}),
    ]
    store.publish(job, owner, candidates)
    rows = _suggestions(store, document)
    first_point = rows["概念甲"]
    assert first_point["chapter_id"] == rows["原文的主题"]["id"]
    assert first_point["sources"] == [
        {
            "block_id": str(first),
            "locator": {"page": 1, "block": 1},
            "claim_indices": [0],
            "available": True,
            "supports_content": True,
        }
    ]
    relation = rows["概念甲和乙"]
    assert relation["relation"]["from_title"] == "概念甲"
    with pytest.raises(KnowledgeError, match="先确认"):
        store.review(document, relation["id"], {"action": "accept"})
    corrected = {
        "type": "contains",
        "from": rows["概念乙"]["id"],
        "to": first_point["id"],
    }
    with pytest.raises(KnowledgeError, match="先确认"):
        store.review(
            document,
            relation["id"],
            {"action": "edit", "relation": corrected, "body": "根据端点更正说明。"},
        )
    with pytest.raises(KnowledgeError, match="不在原建议"):
        store.review(document, first_point["id"], {"action": "edit", "evidence_ids": [second]})
    edited = store.review(
        document,
        first_point["id"],
        {
            "action": "edit",
            "body": "重新措辞。",
            "personal_note": "个人笔记",
            "evidence_ids": [first],
        },
    )
    assert edited["sources"][0]["supports_content"]
    assert "claim_indices" not in edited["sources"][0]
    edited_second = store.review(
        document,
        rows["概念乙"]["id"],
        {
            "action": "edit",
            "body": "此处修订，待重新核对。",
        },
    )
    assert edited_second["sources"][0]["available"]
    assert not edited_second["sources"][0]["supports_content"]
    with pytest.raises(KnowledgeError, match="修改后确认"):
        store.review(document, relation["id"], {"action": "accept", "relation": corrected})
    with pytest.raises(KnowledgeError, match="端点无效"):
        store.review(
            document,
            relation["id"],
            {"action": "edit", "relation": {**corrected, "from": corrected["to"]}},
        )
    with pytest.raises(KnowledgeError, match="更新或清空原说明"):
        store.review(document, relation["id"], {"action": "edit", "relation": corrected})
    reviewed_relation = store.review(
        document, relation["id"], {"action": "edit", "relation": corrected, "body": ""}
    )
    assert reviewed_relation["relation"] == {
        "type": "contains",
        "from": str(corrected["from"]),
        "to": str(corrected["to"]),
    }
    assert reviewed_relation["body"] == ""
    assert not reviewed_relation["sources"][0]["supports_content"]
    verified_relation = store.review(
        document,
        rows["概念的关联"]["id"],
        {
            "action": "edit",
            "relation": {**corrected, "type": "prerequisite"},
            "body": "先理解概念乙，再学习概念甲。",
            "evidence_ids": [first],
        },
    )
    assert verified_relation["sources"][0]["supports_content"]
    store.review(document, rows["原文的主题"]["id"], {"action": "accept"})
    revised_classification = store.review(
        document,
        rows["建议分类"]["id"],
        {
            "action": "edit",
            "classification": {"course": "新课程"},
        },
    )
    assert repository.list_documents(course="新课程")["total"] == 1
    current = repository.get_document(document)
    assert (current["subject"], current["topic"]) == ("", "保留原主题")
    assert revised_classification["body"] == "新课程"
    assert revised_classification["sources"] == [
        {
            "block_id": str(first),
            "locator": {"page": 1, "block": 1},
            "available": True,
            "supports_content": False,
        }
    ]

    job, owner = _claim(store, document)
    store.publish(job, owner, candidates)
    reopened = OrganizationStore(
        KnowledgeRepository(project_connection(), schema=repository.schema)
    )
    assert _suggestions(reopened, document)["概念甲"]["personal_note"] == "个人笔记"
    kept_relation = _suggestions(reopened, document)["概念甲和乙"]
    assert kept_relation["id"] == relation["id"]
    assert kept_relation["status"] == "accepted"
    assert kept_relation["relation"]["type"] == "contains"
    assert kept_relation["relation"]["from_title"] == "概念乙"
    assert _suggestions(reopened, document)["建议分类"] == revised_classification


@pytest.mark.parametrize("changed", [False, True])
def test_review_classification_preserves_unchanged_or_explicit_support(repository, changed):
    store = OrganizationStore(repository)
    document, (_, source) = _document(
        repository,
        ("heading", "数学讲义"),
        ("paragraph", "《初等数学》课程讨论代数。"),
    )
    job, owner = _claim(store, document)
    store.publish(
        job,
        owner,
        [
            _item(
                "classification",
                "classification",
                "分类",
                source,
                classification={"subject": "数学"},
                body="数学",
            )
        ],
    )
    suggestion = _suggestions(store, document)["分类"]
    review = {"action": "edit", "classification": {"subject": " 数学 "}}
    if changed:
        review.update(
            classification={"course": "初等数学", "subject": "数学"}, evidence_ids=[source]
        )
    result = store.review(document, suggestion["id"], review)
    assert result["body"] == ("数学 / 初等数学" if changed else "数学")
    assert result["sources"][0]["supports_content"]
    assert ("claim_indices" in result["sources"][0]) == (not changed)


def test_rerun_preserves_concurrent_review_decisions_across_scopes(repository):
    store = OrganizationStore(repository)
    document, (chapter, source) = _document(
        repository,
        ("heading", "梯度下降"),
        ("paragraph", "原文正文"),
    )
    shared = _item("p1", "point", "保留人工改写", source, chapter=chapter)
    rejected = _item("p2", "point", "不要重审", source, chapter=chapter)
    draft = _item("p3", "point", "前次草稿", source, chapter=chapter)
    job, owner = _claim(store, document, chapter)
    store.publish(job, owner, [shared, rejected, draft])
    first = _suggestions(store, document)
    store.review(document, first["不要重审"]["id"], {"action": "reject"})

    job, owner = _claim(store, document)
    store.publish(job, owner, [shared, rejected])
    assert _suggestions(store, document)["保留人工改写"]["id"] == first["保留人工改写"]["id"]
    assert "不要重审" not in _suggestions(store, document)

    job, owner = _claim(store, document, chapter)
    store.fail(job, owner, "受控故障")
    assert "前次草稿" in _suggestions(store, document)

    job, owner = _claim(store, document, chapter)
    start = Barrier(2)

    def review():
        start.wait(timeout=5)
        return store.review(
            document,
            first["保留人工改写"]["id"],
            {
                "action": "edit",
                "body": "人工改写后的正文。",
            },
        )

    def publish():
        start.wait(timeout=5)
        return store.publish(job, owner, [shared, rejected])

    with ThreadPoolExecutor(max_workers=2) as pool:
        review_task = pool.submit(review)
        publish_task = pool.submit(publish)
        assert review_task.result(timeout=15)["status"] == "accepted"
        assert publish_task.result(timeout=15)["status"] == "succeeded"
    remaining = _suggestions(store, document)
    assert list(remaining) == ["保留人工改写"]
    assert remaining["保留人工改写"]["body"] == "人工改写后的正文。"


def test_rerun_updates_chapter_assignments_and_retains_confirmed_groups(repository):
    store = OrganizationStore(repository)
    document, (source,) = _document(repository, ("paragraph", "无标题的原文"))
    point = _item("p", "point", "重点", source, chapter="c")
    job, owner = _claim(store, document)
    store.publish(job, owner, [_item("c", "chapter", "旧主题", source), point])
    first = _suggestions(store, document)["重点"]
    store.review(document, first["id"], {"action": "edit", "body": "人工修订。"})

    job, owner = _claim(store, document)
    store.publish(job, owner, [_item("c", "chapter", "新主题", source), point])
    rows = _suggestions(store, document)
    new_chapter = rows["新主题"]["id"]
    assert "旧主题" not in rows
    assert rows["重点"]["chapter_ids"] == [new_chapter]
    assert rows["重点"]["id"] == first["id"]
    assert rows["重点"]["body"] == "人工修订。"
    store.review(document, new_chapter, {"action": "accept"})

    job, owner = _claim(store, document)
    store.publish(job, owner, [_item("c", "chapter", "另一主题", source), point])
    rows = _suggestions(store, document)
    assert set(rows["重点"]["chapter_ids"]) == {new_chapter, rows["另一主题"]["id"]}


def test_migration_restores_legacy_shared_chapter_assignments(repository):
    store = OrganizationStore(repository)
    document, (parent, child, source) = _document(
        repository,
        ("heading", "总章"),
        ("heading", "分节"),
        ("paragraph", "分节正文"),
    )
    with repository.transaction() as connection:
        connection.execute("UPDATE document_blocks SET heading_level=2 WHERE id=%s", [child])
    point = _item("p", "point", "重点", source, chapter=child)
    job, owner = _claim(store, document)
    store.publish(job, owner, [point])
    job, owner = _claim(store, document, parent)
    store.publish(job, owner, [{**point, "chapter_id": str(parent)}])
    suggestion = _suggestions(store, document)["重点"]
    assert set(suggestion["chapter_ids"]) == {parent, child}
    store.review(document, suggestion["id"], {"action": "accept"})
    with repository.transaction() as connection:
        connection.execute("UPDATE organization_scope_suggestions SET chapter_ids=NULL")
        connection.execute("UPDATE organization_suggestions SET reviewed_chapter_ids=NULL")

    repository.migrate()
    job, owner = _claim(store, document, parent)
    store.publish(job, owner, [_item("new", "point", "新重点", source, chapter=parent)])
    rows = _suggestions(store, document)
    assert set(rows["重点"]["chapter_ids"]) == {parent, child}
    assert rows["新重点"]["chapter_ids"] == [parent]


def test_expired_lease_and_deletion_invalidate_queued_and_running_publication(repository):
    store = OrganizationStore(repository)
    document, (chapter, source) = _document(
        repository,
        ("heading", "原有章节"),
        ("paragraph", "原文正文"),
    )
    job, owner = _claim(store, document)
    with repository.transaction() as connection:
        connection.execute(
            "UPDATE organization_jobs SET lease_until=clock_timestamp() WHERE id=%s", [job]
        )
    other_document, _ = _document(repository, ("paragraph", "另一份资料正文"))
    with pytest.raises(KnowledgeError, match="整理任务不存在"):
        store.job_status(other_document, job)
    assert store.job_status(document, job)["status"] == "failed"
    assert store.claim(uuid4()) is None
    assert store.detail(document)["jobs"][0]["status"] == "failed"
    with pytest.raises(KnowledgeError, match="已结束"):
        store.heartbeat(job, owner)

    job, owner = _claim(store, document)
    confirmed = _item("p1", "point", "已确认", source)
    draft = _item("p2", "point", "未处理", source)
    store.publish(job, owner, [confirmed, draft])
    store.review(document, _suggestions(store, document)["已确认"]["id"], {"action": "accept"})
    running, owner = _claim(store, document)
    queued = uuid4()
    store.enqueue(document, chapter, queued)
    repository.delete(document)

    assert store.claim(uuid4()) is None
    with pytest.raises(KnowledgeError, match="已结束"):
        store.publish(running, owner, [confirmed, draft])
    reopened = OrganizationStore(
        KnowledgeRepository(project_connection(), schema=repository.schema)
    )
    assert next(item for item in reopened.list_documents()["items"] if item["id"] == document)[
        "deleted"
    ]
    detail = reopened.detail(document)
    assert [row["title"] for row in detail["suggestions"]] == ["已确认"]
    assert detail["suggestions"][0]["sources"][0]["available"] is False
    assert detail["suggestions"][0]["sources"][0]["supports_content"] is False
    jobs = {job["id"]: job for job in detail["jobs"]}
    assert jobs[running]["status"] == jobs[queued]["status"] == "failed"
