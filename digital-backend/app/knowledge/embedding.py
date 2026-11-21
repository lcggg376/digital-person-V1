"""Pinned local Chinese BGE ONNX inference; no network or placeholder vectors."""

import hashlib
from dataclasses import dataclass
from pathlib import Path
from uuid import UUID, uuid5

import numpy as np
import onnxruntime as ort
from tokenizers import Tokenizer

from app.knowledge.contracts import SourceBlock
from app.knowledge.limits import LIMITS

MODEL_ID = "Xenova/bge-small-zh-v1.5"
MODEL_REVISION = "75c43b069aac4d136ba6bc1122f995fedcfd2781"
DIMENSIONS = 512
MAX_TOKENS = 512
BATCH_SIZE = 8
QUERY_PREFIX = "为这个句子生成表示以用于检索相关文章："
MODEL_ROOT = Path(__file__).resolve().parents[3] / ".cache/embeddings/bge-small-zh-v1.5"
MODEL_FILES = {
    "model_quantized.onnx": "15b717c382bcb518ba457b93ea6850ede7f4f1cd8937454aa06972366cd19bcc",
    "tokenizer.json": "48cea5d44424912a6fd1ea647bf4fe50b55ab8b1e5879c3275f80e339e8fae26",
}


@dataclass(frozen=True)
class Chunk:
    id: UUID
    block_id: UUID
    start: int
    end: int
    text: str


def make_chunks(blocks: list[SourceBlock]) -> list[Chunk]:
    chunks = []
    for block in blocks:
        start = 0
        while start < len(block.text):
            end = min(start + 350, len(block.text))
            chunks.append(
                Chunk(
                    uuid5(block.parse_version, f"{block.id}:{start}:{end}"),
                    block.id,
                    start,
                    end,
                    block.text[start:end],
                )
            )
            if len(chunks) > LIMITS.chunks:
                raise ValueError("资料分块数量超过限制")
            if end == len(block.text):
                break
            start = end - 40
    return chunks


class LocalEmbedding:
    model_id, revision, dimensions = MODEL_ID, MODEL_REVISION, DIMENSIONS
    distance_metric = "cosine"

    def __init__(self, root: Path = MODEL_ROOT):
        for name, expected in MODEL_FILES.items():
            path = root / name
            if not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
                raise ValueError("本机向量模型缺失或校验失败，请运行项目模型准备脚本")
        self.tokenizer = Tokenizer.from_file(str(root / "tokenizer.json"))
        self.tokenizer.no_truncation()
        self.tokenizer.enable_padding(pad_id=0, pad_token="[PAD]")
        options = ort.SessionOptions()
        options.intra_op_num_threads = 2
        options.inter_op_num_threads = 1
        self.session = ort.InferenceSession(
            str(root / "model_quantized.onnx"), options, providers=["CPUExecutionProvider"]
        )

    def embed(self, texts: list[str], *, query=False, progress=None) -> np.ndarray:
        result = []
        for start in range(0, len(texts), BATCH_SIZE):
            batch = texts[start : start + BATCH_SIZE]
            if any(not text.strip() for text in batch):
                raise ValueError("空正文不能生成向量")
            encoded = self.tokenizer.encode_batch([QUERY_PREFIX + t if query else t for t in batch])
            if any(len(item.ids) > MAX_TOKENS for item in encoded):
                raise ValueError("向量输入超过模型 token 限额，不能截断正文冒充完整索引")
            inputs = {
                key: np.array([getattr(item, attr) for item in encoded], dtype=np.int64)
                for key, attr in [
                    ("input_ids", "ids"),
                    ("attention_mask", "attention_mask"),
                    ("token_type_ids", "type_ids"),
                ]
            }
            # BGE uses the first (CLS) token, then L2 normalization.
            values = self.session.run(None, inputs)[0][:, 0, :]
            norms = np.linalg.norm(values, axis=1, keepdims=True)
            if (
                values.shape != (len(batch), DIMENSIONS)
                or not np.isfinite(values).all()
                or (norms <= 0).any()
            ):
                raise ValueError("向量模型返回无效结果")
            result.append(values / norms)
            if progress:
                progress()
        return np.vstack(result) if result else np.empty((0, DIMENSIONS), dtype=np.float32)
