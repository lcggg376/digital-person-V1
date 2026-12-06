"""Persistence for document organization tasks, suggestions and review decisions."""

import hashlib
import json
import re
from collections import defaultdict
from uuid import UUID, uuid4

from psycopg.types.json import Jsonb

from app.knowledge.repository import KnowledgeError

LEASE_SECONDS = 45
KINDS = {"chapter", "summary", "point", "relation", "classification"}
CLASSIFICATION_FIELDS = ("subject", "course", "topic")
RELATION_TYPES = {"prerequisite", "contains", "related"}

_SUGGESTION_CHAPTERS = """ARRAY(
    SELECT DISTINCT c.id FROM organization_scope_suggestions p
    CROSS JOIN LATERAL unnest(p.chapter_ids) AS c(id)
    WHERE p.suggestion_id=s.id ORDER BY c.id
) AS current_chapter_ids"""

_JOB_SUMMARY_COLUMNS = """id, status, chapter_id, message, verified_count, candidate_count,
    total_batches, batches, parse_version"""


def _invalid_result():
    return KnowledgeError(
        "ORGANIZATION_INVALID_RESULT", "整理建议的结构或来源无效，请重试", 502, True
    )


def _classification(value):
    if not isinstance(value, dict) or set(value).difference(CLASSIFICATION_FIELDS):
        raise KnowledgeError("INVALID_METADATA", "分类字段无效", 422)
    if any(not isinstance(text, str) or len(text.strip()) > 100 for text in value.values()):
        raise KnowledgeError("INVALID_METADATA", "分类长度无效", 422)
    return {key: text.strip() for key, text in value.items()}


def _public_document(row):
    return {
        **{key: row[key] for key in ("id", "display_name", "status", "subject", "course", "topic")},
        "deleted": row["deleted_at"] is not None,
    }


def _public_job(row, document, *, include_suggestions=False):
    result = {
        key: row[key]
        for key in ("id", "status", "chapter_id", "message", "verified_count", "candidate_count")
    }
    sources_available = (
        document["deleted_at"] is None and document["active_parse_version"] == row["parse_version"]
    )
    if row["total_batches"] is not None:
        batches = [
            {
                **batch,
                "sources": [
                    {**source, "available": sources_available, "supports_content": False}
                    for source in batch["sources"]
                ],
            }
            for batch in row["batches"]
        ]
        completed = sum(batch["status"] == "completed" for batch in batches)
        result.update(
            parse_version=row["parse_version"],
            total_batches=row["total_batches"],
            completed_batches=completed,
            incomplete_batches=len(batches) - completed,
            batches=batches,
        )
    if include_suggestions and row["result_suggestions"] is not None:
        result["suggestions"] = (
            [
                {
                    **item,
                    "sources": [
                        {
                            **source,
                            "available": sources_available,
                            "supports_content": sources_available and source["supports_content"],
                        }
                        for source in item["sources"]
                    ],
                }
                for item in row["result_suggestions"]
            ]
            if document["deleted_at"] is None
            else []
        )
    return result


def _usable_original_block(document, block):
    return document["format"] != "pdf" or block["kind"] != "heading"


def _public_suggestion(row, document, active_blocks, known_chapters=None):
    item = {
        key: row[key]
        for key in (
            "id",
            "kind",
            "title",
            "body",
            "status",
            "verification_status",
            "classification",
            "relation",
            "personal_note",
        )
    }
    # Active scope assignments come first. An older reviewed assignment survives if
    # the original or confirmed chapter is still visible.
    chapters = list(
        dict.fromkeys([*row["current_chapter_ids"], *(row["reviewed_chapter_ids"] or [])])
    )
    if known_chapters is not None:
        chapters = [chapter for chapter in chapters if chapter in known_chapters]
    item["chapter_ids"] = chapters
    item["chapter_id"] = chapters[0] if chapters else None
    if row["relation"] and "from_title" in row:
        item["relation"] = {
            **row["relation"],
            "from_title": row["from_title"],
            "to_title": row["to_title"],
        }
    has_active_parse = (
        document["deleted_at"] is None and document["active_parse_version"] == row["parse_version"]
    )
    item["sources"] = []
    for source in row["sources"]:
        available = has_active_parse and source["block_id"] in active_blocks
        item["sources"].append(
            {
                **source,
                "available": available,
                "supports_content": available and source["supports_content"],
            }
        )
    return item


