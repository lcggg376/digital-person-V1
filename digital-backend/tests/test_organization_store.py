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


def _batch(number, block, *, incomplete=False):
    return {
        "number": number,
        "chapter_number": number,
        "chapter_title": "主题",
        "status": "incomplete" if incomplete else "completed",
        "stage": "生成建议" if incomplete else None,
        "reason": "表述引用了 13 个事实，上限为 12 个" if incomplete else None,
        "sources": [{"block_id": str(block), "start_offset": 0, "end_offset": 4}],
    }


def test_stop_releases_active_scope_and_preserves_reports_and_existing_suggestions(repository):
    store = OrganizationStore(repository)
    document, (chapter, block) = _document(
        repository, ("heading", "主题"), ("paragraph", "原有事实")
    )
    other_document, _ = _document(repository, ("paragraph", "另一份资料"))
    old_job, owner = _claim(store, document)
    previous = _item("previous", "point", "之前的建议", block, chapter=chapter)
    store.publish(old_job, owner, [previous])
    old_results = store.detail(document)["suggestions"]

    queued = uuid4()
    store.enqueue(document, None, queued)
    with pytest.raises(KnowledgeError, match="整理任务不存在"):
        store.stop_job(other_document, queued)
    queued_result = store.stop_job(document, queued)
    assert queued_result["status"] == "stopped"
    assert queued_result["message"] == "整理已停止"
    assert store.stop_job(document, queued) == queued_result
    assert store.enqueue(document, None, queued) == queued_result
    assert store.claim(uuid4()) is None

    running, owner = _claim(store, document)
    batch = _batch(1, block, incomplete=True)
    current = store.record_batch(running, owner, batch, total_batches=2)
    stopped = store.stop_job(document, running)
    assert stopped["status"] == "stopped"
    assert stopped["message"] == "整理已停止"
    assert stopped["batches"] == current["batches"]
    assert stopped["total_batches"] == 2
    assert stopped["incomplete_batches"] == 1
    assert store.job_status(document, running) == stopped
    with repository.transaction() as connection:
        lease = connection.execute(
            "SELECT owner,lease_until FROM organization_jobs WHERE id=%s", [running]
        ).fetchone()
    assert lease == {"owner": None, "lease_until": None}
    with pytest.raises(KnowledgeError, match="已结束"):
        store.read_input(running, owner)
    with pytest.raises(KnowledgeError, match="已结束"):
        store.heartbeat(running, owner)
    with pytest.raises(KnowledgeError, match="已结束"):
        store.record_batch(running, owner, _batch(2, block), total_batches=2)
    with pytest.raises(KnowledgeError, match="已结束"):
        store.publish(running, owner, [previous], batch_report={"total_batches": 2})
    with pytest.raises(KnowledgeError, match="已结束"):
        store.fail(running, owner, "迟到的错误")

    assert store.stop_job(document, old_job)["status"] == "succeeded"
    assert store.detail(document)["suggestions"] == old_results
    failed, owner = _claim(store, document)
    failure = store.fail(failed, owner, "模型请求超时")
    assert store.stop_job(document, failed) == failure
    repository.delete(document)
    after_delete = store.stop_job(document, running)
    assert after_delete["status"] == "stopped"
    assert after_delete["batches"][0]["sources"][0]["available"] is False


def test_stop_migrates_existing_job_status_check(repository):
    store = OrganizationStore(repository)
    document, _ = _document(repository, ("paragraph", "原有事实"))
    job = uuid4()
    store.enqueue(document, None, job)
    with repository.transaction() as connection:
        connection.execute(
            """ALTER TABLE organization_jobs DROP CONSTRAINT organization_jobs_status_check,
               ADD CONSTRAINT organization_jobs_status_check
                   CHECK (status IN ('queued','running','succeeded','failed'))"""
        )
    repository.migrate()
    assert store.stop_job(document, job)["status"] == "stopped"
    repository.migrate()
    assert store.job_status(document, job)["status"] == "stopped"


