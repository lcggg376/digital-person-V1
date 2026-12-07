"""Resolve conversational targets from local metadata, before evidence retrieval."""

import re
from difflib import SequenceMatcher
from unicodedata import normalize
from uuid import NAMESPACE_URL, UUID, uuid5

from app.admin.deployment import LocalAdminBoundary
from app.knowledge.repository import KnowledgeRepository, project_connection
from app.learning.catalog import ASSESSMENT_QUESTION_COUNT, assessment_distribution

_AVAILABLE = "d.status='ready' AND d.deleted_at IS NULL AND d.active_parse_version IS NOT NULL"
_MATERIAL_EXTENSION = re.compile(r"\.(?:md|markdown|html?|pdf|docx)$")
_METADATA_LIMIT = 1000
_MATERIAL_ACTIONS = {"chat.ask_material", "chat.source", "teach.start", "task.deliver"}
_LEARNING_ACTIONS = {"teach.resume", "teach.progress", "teach.review"}
_KIND_TO_JOB = {
    "import": "knowledge_ingestion",
    "ingestion": "knowledge_ingestion",
    "organization": "knowledge_organization",
    "rebuild": "knowledge_rebuild",
    "evaluation": "overall_evaluation",
}
_JOB_LABELS = {
    "knowledge_ingestion": "资料入库",
    "knowledge_organization": "知识整理",
    "knowledge_rebuild": "索引重建",
    "overall_evaluation": "整体评测",
}
_JOB_STATUSES = {
    "queued": "排队中",
    "running": "执行中",
    "succeeded": "成功",
    "partially_succeeded": "部分成功",
    "failed": "失败",
    "cancelled": "已取消",
}
_LEARNING_PHASES = {
    "summary": "资料摘要",
    "plan": "学习计划",
    "study": "自学",
    "types": "选择题型",
    "question": "作答",
    "feedback": "反馈",
    "results": "考核结果",
}


def _repository(request):
    current = getattr(request.app.state, "knowledge_service", None)
    if current is not None:
        return current.repository
    # The resolver performs a read. Leave initial setup and repair to the library entry points.
    return KnowledgeRepository(project_connection())


def _title_key(value):
    # Keep punctuation and word boundaries when a match can skip confirmation.
    value = normalize("NFKC", value or "").casefold().strip()
    return " ".join(value.split())


def _title_matches(requested, title):
    title = _title_key(title)
    if not _MATERIAL_EXTENSION.search(requested):
        title = _MATERIAL_EXTENSION.sub("", title)
    return requested == title


def _normalized(value):
    return re.sub(r"[\W_]+", "", _MATERIAL_EXTENSION.sub("", _title_key(value)))


def _name_match(target, name):
    name = _normalized(name)
    if not target or not name:
        return 0
    if target == name:
        return 3
    if min(len(target), len(name)) >= 2 and (target in name or name in target):
        return 2
    if (
        3 <= len(target) == len(name) <= 5
        and target[:2] == name[:2]
        and all("\u3400" <= char <= "\u9fff" for char in target + name)
        and sum(left != right for left, right in zip(target[2:], name[2:])) == 1
    ):
        return 1
    if min(len(target), len(name)) >= 4 and 2 * min(len(target), len(name)) >= max(
        len(target), len(name)
    ):
        score = SequenceMatcher(None, target, name, autojunk=False)
        if score.quick_ratio() >= 0.8 and score.ratio() >= 0.8:
            return 1
    return 0


def _scope_item(document, *, chapter_id=None):
    item = {
        "document_id": str(document["id"]),
        "parse_version": str(document["active_parse_version"]),
    }
    if chapter_id is not None:
        item["chapter_id"] = str(chapter_id)
    return item