def _fingerprint(kind, title, body, sources, classification, relation):
    block_ids = sorted(source["block_id"] for source in sources)
    data = [kind, title, body, block_ids, classification, relation]
    canonical = json.dumps(data, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(canonical.encode()).hexdigest()


class OrganizationStore:
    def __init__(self, repository):
        self.repository = repository

    def _read_scope(self, connection, document, chapter_id):
        if document["status"] != "ready" or not document["active_parse_version"]:
            raise KnowledgeError("SCOPE_INVALID", "资料尚未准备完成，请重新选择", 409)
        blocks = self.repository._blocks(connection, document)
        chapters = self.repository._chapters(blocks, document["format"])
        if chapter_id is not None:
            chapter = next((item for item in chapters if item["id"] == chapter_id), None)
            if not chapter or not chapter["available"]:
                raise KnowledgeError("SCOPE_INVALID", "章节范围已失效，请重新选择", 409)
            blocks = blocks[chapter["start"] : chapter["end"]]
            chapters = [
                item for item in chapters if chapter["start"] <= item["start"] < chapter["end"]
            ]
        if not any(block["kind"] != "heading" and block["text"].strip() for block in blocks):
            raise KnowledgeError("SCOPE_INVALID", "所选范围没有可整理的正文", 409)
        return blocks, chapters

    @staticmethod
    def _expire(connection, job_id=None):
        condition = " AND id=%s" if job_id is not None else ""
        connection.execute(
            """UPDATE organization_jobs SET status='failed',message='整理中断，请主动重试',
               owner=NULL,lease_until=NULL
               WHERE status='running' AND lease_until<=clock_timestamp()"""
            + condition,
            [job_id] if job_id is not None else [],
        )

    def list_documents(self):
        with self.repository.transaction() as connection:
            rows = connection.execute(
                """SELECT d.* FROM documents d WHERE d.deleted_at IS NULL OR EXISTS (
                       SELECT 1 FROM organization_suggestions s
                       WHERE s.document_id=d.id AND s.status='accepted'
                   ) ORDER BY d.deleted_at NULLS FIRST,d.display_name,d.id"""
            ).fetchall()
            return {"items": [_public_document(row) for row in rows]}

    def detail(self, document_id):
        with self.repository.transaction() as connection:
            self._expire(connection)
            document = self.repository._document(connection, document_id, include_deleted=True)
            blocks = []
            if document["status"] == "ready" and document["active_parse_version"]:
                blocks = self.repository._blocks(connection, document)
            chapters = self.repository._chapters(blocks, document["format"])
            active = {str(block["id"]) for block in blocks}
            jobs = connection.execute(
                f"""SELECT {_JOB_SUMMARY_COLUMNS} FROM organization_jobs WHERE document_id=%s
                   ORDER BY created_at DESC,id DESC""",
                [document_id],
            ).fetchall()
            suggestions = connection.execute(
                f"""SELECT s.*,f.title AS from_title,t.title AS to_title,{_SUGGESTION_CHAPTERS}
                   FROM organization_suggestions s
                   LEFT JOIN organization_suggestions f ON f.id=(s.relation->>'from')::uuid
                   LEFT JOIN organization_suggestions t ON t.id=(s.relation->>'to')::uuid
                   WHERE s.document_id=%s AND (s.status='accepted' OR (
                       s.status='pending' AND EXISTS (
                           SELECT 1 FROM organization_scope_suggestions p WHERE p.suggestion_id=s.id
                       )
                   )) ORDER BY s.created_at,s.id""",
                [document_id],
            ).fetchall()
            known_chapters = {chapter["id"] for chapter in chapters} | {
                item["id"] for item in suggestions if item["kind"] == "chapter"
            }
            return {
                "document": _public_document(document),
                "chapters": [self._public_chapter(chapter) for chapter in chapters],
                "jobs": [_public_job(job, document) for job in jobs],
                "suggestions": [
                    _public_suggestion(row, document, active, known_chapters) for row in suggestions
                ],
            }

    def job_status(self, document_id, job_id):
        with self.repository.transaction() as connection:
            document = self.repository._document(connection, document_id, include_deleted=True)
            row = connection.execute(
                "SELECT * FROM organization_jobs WHERE document_id=%s AND id=%s",
                [document_id, job_id],
            ).fetchone()
            if row is None:
                raise KnowledgeError("ORGANIZATION_JOB_NOT_FOUND", "整理任务不存在", 404)
            if row["status"] == "running":
                self._expire(connection, job_id)
                row = connection.execute(
                    "SELECT * FROM organization_jobs WHERE id=%s", [job_id]
                ).fetchone()
            return _public_job(row, document, include_suggestions=True)

    def stop_job(self, document_id, job_id, *, record_change=None):
        with self.repository.transaction() as connection:
            document = self.repository._document(
                connection, document_id, lock=True, include_deleted=True
            )
            row = connection.execute(
                """UPDATE organization_jobs SET status='stopped',message='整理已停止',
                       owner=NULL,lease_until=NULL
                   WHERE document_id=%s AND id=%s AND status IN ('queued','running')
                   RETURNING *""",
                [document_id, job_id],
            ).fetchone()
            if row is not None and record_change is not None:
                record_change(connection, row)
            if row is None:
                row = connection.execute(
                    "SELECT * FROM organization_jobs WHERE document_id=%s AND id=%s",
                    [document_id, job_id],
                ).fetchone()
            if row is None:
                raise KnowledgeError("ORGANIZATION_JOB_NOT_FOUND", "整理任务不存在", 404)
            return _public_job(row, document, include_suggestions=True)

    @staticmethod
    def _public_chapter(chapter):
        return {key: chapter[key] for key in ("id", "title", "level", "available")}

    def enqueue(self, document_id, chapter_id, request_id, *, record_change=None):
        document_id = UUID(str(document_id))
        chapter_id = UUID(str(chapter_id)) if chapter_id is not None else None
        with self.repository.transaction() as connection:
            document = self.repository._document(connection, document_id, lock=True)
            self._expire(connection)
            existing = connection.execute(
                "SELECT * FROM organization_jobs WHERE id=%s", [request_id]
            ).fetchone()
            if existing:
                return self._existing_request(existing, document, chapter_id)
            self._read_scope(connection, document, chapter_id)
            active = connection.execute(
                """SELECT id FROM organization_jobs
                   WHERE document_id=%s AND chapter_id IS NOT DISTINCT FROM %s
                   AND status IN ('queued','running')""",
                [document_id, chapter_id],
            ).fetchone()
            if active:
                raise KnowledgeError("ORGANIZATION_BUSY", "此范围已有整理任务在进行", 409)
            job = connection.execute(
                """INSERT INTO organization_jobs (id,document_id,parse_version,chapter_id)
                   VALUES (%s,%s,%s,%s) ON CONFLICT (id) DO NOTHING RETURNING *""",
                [request_id, document_id, document["active_parse_version"], chapter_id],
            ).fetchone()
            if job is None:
                existing = connection.execute(
                    "SELECT * FROM organization_jobs WHERE id=%s", [request_id]
                ).fetchone()
                return self._existing_request(existing, document, chapter_id)
            if record_change is not None:
                record_change(connection, job)
            return _public_job(job, document)

    @staticmethod
    def _existing_request(job, document, chapter_id):
        if (job["document_id"], job["chapter_id"]) != (document["id"], chapter_id):
            raise KnowledgeError("REQUEST_CONFLICT", "请求标识已用于其他整理范围", 409)
        return _public_job(job, document)

    def claim(self, owner):
        with self.repository.transaction() as connection:
            self._expire(connection)
            return connection.execute(
                """WITH next_job AS (
                       SELECT id FROM organization_jobs WHERE status='queued'
                       ORDER BY created_at,id FOR UPDATE SKIP LOCKED LIMIT 1
                   ) UPDATE organization_jobs j SET status='running',owner=%s,
                       lease_until=clock_timestamp()+make_interval(secs=>%s)
                   FROM next_job WHERE j.id=next_job.id
                   RETURNING j.id,j.document_id,j.chapter_id""",
                [owner, LEASE_SECONDS],
            ).fetchone()

    @staticmethod
    def _lost_job():
        return KnowledgeError("ORGANIZATION_JOB_INACTIVE", "整理任务已结束或资料已失效", 409)

    def _owned_job(self, connection, job_id, owner):
        lookup = connection.execute(
            "SELECT document_id FROM organization_jobs WHERE id=%s", [job_id]
        ).fetchone()
        if not lookup:
            raise self._lost_job()
        document = self.repository._document(
            connection, lookup["document_id"], lock=True, include_deleted=True
        )
        job = connection.execute(
            """SELECT * FROM organization_jobs WHERE id=%s AND owner=%s AND status='running'
               AND lease_until>clock_timestamp() FOR UPDATE""",
            [job_id, owner],
        ).fetchone()
        if (
            not job
            or document["deleted_at"]
            or document["active_parse_version"] != job["parse_version"]
        ):
            raise self._lost_job()
        return job, document

    def read_input(self, job_id, owner):
        with self.repository.transaction() as connection:
            job, document = self._owned_job(connection, job_id, owner)
            blocks, chapters = self._read_scope(connection, document, job["chapter_id"])
            headings = {chapter["start"]: chapter for chapter in chapters if chapter["available"]}
            stack = []
            items = []
            for block in blocks:
                ordinal = block["ordinal"]
                while stack and stack[-1]["end"] <= ordinal:
                    stack.pop()
                if ordinal in headings:
                    stack.append(headings[ordinal])
                if not _usable_original_block(document, block):
                    continue
                items.append(
                    {
                        **{key: block[key] for key in ("id", "text", "locator")},
                        "chapter_id": stack[-1]["id"] if stack else job["chapter_id"],
                    }
                )
            return {
                "blocks": items,
                "chapters": [self._public_chapter(chapter) for chapter in chapters],
                "chapter_id": job["chapter_id"],
            }

    def heartbeat(self, job_id, owner):
        with self.repository.transaction() as connection:
            result = connection.execute(
                """UPDATE organization_jobs
                   SET lease_until=clock_timestamp()+make_interval(secs=>%s)
                   WHERE id=%s AND owner=%s AND status='running'
                   AND lease_until>clock_timestamp()""",
                [LEASE_SECONDS, job_id, owner],
            )
            if result.rowcount == 0:
                raise self._lost_job()
            return True

    def fail(self, job_id, owner, message):
        with self.repository.transaction() as connection:
            _, document = self._owned_job(connection, job_id, owner)
            job = connection.execute(
                """UPDATE organization_jobs
                   SET status='failed',message=%s,owner=NULL,lease_until=NULL
                   WHERE id=%s RETURNING *""",
                [message[:300], job_id],
            ).fetchone()
            return _public_job(job, document)

    def record_batch(self, job_id, owner, batch, *, total_batches):
        with self.repository.transaction() as connection:
            job, document = self._owned_job(connection, job_id, owner)
            if (
                job["chapter_id"] is not None
                or type(total_batches) is not int
                or total_batches < 0
                or job["total_batches"] not in (None, total_batches)
            ):
                raise _invalid_result()
            batches = job["batches"]
            if batch is not None:
                recorded = self._batch_result(connection, job, document, batch, total_batches)
                number = recorded["number"]
                if number <= len(batches):
                    if recorded != batches[number - 1]:
                        raise _invalid_result()
                    return _public_job(job, document)
                if number != len(batches) + 1:
                    raise _invalid_result()
                batches.append(recorded)
            row = connection.execute(
                """UPDATE organization_jobs SET total_batches=%s,batches=%s
                   WHERE id=%s RETURNING *""",
                [total_batches, Jsonb(batches), job_id],
            ).fetchone()
            return _public_job(row, document)

    @staticmethod
    def _batch_result(connection, job, document, batch, total_batches):
        if not isinstance(batch, dict):
            raise _invalid_result()
        number = batch.get("number")
        chapter_number = batch.get("chapter_number")
        status = batch.get("status")
        stage, reason = batch.get("stage"), batch.get("reason")
        sources = batch.get("sources")
        if (
            type(number) is not int
            or not 1 <= number <= total_batches
            or (
                chapter_number is not None
                and (type(chapter_number) is not int or chapter_number < 1)
            )
            or status not in ("completed", "incomplete")
            or not isinstance(sources, list)
            or not sources
            or (
                status == "incomplete"
                and not all(isinstance(value, str) and value.strip() for value in (stage, reason))
            )
        ):
            raise _invalid_result()
        try:
            identities = [UUID(str(source["block_id"])) for source in sources]
        except (KeyError, TypeError, ValueError) as error:
            raise _invalid_result() from error
        rows = connection.execute(
            """SELECT id,locator,kind,length(text) AS text_length FROM document_blocks
               WHERE document_id=%s AND parse_version=%s AND id=ANY(%s)""",
            [job["document_id"], job["parse_version"], identities],
        ).fetchall()
        blocks = {row["id"]: row for row in rows if _usable_original_block(document, row)}
        positions = []
        for source, identity in zip(sources, identities, strict=True):
            if identity not in blocks:
                raise _invalid_result()
            block = blocks[identity]
            position = {"block_id": str(identity), "locator": block["locator"]}
            if "start_offset" in source or "end_offset" in source:
                start, end = source.get("start_offset"), source.get("end_offset")
                if (
                    type(start) is not int
                    or type(end) is not int
                    or not 0 <= start < end <= block["text_length"]
                ):
                    raise _invalid_result()
                position.update(start_offset=start, end_offset=end)
            positions.append(position)
        chapter = batch.get("chapter_id")
        return {
            "number": number,
            "chapter_id": str(chapter) if chapter is not None else None,
            "chapter_number": chapter_number,
            "chapter_title": batch.get("chapter_title"),
            "status": status,
            "stage": stage,
            "reason": reason,
            "sources": positions,
        }

    def publish(self, job_id, owner, suggestions, *, batch_report=None):
        with self.repository.transaction() as connection:
            job, document = self._owned_job(connection, job_id, owner)
            whole_report = batch_report is not None
            if whole_report:
                if not isinstance(batch_report, dict):
                    raise _invalid_result()
                total = batch_report.get("total_batches")
                if (
                    job["chapter_id"] is not None
                    or type(total) is not int
                    or total < 0
                    or job["total_batches"] not in (None, total)
                    or len(job["batches"]) != total
                    or (
                        suggestions
                        and not any(batch["status"] == "completed" for batch in job["batches"])
                    )
                    or any(
                        item.get("verification_status") not in {"verified", "unverified"}
                        for item in suggestions
                    )
                ):
                    raise _invalid_result()
            elif job["total_batches"] is not None:
                raise _invalid_result()
            fingerprints = [item.get("candidate_fingerprint") for item in suggestions]
            if any(value is not None for value in fingerprints):
                if any(
                    not isinstance(value, str) or not re.fullmatch(r"[0-9a-f]{64}", value)
                    for value in fingerprints
                ):
                    raise _invalid_result()
                if len(set(fingerprints)) != len(fingerprints):
                    raise _invalid_result()
            blocks, chapters = self._read_scope(connection, document, job["chapter_id"])
            locations = {
                str(block["id"]): block["locator"]
                for block in blocks
                if _usable_original_block(document, block)
            }
            if whole_report:
                completed_sources = {
                    source["block_id"]
                    for batch in job["batches"]
                    if batch["status"] == "completed"
                    for source in batch["sources"]
                }
                locations = {
                    key: value for key, value in locations.items() if key in completed_sources
                }
            original_chapters = {str(chapter["id"]): chapter["id"] for chapter in chapters}
            if (suggestions or not whole_report) and (
                any(item["kind"] == "chapter" for item in suggestions) == bool(original_chapters)
            ):
                raise _invalid_result()
            scope = [document["id"], str(job["chapter_id"] or "")]
            replace_drafts = not whole_report or (
                suggestions and all(batch["status"] == "completed" for batch in job["batches"])
            )
            if replace_drafts:
                connection.execute(
                    """DELETE FROM organization_scope_suggestions
                       WHERE document_id=%s AND chapter_key=%s""",
                    scope,
                )
            identities = {}
            results_by_key = {}
            chapters_by_suggestion = defaultdict(set)
            priority = {"chapter": 0, "point": 1, "summary": 2, "relation": 3, "classification": 3}
            for item in sorted(suggestions, key=lambda item: priority.get(item["kind"], 4)):
                if item["key"] in identities:
                    raise _invalid_result()
                identity, chapter, result = self._save_candidate(
                    connection,
                    job,
                    item,
                    locations,
                    original_chapters,
                    identities,
                )
                identities[item["key"]] = (
                    item["kind"],
                    identity,
                    item.get("verification_status", "legacy"),
                )
                if whole_report:
                    results_by_key[item["key"]] = result
                assignments = chapters_by_suggestion[identity]
                if chapter is not None:
                    assignments.add(chapter)
            for identity, assignments in chapters_by_suggestion.items():
                connection.execute(
                    """INSERT INTO organization_scope_suggestions
                           (document_id,chapter_key,suggestion_id,chapter_ids)
                       VALUES (%s,%s,%s,%s)
                       ON CONFLICT(document_id,chapter_key,suggestion_id) DO UPDATE SET
                           chapter_ids=ARRAY(SELECT DISTINCT c.id FROM unnest(
                               organization_scope_suggestions.chapter_ids || EXCLUDED.chapter_ids
                           ) AS c(id) ORDER BY c.id)""",
                    [*scope, identity, sorted(assignments)],
                )
            connection.execute(
                """UPDATE organization_suggestions s SET reviewed_chapter_ids=ARRAY(
                       SELECT DISTINCT c.id FROM unnest(
                           s.reviewed_chapter_ids || p.chapter_ids
                       ) AS c(id) ORDER BY c.id
                   )
                   FROM organization_scope_suggestions p
                   WHERE p.document_id=%s AND p.chapter_key=%s AND p.suggestion_id=s.id
                   AND s.status='accepted' AND NOT p.chapter_ids <@ s.reviewed_chapter_ids""",
                scope,
            )
            connection.execute(
                """DELETE FROM organization_suggestions s
                   WHERE s.document_id=%s AND s.status='pending' AND NOT EXISTS (
                       SELECT 1 FROM organization_scope_suggestions p WHERE p.suggestion_id=s.id
                   )""",
                [document["id"]],
            )
            measured = all(
                item.get("verification_status") in {"verified", "unverified"}
                for item in suggestions
            )
            if any("verification_status" in item for item in suggestions) and not measured:
                raise _invalid_result()
            if whole_report:
                # A round keeps separate chapter candidates even when they reuse
                # the same stored review decision.
                distinct_results = {}
                for item in suggestions:
                    result = results_by_key[item["key"]]
                    fingerprint = item.get("candidate_fingerprint") or result["id"]
                    distinct_results[fingerprint] = result
                results = list(distinct_results.values())
                unique_candidates = {
                    key: result["verification_status"] for key, result in distinct_results.items()
                }
            else:
                results = None
                # Chapter jobs still count shared persisted identities once.
                unique_candidates = {
                    identity: status for _, identity, status in identities.values()
                }
            candidate_count = len(unique_candidates) if measured else None
            verified_count = (
                sum(status == "verified" for status in unique_candidates.values())
                if measured
                else None
            )
            if (
                job["chapter_id"] is not None
                and measured
                and (not candidate_count or 5 * verified_count < 4 * candidate_count)
            ):
                raise _invalid_result()
            job = connection.execute(
                """UPDATE organization_jobs SET status='succeeded',owner=NULL,lease_until=NULL,
                       verified_count=%s,candidate_count=%s,total_batches=%s,result_suggestions=%s
                   WHERE id=%s RETURNING *""",
                [
                    verified_count,
                    candidate_count,
                    total if whole_report else None,
                    Jsonb(results) if results is not None else None,
                    job_id,
                ],
            ).fetchone()
            return _public_job(job, document)

    @staticmethod
    def _resolve(identities, key, expected):
        entry = identities.get(key)
        if not entry or entry[0] != expected:
            raise _invalid_result()
        return entry[1]

    def _save_candidate(self, connection, job, item, locations, original_chapters, identities):
        kind = item["kind"]
        verification = item.get("verification_status", "legacy")
        if verification not in {"legacy", "verified", "unverified"}:
            raise _invalid_result()
        if kind not in KINDS or (job["chapter_id"] and kind == "classification"):
            raise _invalid_result()
        chapter = item.get("chapter_id")
        if chapter is not None and kind not in {"chapter", "classification"}:
            chapter = original_chapters.get(str(chapter)) or self._resolve(
                identities, chapter, "chapter"
            )
        elif kind not in {"chapter", "classification"}:
            chapter = job["chapter_id"]
        else:
            chapter = None
        title, body = (
            ("待核对原文", "") if verification == "unverified" else (item["title"], item["body"])
        )
        line_count = len(body.splitlines())
        by_block = {}
        for source in item["sources"]:
            block = str(source["block_id"])
            if block not in locations:
                raise _invalid_result()
            support = source.get("supports_content", verification != "unverified")
            if type(support) is not bool:
                raise _invalid_result()
            support = support and verification != "unverified"
            recorded = by_block.setdefault(
                block,
                {
                    "block_id": block,
                    "locator": locations[block],
                    "supports_content": False,
                },
            )
            recorded["supports_content"] |= support
            claims = source.get("claim_indices", [])
            if not isinstance(claims, list) or any(
                type(index) is not int or not 0 <= index < line_count for index in claims
            ):
                raise _invalid_result()
            if claims and support:
                recorded["claim_indices"] = sorted(
                    {
                        *recorded.get("claim_indices", []),
                        *claims,
                    }
                )
        sources = list(by_block.values())
        if not sources and (
            verification == "unverified" or kind in {"chapter", "summary", "point"}
        ):
            raise _invalid_result()
        source_type = item.get("source_type")
        if source_type is not None:
            if source_type != "endpoint" or kind != "relation" or verification != "unverified":
                raise _invalid_result()
            proposed = item.get("relation")
            if not isinstance(proposed, dict) or proposed.get("type") not in RELATION_TYPES:
                raise _invalid_result()
            first = self._resolve(identities, proposed.get("from"), "point")
            second = self._resolve(identities, proposed.get("to"), "point")
            if first == second:
                raise _invalid_result()
            endpoint_rows = connection.execute(
                "SELECT id,sources FROM organization_suggestions "
                "WHERE id=ANY(%s) AND document_id=%s",
                [[first, second], job["document_id"]],
            ).fetchall()
            endpoint_sources = [
                {source["block_id"] for source in row["sources"]} for row in endpoint_rows
            ]
            actual = {source["block_id"] for source in sources}
            if (
                len(endpoint_sources) != 2
                or any(not actual.intersection(expected) for expected in endpoint_sources)
                or not actual.issubset(set.union(*endpoint_sources))
            ):
                raise _invalid_result()
            for source in sources:
                source["context_type"] = "relation_endpoint"
        classification = None
        if kind == "classification" and verification != "unverified":
            classification = _classification(item["classification"])
        relation = None
        if kind == "relation" and verification != "unverified":
            proposed = item["relation"]
            if any(
                identities.get(proposed[key], (None, None, None))[2] == "unverified"
                for key in ("from", "to")
            ):
                raise _invalid_result()
            first = self._resolve(identities, proposed["from"], "point")
            second = self._resolve(identities, proposed["to"], "point")
            if first == second or proposed["type"] not in RELATION_TYPES:
                raise _invalid_result()
            relation = {"type": proposed["type"], "from": str(first), "to": str(second)}
        digest = _fingerprint(kind, title, body, sources, classification, relation)
        if verification == "unverified":
            original = (
                item.get("candidate_fingerprint") if job["total_batches"] is not None else None
            )
            original = original or f"{job['id']}:{item['key']}"
            digest = hashlib.sha256(f"{digest}:unverified:{original}".encode()).hexdigest()
        row = connection.execute(
            """INSERT INTO organization_suggestions
                  (id,document_id,parse_version,fingerprint,chapter_id,kind,title,body,
                   classification,relation,sources,verification_status)
               VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)
               ON CONFLICT (document_id,fingerprint) DO NOTHING RETURNING id""",
            [
                uuid4(),
                job["document_id"],
                job["parse_version"],
                digest,
                chapter,
                kind,
                title,
                body,
                Jsonb(classification) if classification is not None else None,
                Jsonb(relation) if relation is not None else None,
                Jsonb(sources),
                verification,
            ],
        ).fetchone()
        if row is None:
            row = connection.execute(
                "SELECT id FROM organization_suggestions WHERE document_id=%s AND fingerprint=%s",
                [job["document_id"], digest],
            ).fetchone()
        result = {
            "id": str(row["id"]),
            "kind": kind,
            "title": title,
            "body": body,
            "chapter_id": str(chapter) if chapter is not None else None,
            "verification_status": verification,
            "sources": sources,
            "classification": classification,
            "relation": relation,
        }
        return row["id"], chapter, result

    def review(
        self, document_id, suggestion_id, change, *, record_change=None, project_result=None
    ):
        with self.repository.transaction() as connection:
            document = self.repository._document(connection, document_id, lock=True)
            row = connection.execute(
                f"""SELECT s.*,{_SUGGESTION_CHAPTERS} FROM organization_suggestions s
                   WHERE s.id=%s AND s.document_id=%s
                   AND (s.status!='pending' OR EXISTS (
                       SELECT 1 FROM organization_scope_suggestions p WHERE p.suggestion_id=s.id
                   ))""",
                [suggestion_id, document_id],
            ).fetchone()
            if not row:
                raise KnowledgeError("SUGGESTION_NOT_FOUND", "整理建议不存在或已更新", 404)
            active = {
                str(block["id"])
                for block in connection.execute(
                    "SELECT id FROM document_blocks WHERE document_id=%s AND parse_version=%s",
                    [document_id, document["active_parse_version"]],
                ).fetchall()
            }

            def project(result):
                if project_result is not None:
                    return project_result(connection)
                return _public_suggestion(result, document, active)

            action = change.get("action")
            if action not in {"accept", "edit", "reject"}:
                raise KnowledgeError("INVALID_REVIEW", "审核操作无效", 422)
            if row["verification_status"] == "unverified" and action != "reject":
                raise KnowledgeError(
                    "SUGGESTION_UNVERIFIED", "该内容尚未通过原文核对，不能确认", 409
                )
            if action != "edit" and change.get("relation") is not None:
                raise KnowledgeError("INVALID_REVIEW", "请通过修改后确认来更正知识关系", 422)
            status = "rejected" if action == "reject" else "accepted"
            if row["status"] != "pending":
                if row["status"] == status and action != "edit":
                    return project(row)
                raise KnowledgeError("SUGGESTION_REVIEWED", "此建议已审核，请刷新", 409)
            if action == "edit":
                self._edit(row, change, active)
            if action != "reject" and row["relation"]:
                self._require_accepted_endpoints(connection, document_id, row["relation"])
            if action != "reject" and row["classification"]:
                self.repository._write_metadata(connection, document_id, row["classification"])
            result = connection.execute(
                """UPDATE organization_suggestions SET status=%s,title=%s,body=%s,
                       classification=%s,personal_note=%s,sources=%s,relation=%s,
                       reviewed_chapter_ids=%s WHERE id=%s RETURNING *""",
                [
                    status,
                    row["title"],
                    row["body"],
                    Jsonb(row["classification"]) if row["classification"] is not None else None,
                    row["personal_note"],
                    Jsonb(row["sources"]),
                    Jsonb(row["relation"]) if row["relation"] is not None else None,
                    row["current_chapter_ids"] if status == "accepted" else None,
                    suggestion_id,
                ],
            ).fetchone()
            result["current_chapter_ids"] = row["current_chapter_ids"]
            if record_change is not None:
                record_change(connection, result)
            return project(result)

    @staticmethod
    def _edit(row, change, active):
        previous = {field: row[field] for field in ("title", "body", "classification", "relation")}
        editable_text = ("title", "personal_note")
        if row["kind"] != "classification":
            editable_text += ("body",)
        for field in editable_text:
            if change.get(field) is not None:
                row[field] = change[field]
        if not row["title"].strip() or len(row["title"]) > 240:
            raise KnowledgeError("INVALID_REVIEW", "标题不能为空且不超过 240 字", 422)
        if row["kind"] == "classification" and change.get("classification") is not None:
            fields = _classification(change["classification"])
            row["classification"] = fields
            if fields != previous["classification"]:
                values = (fields.get(field) for field in CLASSIFICATION_FIELDS)
                row["body"] = " / ".join(value for value in values if value)
        if change.get("relation") is not None:
            if row["kind"] != "relation":
                raise KnowledgeError("INVALID_REVIEW", "只有知识关系建议可以修改关系", 422)
            corrected = OrganizationStore._review_relation(change["relation"])
            old_explanation = previous["body"].strip()
            if (
                corrected != previous["relation"]
                and old_explanation
                and row["body"].strip() == old_explanation
            ):
                raise KnowledgeError("INVALID_REVIEW", "更正知识关系后，请更新或清空原说明", 422)
            row["relation"] = corrected
        evidence = change.get("evidence_ids")
        claims_changed = any(
            row[field] != previous[field] for field in ("body", "classification", "relation")
        )
        if evidence is None and row["title"] == previous["title"] and not claims_changed:
            return
        evidence = {str(block) for block in evidence or ()}
        original = {source["block_id"] for source in row["sources"]}
        if not evidence <= original & active:
            raise KnowledgeError("INVALID_REVIEW", "所选原文依据已失效或不在原建议中", 422)
        for source in row["sources"]:
            source["supports_content"] = source["block_id"] in evidence
            if claims_changed:
                source.pop("claim_indices", None)

    @staticmethod
    def _review_relation(proposed):
        invalid = KnowledgeError("INVALID_REVIEW", "知识关系类型或端点无效", 422)
        if not isinstance(proposed, dict) or set(proposed) != {"type", "from", "to"}:
            raise invalid
        kind = proposed["type"]
        if not isinstance(kind, str) or kind not in RELATION_TYPES:
            raise invalid
        try:
            first, second = (UUID(str(proposed[key])) for key in ("from", "to"))
        except ValueError as error:
            raise invalid from error
        if first == second:
            raise invalid
        return {"type": kind, "from": str(first), "to": str(second)}

    @staticmethod
    def _require_accepted_endpoints(connection, document_id, relation):
        endpoints = [UUID(relation["from"]), UUID(relation["to"])]
        count = connection.execute(
            """SELECT count(*) AS found FROM organization_suggestions
               WHERE document_id=%s AND id=ANY(%s) AND kind='point' AND status='accepted'
               AND verification_status != 'unverified'""",
            [document_id, endpoints],
        ).fetchone()["found"]
        if count != 2:
            raise KnowledgeError("RELATION_ENDPOINTS_UNREVIEWED", "请先确认关系两端的知识点", 409)
