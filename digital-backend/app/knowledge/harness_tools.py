"""Read-only material access and exact evidence for one scoped Agent turn."""

from copy import deepcopy
from functools import partial
from uuid import uuid4

from app.demo import DemoError
from app.knowledge.answer import _run_local, _vectorize
from app.knowledge.retrieval import (
    read_scoped_context,
    refresh_scoped_citations,
    revalidate_evidence,
)

_MODES = {"keyword", "vector", "hybrid"}
_SOURCE_KEYS = ("document_id", "parse_version", "block_id")
_FRAGMENT_CHARS = 1200
_FRAGMENT_LIMIT = 10
_EVIDENCE_CHARS = 12000
_TOOL_SECONDS = 12


def _invalid(message):
    return DemoError("INVALID_ARGUMENT", message, 422)


def _span(row):
    return (*[str(row[key]) for key in _SOURCE_KEYS], row["start_offset"], row["end_offset"])


def _position(locator):
    page = locator.get("page")
    if page:
        paragraph = locator.get("page_paragraph")
        return f"第 {page} 页" + (f" 第 {paragraph} 段" if paragraph else "")
    if paragraph := locator.get("paragraph"):
        return f"第 {paragraph} 段"
    if block := locator.get("block"):
        return f"正文块 {block}"
    return "原文片段"


def _search(repository, scope, query, mode):
    vector = None if mode == "keyword" else _vectorize(query)
    return repository.search_hybrid(query, vector, scope, mode=mode, limit=6)


class MaterialTools:
    def __init__(
        self, repository, scope, *, default_mode="hybrid", locked_mode=False, on_late=None
    ):
        if default_mode not in _MODES:
            raise ValueError("Unknown retrieval mode")
        self.repository = repository
        self.scope = deepcopy(scope)
        self.default_mode = default_mode
        self.locked_mode = locked_mode
        self.on_late = on_late
        self._issued = {}
        self._by_span = {}
        self._characters = 0

    @property
    def exhausted(self):
        return len(self._issued) >= _FRAGMENT_LIMIT or self._characters >= _EVIDENCE_CHARS

    def normalize(self, tool_name, arguments):
        if tool_name not in ("search_material", "read_source"):
            raise DemoError("TOOL_NOT_ALLOWED", "该工具不能用于当前资料问答", 422)
        if not isinstance(arguments, dict):
            raise _invalid("工具参数必须为 JSON 对象")
        if tool_name == "read_source":
            identity = arguments.get("evidence_id")
            if arguments.keys() != {"evidence_id"} or not isinstance(identity, str):
                raise _invalid("请提供本轮有效的证据标识")
            if identity not in self._issued:
                raise _invalid("请提供本轮有效的证据标识")
            return {"evidence_id": identity}
        if arguments.keys() - {"query", "mode"}:
            raise _invalid("搜索只接受查询词和检索方式")
        value = arguments.get("query")
        query = value.strip() if isinstance(value, str) else ""
        if not 1 <= len(query) <= 512 or "\x00" in query:
            raise _invalid("查询词须为 1 至 512 个字符")
        try:
            query.encode("utf-8")
        except UnicodeError:
            raise _invalid("查询词含无效字符") from None
        mode = arguments.get("mode", self.default_mode)
        if not isinstance(mode, str) or mode not in _MODES:
            raise _invalid("检索方式无效")
        if self.locked_mode and mode != self.default_mode:
            raise _invalid("当前回合的检索方式已锁定")
        return {"query": query, "mode": mode}

    async def execute(self, tool_name, arguments, *, timeout):
        arguments = self.normalize(tool_name, arguments)
        timeout = min(_TOOL_SECONDS, timeout)
        if tool_name == "read_source":
            source = self._issued[arguments["evidence_id"]]
            rows = await self._local(
                read_scoped_context,
                self.repository,
                self.scope,
                {**source, "quote": source["text"]},
                timeout=timeout,
                tool_name=tool_name,
            )
            return self._issue(rows, limit=3)
        rows = await self._local(
            _search,
            self.repository,
            self.scope,
            arguments["query"],
            arguments["mode"],
            timeout=timeout,
            tool_name=tool_name,
        )
        return self._issue(rows, limit=6)

    async def seed(self, anchors, *, timeout):
        if not anchors:
            return []
        rows = await self._local(
            revalidate_evidence, self.repository, self.scope, list(anchors)[:20], timeout=timeout
        )
        return self._issue(rows, limit=_FRAGMENT_LIMIT)

    def citation(self, evidence_id, quote):
        source = self._issued.get(evidence_id) if isinstance(evidence_id, str) else None
        if not source or not isinstance(quote, str) or not quote.strip():
            return None
        index = source["text"].find(quote)
        if index == -1:
            return None
        start = source["start_offset"] + index
        return {
            **{key: str(source[key]) for key in _SOURCE_KEYS},
            "locator": dict(source["locator"]),
            "display_name": source["display_name"],
            "start_offset": start,
            "end_offset": start + len(quote),
            "quote": quote,
        }

    async def revalidate(self, anchors, *, timeout):
        return await self._local(
            refresh_scoped_citations, self.repository, self.scope, list(anchors), timeout=timeout
        )

    async def _local(self, function, *args, timeout, tool_name=None):
        on_late = partial(self.on_late, tool_name) if self.on_late and tool_name else None
        try:
            return await _run_local(function, *args, local_timeout=timeout, on_late=on_late)
        except DemoError as error:
            if error.code in {"SCOPE_INVALID", "INVALID_ARGUMENT"}:
                raise
            if error.code == "DOCUMENT_NOT_FOUND":
                raise DemoError("SCOPE_INVALID", "所选资料已失效，请重新选择", 409) from None
            if error.code == "KNOWLEDGE_VECTOR_UNAVAILABLE":
                message = (
                    "本机向量暂不可用，可在检索设置切换到关键词检索后重试"
                    if self.locked_mode
                    else "本机向量暂不可用，请改用 keyword 搜索"
                )
                raise DemoError("TOOL_UNAVAILABLE", message, 503, True) from None
            if error.code == "KNOWLEDGE_TIMEOUT":
                raise DemoError("TOOL_TIMEOUT", "查证工具超时", 504, True) from None
            raise DemoError("TOOL_UNAVAILABLE", "查证工具暂不可用", 503, True) from None

    @staticmethod
    def references(rows):
        return [{key: value for key, value in row.items() if key != "text"} for row in rows]

    def _issue(self, rows, *, limit):
        evidence, seen = [], set()
        capacity = False
        for row in rows:
            if len(evidence) == limit:
                break
            start = row["start_offset"]
            text = row["text"][:_FRAGMENT_CHARS]
            fragment = {**row, "text": text, "end_offset": start + len(text)}
            span = _span(fragment)
            if not text.strip() or span in seen:
                continue
            seen.add(span)
            identity = self._by_span.get(span)
            location = _position(fragment["locator"])
            if identity is not None:
                evidence.append({"evidence_id": identity, "location": location})
            elif self.exhausted or self._characters + len(text) > _EVIDENCE_CHARS:
                capacity = True
            else:
                identity = f"E-{uuid4().hex}"
                self._by_span[span] = identity
                self._issued[identity] = fragment
                self._characters += len(text)
                evidence.append({"evidence_id": identity, "location": location, "text": text})
        if capacity and not evidence:
            raise DemoError("EVIDENCE_LIMIT", "本轮原文证据已达上限", 422)
        return evidence