def _admin_access(request):
    settings = getattr(request.app.state, "settings", None)
    release_origin = getattr(settings, "release_origin", None)
    origin = release_origin or getattr(settings, "admin_api_origin", None)
    if not origin or not hasattr(request.headers, "getlist"):
        return False, False
    # Match the Host check applied to the existing admin read routes.
    same_host = LocalAdminBoundary(None, origin=origin, release=bool(release_origin))._host_allowed(
        request.headers
    )
    return same_host, bool(same_host and release_origin)


def task_center_candidate(request):
    if getattr(request, "app", None) is not None and _admin_access(request)[1]:
        return {"id": "task-center", "label": "打开任务中心", "href": "/admin/jobs"}
    return None


def _document_candidate(document, *, chapter=None):
    item = _scope_item(document, chapter_id=chapter["chapter_id"] if chapter else None)
    label = document["display_name"]
    if chapter:
        label = f"{label} · {chapter['title']}"
    detail = " · ".join(
        filter(None, (document["subject"], document["course"], document["topic"]))
    )
    return {
        "id": str(chapter["chapter_id"] if chapter else document["id"]),
        "label": label,
        "detail": detail,
        "document_id": item["document_id"],
        "scope": {"documents": [item]},
        "href": f"/admin/documents/{item['document_id']}/show",
    }


def _course_candidate(connection, subject, course):
    rows = connection.execute(
        f"""SELECT d.id,d.active_parse_version,d.display_name FROM documents d WHERE {_AVAILABLE}
            AND d.subject=%s AND d.course=%s ORDER BY d.display_name,d.id LIMIT 1001""",
        [subject, course],
    ).fetchall()
    if not 1 <= len(rows) <= 1000:
        return None
    return {
        "id": str(uuid5(NAMESPACE_URL, f"course:{subject}\n{course}")),
        "label": f"{subject} · {course}" if subject else course,
        "detail": f"课程 · {len(rows)} 份资料",
        "members": [row["display_name"] for row in rows],
        "scope": {"documents": [_scope_item(row) for row in rows]},
    }


def _material_candidates(repository, request, action, target, scope):
    options = []
    selected = {str(item["document_id"]) for item in (scope or {}).get("documents", [])}
    target_tokens = _normalized(target)
    requested_title = _title_key(target)
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        connection.execute("SET LOCAL statement_timeout = '400ms'")
        documents = connection.execute(
            f"""SELECT d.id,d.display_name,d.original_name,d.subject,d.course,d.topic,
                       d.tags,d.active_parse_version FROM documents d WHERE {_AVAILABLE}
                ORDER BY (strpos(lower(d.display_name),lower(%s))>0) DESC,
                         d.updated_at DESC,d.id LIMIT %s""",
            [target or "", _METADATA_LIMIT],
        ).fetchall()
        for document in documents:
            score = max(
                4 * _name_match(target_tokens, document["display_name"]),
                3 * _name_match(target_tokens, document["original_name"]),
                *(
                    2 * _name_match(target_tokens, value)
                    for value in [document["subject"], document["topic"], *document["tags"]]
                ),
            )
            if score or not target:
                if not target and selected and str(document["id"]) not in selected:
                    continue
                candidate = _document_candidate(document)
                if requested_title and any(
                    _title_matches(requested_title, document[key])
                    for key in ("display_name", "original_name")
                ):
                    candidate["_exact_target"] = True
                options.append((score, candidate))
        if target_tokens and action in {"chat.ask_material", "chat.source", "task.deliver"}:
            courses = dict.fromkeys(
                (row["subject"], row["course"])
                for row in documents
                if row["course"] and _name_match(target_tokens, row["course"]) == 3
            )
            for subject, course in list(courses)[:3]:
                candidate = _course_candidate(connection, subject, course)
                if candidate:
                    if requested_title == _title_key(course):
                        candidate["_exact_target"] = True
                    options.append((11, candidate))
        if (
            documents
            and target_tokens
            and action in {"chat.ask_material", "chat.source", "task.deliver"}
            and not any(score == 12 for score, _ in options)
        ):
            # PDF outline reliability depends on page text. The existing picker handles
            # those cases after the user opens it. Here only expose known heading metadata.
            by_id = {row["id"]: row for row in documents}
            chapters = connection.execute(
                """SELECT b.document_id,b.id AS chapter_id,b.text AS title
                   FROM document_blocks b JOIN documents d ON d.id=b.document_id
                   WHERE b.kind='heading' AND d.format<>'pdf' AND b.document_id=ANY(%s)
                   AND b.parse_version=d.active_parse_version
                   ORDER BY (strpos(lower(b.text),lower(%s))>0) DESC,
                            d.updated_at DESC, b.ordinal LIMIT %s""",
                [list(by_id), target or "", _METADATA_LIMIT],
            ).fetchall()
            for chapter in chapters:
                score = 3 * _name_match(target_tokens, chapter["title"])
                if score:
                    candidate = _document_candidate(by_id[chapter["document_id"]], chapter=chapter)
                    if requested_title == _title_key(chapter["title"]):
                        candidate["_exact_target"] = True
                    options.append((score, candidate))
    choices = [option for _, option in sorted(options, key=lambda pair: -pair[0])[:3]]
    release_available = _admin_access(request)[1]
    for choice in choices:
        if sum(other["label"] == choice["label"] for other in choices) > 1:
            detail = choice["detail"]
            choice["detail"] = f"{detail} · {choice['id'][-8:]}" if detail else choice["id"][-8:]
        if not release_available:
            choice.pop("href", None)
    return choices


