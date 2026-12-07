import asyncio
from types import SimpleNamespace
from uuid import uuid4

import pytest
from psycopg.types.json import Jsonb
from starlette.datastructures import Headers
from test_knowledge_repository import repository as existing_repository

from app.admin.job_store import migrate_jobs
from app.intent_catalog import resolve_candidates
from app.intent_routing import decide
from app.knowledge.learning_store import LearningStore
from app.knowledge.repository import KnowledgeError
from app.learning.catalog import LearningCatalog

repository = existing_repository


def _request(repository):
    state = SimpleNamespace(knowledge_service=SimpleNamespace(repository=repository))
    state.settings = SimpleNamespace(release_origin="http://127.0.0.1:3000")
    return SimpleNamespace(
        app=SimpleNamespace(state=state), headers=Headers({"Host": "127.0.0.1:3000"})
    )


def _material(repository, title, *, ready=True, subject="", course="", tags=()):
    document = repository.import_document(
        uuid4(), title, "markdown", 12, "a" * 64, tags=list(tags)
    )
    identity, version = document["id"], uuid4()
    with repository.transaction() as connection:
        connection.execute(
            """UPDATE documents SET status=%s, active_parse_version=%s, subject=%s, course=%s
               WHERE id=%s""",
            ["ready" if ready else "queued", version if ready else None, subject, course, identity],
        )
    return {"document_id": str(identity), "parse_version": str(version)}


def test_named_candidate_uses_ready_metadata_and_returns_exact_scope(repository):
    expected = _material(repository, "Excel.md", tags=("业务工具",))
    queued = _material(repository, "Excel.docx", ready=False)
    _material(repository, "Excel 学练笔记.md")
    request = _request(repository)

    candidates = resolve_candidates(
        request, "teach.start", "Ｅｘｃｅｌ", {"documents": [queued]}, None, None,
    )

    assert candidates[0]["label"] == "Excel.md"
    assert candidates[0]["scope"] == {"documents": [expected]}
    assert queued["document_id"] not in [candidate["id"] for candidate in candidates]
    assert resolve_candidates(request, "chat.ask_material", "别的资料", None, None, None) == []


def test_same_course_name_produces_separate_subject_scopes(repository):
    first = _material(repository, "化学第一章.md", subject="化学", course="基础")
    second = _material(repository, "化学第二章.md", subject="化学", course="基础")
    third = _material(repository, "天文第一章.md", subject="天文", course="基础")
    _material(repository, "天文第二章.md", subject="天文", course="基础", ready=False)

    choices = resolve_candidates(
        _request(repository), "chat.ask_material", "基础", None, None, None
    )

    assert {choice["label"]: choice["scope"]["documents"] for choice in choices} == {
        "化学 · 基础": [first, second],
        "天文 · 基础": [third],
    }
    assert {choice["label"]: choice["members"] for choice in choices} == {
        "化学 · 基础": ["化学第一章.md", "化学第二章.md"],
        "天文 · 基础": ["天文第一章.md"],
    }


def test_short_transcription_variant_can_match_only_as_a_low_priority_candidate(repository):
    _material(repository, "透视表.md")
    _material(repository, "透示栏.md")
    _material(repository, "透视原理.md")
    request = _request(repository)

    choices = resolve_candidates(request, "chat.ask_material", "透视标", None, None, None)
    assert [choice["label"] for choice in choices] == ["透视表.md"]

    _material(repository, "透视标.md")
    choices = resolve_candidates(request, "chat.ask_material", "透视标", None, None, None)
    assert [choice["label"] for choice in choices] == ["透视标.md", "透视表.md"]


def test_matching_the_current_range_requires_the_named_document(repository):
    appendix = _material(repository, "星漩报告附录.md")
    _material(repository, "星漩报告.md", ready=False)
    _material(repository, "星漩报告附录.pdf", ready=False)
    scope = {"documents": [appendix]}
    request = _request(repository)

    missing = asyncio.run(decide(request, "仅根据《星漩报告》回答", scope=scope))
    assert missing["decision"] == "show_candidates"
    assert missing["target_text"] == "星漩报告"
    assert missing["options"][0]["scope"] == scope

    different_file = asyncio.run(decide(request, "仅根据《星漩报告附录.pdf》回答", scope=scope))
    assert different_file["decision"] == "show_candidates"
    assert different_file["options"][0]["scope"] == scope

    explicit = asyncio.run(decide(request, "请基于《星漩报告附录》回答", scope=scope))
    assert explicit["action"] == "chat.ask_material"
    assert explicit["decision"] == "reply"
    assert explicit["reason_code"] == "scope_matches"