def test_whole_round_reports_partial_progress_and_counts_below_threshold(repository):
    store = OrganizationStore(repository)
    document, (heading, first, second) = _document(
        repository,
        ("heading", "主题"),
        ("paragraph", "原有事实"),
        ("paragraph", "原文第二段"),
    )
    previous, owner = _claim(store, document)
    shared = _item("existing", "point", "保留人工改写", first, chapter=heading)
    reject = _item("rejected", "point", "不要重审", first, chapter=heading)
    untouched = _item("draft", "point", "保留旧草稿", first, chapter=heading)
    store.publish(previous, owner, [shared, reject, untouched])
    old = _suggestions(store, document)
    edited = store.review(
        document, old["保留人工改写"]["id"], {"action": "edit", "body": "用户自己改写。"}
    )
    store.review(document, old["不要重审"]["id"], {"action": "reject"})

    job, owner = _claim(store, document)
    planned = store.record_batch(job, owner, None, total_batches=2)
    assert planned["total_batches"] == 2
    assert planned["batches"] == []
    store.record_batch(job, owner, _batch(1, first), total_batches=2)
    during = store.job_status(document, job)
    assert during["status"] == "running"
    assert (during["completed_batches"], during["incomplete_batches"]) == (1, 0)
    with pytest.raises(KnowledgeError, match="无效"):
        store.publish(job, owner, [], batch_report={"total_batches": 2})
    failed_batch = _batch(2, second, incomplete=True)
    store.record_batch(job, owner, failed_batch, total_batches=2)
    assert store.record_batch(job, owner, failed_batch, total_batches=2)["incomplete_batches"] == 1

    verified = [
        {**shared, "verification_status": "verified"},
        {**reject, "verification_status": "verified"},
        _item(
            "limit",
            "point",
            "上限容纳",
            first,
            verification_status="verified",
            body="\n".join(["字" * 600] * 12),
            sources=[{"block_id": str(first), "claim_indices": list(range(12))}],
        ),
        *[
            _item(f"v{i}", "point", f"已核验{i}", first, verification_status="verified")
            for i in range(18)
        ],
    ]
    pending = [
        _item(
            f"p{i}",
            "point",
            f"待核对{i}",
            first,
            verification_status="unverified",
            sources=[{"block_id": str(first)}],
        )
        for i in range(9)
    ]
    out_of_batch = _item(
        "invalid", "point", "来自未完成批次", second, verification_status="verified"
    )
    with pytest.raises(KnowledgeError, match="无效"):
        store.publish(job, owner, [*verified, out_of_batch], batch_report={"total_batches": 2})
    store.publish(job, owner, [*verified, *pending], batch_report={"total_batches": 2})
    reopened = OrganizationStore(
        KnowledgeRepository(project_connection(), schema=repository.schema)
    )
    outcome = reopened.job_status(document, job)
    assert outcome["status"] == "succeeded"
    assert (outcome["verified_count"], outcome["candidate_count"]) == (21, 30)
    assert (
        outcome["total_batches"],
        outcome["completed_batches"],
        outcome["incomplete_batches"],
    ) == (
        2,
        1,
        1,
    )
    assert outcome["batches"][1]["reason"] == failed_batch["reason"]
    assert outcome["batches"][1]["sources"] == [
        {
            "block_id": str(second),
            "locator": {"page": 1, "block": 3},
            "start_offset": 0,
            "end_offset": 4,
            "available": True,
            "supports_content": False,
        }
    ]
    assert len(outcome["suggestions"]) == 30
    boundary = next(item for item in outcome["suggestions"] if item["title"] == "上限容纳")
    assert [len(line) for line in boundary["body"].splitlines()] == [600] * 12
    assert boundary["sources"][0]["claim_indices"] == list(range(12))
    assert (
        next(item for item in outcome["suggestions"] if item["id"] == str(edited["id"]))["body"]
        == shared["body"]
    )
    current = _suggestions(reopened, document)
    assert current["保留人工改写"] == edited
    assert current["保留旧草稿"]["id"] == old["保留旧草稿"]["id"]
    assert "不要重审" not in current