def _learning_candidates(repository, action, target, scope, learning):
    target_tokens = _normalized(target)
    selected = {str(item["document_id"]) for item in (scope or {}).get("documents", [])}
    record = str((learning or {}).get("record_id") or "")
    if target:
        record = target
    with repository.transaction() as connection:
        connection.execute("SET LOCAL statement_timeout = '400ms'")
        rows = connection.execute(
            f"""SELECT r.id,r.document_id,r.revision,r.status,r.state->>'phase' AS phase,
                       r.state->'assessment' AS assessment,
                       COALESCE(d.display_name,r.document_name) AS display_name,
                       ({_AVAILABLE} AND d.active_parse_version=r.parse_version) AS available
                FROM learning_records r LEFT JOIN documents d ON d.id=r.document_id
                WHERE r.workflow='whole_document' AND r.rules_version='2.8'
                  AND r.status IN ('active','finished')
                ORDER BY (r.id::text=%s) DESC,
                         (strpos(lower(COALESCE(d.display_name,r.document_name)),lower(%s))>0)
                             DESC,
                         r.updated_at DESC,r.id LIMIT %s""",
            [record, target or "", _METADATA_LIMIT],
        ).fetchall()
    options = []
    for row in rows:
        identity = str(row["id"])
        document_id = str(row["document_id"])
        score = 4 if record == identity else _name_match(target_tokens, row["display_name"])
        if target and not score:
            continue
        if not target and record and score != 4:
            continue
        if not target and not record and selected and document_id not in selected:
            continue
        if action == "teach.resume" and not row["available"]:
            continue
        graded_count = sum(assessment_distribution(row["assessment"] or {}).values())
        if action == "teach.review" and not graded_count:
            continue
        phase = _LEARNING_PHASES.get(row["phase"], "学习中")
        detail = f"{phase} · 已评阅 {graded_count}/{ASSESSMENT_QUESTION_COUNT} 题"
        if not row["available"]:
            detail += " · 来源不可用"
        options.append(
            (score, {
                "id": identity,
                "record_id": identity,
                "document_id": document_id,
                "revision": row["revision"],
                "label": row["display_name"],
                "detail": detail,
                "status": row["status"],
            })
        )
    return [option for _, option in sorted(options, key=lambda pair: -pair[0])[:3]]


def _uuid(value):
    try:
        return UUID(value) if value else None
    except ValueError:
        return None