def test_learning_resume_uses_available_existing_record(repository):
    material = _material(repository, "透视表.md")
    scope = {"documents": [material]}
    record = LearningStore(repository).open_whole_document(scope, rules_version="2.8")
    record_id = str(record["id"])

    (candidate,) = resolve_candidates(
        _request(repository), "teach.resume", "透视表", None, None, None,
    )

    assert candidate["record_id"] == record_id
    assert candidate["document_id"] == material["document_id"]


def test_learning_progress_counts_the_same_valid_grades_as_the_library(repository):
    material = _material(repository, "透视表.md")
    scope = {"documents": [material]}
    record = LearningStore(repository).open_whole_document(scope, rules_version="2.8")
    timestamp = "2026-11-25T10:00:00+08:00"
    assessment = {
        "questions": [
            {"id": question} for question in ("valid", "no-timezone", "bad-rating", "incomplete")
        ],
        "results": {
            "valid": {"rating": "答对", "graded_at": timestamp},
            "no-timezone": {"rating": "答错", "graded_at": "2026-11-25T10:00:00"},
            "bad-rating": {"rating": "未知", "graded_at": timestamp},
            "incomplete": None,
            "orphan": {"rating": "答对", "graded_at": timestamp},
        },
    }
    with repository.transaction() as connection:
        connection.execute(
            "UPDATE learning_records SET state=%s WHERE id=%s",
            [Jsonb({"phase": "question", "assessment": assessment}), record["id"]],
        )

    (candidate,) = resolve_candidates(
        _request(repository), "teach.progress", None, scope, None, None,
    )
    (progress,) = LearningCatalog(repository).progress()["items"]

    assert progress["graded_count"] == 1
    assert candidate["detail"] == "作答 · 已评阅 1/5 题"


def test_ingestion_status_uses_actual_readable_task(repository):
    migrate_jobs(repository)
    document = repository.import_document(uuid4(), "练习.md", "markdown", 10, "a" * 64)
    repository.import_document(uuid4(), "课堂笔记.md", "markdown", 10, "b" * 64)
    identity = str(document["job_id"])

    (candidate,) = resolve_candidates(
        _request(repository), "task.status", identity, None, None, "ingestion",
    )

    assert candidate["id"] == identity
    assert candidate["status"] == "queued"
    assert candidate["href"] == f"/admin/jobs/{identity}/show"
    (named,) = resolve_candidates(
        _request(repository), "task.status", "练习", None, None, "ingestion",
    )
    assert named["id"] == identity
    assert resolve_candidates(
        _request(repository), "task.prepare", identity, None, None, "retry",
    ) == []
    untrusted = _request(repository)
    untrusted.headers = Headers({"Host": "unexpected.local:3000"})
    assert resolve_candidates(untrusted, "task.status", identity, None, None, "ingestion") == []


def test_task_lookup_times_out_before_the_default_lock_wait(repository):
    migrate_jobs(repository)
    with repository.transaction() as locker:
        locker.execute("LOCK TABLE admin_jobs IN ACCESS EXCLUSIVE MODE")
        with pytest.raises(KnowledgeError) as failure:
            resolve_candidates(_request(repository), "task.status", None, None, None, None)

    assert failure.value.__cause__.sqlstate == "57014"


def test_chapter_candidate_comes_from_title_metadata_without_matching_body(repository):
    selected = _material(repository, "电子表格.md")
    chapter_id, block_id = uuid4(), uuid4()
    document_id, version = selected["document_id"], selected["parse_version"]
    with repository.transaction() as connection:
        connection.execute(
            """INSERT INTO document_blocks(id,document_id,parse_version,ordinal,text,
                        kind,heading_level,locator) VALUES
                (%s,%s,%s,0,'透视表','heading',1,'{}'),
                (%s,%s,%s,1,'本地正文不参与命名','paragraph',NULL,'{}')""",
            [chapter_id, document_id, version, block_id, document_id, version],
        )

    (chapter,) = resolve_candidates(
        _request(repository), "chat.ask_material", "透视表", None, None, None
    )
    assert chapter["scope"] == {"documents": [{**selected, "chapter_id": str(chapter_id)}]}
    assert resolve_candidates(
        _request(repository), "chat.ask_material", "本地正文不参与命名", None, None, None
    ) == []
