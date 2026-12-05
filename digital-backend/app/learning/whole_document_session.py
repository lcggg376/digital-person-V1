"""Transitions and public state for a V2.8 whole-document learning round."""

import asyncio
import json
import logging
from collections import Counter
from datetime import UTC, datetime
from hashlib import sha256
from time import monotonic
from uuid import UUID, uuid4, uuid5

from starlette.concurrency import run_in_threadpool as background

from app.agent_harness import diagnostics
from app.agent_harness.runtime import Turn
from app.demo import DemoError
from app.learning import generation, opening, whole_document
from app.learning.deepseek import RATINGS, teaching_steps

_CARD_FIELDS = ("id", "type", "topic", "topic_id", "text", "number", "type_order")
ASSESSMENT_ACTIONS = frozenset(("document-answer", "document-retry"))
_assessment_logger = logging.getLogger("uvicorn.error.learning")


def request_hash(action, inputs):
    arguments = {
        key: value
        for key, value in inputs.items()
        if key != "retry_pending" and value is not None and value != []
    }
    encoded = json.dumps([action, arguments], sort_keys=True, default=str).encode()
    return sha256(encoded).hexdigest()


def _card(question):
    return {key: question[key] for key in _CARD_FIELDS}


def _current(assessment):
    identity = assessment.get("current_question_id")
    return next(
        (question for question in assessment["questions"] if question["id"] == identity), None
    )


def _feedback(result):
    if result is None:
        return None
    public = {key: val for key, val in result.items() if key != "submission_operation_id"}
    if question_id := result.get("question_id"):
        public.setdefault("feedback_id", str(uuid5(UUID(question_id), "learning-feedback")))
    return public


def assessment_receipt(record, question_id, operation_id, status):
    assessment = record["state"].get("assessment") or {}
    result = _feedback(assessment.get("results", {}).get(question_id))
    if status == "saved" and result is None:
        raise _conflict()
    pending = assessment.get("pending_answer")
    logical_id = (
        ((assessment.get("results") or {}).get(question_id) or {}).get("submission_operation_id")
        or (pending["operation_id"] if pending and pending["question_id"] == question_id else None)
        or str(operation_id)
    )
    receipt = {
        "status": status,
        "question_id": question_id,
        "operation_id": logical_id,
        "auto_play": status == "saved",
    }
    if result:
        receipt.update(feedback_id=result.get("feedback_id"), feedback=result)
    return receipt


def log_assessment(operation_id, started, outcome, *, attempt_id=None):
    _assessment_logger.info(
        "learning_assessment operation_id=%s step=%s attempt_id=%s elapsed_ms=%d outcome=%s",
        operation_id,
        "attempt" if attempt_id is not None else "delivery",
        attempt_id or "-",
        int((monotonic() - started) * 1000),
        outcome,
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
                {field: pending[field] for field in ("question_id", "answer", "operation_id")}
                if pending
                else None
            ),
            "feedback": _feedback(assessment["results"].get(current["id"])) if current else None,
        }
        if history:
            view.update(
                questions=[
                    _card(question)
                    for question in assessment["questions"]
                    if question["id"] in assessment["results"]
                ],
                results={
                    identity: _feedback(item) for identity, item in assessment["results"].items()
                },
            )
        public["assessment"] = view
    return public


def _invalid(message, code="LEARNING_INVALID_ACTION"):
    return DemoError(code, message, 409, True)


def _conflict(message="学习进度已更新，请刷新后重试"):
    return _invalid(message, "LEARNING_CONFLICT")


