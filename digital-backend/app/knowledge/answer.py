"""Shared local retrieval, source formatting, and structured model responses."""

import asyncio
import json
import re
import threading
from concurrent.futures import ThreadPoolExecutor
from contextlib import suppress

from app.demo import DemoError
from app.knowledge.embedding import MAX_TOKENS, QUERY_PREFIX, LocalEmbedding

_executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="knowledge-query")
_local_slots = threading.BoundedSemaphore(8)
_LOCAL_TIMEOUT_SECONDS = 30
_model = None


def _vectorize(query):
    global _model
    try:
        if _model is None:
            _model = LocalEmbedding()
        while len(_model.tokenizer.encode(QUERY_PREFIX + query).ids) > MAX_TOKENS:
            query = query[len(query) // 4 :]
        return _model.embed([query], query=True)[0]
    except Exception as error:
        raise DemoError("KNOWLEDGE_VECTOR_UNAVAILABLE", "本机向量暂不可用", 503, True) from error


async def _run_local(function, *args, local_timeout=None, on_late=None, **kwargs):
    from functools import partial

    timeout = _LOCAL_TIMEOUT_SECONDS if local_timeout is None else local_timeout
    if timeout <= 0:
        raise DemoError("KNOWLEDGE_TIMEOUT", "资料检索超时，请重试", 504, True)
    slots = _local_slots
    if not slots.acquire(blocking=False):
        raise DemoError("KNOWLEDGE_BUSY", "资料检索繁忙，请稍后重试", 503, True)
    future = None
    try:
        try:
            future = _executor.submit(partial(function, *args, **kwargs))
        except BaseException:
            slots.release()
            raise
        future.add_done_callback(lambda _: slots.release())
        async with asyncio.timeout(timeout):
            return await asyncio.wrap_future(future)
    except (TimeoutError, asyncio.CancelledError) as exc:
        if on_late is not None and future is not None:
            loop = asyncio.get_running_loop()

            def report_late(completed):
                if not completed.cancelled():
                    with suppress(RuntimeError):
                        loop.call_soon_threadsafe(on_late)

            future.add_done_callback(report_late)
        if isinstance(exc, asyncio.CancelledError):
            raise
        raise DemoError("KNOWLEDGE_TIMEOUT", "资料检索超时，请重试", 504, True) from exc
    except (ValueError, OSError) as exc:
        raise DemoError("KNOWLEDGE_UNAVAILABLE", "资料检索暂不可用，请重试", 503, True) from exc


def _json_message(mimo, response, *, max_response_chars=12000):
    try:
        if response["choices"][0].get("finish_reason") not in (None, "stop"):
            raise ValueError("incomplete")
        content = mimo.message(response)["content"]
        if not isinstance(content, str) or len(content) > max_response_chars:
            raise ValueError("invalid content")
        content = content.strip()
        fenced = re.fullmatch(r"```(?:json)?[ \t]*\r?\n(.*?)\r?\n```", content, re.DOTALL | re.I)
        if fenced:
            content = fenced.group(1)
        return json.loads(content)
    except (KeyError, IndexError, TypeError, ValueError) as exc:
        raise DemoError("UPSTREAM_INVALID", "资料问答结果格式无效，请重试", 502, True) from exc


async def _call_json(
    mimo,
    system,
    payload,
    *,
    disable_thinking=False,
    temperature=None,
    max_completion_tokens=4096,
    max_response_chars=12000,
):
    body = {
        "model": mimo.settings.deepseek_model,
        "messages": [
            {"role": "system", "content": system},
            {"role": "user", "content": json.dumps(payload, ensure_ascii=False)},
        ],
        "max_tokens": max_completion_tokens,
    }
    if disable_thinking:
        body["thinking"] = {"type": "disabled"}
    if temperature is not None:
        body["temperature"] = temperature
    response = await mimo.call(body)
    return _json_message(mimo, response, max_response_chars=max_response_chars)


def _location(source):
    locator = source["locator"]
    if isinstance(locator, str):
        locator = json.loads(locator)
    locator = dict(locator)
    location = []
    if locator.get("page"):
        location.append(f"第 {locator['page']} 页")
    if locator.get("kind") == "pdf" or locator.get("page") is not None:
        locator.pop("paragraph", None)
        if locator.get("block"):
            location.append(f"解析文本块 {locator['block']}")
    elif locator.get("paragraph"):
        location.append(f"第 {locator['paragraph']} 段")
    elif locator.get("block"):
        location.append(f"正文块 {locator['block']}")
    return locator, " ".join(location)


def only_materials(question):
    return bool(
        re.search(
            r"(?:只|仅).{0,8}(?:依据|根据|基于|凭|使用|用|参考|读|看|限于)"
            r".{0,8}(?:资料|材料|文档|原文|章节|讲义|正文)"
            r"|(?:不要|不需要|无需|禁止).{0,8}(?:补充|使用|加入|引入|参考|引用)"
            r".{0,8}(?:常识|一般知识|外部知识|资料外)",
            question,
        )
    )
