"""Source selection and grounded outputs for one whole-document learning record."""

import asyncio
import logging
from collections import Counter, deque
from contextlib import contextmanager
from uuid import uuid4

from app.companion_turn import expression_for
from app.demo import DemoError
from app.knowledge.lexical import query_terms
from app.knowledge.sources import source_locators
from app.learning import generation
from app.personality import Scene

BATCH_CHARS = 6000
BATCH_ITEMS = 20
PASSAGE_CHARS = 1200
SUMMARY_INPUT_CHARS = 48_000
SUMMARY_EXCERPTS = 6
QUESTION_TYPES = ("概念", "业务运用", "取舍权衡", "成本风险")
_logger = logging.getLogger("uvicorn.error.learning")
_ASSESSMENT_VALIDATION_MESSAGES = {
    "question_structure": "本次题组格式未通过校验，请重试出题",
    "knowledge_verdict": "知识点核验未返回完整判定，请重试出题",
    "knowledge_fit": "本次题组中有题目与资料知识点不符，请重试组卷",
}


class _AssessmentValidationError(DemoError):
    def __init__(self, stage, question_number=None):
        off_topic = stage == "knowledge_fit"
        super().__init__(
            "LEARNING_UNSUITABLE_QUESTIONS" if off_topic else "LEARNING_INVALID_RESULT",
            _ASSESSMENT_VALIDATION_MESSAGES[stage],
            409 if off_topic else 502,
            True,
        )
        self.stage = stage
        self.question_number = question_number


@contextmanager
def _validate_assessment(stage, question_number=None):
    try:
        yield
    except DemoError as error:
        if error.code != "LEARNING_INVALID_RESULT":
            raise
        raise _AssessmentValidationError(stage, question_number) from error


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


