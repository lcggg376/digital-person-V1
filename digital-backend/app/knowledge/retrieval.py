"""Scope-first vector, BM25 and reciprocal-rank fusion retrieval."""

import json
from collections import Counter
from itertools import zip_longest
from uuid import UUID, uuid4

import numpy as np

from app.knowledge.embedding import DIMENSIONS, MODEL_ID, MODEL_REVISION
from app.knowledge.lexical import query_terms, tokenize
from app.knowledge.repository import KnowledgeError
from app.knowledge.sources import source_statuses

_RRF_K = 60


def search_hybrid(repository, query, vector, scope, *, mode="hybrid", limit=12):
    if mode not in {"vector", "keyword", "hybrid"} or not 1 <= limit <= 100:
        raise KnowledgeError("INVALID_SEARCH", "检索方式或结果数量无效", 422)
    encoded = None
    if mode != "keyword":
        values = np.asarray(vector, dtype=np.float32)
        if (
            values.shape != (DIMENSIONS,)
            or not np.isfinite(values).all()
            or not np.isclose(np.linalg.norm(values), 1, atol=0.001)
        ):
            raise KnowledgeError("INVALID_EMBEDDING", "查询向量维度或数值无效", 422)
        encoded = json.dumps(values.tolist())
    terms = list(Counter(query_terms(query)))
    candidate_limit = max(limit * 4, 48)
    with repository.transaction() as connection:
        # Vector ranking, lexical ranking, source expansion and scope metadata
        # must describe the same committed index generation.
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        bounds = repository._scope_bounds(connection, scope)
        positions, originals, chapter_paths, allowed = {}, {}, {}, []
        for document, blocks, start, end in bounds:
            paragraph_count = 0
            chapters = [
                chapter
                for chapter in repository._chapters(blocks, document["format"])
                if chapter["available"]
            ]
            chapter_index, active_chapters = 0, []
            for index, block in enumerate(blocks):
                locator = dict(block["locator"])
                if block["kind"] == "paragraph" and document["format"] != "pdf":
                    paragraph_count += 1
                    locator["paragraph"] = locator.get("paragraph") or paragraph_count
                positions[block["id"]] = locator
                while active_chapters and active_chapters[-1]["end"] <= index:
                    active_chapters.pop()
                while chapter_index < len(chapters) and chapters[chapter_index]["start"] == index:
                    active_chapters.append(chapters[chapter_index])
                    chapter_index += 1
                chapter_paths[block["id"]] = [chapter["title"] for chapter in active_chapters]
                if start <= index < end:
                    allowed.append(block["id"])
                    originals[block["id"]] = block
        if not allowed:
            return []
        # Reject an entire chunk if any source lies outside the selected scope.
        # This prevents a merged chunk from leaking a neighbouring chapter.
        scoped = """SELECT c.id,c.document_id,c.block_id,c.parse_version,c.text,
                 c.start_offset,c.end_offset,c.embedding,c.token_count,d.format,d.display_name,d.course
                 FROM document_chunks c JOIN documents d ON d.id=c.document_id
                 WHERE d.deleted_at IS NULL AND d.status='ready'
                 AND d.active_parse_version=c.parse_version
                 AND c.model_id=%s AND c.model_revision=%s
                 AND EXISTS (SELECT 1 FROM document_chunk_sources s WHERE s.chunk_id=c.id)
                 AND EXISTS (SELECT 1 FROM document_chunk_sources s
                             JOIN document_blocks b ON b.id=s.block_id
                             WHERE s.chunk_id=c.id AND (d.format <> 'pdf' OR b.kind <> 'heading'))
                 AND NOT EXISTS (SELECT 1 FROM document_chunk_sources s
                                 WHERE s.chunk_id=c.id AND NOT (s.block_id=ANY(%s::uuid[])))"""
        args = [MODEL_ID, MODEL_REVISION, allowed]
        rankings = []
        if encoded is not None:
            rows = connection.execute(
                f"WITH scoped AS ({scoped}) SELECT id, 1-(embedding<=>%s::vector) AS score "
                "FROM scoped ORDER BY embedding<=>%s::vector, id LIMIT %s",
                [*args, encoded, encoded, candidate_limit],
            ).fetchall()
            rankings.append(rows)
        if mode != "vector" and terms:
            rows = connection.execute(
                f"""WITH scoped AS ({scoped}), stats AS (
                    SELECT count(*)::float8 AS n, avg(token_count)::float8 AS avg_len FROM scoped
                ), term_stats AS (
                    SELECT t.term, count(*)::float8 AS df FROM document_chunk_terms t
                    JOIN scoped s ON s.id=t.chunk_id WHERE t.term=ANY(%s::text[]) GROUP BY t.term
                )
                SELECT s.id, sum(ln(1+(stats.n-ts.df+0.5)/(ts.df+0.5)) *
                    ((t.frequency*2.2)/(t.frequency+1.2*(0.25+0.75*s.token_count/
                    greatest(stats.avg_len,1))))) AS score
                FROM scoped s JOIN document_chunk_terms t ON t.chunk_id=s.id
                JOIN term_stats ts ON ts.term=t.term CROSS JOIN stats
                WHERE t.term=ANY(%s::text[]) GROUP BY s.id ORDER BY score DESC,s.id LIMIT %s""",
                [*args, terms, terms, candidate_limit],
            ).fetchall()
            rankings.append(rows)
        if not rankings:
            return []
        scores = Counter()
        for ranking in rankings:
            for rank, row in enumerate(ranking, 1):
                scores[row["id"]] += (
                    1 / (_RRF_K + rank) if mode == "hybrid" else float(row["score"])
                )
        chosen = sorted(scores, key=lambda identity: (-scores[identity], str(identity)))[:limit]
        if not chosen:
            return []
        sources = connection.execute(
            f"""WITH scoped AS ({scoped}) SELECT s.id,s.document_id,s.parse_version,
                s.text AS chunk_text,
                s.format,s.display_name,s.course,b.kind,b.ordinal AS paragraph_order,
                src.block_id,src.start_offset,src.end_offset,
                src.chunk_start,src.chunk_end,src.ordinal
                FROM scoped s JOIN document_chunk_sources src ON src.chunk_id=s.id
                JOIN document_blocks b ON b.id=src.block_id
                WHERE s.id=ANY(%s::uuid[])
                ORDER BY src.ordinal""",
            [*args, chosen],
        ).fetchall()
        by_chunk, invalid_chunks = {}, set()
        for row in sources:
            original = originals[row["block_id"]]
            block_text, chunk_text = original["text"], row.pop("chunk_text")
            block_start, block_end = row["start_offset"], row["end_offset"]
            chunk_start, chunk_end = row.pop("chunk_start"), row.pop("chunk_end")
            if (
                original["document_id"] != row["document_id"]
                or original["parse_version"] != row["parse_version"]
                or not 0 <= block_start < block_end <= len(block_text)
                or not 0 <= chunk_start < chunk_end <= len(chunk_text)
                or block_text[block_start:block_end] != chunk_text[chunk_start:chunk_end]
            ):
                invalid_chunks.add(row["id"])
                continue
            if row["format"] == "pdf" and row["kind"] == "heading":
                continue
            row["text"] = block_text[block_start:block_end]
            row["locator"] = positions[row["block_id"]]
            row["chapter_path"] = chapter_paths[row["block_id"]]
            row["score"] = scores[row["id"]]
            by_chunk.setdefault(row["id"], []).append(row)
        # A short section may contain many original blocks. Keep the section's
        # retrieval rank but put its most query-relevant source first, and
        # interleave sections so one long section cannot consume all evidence.
        for rows in by_chunk.values():
            rows.sort(
                key=lambda row: (
                    -len(set(tokenize(row["text"])) & set(terms)),
                    row["ordinal"],
                )
            )
            for row in rows:
                row.pop("ordinal")
        result = [
            row
            for batch in zip_longest(
                *(
                    by_chunk.get(identity, [])
                    for identity in chosen
                    if identity not in invalid_chunks
                )
            )
            for row in batch
            if row is not None
        ]
    # The consistent snapshot may predate a concurrent deletion. Recheck in a
    # fresh transaction before returning any evidence to callers.
    repository.validate_scope(scope)
    return result