def test_whole_round_zero_percent_and_no_candidates_are_distinct(repository):
    store = OrganizationStore(repository)
    document, (heading, block) = _document(
        repository, ("heading", "主题"), ("paragraph", "原有事实")
    )
    previous, owner = _claim(store, document)
    store.publish(previous, owner, [_item("previous", "point", "未处理", block, chapter=heading)])

    empty, owner = _claim(store, document)
    store.record_batch(empty, owner, _batch(1, block, incomplete=True), total_batches=1)
    store.publish(empty, owner, [], batch_report={"total_batches": 1})
    report = store.job_status(document, empty)
    assert (report["verified_count"], report["candidate_count"], report["suggestions"]) == (
        0,
        0,
        [],
    )
    assert "未处理" in _suggestions(store, document)

    pending, owner = _claim(store, document)
    store.record_batch(pending, owner, _batch(1, block), total_batches=1)
    item = _item(
        "u",
        "point",
        "模型结论",
        block,
        verification_status="unverified",
        candidate_fingerprint="a" * 64,
        sources=[{"block_id": str(block)}],
    )
    store.publish(pending, owner, [item], batch_report={"total_batches": 1})
    report = store.job_status(document, pending)
    assert (report["verified_count"], report["candidate_count"]) == (0, 1)
    assert report["suggestions"][0]["title"] == "待核对原文"
    assert report["suggestions"][0]["body"] == ""
    assert report["suggestions"][0]["sources"][0]["supports_content"] is False
    assert set(_suggestions(store, document)) == {"待核对原文"}
    first_id = report["suggestions"][0]["id"]
    store.review(document, first_id, {"action": "reject"})
    again, owner = _claim(store, document)
    store.record_batch(again, owner, _batch(1, block), total_batches=1)
    store.publish(again, owner, [{**item, "key": "new-key"}], batch_report={"total_batches": 1})
    assert store.job_status(document, again)["suggestions"][0]["id"] == first_id
    assert _suggestions(store, document) == {}


def test_record_batch_respects_source_scope_document_version_and_lease(repository):
    store = OrganizationStore(repository)
    document, (source,) = _document(repository, ("paragraph", "原有事实"))
    _, (other_source,) = _document(repository, ("paragraph", "另一份资料"))
    job, owner = _claim(store, document)
    with pytest.raises(KnowledgeError, match="无效"):
        store.record_batch(job, owner, _batch(1, other_source), total_batches=2)
    with pytest.raises(KnowledgeError, match="无效"):
        store.record_batch(job, owner, _batch(2, source), total_batches=2)
    store.record_batch(job, owner, _batch(1, source), total_batches=2)
    with repository.transaction() as connection:
        connection.execute(
            "UPDATE documents SET active_parse_version=%s WHERE id=%s", [uuid4(), document]
        )
    with pytest.raises(KnowledgeError, match="已结束"):
        store.record_batch(job, owner, _batch(2, source), total_batches=2)
    with pytest.raises(KnowledgeError, match="已结束"):
        store.publish(job, owner, [], batch_report={"total_batches": 2})
    report = store.job_status(document, job)
    assert report["batches"][0]["sources"][0]["available"] is False

    with repository.transaction() as connection:
        connection.execute(
            "UPDATE organization_jobs SET lease_until=clock_timestamp() WHERE id=%s", [job]
        )
    with pytest.raises(KnowledgeError, match="已结束"):
        store.record_batch(job, owner, _batch(2, source), total_batches=2)
    report = store.job_status(document, job)
    assert report["status"] == "failed"
    assert report["completed_batches"] == 1
    assert report["candidate_count"] is None


def test_partial_results_guard_unverified_and_keep_original_source(repository):
    store = OrganizationStore(repository)
    document, (heading, block) = _document(
        repository, ("heading", "主题"), ("paragraph", "原有事实")
    )
    job, owner = _claim(store, document, heading)
    items = [
        _item(
            f"v{i}", "point", f"已核验{i}", block, chapter=heading, verification_status="verified"
        )
        for i in range(4)
    ]
    items.append(
        {
            **_item("u", "point", "未经核对的模型结论", block, chapter=heading),
            "body": "未经核对的模型正文",
            "verification_status": "unverified",
            "sources": [{"block_id": str(block), "claim_indices": []}],
        }
    )
    outcome = store.publish(job, owner, items)
    assert (outcome["verified_count"], outcome["candidate_count"]) == (4, 5)
    pending = _suggestions(store, document)["待核对原文"]
    assert pending["verification_status"] == "unverified"
    assert pending["body"] == ""
    assert pending["sources"][0]["available"] is True
    assert pending["sources"][0]["supports_content"] is False
    for action in ("accept", "edit"):
        with pytest.raises(KnowledgeError, match="尚未通过"):
            store.review(document, pending["id"], {"action": action})
    assert store.review(document, pending["id"], {"action": "reject"})["status"] == "rejected"


def test_under_threshold_is_atomic_and_retains_previous_results(repository):
    store = OrganizationStore(repository)
    document, (heading, block) = _document(
        repository, ("heading", "主题"), ("paragraph", "原有事实")
    )
    job, owner = _claim(store, document, heading)
    store.publish(job, owner, [_item("old", "point", "原有结果", block, chapter=heading)])
    job, owner = _claim(store, document, heading)
    items = [
        _item(
            f"v{i}", "point", f"已核验{i}", block, chapter=heading, verification_status="verified"
        )
        for i in range(3)
    ]
    items.extend(
        {
            **_item(f"u{i}", "point", "未经核对", block, chapter=heading),
            "verification_status": "unverified",
            "sources": [{"block_id": str(block)}],
        }
        for i in range(2)
    )
    with pytest.raises(KnowledgeError, match="无效"):
        store.publish(job, owner, items)
    assert "原有结果" in _suggestions(store, document)


