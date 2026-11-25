"""Source selection and grounded outputs for one whole-document learning record."""

from collections import deque
from uuid import uuid4

from app.demo import DemoError
from app.knowledge.lexical import query_terms
from app.learning import generation

BATCH_CHARS = 6000
BATCH_ITEMS = 20
PASSAGE_CHARS = 1200
QUESTION_TYPES = ("概念", "业务运用", "取舍权衡", "成本风险")


def read_material(repository, scope):
    with repository.transaction() as connection:
        connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        ((document, blocks, _, _),) = repository._scope_bounds(connection, scope)
    if not blocks:
        raise DemoError("LEARNING_NO_SOURCE", "这份资料没有可核对的正文，请重新选择", 409)
    chapters = repository._chapters(blocks, document["format"])
    section_titles = {
        chapter["id"]: chapter["title"] for chapter in chapters if chapter["available"]
    }
    sections, passages = [], []
    title = "正文"
    for block in blocks:
        if block["id"] in section_titles:
            if passages:
                sections.append((title, passages))
            title = section_titles[block["id"]]
            passages = []
        body = block["text"]
        for start in range(0, len(body), PASSAGE_CHARS):
            passages.append(
                {
                    "document_id": block["document_id"],
                    "parse_version": block["parse_version"],
                    "block_id": block["id"],
                    "display_name": document["display_name"],
                    "kind": block["kind"],
                    "locator": block["locator"],
                    "start_offset": start,
                    "text": body[start : start + PASSAGE_CHARS],
                }
            )
    if passages:
        sections.append((title, passages))
    batches = [(name, batch) for name, rows in sections for batch in _bounded_batches(rows)]
    coverage = {
        "mode": "chapters" if section_titles else "ordered_blocks",
        "block_count": len(blocks),
        "ranges": [
            {
                "title": name,
                "first": generation._citation(rows[0]),
                "last": generation._citation(rows[-1]),
            }
            for name, rows in sections
        ],
        "quality": document["quality"],
        "warnings": document["warnings"],
    }
    return batches, coverage


def _bounded_batches(rows):
    batch, size = [], 0
    for row in rows:
        length = len(row["text"])
        if batch and (len(batch) == BATCH_ITEMS or size + length > BATCH_CHARS):
            yield batch
            batch, size = [], 0
        batch.append(row)
        size += length
    if batch:
        yield batch


def _anchor(evidence, value):
    reference, quote = evidence.reference(generation.mapping(value))
    if reference is None:
        raise generation.invalid()
    row = evidence.rows[value["evidence_id"]]
    start = row["start_offset"] + row["text"].index(quote)
    return {**reference, "start_offset": start, "end_offset": start + len(quote), "quote": quote}


def public_anchor(source):
    return {key: value for key, value in source.items() if key != "quote"}


async def summarize(mimo, batches, coverage):
    summaries = []
    for title, rows in batches:
        output = await generation.request(
            mimo,
            "概括当前一批原文的主要内容。只描述能够从原文查到的内容，返回 summary（最多 280 字）。",
            {"section": title},
            generation.Evidence(rows),
        )
        summaries.append(generation.value(output.get("summary"), 280))
    while len(summaries) > 1:
        merged = []
        for start in range(0, len(summaries), 12):
            output = await generation.request(
                mimo,
                "按原始顺序合并资料概述，保留主要内容，不补写资料以外的内容。"
                "返回 summary（最多 280 字）。",
                {"sections": summaries[start : start + 12]},
                generation.Evidence(),
            )
            merged.append(generation.value(output.get("summary"), 280))
        summaries = merged
    return {"text": summaries[0], "coverage": coverage}