class Session:
    def __init__(self, store, grader, personality_store=None):
        self.store = store
        self.grader = grader
        self.personality_store = personality_store

    async def act(self, record, scope, operation_id, action, inputs, save):
        state = record["state"]
        if action in {"document-summary", "document-plan", "document-assessment"}:
            turn = Turn.start(
                operation_id, inputs.get("conversation_id"), (), learning_id=record["id"]
            )
            started_at, started, steps = diagnostics.now(), monotonic(), []
            trace = teaching_steps.set(steps)
            status = "error"
            try:
                result = await self.material(record, scope, action, inputs, save)
                status = "answered"
                return result
            except DemoError as error:
                status = error.code
                raise
            except asyncio.CancelledError:
                status = "cancelled"
                raise
            finally:
                teaching_steps.reset(trace)
                if steps:
                    diagnostics.submit(
                        self.store.repository,
                        turn,
                        started_at,
                        status,
                        monotonic() - started,
                        steps,
                    )
        if action in {"document-select", "document-continue"}:
            return await self.card(state, action, inputs, save)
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
        if field in {"summary", "plan"}:
            from app.personality import load_personality

            personality = await background(load_personality, self.personality_store)
        batches, coverage = await background(
            whole_document.read_material, self.store.repository, scope
        )
        anchors, topic_ids = [], []
        first_opening = None
        if field == "summary":
            outcome = await whole_document.summarize(
                self.grader, batches, coverage, overview=True, personality=personality
            )
            first_opening = await opening.prepare(
                self.store.repository,
                self.grader,
                record,
                inputs.get("text") or "",
                personality,
                summary=outcome["text"],
            )
        elif field == "plan":
            goal = inputs.get("text") or ""
            outcome, anchors = await whole_document.plan(
                self.grader,
                batches,
                coverage,
                goal,
                flexible=True,
                summary=state.get("summary", {}).get("text", ""),
                personality=personality,
            )
            outcome["goal"] = goal
        else:
            topics = await background(self.store.enabled_topics, record["document_id"])
            questions = await whole_document.assess(
                self.grader, batches, state["plan"], registered_topics=topics
            )
            topic_ids = [question["topic_id"] for question in questions if question["topic_id"]]
            anchors = [source for question in questions for source in question["sources"]]
            outcome = {"questions": questions, "results": {}}

        def update(saved):
            saved[field] = outcome
            saved["phase"] = next_phase

        return await save(update, anchors=anchors, topic_ids=topic_ids, opening=first_opening)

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

    async def assess_answer(
        self, record_id, revision, operation_id, action, inputs, fingerprint, save
    ):
        question_id = str(inputs.get("question_id"))
        answer = (inputs.get("text") or "").strip()
        legacy_retry = action == "document-retry"
        retry = legacy_retry or inputs.get("retry_pending") is True
        async with self.store.own_assessment_attempt(record_id) as owned:
            record = await background(self.store.get, record_id)
            state = record["state"]
            assessment = state.get("assessment") or {}
            question = _current(assessment) if assessment else None
            pending = assessment.get("pending_answer")
            result = assessment.get("results", {}).get(question_id)
            logical = result or (
                pending if pending and pending["question_id"] == question_id else {}
            )
            submission_id = logical.get("submission_operation_id") or logical.get("operation_id")
            same_submission = submission_id == str(operation_id)

            def receipt(current, status):
                return current, assessment_receipt(current, question_id, operation_id, status)

            if same_submission:
                if legacy_retry or answer != logical.get("answer"):
                    raise _conflict("此操作标识对应不同作答")
                if result or not retry or record["revision"] > revision:
                    return receipt(record, "replayed")
            else:
                previous = await background(
                    self.store.operation_applied, record_id, operation_id, fingerprint
                )
                if previous:
                    return receipt(previous, "replayed")
                if retry and not legacy_retry:
                    raise _conflict("重试必须使用当前待评答案的原提交标识")

            if not question:
                raise _invalid("请先打开当前考核题")
            if question["id"] != question_id:
                raise _conflict("本次提交不属于当前的题卡")
            if result:
                if not retry and answer == result["answer"]:
                    return receipt(record, "replayed")
                raise _conflict("本题已有正式评阅，请查看原反馈")
            if pending:
                if not legacy_retry and answer != pending["answer"]:
                    raise _conflict("本题已有不同的待评答案")
                if not retry or not owned:
                    return receipt(record, "pending")
                answer = pending["answer"]
                submission_id = pending["operation_id"]
            elif retry:
                raise _conflict("当前题没有可以重试的原答案")
            elif state["phase"] != "question" or not answer:
                raise DemoError("LEARNING_INVALID_ACTION", "请输入当前题的作答", 422)
            else:
                submission_id = str(operation_id)
            if record["status"] != "active" or record["revision"] != revision:
                raise _conflict()
            if not owned:
                raise _invalid("正在评阅本题，请稍候", "LEARNING_REVIEW_IN_PROGRESS")
            completed = await self._grade(
                record,
                question,
                answer,
                submission_id,
                operation_id,
                save,
                new_attempt_operation=retry and not legacy_retry,
            )
            return receipt(completed, "saved")

    async def _grade(
        self, record, question, answer, submission_id, operation_id, save, *, new_attempt_operation
    ):
        attempt_id = uuid4()
        anchors = question["sources"]
        feedback_anchors = anchors
        material_explanation = question.get("material_explanation")

        def save_pending(saved):
            saved["phase"] = "pending_review"
            saved["assessment"]["pending_answer"] = {
                "answer": answer,
                "question_id": question["id"],
                "operation_id": submission_id,
                "attempt_id": str(attempt_id),
            }

        finished = len(record["state"]["assessment"]["results"]) == 4

        def publish(saved):
            saved_assessment = saved["assessment"]
            pending = saved_assessment.get("pending_answer")
            if not pending or pending.get("attempt_id") != str(attempt_id):
                raise _conflict()
            saved["phase"] = "feedback"
            saved_assessment.pop("pending_answer")
            feedback = {
                **grade,
                "question_id": question["id"],
                "question": question["text"],
                "submission_operation_id": submission_id,
                "feedback_id": str(uuid5(UUID(question["id"]), "learning-feedback")),
                "topic_id": question["topic_id"],
                "answer": answer,
                "sources": [whole_document.public_anchor(source) for source in feedback_anchors],
                "graded_at": datetime.now(UTC).isoformat(),
            }
            if material_explanation:
                feedback["material_explanation"] = material_explanation
            saved_assessment["results"][question["id"]] = feedback

        started, outcome = monotonic(), "error"
        try:
            pending_record = await save(
                save_pending,
                current=record,
                identity=attempt_id if new_attempt_operation else operation_id,
                anchors=anchors,
            )
            pending = pending_record["state"]["assessment"].get("pending_answer")
            if not pending or pending.get("attempt_id") != str(attempt_id):
                raise _conflict()
            grade = await self.grader.grade(question, answer)
            if anchors:
                try:
                    await generation.verify(
                        self.grader,
                        [(grade["reference_answer"], "\n".join(s["quote"] for s in anchors))],
                    )
                except DemoError:
                    # Use the vetted key points when the generated reference cannot be confirmed.
                    grade["reference_answer"] = question["criterion"]
                    feedback_anchors = []
            result = await save(
                publish,
                current=pending_record,
                identity=uuid5(attempt_id, "learning-feedback"),
                anchors=anchors,
                finish=finished,
            )
            outcome = "saved"
            return result
        except DemoError as error:
            outcome = error.code
            raise
        except asyncio.CancelledError:
            outcome = "cancelled"
            raise
        finally:
            log_assessment(submission_id, started, outcome, attempt_id=attempt_id)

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