def _summary_material(batches):
    parts = []
    previous_block = None
    for _, rows in batches:
        for row in rows:
            block = row.get("block_id")
            if parts and (block is None or block != previous_block):
                parts.append("\n\n")
            parts.append(row["text"])
            previous_block = block
    material = "".join(parts)
    if len(material) <= SUMMARY_INPUT_CHARS:
        return material, False

    gap = "\n\n[…]\n\n"
    width = (SUMMARY_INPUT_CHARS - len(gap) * (SUMMARY_EXCERPTS - 1)) // SUMMARY_EXCERPTS
    last_start = len(material) - width
    starts = (index * last_start // (SUMMARY_EXCERPTS - 1) for index in range(SUMMARY_EXCERPTS))
    return gap.join(material[start : start + width] for start in starts), True


async def _summarize_overview(mimo, batches, coverage, personality):
    material, excerpted = _summary_material(batches)
    instructions = (
        "用一小段话介绍这份资料，帮助用户在学习前了解它是什么、主要讲什么。"
        "建议两到三句自然的中文，只概括核心内容。"
        "excerpted 为 true 时，material 包含按原文顺序选取的代表片段，"
        "可据此概括主要主题，不要断言未读部分的内容。返回 summary 字符串。"
    )
    if personality is not None:
        instructions = personality.prompt(Scene.STUDY_INTRO, instructions)
    context = {"material": material, "excerpted": excerpted}
    rewriting = False
    for attempt in (1, 2):
        if attempt == 2:
            instructions += ' 请直接返回 JSON 对象 {"summary":"资料的简短概括"}。'
        try:
            output = await generation.request(
                mimo, instructions, context, generation.Evidence(), read_material=True
            )
        except DemoError as error:
            if error.code not in {"LEARNING_INVALID_RESULT", "LEARNING_GRADING_INVALID"}:
                raise
            reason = error.code
        else:
            reason = "no_usable_summary"
            for field in ("summary", "text"):
                value = output.get(field)
                if isinstance(value, str) and value.strip():
                    if personality is not None and personality.blocked(value):
                        instructions += personality.rewrite_instruction(value)
                        reason = "expression_blocked"
                        rewriting = True
                        break
                    summary = value.strip()
                    if rewriting:
                        await generation.verify(mimo, [(summary, material)])
                    result_coverage = {**coverage, "excerpted": True} if excerpted else coverage
                    return {"text": summary, "coverage": result_coverage}
        _logger.warning("learning_summary_invalid attempt=%s reason=%s", attempt, reason)

    raise DemoError("LEARNING_INVALID_RESULT", "摘要服务未返回可用的概述，请重试摘要", 502, True)


async def summarize(mimo, batches, coverage, *, overview=False, personality=None):
    if overview:
        return await _summarize_overview(mimo, batches, coverage, personality)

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


async def plan(mimo, batches, coverage, goal, *, flexible=False, summary="", personality=None):
    rows = [row for _, batch in batches for row in batch]
    if flexible:
        return await _plan_from_material(mimo, rows, coverage, goal, summary, personality)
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


def _plan_context(rows, goal):
    # Include the per-fragment JSON overhead in the input budget.
    if sum(len(row["text"]) + 32 for row in rows) <= 32_000:
        return rows, False
    positions = {(len(rows) - 1) * index // 19 for index in range(20)}
    if terms := set(query_terms(goal)):
        ranked = sorted(
            (-len(terms.intersection(query_terms(row["text"]))), index)
            for index, row in enumerate(rows)
        )
        positions.update(index for score, index in ranked[:5] if score < 0)
    return [rows[index] for index in sorted(positions)], True


def _reading_field(item, key, limit):
    value = item.get(key)
    return value.strip()[:limit].rstrip() if isinstance(value, str) else ""


def _plan_readings(output, evidence):
    items = output.get("readings")
    if not isinstance(items, list):
        return [], []
    readings, anchors = [], []
    for item in items:
        if not isinstance(item, dict):
            continue
        text = _reading_field(item, "text", 600)
        goal = _reading_field(item, "goal", 240)
        if not text:
            text, goal = goal, ""
        if not text:
            continue
        reading = {
            "title": _reading_field(item, "title", 100) or text[:100].rstrip(),
            "text": text,
            "goal": goal,
            "check": _reading_field(item, "check", 200),
        }
        if sources := _optional_assessment_anchors(evidence, [item]):
            reading["source"] = public_anchor(sources[0])
            anchors.append(sources[0])
        readings.append(reading)
        if len(readings) == 6:
            break
    return readings, anchors


async def _plan_from_material(mimo, rows, coverage, goal, summary, personality):
    if not rows:
        raise DemoError("LEARNING_NO_SOURCE", "资料中没有可阅读的内容", 409)
    rows, sampled = _plan_context(rows, goal)
    evidence = generation.Evidence(rows)
    instructions = (
        "按学习目标给出简短、可执行的自学计划。挑选这份资料最值得掌握的内容，"
        "根据资料多少调整，一项即可，最多六项。可归纳或合并多个片段，不补写资料没有的事实。"
        "如果用户目标超出资料，只安排这份资料能支持的学习内容。"
        "资料仅给部分片段时，结合资料概述了解整体，缺失细节不要臆测。"
        "返回 readings 数组，每项有简短 title 和 text（具体读什么或练什么），"
        "可附 goal 和 check。能准确定位有帮助的原句时才添加 evidence_id 和 quote。"
    )
    if personality is not None:
        instructions = personality.prompt(
            Scene.STUDY_INTRO,
            instructions + "角色措辞仅用于 text 和 check。标题、目标和原文定位由上述学习任务决定。",
        )
    context = {"learning_goal": goal, "document_summary": summary, "partial_material": sampled}
    rewrite = False
    original_anchors = 0
    for attempt in range(2):
        try:
            output = await generation.request(
                mimo, instructions, context, evidence, read_material=True
            )
        except DemoError as error:
            if error.code not in {"LEARNING_INVALID_RESULT", "LEARNING_GRADING_INVALID"}:
                raise
        else:
            readings, anchors = _plan_readings(output, evidence)
            if readings:
                authored = "\n".join(
                    row[field] for row in readings for field in ("title", "text", "goal", "check")
                )
                if personality is not None and personality.blocked(authored):
                    instructions += personality.rewrite_instruction(authored)
                    rewrite = True
                    original_anchors = len(anchors)
                else:
                    if rewrite:
                        if len(anchors) < original_anchors:
                            raise generation.invalid()
                        cited = (row for row in readings if "source" in row)
                        await generation.verify(
                            mimo,
                            [
                                (f"{row['title']}：{row['text']}", anchor["quote"])
                                for row, anchor in zip(cited, anchors, strict=True)
                            ],
                        )
                    return {"readings": readings, "coverage": coverage}, anchors
        if attempt == 0:
            instructions += (
                "请至少给出一项可执行内容，"
                '格式为 {"readings":[{"title":"短标题","text":"阅读任务"}]}。'
            )
    raise DemoError("LEARNING_INVALID_RESULT", "学习计划未生成可用的阅读项，请重试", 502, True)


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
    formal_assessment = registered_topics is not None
    labels = (
        [row["name"] for row in registered_topics]
        if registered_topics
        else list(dict.fromkeys(row["title"] for row in learning_plan["readings"]))
    )
    topics = {f"T{index}": label for index, label in enumerate(labels, 1)}
    rows = _coverage_sample(batches, topics)
    if formal_assessment:
        available = [row for _, batch in batches for row in batch]
        if sum(len(row["text"]) + 32 for row in available) <= 20_000:
            rows = available
    if not labels or not rows:
        if formal_assessment:
            _insufficient_material()
        insufficient()
    evidence = generation.Evidence(rows)
    if formal_assessment:
        instructions = (
            "依据所选资料及其学习计划，出恰好五道不同的考核题。"
            "每题的题干和判定要点应符合资料中的知识点，可考基础概念或在合理假设下应用和推导。"
            "简短资料可围绕同一知识点，从解释、识别、举例、应用和易错点等角度形成不同题目。"
            "题目需要额外情境时，在题干写明假设条件，不要添加资料中不存在的事实。"
            "type 从 types 选择，选用适合资料的题型。允许重复使用同一题型，使用一种即可。"
            "topic_id 从 topics 的 T 编号选择。用简明的 text 写题干，用 criterion 写判定要点。"
            "有直接相关的原文时可给出最多四条 sources，每条含给定的 evidence_id 和连续原文 quote；"
            "无法逐字引用时可以省略 sources 或返回空数组。"
            '只有资料与学习计划不足以形成五道知识点相关的不同题目时，才返回 {"insufficient":true}。'
            'JSON 结构示例（实际须五道题，不得照抄示例内容）：{"questions":[{"type":"概念",'
            '"topic_id":"T1","text":"题干","criterion":"判定要点","sources":[]}]}。'
        )
    else:
        instructions = (
            "从已经取样的原文出五道正式题。每题考实际理解，题干及判定要点均可从原文验证。"
            "四种题型各至少一道。每题选一个 topic_id，返回 questions 数组，每题包含 "
            "type、topic_id、text、criterion，及 sources 数组，"
            "每个来源含 evidence_id 和连续 quote。跨段分别引用，不拼接。"
            "证据不足时返回 missing（缺少依据的题型名称数组），不给出部分题组。"
        )
    context = {"types": QUESTION_TYPES, "topics": topics}
    if formal_assessment:
        context["learning_goal"] = learning_plan.get("goal", "")
        context["reading_goals"] = [row["goal"] for row in learning_plan["readings"]]
    try:
        return await _assess_once(mimo, instructions, context, evidence, registered_topics)
    except _AssessmentValidationError as error:
        if not formal_assessment:
            raise generation.invalid() from error
        _log_assessment_validation(error, attempt=1)
        repair = {"stage": error.stage}
        if error.question_number is not None:
            repair["question_number"] = error.question_number

    try:
        return await _assess_once(
            mimo,
            instructions
            + "上一组未通过校验，根据 repair 说明纠正。重新提交完整且符合资料知识点的五题。"
            "question_structure 表示题目的数量、字段或编号无效。"
            "knowledge_verdict 表示核验结果格式不完整。"
            "knowledge_fit 表示上组有题偏离资料，请紧扣已有知识点重新组卷。",
            {**context, "repair": repair},
            evidence,
            registered_topics,
        )
    except _AssessmentValidationError as error:
        _log_assessment_validation(error, attempt=2)
        raise


def _log_assessment_validation(error, *, attempt):
    _logger.warning(
        "learning_assessment_validation attempt=%s stage=%s question=%s",
        attempt,
        error.stage,
        error.question_number if error.question_number is not None else "-",
    )


def _optional_assessment_anchors(evidence, sources, *, limit=4):
    if not isinstance(sources, list):
        return []
    anchors = []
    for raw in sources[:limit]:
        try:
            anchors.append(_anchor(evidence, raw))
        except DemoError as error:
            if error.code != "LEARNING_INVALID_RESULT":
                raise
    return anchors


async def _assess_once(mimo, instructions, context, evidence, registered_topics):
    formal_assessment = registered_topics is not None
    topics = context["topics"]
    with _validate_assessment("question_structure"):
        if formal_assessment:
            result = await generation.request(
                mimo,
                instructions,
                context,
                evidence,
                assessment_generation=True,
                read_material=True,
            )
        else:
            result = await generation.request(mimo, instructions, context, evidence)
        if formal_assessment:
            if result.get("insufficient") is True:
                _insufficient_material()
        elif missing := result.get("missing"):
            if not all(
                isinstance(item, str) and item in QUESTION_TYPES
                for item in generation.items(missing, 1, len(QUESTION_TYPES))
            ):
                raise generation.invalid()
            insufficient(missing)
        candidates = generation.items(result.get("questions"), 5, 5)
    questions, types, seen = [], Counter(), set()
    for number, raw in enumerate(candidates, 1):
        with _validate_assessment("question_structure", number):
            raw = generation.mapping(raw)
            kind = generation.value(raw.get("type"), 12)
            topic = generation.value(raw.get("topic_id"), 12)
            text = generation.value(raw.get("text"), None if formal_assessment else 400)
            criterion = generation.value(raw.get("criterion"), None if formal_assessment else 550)
            if kind not in QUESTION_TYPES or topic not in topics or text in seen:
                raise generation.invalid()
        if formal_assessment:
            anchors = _optional_assessment_anchors(evidence, raw.get("sources"))
        else:
            anchors = [
                _anchor(evidence, item) for item in generation.items(raw.get("sources"), 1, 4)
            ]
        types[kind] += 1
        question = {
            "id": str(uuid4()),
            "type": kind,
            "topic": topics[topic],
            "text": text,
            "criterion": criterion,
            "sources": anchors,
        }
        if formal_assessment:
            question.update(
                topic_id=str(registered_topics[int(topic[1:]) - 1]["id"])
                if registered_topics
                else None,
                number=number,
                type_order=types[kind],
            )
        questions.append(question)
        seen.add(text)
    if formal_assessment:
        with _validate_assessment("knowledge_verdict"):
            await _verify_knowledge_fit(mimo, questions, context, evidence)
        return questions

    if missing := [kind for kind in QUESTION_TYPES if kind not in types]:
        insufficient(missing)
    checks = []
    for question in questions:
        quotes = "\n".join(item["quote"] for item in question["sources"])
        checks.extend(
            [(f"原文足以回答这道题：{question['text']}", quotes), (question["criterion"], quotes)]
        )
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


async def _verify_knowledge_fit(mimo, questions, context, evidence):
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
        f"须有恰好 {len(questions)} 个判定，每题对应一个。"
        "判断题干和判定要点是否符合所选资料的知识点。结合 evidence 与学习计划判断，"
        "允许同义转述、基础概念题和合理的应用推导。两者相关且不违背资料知识时，"
        "记布尔值 matches_knowledge=true，即使没有逐字引文。不要按题型分布或推理难度判断。"
        "从该题 quotes 中选出合起来能支持判定要点的原文，返回从 1 开始的 matching_quote_indices。"
        "只提到同一术语或只覆盖部分判定要点时返回空数组。"
        "没有匹配引文时，用 material_explanation（最多 300 字）解释题目运用了资料里的哪个知识点，"
        "必要时说明如何推导，不要编造引文和位置。"
        'JSON 结构示例（仅展示结构）：{"verdicts":'
        '[{"matches_knowledge":true,"matching_quote_indices":[],"material_explanation":"知识点说明"}]}。',
        {**context, "questions": criteria},
        evidence,
        assessment_generation=True,
    )
    verdicts = [
        generation.mapping(entry)
        for entry in generation.items(result.get("verdicts"), len(questions), len(questions))
    ]
    if any(type(entry.get("matches_knowledge")) is not bool for entry in verdicts):
        raise generation.invalid()
    for number, entry in enumerate(verdicts, 1):
        if not entry["matches_knowledge"]:
            raise _AssessmentValidationError("knowledge_fit", number)

    for question, verdict in zip(questions, verdicts, strict=True):
        indices = verdict.get("matching_quote_indices")
        matching = (
            {index for index in indices if type(index) is int}
            if isinstance(indices, list)
            else set()
        )
        question["sources"] = [
            anchor for index, anchor in enumerate(question["sources"], 1) if index in matching
        ]
        explanation = verdict.get("material_explanation")
        if not question["sources"] and isinstance(explanation, str) and explanation.strip():
            question["material_explanation"] = explanation.strip()[:300]


def _insufficient_material():
    raise DemoError(
        "LEARNING_INSUFFICIENT_EVIDENCE",
        "这份资料的知识点不足以生成五道不同考核题，请补充或重新选择资料。",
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
    expression = await asyncio.to_thread(expression_for, "review")
    sources = {
        (source["block_id"], source["start_offset"], source["end_offset"]): source
        for question in questions
        for source in question["sources"]
    }
    evidence = generation.Evidence(
        [{**source, "text": source["quote"]} for source in sources.values()]
    )
    contract = (
        "根据已经提交的五条判定给出简短复习建议，返回 text。可返回最多三条需回读的出处，"
        "放在 sources 中，每条包含 evidence_id 和原文连续 quote。无需回读时返回空数组。"
        "只写复习动作和回读位置。证据列表为空时依据答题反馈给出建议，sources 留空。"
    )
    facts = {
        "results": [
            {
                "topic": question["topic"],
                "rating": results[question["id"]]["rating"],
                "reason": results[question["id"]]["reason"],
                **(
                    {"material_explanation": question["material_explanation"]}
                    if question.get("material_explanation")
                    else {}
                ),
            }
            for question in questions
        ]
    }
    prompt = expression.prompt(contract)
    result = await generation.request(mimo, prompt, facts, evidence)
    body = generation.value(result.get("text"), None)
    rewritten = expression.blocked(body)
    if rewritten:
        result = await generation.request(mimo, prompt + expression.rewrite(body), facts, evidence)
        body = generation.value(result.get("text"), None)
        if expression.blocked(body):
            return {"text": "复习建议暂时无法交付，可继续查看逐题反馈。", "sources": []}, []
    anchors = (
        _optional_assessment_anchors(evidence, result.get("sources"), limit=3) if sources else []
    )
    if rewritten and anchors:
        try:
            await generation.verify(
                mimo, [(body, "\n".join(anchor["quote"] for anchor in anchors))]
            )
        except DemoError:
            return {"text": "复习建议暂时无法交付，可继续查看逐题反馈。", "sources": []}, []
    return {
        "text": body,
        "sources": [public_anchor(source) for source in anchors],
    }, anchors