async def plan(mimo, batches, coverage, goal):
    rows = [row for _, batch in batches for row in batch]
    if len(rows) > BATCH_ITEMS or sum(len(row["text"]) for row in rows) > BATCH_CHARS:
        shortlisted = []
        for title, batch in batches:
            evidence = generation.Evidence(batch)
            result = await generation.request(
                mimo,
                "根据学习目标，从本批资料选择最值得阅读的最多两个证据编号。"
                "返回 evidence_ids，资料不涉及学习目标时允许为空数组。",
                {"section": title, "goal": goal},
                evidence,
            )
            for identity in generation.items(result.get("evidence_ids"), 0, 2):
                if not isinstance(identity, str) or identity not in evidence.rows:
                    raise generation.invalid()
                shortlisted.append(evidence.rows[identity])
        rows = _sample_rows(shortlisted, goal, limit=BATCH_CHARS // PASSAGE_CHARS)
    if not rows:
        raise DemoError("LEARNING_NO_SOURCE", "资料中没有可支持该学习目标的阅读内容", 409)
    evidence = generation.Evidence(rows)
    output = await generation.request(
        mimo,
        "按学习目标给出 1 至 6 个阅读项，返回 readings 数组。每项包含 title、goal、check、"
        "text（建议阅读的实际内容）、evidence_id 与逐字连续的 quote。",
        {"learning_goal": goal},
        evidence,
    )
    readings, checks = [], []
    for item in generation.items(output.get("readings"), 1, 6):
        source = _anchor(evidence, item)
        text = generation.value(item.get("text"), 200)
        title = generation.value(item.get("title"), 100)
        checks.append((f"{title}：{text}", source["quote"]))
        readings.append(
            {
                "title": title,
                "goal": generation.value(item.get("goal"), 240),
                "check": generation.value(item.get("check"), 200),
                "text": text,
                "source": source,
            }
        )
    await generation.verify(mimo, checks)
    anchors = [item["source"] for item in readings]
    for item in readings:
        item["source"] = public_anchor(item["source"])
    return {"readings": readings, "coverage": coverage}, anchors


def _sample_rows(rows, topic, *, limit):
    terms = set(query_terms(topic))
    if terms:
        rows = sorted(rows, key=lambda row: -len(terms.intersection(query_terms(row["text"]))))
    unique = {}
    for row in rows:
        unique.setdefault(row["text"], row)
        if len(unique) == limit:
            break
    return list(unique.values())


def _coverage_sample(batches, topics):
    groups = [tuple(row for row in rows if row["kind"] != "heading") for _, rows in batches]
    groups = [group for group in groups if group]
    chosen = {}
    if len(groups) > 10:
        spread = (groups[index * (len(groups) - 1) // 9] for index in range(10))
    else:
        spread = iter(groups)
    pending = deque(deque(group) for group in spread)
    while pending and len(chosen) < 10:
        group = pending.popleft()
        row = group.popleft()
        chosen.setdefault(row["text"], row)
        if group:
            pending.append(group)
    if len(chosen) < 10:
        for row in (row for group in groups for row in group):
            chosen.setdefault(row["text"], row)
            if len(chosen) == 10:
                break
    all_rows = [row for group in groups for row in group]
    for topic in list(topics.values())[:6]:
        for row in _sample_rows(all_rows, topic, limit=2):
            chosen.setdefault(row["text"], row)
            if len(chosen) == 16:
                return list(chosen.values())
    return list(chosen.values())


async def assess(mimo, batches, learning_plan):
    labels = [row["title"] for row in learning_plan["readings"]]
    topics = {f"T{index}": label for index, label in enumerate(dict.fromkeys(labels), 1)}
    if not (rows := _coverage_sample(batches, topics)):
        insufficient()
    evidence = generation.Evidence(rows)
    result = await generation.request(
        mimo,
        "从已经取样的原文出五道正式题。每题考实际理解，题干及判定要点均可从原文验证。"
        "四种题型各至少一道。每题选一个 topic_id，返回 questions 数组，每题包含 "
        "type、topic_id、text、criterion，及 sources 数组，每个来源含 evidence_id 和连续 quote。"
        "跨段分别引用，不拼接。证据不足时返回 missing（缺少依据的题型名称数组），不给出部分题组。",
        {"types": QUESTION_TYPES, "topics": topics},
        evidence,
    )
    if missing := result.get("missing"):
        missing = generation.items(missing, 1, len(QUESTION_TYPES))
        if not all(isinstance(item, str) and item in QUESTION_TYPES for item in missing):
            raise generation.invalid()
        insufficient(missing)
    questions, checks, types, seen = [], [], set(), set()
    for raw in generation.items(result.get("questions"), 5, 5):
        raw = generation.mapping(raw)
        kind = generation.value(raw.get("type"), 12)
        topic = generation.value(raw.get("topic_id"), 12)
        text = generation.value(raw.get("text"), 400)
        criterion = generation.value(raw.get("criterion"), 550)
        if kind not in QUESTION_TYPES or topic not in topics or text in seen:
            raise generation.invalid()
        anchors = [_anchor(evidence, item) for item in generation.items(raw.get("sources"), 1, 4)]
        sources = "\n".join(item["quote"] for item in anchors)
        checks.extend([(f"原文足以回答这道题：{text}", sources), (criterion, sources)])
        questions.append(
            {
                "id": str(uuid4()),
                "type": kind,
                "topic": topics[topic],
                "text": text,
                "criterion": criterion,
                "sources": anchors,
            }
        )
        types.add(kind)
        seen.add(text)
    if missing := [kind for kind in QUESTION_TYPES if kind not in types]:
        insufficient(missing)
    supported = await generation._support_results(mimo, checks)
    if not all(supported):
        insufficient(
            list(
                dict.fromkeys(
                    question["type"]
                    for index, question in enumerate(questions)
                    if not all(supported[2 * index : 2 * index + 2])
                )
            )
        )
    return questions


def insufficient(missing=QUESTION_TYPES):
    raise DemoError(
        "LEARNING_INSUFFICIENT_EVIDENCE",
        "以下题型缺少可核对的原文依据：" + "、".join(missing) + "。请补充或重新选择资料。",
        409,
        True,
    )


async def grade(mimo, question, answer):
    output = await generation.request(
        mimo,
        "依据已固定的原文和判定要点评阅。返回 rating（答对、部分答对或答错）与 feedback，"
        "指出答对处以及应补充的内容。",
        {
            "question": question["text"],
            "criterion": question["criterion"],
            "quotes": [source["quote"] for source in question["sources"]],
            "answer": answer,
        },
        generation.Evidence(),
    )
    rating = output.get("rating")
    if rating not in ("答对", "部分答对", "答错"):
        raise generation.invalid()
    return {
        "rating": rating,
        "feedback": generation.value(output.get("feedback"), 650),
        "answer": answer,
        "sources": [public_anchor(source) for source in question["sources"]],
    }