def test_unverified_candidates_on_same_source_remain_distinct(repository):
    store = OrganizationStore(repository)
    document, (heading, block) = _document(
        repository, ("heading", "主题"), ("paragraph", "原有事实")
    )
    job, owner = _claim(store, document, heading)
    items = [
        _item(
            f"v{i}", "point", f"已核验{i}", block, chapter=heading, verification_status="verified"
        )
        for i in range(8)
    ]
    items.extend(
        {
            **_item(f"u{i}", "point", "未核对", block, chapter=heading),
            "verification_status": "unverified",
            "sources": [{"block_id": str(block)}],
        }
        for i in range(2)
    )
    outcome = store.publish(job, owner, items)
    assert (outcome["verified_count"], outcome["candidate_count"]) == (8, 10)
    pending = [
        item
        for item in store.detail(document)["suggestions"]
        if item["verification_status"] == "unverified"
    ]
    assert len(pending) == 2


def test_duplicate_verified_candidates_cannot_inflate_pass_rate(repository):
    store = OrganizationStore(repository)
    document, (heading, block) = _document(
        repository, ("heading", "主题"), ("paragraph", "原有事实")
    )
    job, owner = _claim(store, document, heading)
    items = [
        _item(f"v{i}", "point", "重复结论", block, chapter=heading, verification_status="verified")
        for i in range(4)
    ]
    items.append(
        {
            **_item("u", "point", "待核对", block, chapter=heading),
            "verification_status": "unverified",
            "sources": [{"block_id": str(block)}],
        }
    )
    with pytest.raises(KnowledgeError, match="无效"):
        store.publish(job, owner, items)
    assert store.detail(document)["suggestions"] == []


def test_duplicate_candidate_fingerprint_is_rejected_atomically(repository):
    store = OrganizationStore(repository)
    document, (heading, block) = _document(
        repository, ("heading", "主题"), ("paragraph", "原有事实")
    )
    job, owner = _claim(store, document, heading)
    items = [
        _item(
            f"v{i}",
            "point",
            f"结论{i}",
            block,
            chapter=heading,
            verification_status="verified",
            candidate_fingerprint="a" * 64,
        )
        for i in range(2)
    ]
    with pytest.raises(KnowledgeError, match="无效"):
        store.publish(job, owner, items)
    assert store.detail(document)["suggestions"] == []


def test_unverified_relation_endpoint_sources_are_distinctly_marked(repository):
    store = OrganizationStore(repository)
    document, (heading, first, second, unrelated) = _document(
        repository,
        ("heading", "主题"),
        ("paragraph", "原文甲"),
        ("paragraph", "原文乙"),
        ("paragraph", "不相关"),
    )
    job, owner = _claim(store, document, heading)
    points = [
        _item(
            f"p{i}",
            "point",
            f"知识点{i}",
            first if i % 2 == 0 else second,
            chapter=heading,
            verification_status="verified",
        )
        for i in range(4)
    ]
    relation = {
        **_item("r", "relation", "未经证实的关系", first, chapter=heading),
        "verification_status": "unverified",
        "source_type": "endpoint",
        "relation": {"from": "p0", "to": "p1", "type": "related"},
        "sources": [{"block_id": str(first)}, {"block_id": str(second)}],
    }
    result = store.publish(job, owner, [*points, relation])
    assert (result["verified_count"], result["candidate_count"]) == (4, 5)
    found = next(
        item
        for item in store.detail(document)["suggestions"]
        if item["verification_status"] == "unverified"
    )
    assert found["relation"] is None
    assert all(source["context_type"] == "relation_endpoint" for source in found["sources"])
    assert all(source["supports_content"] is False for source in found["sources"])
    with pytest.raises(KnowledgeError, match="尚未通过"):
        store.review(document, found["id"], {"action": "accept"})

    job, owner = _claim(store, document, heading)
    relation["sources"] = [{"block_id": str(first)}, {"block_id": str(unrelated)}]
    with pytest.raises(KnowledgeError, match="无效"):
        store.publish(job, owner, [*points, relation])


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
