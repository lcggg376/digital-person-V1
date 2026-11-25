"""Transitions and public state for a V2.8 whole-document learning round."""

import json
from collections import Counter
from datetime import UTC, datetime
from hashlib import sha256
from uuid import uuid5

from starlette.concurrency import run_in_threadpool as background

from app.demo import DemoError
from app.learning import generation, whole_document
from app.learning.deepseek import RATINGS

_CARD_FIELDS = ("id", "type", "topic", "topic_id", "text", "number", "type_order")


def request_hash(action, inputs):
    arguments = {key: value for key, value in inputs.items() if value is not None and value != []}
    encoded = json.dumps([action, arguments], sort_keys=True, default=str).encode()
    return sha256(encoded).hexdigest()


def _card(question):
    return {key: question[key] for key in _CARD_FIELDS}


def _current(assessment):
    identity = assessment.get("current_question_id")
    return next(
        (question for question in assessment["questions"] if question["id"] == identity), None
    )


def _totals(assessment):
    results = assessment["results"]
    questions = assessment["questions"]
    total = Counter(question["type"] for question in questions)
    completed = Counter(question["type"] for question in questions if question["id"] in results)
    ratings = Counter(result["rating"] for result in results.values())
    return {
        "type_counts": {
            kind: {"total": total[kind], "completed": completed[kind]}
            for kind in whole_document.QUESTION_TYPES
        },
        "distribution": {rating: ratings[rating] for rating in RATINGS},
        "completed": len(results),
        "total": len(questions),
    }


def present(state, *, history=False):
    public = {"phase": state["phase"]}
    for name in ("summary", "plan"):
        if field := state.get(name):
            content = dict(field)
            if coverage := content.get("coverage"):
                content["coverage"] = {
                    **coverage,
                    "ranges": [{"title": row["title"]} for row in coverage.get("ranges", [])],
                }
            if name == "plan":
                content["readings"] = [
                    {key: value for key, value in item.items() if key != "source"}
                    for item in field["readings"]
                ]
            public[name] = content
    if "review" in state:
        public["review"] = state["review"]
    if assessment := state.get("assessment"):
        current = _current(assessment)
        if history and current and current["id"] not in assessment["results"]:
            current = None
        pending = assessment.get("pending_answer")
        view = {
            **_totals(assessment),
            "current_question_id": current["id"] if current else None,
            "current_question": _card(current) if current else None,
            "pending_answer": (
                {"question_id": pending["question_id"], "answer": pending["answer"]}
                if pending
                else None
            ),
            "feedback": assessment["results"].get(current["id"]) if current else None,
        }
        if history:
            view.update(
                questions=[
                    _card(question)
                    for question in assessment["questions"]
                    if question["id"] in assessment["results"]
                ],
                results=assessment["results"],
            )
        public["assessment"] = view
    return public


def _invalid(message, code="LEARNING_INVALID_ACTION"):
    return DemoError(code, message, 409, True)