def _jobs_candidates(repository, request, target, scope, task_kind):
    from app.admin.job_store import JobStore

    access, release_available = _admin_access(request)
    if not access:
        return []
    task_id = _uuid(target)
    job_type = _KIND_TO_JOB.get(task_kind)
    with repository.transaction() as connection:
        connection.execute("SET LOCAL statement_timeout = '400ms'")
        present = connection.execute(
            "SELECT to_regclass('admin_jobs') IS NOT NULL AS present"
        ).fetchone()["present"]
        if not present:
            if job_type not in (None, "knowledge_ingestion"):
                return []
            jobs = connection.execute(
                """SELECT j.id,'knowledge_ingestion' AS type,
                      CASE j.status WHEN 'ready' THEN 'succeeded'
                          WHEN 'interrupted' THEN 'failed' ELSE j.status END AS status,
                      jsonb_build_object('document_id',j.document_id) AS target,
                      j.status IN ('failed','interrupted')
                          AND d.status IN ('failed','queued','running') AS can_retry
                   FROM ingestion_jobs j JOIN documents d ON d.id=j.document_id
                   WHERE d.deleted_at IS NULL AND (%s::uuid IS NULL OR j.id=%s)
                   ORDER BY j.created_at DESC,j.id LIMIT 100""",
                [task_id, task_id],
            ).fetchall()
    if present:
        jobs = JobStore(repository).list(
            page=1, per_page=100, sort="created_at", order="DESC",
            ids=[task_id] if task_id else None, job_type=job_type,
            statement_timeout_ms=400,
        )["items"]
    jobs = [
        row for row in jobs
        if row["type"] in _JOB_LABELS and (task_kind != "retry" or row["can_retry"])
    ]
    selected = {str(item["document_id"]) for item in (scope or {}).get("documents", [])}
    document_ids = {
        identity
        for job in jobs
        for value in _job_documents(job["target"])
        if (identity := _uuid(value))
    }
    with repository.transaction() as connection:
        connection.execute("SET LOCAL statement_timeout = '400ms'")
        documents = {
            str(row["id"]): row["display_name"]
            for row in connection.execute(
                "SELECT id,display_name FROM documents WHERE id=ANY(%s) AND deleted_at IS NULL",
                [list(document_ids)],
            ).fetchall()
        }
    options = []
    target_tokens = _normalized(target)
    for job in jobs:
        job_id = str(job["id"])
        document_ids = _job_documents(job["target"])
        names = [documents[doc] for doc in document_ids if doc in documents]
        title = _JOB_LABELS[job["type"]]
        score = max([_name_match(target_tokens, name) for name in (title, *names)])
        if target and not task_id and not score:
            continue
        if not target and selected and job["type"] != "overall_evaluation" and not (
            selected.intersection(document_ids)
        ):
            continue
        candidate = {
            "id": job_id,
            "label": f"{title} · {'、'.join(names[:2])}" if names else title,
            "detail": f"{_JOB_STATUSES.get(job['status'], job['status'])} · {job_id[:8]}",
            "status": job["status"],
        }
        if release_available:
            candidate["href"] = f"/admin/jobs/{job_id}/show"
        if len(document_ids) == 1:
            candidate["document_id"] = document_ids[0]
        options.append((score, candidate))
    return [option for _, option in sorted(options, key=lambda pair: -pair[0])[:3]]


def _job_documents(target):
    if target.get("document_id"):
        return [str(target["document_id"])]
    return [str(value) for value in target.get("document_ids", [])]


def resolve_candidates(request, action: str, target: str | None, scope: dict | None,
                       learning: dict | None, task_kind: str | None) -> list[dict]:
    if action in _MATERIAL_ACTIONS or (
        action == "task.prepare" and task_kind in {"rebuild", "organization"}
    ):
        return _material_candidates(_repository(request), request, action, target, scope)
    if action in _LEARNING_ACTIONS:
        return _learning_candidates(_repository(request), action, target, scope, learning)
    if action == "task.status" or (action == "task.prepare" and task_kind == "retry"):
        return _jobs_candidates(_repository(request), request, target, scope, task_kind)
    return []
