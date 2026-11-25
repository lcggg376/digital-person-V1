"""Source selection and grounded outputs for one whole-document learning record."""

from collections import Counter, deque
from uuid import uuid4

from app.demo import DemoError
from app.knowledge.lexical import query_terms
from app.knowledge.sources import source_locators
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
    for block, locator in zip(blocks, source_locators(blocks, document["format"]), strict=True):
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
                    "locator": locator,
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
        "text（建议阅读的实际内容）、evidence_id 与逐字连续的 quote。"
        "每项只依据一处原文，quote 需要覆盖标题及 text 涉及的全部材料内容。"
        "如果证据不足，缩小该项的内容或选一段更完整的原文。显示给用户的文字不要写证据编号。",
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


async def assess(mimo, batches, learning_plan, *, registered_topics=None):
    if registered_topics is None:
        labels = list(dict.fromkeys(row["title"] for row in learning_plan["readings"]))
    else:
        labels = [row["name"] for row in registered_topics]
        if not labels:
            raise DemoError(
                "LEARNING_TOPIC_REQUIRED", "请先在资料详情登记一个可学习主题，再开始考核", 409
            )
    topics = {f"T{index}": label for index, label in enumerate(labels, 1)}
    if not (rows := _coverage_sample(batches, topics)):
        insufficient()
    evidence = generation.Evidence(rows)
    instructions = (
        "从已经取样的原文出五道正式题。每题考实际理解，题干及判定要点均可从原文验证。"
        "四种题型各至少一道。每题选一个 topic_id，返回 questions 数组，每题包含 "
        "type、topic_id、text、criterion，及 sources 数组，每个来源含 evidence_id 和连续 quote。"
        "跨段分别引用，不拼接。证据不足时返回 missing（缺少依据的题型名称数组），不给出部分题组。"
    )
    if registered_topics is not None:
        instructions += (
            "每题从业务和产品视角提问，考用户、业务目标、运营动作、方案取舍、投入风险或效果验证。"
            "概念考定义边界，业务运用考如何将方法用到一个具体目标，取舍权衡考选项及取舍，"
            "成本风险考执行或扩大范围的投入、风险及应对。严禁考源码、接口、数据库结构或编程实现。"
            "给出原文没有直接回答的虚构业务情境。每题要求判断至少一个具体案例或对比两个结果，"
            "在判定要点写出结论及题干条件如何触发原文规则。题干不得直接给出解法或照抄关键适用条件，"
            "只复述引文就能完整作答的题必须重写。资料结论仍须由原文支持。"
        )
    context = {"types": QUESTION_TYPES, "topics": topics}
    if registered_topics is not None:
        context["learning_goal"] = learning_plan.get("goal", "")
        context["reading_goals"] = [row["goal"] for row in learning_plan["readings"]]
    result = await generation.request(mimo, instructions, context, evidence)
    if missing := result.get("missing"):
        missing = generation.items(missing, 1, len(QUESTION_TYPES))
        if not all(isinstance(item, str) and item in QUESTION_TYPES for item in missing):
            raise generation.invalid()
        insufficient(missing)
    questions, checks, types, seen = [], [], Counter(), set()
    for number, raw in enumerate(generation.items(result.get("questions"), 5, 5), 1):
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
        types[kind] += 1
        question = {
            "id": str(uuid4()),
            "type": kind,
            "topic": topics[topic],
            "text": text,
            "criterion": criterion,
            "sources": anchors,
        }
        if registered_topics is not None:
            question.update(
                topic_id=str(registered_topics[int(topic[1:]) - 1]["id"]),
                number=number,
                type_order=types[kind],
            )
        questions.append(question)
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
    if registered_topics is not None:
        await _verify_business_questions(mimo, questions)
    return questions


async def _verify_business_questions(mimo, questions):
    criteria = [
        {
            **{key: item[key] for key in ("text", "criterion", "type", "topic")},
            "quotes": [source["quote"] for source in item["sources"]],
        }
        for item in questions
    ]
    result = await generation.request(
        mimo,
        "独立复核考核题。按输入顺序返回 verdicts。"
        "每条含布尔值 business、reasoning 和 type_matches。"
        "题干与判定要点都考业务或产品判断才记 business=true；若考源码、接口、数据库结构或"
        "编程实现，记 false。完整作答必须解释、应用、取舍或判断，而不能只靠背诵、复述，"
        "才记 reasoning=true。先看原文 quotes，若直接拼读引文便能完整回答，记 reasoning=false；"
        "虚构背景本身不算推理，考生必须用原文判断题干里未给出答案的具体事实。"
        "概念考定义边界，业务运用考具体方法应用，取舍权衡要比较得失，成本风险要判断投入或风险。"
        "实际考核内容符合指定题型才记 type_matches=true。",
        {"questions": criteria},
        generation.Evidence(),
    )
    for entry in generation.items(result.get("verdicts"), 5, 5):
        entry = generation.mapping(entry)
        if not all(entry.get(flag) is True for flag in ("business", "reasoning", "type_matches")):
            raise DemoError(
                "LEARNING_UNSUITABLE_QUESTIONS",
                "本次题组未通过业务理解或题型校验，请重试组卷",
                409,
                True,
            )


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


async def review(mimo, questions, results):
    sources = {
        (source["block_id"], source["start_offset"], source["end_offset"]): source
        for question in questions
        for source in question["sources"]
    }
    evidence = generation.Evidence(
        [{**source, "text": source["quote"]} for source in sources.values()]
    )
    result = await generation.request(
        mimo,
        "根据已经提交的五条判定给出简短复习建议，返回 text。可返回最多三条需回读的出处，"
        "放在 sources 中，每条包含 evidence_id 和原文连续 quote。无需回读时返回空数组。",
        {
            "results": [
                {
                    "topic": question["topic"],
                    "rating": results[question["id"]]["rating"],
                    "reason": results[question["id"]]["reason"],
                }
                for question in questions
            ]
        },
        evidence,
    )
    anchors = [
        _anchor(evidence, source) for source in generation.items(result.get("sources", []), 0, 3)
    ]
    return {
        "text": generation.value(result.get("text"), 650),
        "sources": [public_anchor(source) for source in anchors],
    }, anchors