def revalidate_evidence(repository, scope, sources):
    """Read and assign fresh turn-local IDs to previously recorded source anchors."""
    sources = list(sources)
    if len(sources) > 20:
        raise KnowledgeError("INVALID_SEARCH", "待核对证据数量超过限制", 422)
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        bounds = repository._scope_bounds(connection, scope)
        allowed = {
            (block["document_id"], block["parse_version"], block["id"]): block
            for _, blocks, start, end in bounds
            for block in blocks[start:end]
        }
        checked, seen = [], set()
        for source, status in zip(sources, source_statuses(connection, sources), strict=True):
            if status["status"] != "available":
                continue
            key = tuple(
                UUID(str(source[field])) for field in ("document_id", "parse_version", "block_id")
            )
            if key not in allowed:
                continue
            block = allowed[key]
            start, end = source.get("start_offset"), source.get("end_offset")
            if start is None:
                quote = source.get("quote")
                start = block["text"].index(quote) if quote else 0
                end = start + len(quote) if quote else len(block["text"])
            end = min(end, start + 1200)
            anchor = (*key, start, end)
            if anchor in seen:
                continue
            seen.add(anchor)
            checked.append(
                {
                    "evidence_id": f"E-{uuid4().hex}",
                    "document_id": str(key[0]),
                    "parse_version": str(key[1]),
                    "block_id": str(key[2]),
                    "locator": block["locator"],
                    "start_offset": start,
                    "end_offset": end,
                    "text": block["text"][start:end],
                }
            )
    repository.validate_scope(scope)
    return checked
