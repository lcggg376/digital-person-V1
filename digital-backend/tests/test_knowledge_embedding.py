from uuid import uuid4

import numpy as np
import pytest

from app.knowledge.contracts import SourceBlock
from app.knowledge.embedding import LocalEmbedding, make_chunks


def test_local_chinese_model_retrieves_synonyms_short_terms_and_preserves_chunk_sources():
    model = LocalEmbedding()
    texts = [
        "植物通过光合作用，将光能转化为化学能并制造有机物。",
        "细胞膜具有选择透过性，控制物质进出细胞。",
        "牛顿第二定律：物体的加速度与所受合外力成正比，与质量成反比。",
        "唐代诗人李白善用夸张和想象表达情感。",
    ]
    vectors = model.embed(texts)
    queries = model.embed(
        ["植物怎样利用太阳能制造养分？", "细胞膜", "质量不变，施加更大的力，运动会怎样变化？"],
        query=True,
    )
    assert vectors.shape == (4, 512)
    assert np.isfinite(vectors).all()
    assert np.allclose(np.linalg.norm(vectors, axis=1), 1, atol=1e-5)
    assert (queries @ vectors.T).argmax(axis=1).tolist() == [0, 1, 2]
    block = SourceBlock(
        id=uuid4(),
        document_id=uuid4(),
        parse_version=uuid4(),
        ordinal=0,
        text=texts[0] * 30,
        locator={"kind": "pdf", "page": 3, "block": 1},
    )
    chunks = make_chunks([block])
    assert len(chunks) > 1
    assert "".join(c.text if i == 0 else c.text[40:] for i, c in enumerate(chunks)) == block.text
    assert all(c.block_id == block.id and c.text == block.text[c.start : c.end] for c in chunks)
    model.embed([c.text for c in chunks])


def test_missing_model_never_returns_placeholder_vectors(tmp_path):
    with pytest.raises(ValueError, match="模型"):
        LocalEmbedding(tmp_path).embed(["有效正文"])