class Session:
    def __init__(self, store, mimo, grader):
        self.store = store
        self.mimo = mimo
        self.grader = grader

    async def ask(self, record, scope, inputs):
        from app.knowledge.answer import answer

        if record["state"]["phase"] != "study":
            raise _invalid("请先进入自学环节再追问资料")
        question = (inputs.get("text") or "").strip()
        if not question:
            raise DemoError("LEARNING_INVALID_ACTION", "请输入问题", 422)
        return await answer(self.mimo, self.store.repository, question, [], scope)

    async def act(self, record, scope, operation_id, action, inputs, save):
        state = record["state"]
        if action in {"document-summary", "document-plan", "document-assessment"}:
            return await self.material(record, scope, action, inputs, save)
        if action in {"document-select", "document-continue"}:
            return await self.card(state, action, inputs, save)
        if action in {"document-answer", "document-retry"}:
            return await self.assess_answer(state, operation_id, action, inputs, save)
        if action == "document-results":
            return await self.results(state, operation_id, save)
        raise DemoError("LEARNING_INVALID_ACTION", "此操作不适用于当前学习记录", 422)

    async def material(self, record, scope, action, inputs, save):
        state = record["state"]
        field, phase, next_phase = {
            "document-summary": ("summary", "summary", "plan"),
            "document-plan": ("plan", "plan", "study"),
            "document-assessment": ("assessment", "study", "types"),
        }[action]
        if field in state:
            return record
        if phase != state["phase"]:
            raise _invalid("请先完成当前学习环节")
        topics = None
        if field == "assessment":
            topics = await background(self.store.enabled_topics, record["document_id"])
            if not topics:
                raise _invalid(
                    "请先在资料详情登记一个可学习主题，再开始考核", "LEARNING_TOPIC_REQUIRED"
                )
        batches, coverage = await background(
            whole_document.read_material, self.store.repository, scope
        )
        anchors, topic_ids = [], []
        if field == "summary":
            outcome = await whole_document.summarize(self.grader, batches, coverage)
        elif field == "plan":
            goal = inputs.get("text") or ""
            outcome, anchors = await whole_document.plan(self.grader, batches, coverage, goal)
            outcome["goal"] = goal
        else:
            questions = await whole_document.assess(
                self.grader, batches, state["plan"], registered_topics=topics
            )
            topic_ids = [question["topic_id"] for question in questions]
            anchors = [source for question in questions for source in question["sources"]]
            outcome = {"questions": questions, "results": {}}

        def update(saved):
            saved[field] = outcome
            saved["phase"] = next_phase

        return await save(update, anchors=anchors, topic_ids=topic_ids)

    async def card(self, state, action, inputs, save):
        phase = state["phase"]
        assessment = state.get("assessment")
        if phase not in {"types", "feedback"} or not assessment or len(assessment["results"]) == 5:
            raise _invalid("请完成当前题后再选择下一题")
        if action == "document-continue":
            if phase != "feedback":
                raise _invalid("当前没有需要继续的本题反馈")

            def continue_to_types(saved):
                saved["phase"] = "types"
                saved["assessment"].pop("current_question_id", None)

            return await save(continue_to_types)
        question = next(
            (
                question
                for question in assessment["questions"]
                if question["type"] == inputs.get("question_type")
                and question["id"] not in assessment["results"]
            ),
            None,
        )
        if not question:
            raise _invalid("该题型没有未评阅题目，请选择其他题型")

        def select(saved):
            saved["phase"] = "question"
            saved["assessment"]["current_question_id"] = question["id"]

        return await save(select, anchors=question["sources"])

    async def assess_answer(self, state, operation_id, action, inputs, save):
        assessment = state.get("assessment")
        question = _current(assessment) if assessment else None
        if not question or question["id"] != str(inputs.get("question_id")):
            raise _invalid("本次提交不属于当前的题卡")
        if action == "document-retry":
            pending = assessment.get("pending_answer")
            if state["phase"] != "pending_review" or not pending:
                raise _invalid("当前题没有可以重试的原答案")
            answer = pending["answer"]
        else:
            if state["phase"] != "question":
                raise _invalid("这道题已提交，请查看反馈或重试原答案")
            answer = (inputs.get("text") or "").strip()
            if not answer:
                raise DemoError("LEARNING_INVALID_ACTION", "请输入答案", 422)
        anchors = question["sources"]

        def save_pending(saved):
            saved["phase"] = "pending_review"
            saved["assessment"]["pending_answer"] = {
                "answer": answer,
                "question_id": question["id"],
                "operation_id": str(operation_id),
            }

        pending_record = await save(save_pending, anchors=anchors)
        grade = await self.grader.grade(question, answer)
        await generation.verify(
            self.grader,
            [(grade["reference_answer"], "\n".join(source["quote"] for source in anchors))],
        )
        finished = len(assessment["results"]) == 4

        def publish(saved):
            saved["phase"] = "feedback"
            saved_assessment = saved["assessment"]
            saved_assessment.pop("pending_answer")
            saved_assessment["results"][question["id"]] = {
                **grade,
                "question_id": question["id"],
                "question": question["text"],
                "topic_id": question["topic_id"],
                "answer": answer,
                "sources": [whole_document.public_anchor(source) for source in anchors],
                "graded_at": datetime.now(UTC).isoformat(),
            }

        return await save(
            publish,
            current=pending_record,
            identity=uuid5(operation_id, "v2.8-feedback"),
            anchors=anchors,
            finish=finished,
        )

    async def results(self, state, operation_id, save):
        assessment = state.get("assessment")
        if not assessment or len(assessment["results"]) != 5:
            raise _invalid("请完成五道题后查看复习结果")

        def show_results(saved):
            saved["phase"] = "results"
            saved["assessment"].pop("current_question_id", None)

        result_record = await save(show_results, allow_finished=True)
        if "review" in result_record["state"]:
            return result_record
        results = assessment["results"]
        questions = assessment["questions"]
        await background(
            self.store.validate_anchors,
            [source for question in questions for source in question["sources"]],
        )
        review, anchors = await whole_document.review(self.grader, questions, results)

        def save_review(saved):
            saved["review"] = review

        return await save(
            save_review,
            current=result_record,
            identity=uuid5(operation_id, "v2.8-review"),
            allow_finished=True,
            anchors=anchors,
        )
