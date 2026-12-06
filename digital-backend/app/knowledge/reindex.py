"""Rebuild a document's search index without replacing its source blocks."""

import json
import sys
from collections import Counter
from uuid import UUID

import numpy as np

from app.knowledge.contracts import SourceBlock
from app.knowledge.embedding import (
    DIMENSIONS,
    MODEL_ID,
    MODEL_REVISION,
    LocalEmbedding,
    make_chunks,
)
from app.knowledge.lexical import tokenize
from app.knowledge.repository import KnowledgeError, KnowledgeRepository, project_connection


def rebuild(repository, document_id, embed=None, *, parse_version=None,
            check_publish=None, record_publish=None):
    document_id = UUID(str(document_id))
    with repository.transaction() as connection:
        document = repository._document(connection, document_id)
        if document["status"] != "ready" or not document["active_parse_version"]:
            raise KnowledgeError("CONTENT_NOT_READY", "资料尚未准备完成", 409)
        version = document["active_parse_version"]
        if parse_version is not None and version != parse_version:
            raise KnowledgeError("SCOPE_INVALID", "资料已变更，原索引未被覆盖", 409)
        rows = repository._blocks(connection, document)
    blocks = [SourceBlock.model_validate(row) for row in rows]
    chunks = make_chunks(blocks)
    if not chunks:
        raise KnowledgeError("INVALID_CONTENT", "资料没有可索引的正文", 422)
    values = np.asarray(
        (embed or LocalEmbedding().embed)([c.text for c in chunks]), dtype=np.float32
    )
    if (
        values.shape != (len(chunks), DIMENSIONS)
        or not np.isfinite(values).all()
        or not np.allclose(np.linalg.norm(values, axis=1), 1, atol=0.001)
    ):
        raise KnowledgeError("INVALID_EMBEDDING", "向量结果无效，原索引保留", 422)
    with repository.transaction() as connection:
        current = connection.execute(
            "SELECT status,deleted_at,active_parse_version FROM documents WHERE id=%s FOR UPDATE",
            [document_id],
        ).fetchone()
        if (
            not current
            or current["deleted_at"] is not None
            or current["status"] != "ready"
            or current["active_parse_version"] != version
        ):
            raise KnowledgeError("SCOPE_INVALID", "资料已变更，原索引未被覆盖", 409)
        if check_publish is not None:
            check_publish(connection)
        connection.execute(
            "DELETE FROM document_chunks WHERE document_id=%s AND parse_version=%s",
            [document_id, version],
        )
        with connection.cursor() as cursor:
            cursor.executemany(
                """INSERT INTO document_chunks
                (id,document_id,parse_version,block_id,start_offset,end_offset,text,embedding,
                 model_id,model_revision,dimensions,distance_metric,token_count)
                VALUES(%s,%s,%s,%s,%s,%s,%s,%s::vector,%s,%s,%s,'cosine',%s)""",
                [
                    (
                        c.id,
                        document_id,
                        version,
                        c.block_id,
                        c.start,
                        c.end,
                        c.text,
                        json.dumps(v.tolist()),
                        MODEL_ID,
                        MODEL_REVISION,
                        DIMENSIONS,
                        len(tokenize(c.text)),
                    )
                    for c, v in zip(chunks, values, strict=True)
                ],
            )
            cursor.executemany(
                """INSERT INTO document_chunk_sources
                (chunk_id,block_id,start_offset,end_offset,chunk_start,chunk_end,ordinal)
                VALUES(%s,%s,%s,%s,%s,%s,%s)""",
                [
                    (c.id, s.block_id, s.start, s.end, s.chunk_start, s.chunk_end, i)
                    for c in chunks
                    for i, s in enumerate(c.sources)
                ],
            )
            terms = [
                (c.id, term, count)
                for c in chunks
                for term, count in Counter(tokenize(c.text)).items()
            ]
            if terms:
                cursor.executemany(
                    "INSERT INTO document_chunk_terms(chunk_id,term,frequency) VALUES(%s,%s,%s)",
                    terms,
                )
        connection.execute(
            "UPDATE documents SET updated_at=clock_timestamp() WHERE id=%s", [document_id]
        )
        if record_publish is not None:
            record_publish(connection, len(chunks))
    return len(chunks)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("用法: python -m app.knowledge.reindex <资料 ID>")
    repo = KnowledgeRepository(project_connection())
    repo.migrate()
    print(f"索引重建完成：{rebuild(repo, sys.argv[1])} 个片段")
