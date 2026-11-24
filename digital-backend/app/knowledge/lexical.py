"""Deterministic, dependency-free tokenization for the local inverted index."""

import re
import unicodedata

_PARTS = re.compile(r"[a-z0-9]+(?:[._-][a-z0-9]+)*|[\u3400-\u9fff]+")
_QUERY_FILLER = frozenset(
    {"什", "么", "是", "的", "吗", "呢", "请", "问", "什么", "么是", "请问", "如何", "怎样", "怎么"}
)
_MAX_TERM_LENGTH = 128


def tokenize(text: str) -> list[str]:
    words = []
    for match in _PARTS.finditer(unicodedata.normalize("NFKC", text).lower()):
        part = match.group()
        if "\u3400" <= part[0] <= "\u9fff":
            words.extend(part)
            words.extend(part[i : i + 2] for i in range(len(part) - 1))
        else:
            words.extend(
                part[i : i + _MAX_TERM_LENGTH] for i in range(0, len(part), _MAX_TERM_LENGTH)
            )
    return words


def query_terms(text: str) -> list[str]:
    """Ignore conversational question words when substantive terms remain."""
    tokens = tokenize(text)
    meaningful = [token for token in tokens if token not in _QUERY_FILLER]
    return meaningful or tokens
