"""Bounded child entry point. It can write staging, never the database."""

import json
import logging
import sys
from pathlib import Path
from uuid import UUID

from app.knowledge.limits import LIMITS
from app.knowledge.process_budget import limit_memory


def main():
    stage, request_path = sys.argv[1], Path(sys.argv[2])
    limit_memory(LIMITS.parse_memory_bytes)
    logging.disable(logging.CRITICAL)
    request = json.loads(request_path.read_text(encoding="utf-8"))
    target = request_path.parent
    try:
        if stage == "parsing":
            from app.knowledge.parsing import parse_document

            result = parse_document(
                Path(request["path"]),
                request["format"],
                UUID(request["document_id"]),
                UUID(request["version"]),
            )
            payload = result.model_dump_json()
            if len(payload.encode("utf-8")) > LIMITS.staging_bytes:
                raise ValueError("解析暂存输出超过限制")
            (target / "content.json").write_text(payload, encoding="utf-8")
        elif stage == "embedding":
            import numpy as np

            from app.knowledge.embedding import LocalEmbedding, make_chunks
            from app.knowledge.parsing import ParseResult

            result = ParseResult.model_validate_json(
                (target / "content.json").read_text(encoding="utf-8")
            )
            values = LocalEmbedding().embed([chunk.text for chunk in make_chunks(result.blocks)])
            np.save(target / "vectors.npy", values, allow_pickle=False)
        else:
            raise ValueError("Unknown processing stage")
    except Exception as error:
        from app.knowledge.parsing import ParseError

        # Parser errors are safe messages; other exceptions can contain file paths.
        message = (
            str(error)
            if isinstance(error, ParseError) or type(error) is ValueError
            else "处理失败：文件损坏、资源受限或本机组件不可用"
        )
        (target / "error.json").write_text(
            json.dumps({"message": message[:1000]}, ensure_ascii=False), encoding="utf-8"
        )
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
