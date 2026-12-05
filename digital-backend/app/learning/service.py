"""Explicit learning actions shared by text controls and speech transcripts."""

from __future__ import annotations

import asyncio
import re
from collections import OrderedDict
from collections.abc import Awaitable, Callable
from copy import deepcopy
from dataclasses import dataclass, replace
from time import monotonic
from typing import TYPE_CHECKING
from uuid import UUID, uuid4, uuid5

from starlette.concurrency import run_in_threadpool as background

from app.demo import DemoError
from app.learning import generation, whole_document, whole_document_session

if TYPE_CHECKING:
    from app.agent_harness.runtime import Turn

PROMPT = "你现在对这部分已经会什么？"
RATINGS = {"mastered": "已掌握", "not-mastered": "未掌握", "unclear": "模糊"}
END_COMMANDS = {"结束学习", "结束本次学习"}
QUIZ_COMMAND = re.compile(
    r"\s*(?:第\s*([1-9][0-9]*|[一二三四五六七八九十])\s*阶段|本阶段|这个阶段)?"
    r"\s*(?:我)?\s*(?:已经?学完了?|学完了?|完成了?|开始考核|请考核)"
    r"(?:[，,。 ]*(?:开始考核|请考核))?[。！!！\s]*"
)
DIRECT_QUIZ_COMMAND = re.compile(
    r"\s*(?:请|我想|我要)?\s*(?:直接)?\s*(?:考核|考|测试)\s*"
    r"第\s*([1-9][0-9]*|[一二三四五六七八九十])\s*阶段[。！!？?\s]*"
)
CHINESE_STAGE = {value: index for index, value in enumerate("一二三四五六七八九十", 1)}


def problem(message, code="LEARNING_INVALID_ACTION", status=409):
    return DemoError(code, message, status, status == 409)


def is_end_command(text):
    return bool(text and text.strip().rstrip("。！! ") in END_COMMANDS)


@dataclass(frozen=True)
class StudyReply:
    content: dict
    turn: Turn
    verify: Callable[[], Awaitable[None]]


def message(text, citations=()):
    from app.learning_speech import spoken_learning_text

    return {
        "assistant_text": text,
        "speech_text": spoken_learning_text(text),
        "citations": list(citations),
    }


def rendered(value):
    return message(value["assistant_text"], value.get("citations", []))


def scope_for(record):
    return {
        "documents": [
            {
                key: record[key]
                for key in ("document_id", "parse_version", "chapter_id")
                if record.get(key) is not None
            }
        ]
    }


def _current(record):
    state = record["state"]
    return _stage(state, state.get("current_stage_id"))


def _stage(state, stage_id):
    if stage_id is None:
        return None
    return next((stage for stage in state["stages"] if stage["id"] == str(stage_id)), None)


def _stage_or_error(state, stage_id):
    result = _stage(state, stage_id)
    if result is None:
        raise problem("请选择当前学习规划中的阶段")
    return result


def _question(assessment):
    position = assessment["position"]
    return assessment["questions"][position] if position < 5 else None


def _mark(message_data):
    if not message_data:
        return None
    return rendered(message_data)


def _question_message(question):
    if question is None:
        return message("本阶段五道题已处理。可以查看考核结果，再决定复习或继续学习。")
    label = "（通用知识）" if question["basis"] == "general" else ""
    return message(
        f"{question['text']}{label}", [question["source"]] if question.get("source") else []
    )


def _result_message(result):
    prefix = "通用知识，" if result["basis"] == "general" else ""
    sources = [result["source"]] if result.get("source") else []
    evaluation = f"{prefix}{result['rating']}。{result['feedback']}"
    explanation = result.get("source_explanation")
    if explanation:
        evaluation += f"\n原文依据：{explanation}"
    return message(evaluation, sources)


def _review_points(stage, assessment):
    reasons = {point["id"]: [] for point in stage["points"]}
    for question in assessment["questions"]:
        result = assessment["results"].get(question["id"])
        if not result or result["rating"] == "答对":
            continue
        for point_id in question["point_ids"]:
            reasons[point_id].append(
                {
                    "rating": result["rating"],
                    "feedback": result.get("feedback"),
                    "source": result.get("source") or question.get("source"),
                }
            )
    return [
        {"point_id": point["id"], "title": point["title"], "reasons": reasons[point["id"]]}
        for point in stage["points"]
        if reasons[point["id"]]
    ]


def _summary_progress(state):
    lines, sources, progress = [], [], []
    for stage in state["stages"]:
        intro = stage.get("intro")
        assessment = stage.get("assessment")
        results = (assessment or {}).get("results", {})
        if intro:
            phase = "已简讲"
            for source in intro.get("citations", []):
                if source not in sources:
                    sources.append(source)
        else:
            phase = "已进入考核" if assessment else "尚未开始"
        answered = sum(result["status"] == "answered" for result in results.values())
        skipped = len(results) - answered
        pending = len(assessment["questions"]) - len(results) if assessment else None
        counts = f"作答 {answered} 题、跳过 {skipped} 题、未处理 {pending} 题"
        if pending is None:
            counts = "尚未开始考核"
        self_ratings = [
            f"{point['title']}（{RATINGS[stage['point_ratings'][point['id']]]}）"
            for point in stage["points"]
            if point["id"] in stage["point_ratings"]
        ]
        if stage.get("stage_rating") == "mastered":
            self_ratings.insert(0, "整个阶段（已掌握）")
        elif stage.get("stage_rating") == "later":
            self_ratings.insert(0, "整个阶段（稍后学习）")
        line = f"「{stage['title']}」{phase}。{counts}。"
        if self_ratings:
            line += f"用户自评：{'、'.join(self_ratings)}。"
        review = _review_points(stage, assessment) if assessment else []
        review_labels = []
        for item in review[:3]:
            ratings = "、".join(dict.fromkeys(reason["rating"] for reason in item["reasons"]))
            review_labels.append(f"{item['title']}（{ratings}）")
            for reason in item["reasons"]:
                if reason["source"] and reason["source"] not in sources:
                    sources.append(reason["source"])
        if review_labels:
            line += f"可回顾：{'、'.join(review_labels)}。"
        feedback = [
            result["feedback"][:120] for result in results.values() if result.get("feedback")
        ]
        if feedback:
            line += f"答题反馈：{feedback[-1]}"
        lines.append(line)
        progress.append(
            {
                "stage": stage["title"],
                "phase": phase,
                "counts": counts,
                "self_ratings": self_ratings,
                "needs_review": review_labels,
                "feedback": feedback,
            }
        )
    return lines, sources, progress


def _source_status(value, record):
    if isinstance(value, dict):
        if {"document_id", "parse_version", "block_id", "display_name", "locator"} <= value.keys():
            value["display_name"] = record["document_name"]
            value.setdefault("available", record["source_available"])
        for child in value.values():
            _source_status(child, record)
    elif isinstance(value, list):
        for child in value:
            _source_status(child, record)


def _record_public(record, *, history=False):
    if record is None:
        return None
    record = deepcopy(record)
    opening_pending = record.pop("opening_pending", False)
    if record.get("workflow") == "whole_document":
        state = record["state"]
        if record.get("rules_version") == "2.8":
            record["state"] = whole_document_session.present(state, history=history)
            if opening_pending and not history and record["status"] == "active":
                record["opening_pending"] = True
            _source_status(record["state"], record)
            return record
        if plan := state.get("plan"):
            for item in plan["readings"]:
                item.pop("source", None)
        if assessment := state.get("assessment"):
            assessment["questions"] = [
                {key: question[key] for key in ("id", "type", "topic", "text")}
                for question in assessment["questions"]
            ]
        _source_status(state, record)
        return record
    finished = record["status"] != "active"
    for stage in record["state"]["stages"]:
        assessment = stage.get("assessment")
        if assessment is None:
            continue
        if not finished:
            assessment["questions"] = assessment["questions"][: assessment["position"] + 1]
        for question in assessment["questions"]:
            question.pop("criterion", None)
            question.pop("quote", None)
    _source_status(record["state"], record)
    return record


def _reply(record, spoken=None, notice=None):
    result = {"record": _record_public(record)}
    if spoken:
        result["message"] = spoken
    if notice:
        result["notice"] = notice
    return result


def _previous_target(scope, target):
    documents = scope.get("documents", []) if isinstance(scope, dict) else []
    if not isinstance(documents, list) or len(documents) != 1 or not isinstance(documents[0], dict):
        return False
    first = documents[0]
    return all(
        str(first.get(key)) == str(target.get(key))
        for key in ("document_id", "chapter_id", "parse_version")
    )


class LearningService:
    def __init__(self, store, text_model, registry, *, grader=None, harness_state=None):
        self.store, self.text_model, self.registry = store, text_model, registry
        self.harness_state = harness_state
        self.repository = store.repository
        self.drafts = OrderedDict()
        self.stage_drafts = OrderedDict()
        self.operations = {}
        self.operation_hashes = {}
        self.plans = {}
        self.cancelled = OrderedDict()
        self.whole_document_session = whole_document_session.Session(
            store, grader, getattr(harness_state, "personality_store", None)
        )

    async def records(self, **values):
        result = await background(self.store.list_records, **values)
        return {**result, "items": [_record_public(record) for record in result["items"]]}

    async def record(self, record_id, *, history=False):
        return _record_public(await background(self.store.get, record_id), history=history)

    async def open_whole_document(self, scope, *, rules_version="1"):
        return _reply(
            await background(self.store.open_whole_document, scope, rules_version=rules_version)
        )

    async def prepare(self, scope):
        target = await background(self.store.resolve_scope, scope)
        active = await background(self.store.current, scope)
        return {"target": target, "active_record": _record_public(active), "prompt": PROMPT}

    def _remember_cancellation(self, key):
        self.cancelled[key] = None
        if len(self.cancelled) > 128:
            self.cancelled.popitem(last=False)

    async def plan(self, scope, baseline, draft_id=None, instruction=None, request_id=None):
        if request_id is None:
            return await self._plan(scope, baseline, draft_id, instruction)
        if request_id in self.cancelled:
            raise problem("规划已取消，请重新发起", "LEARNING_CANCELLED")
        if existing := self.plans.get(request_id):
            return await asyncio.shield(existing)
        task = asyncio.create_task(self._plan(scope, baseline, draft_id, instruction))
        self.plans[request_id] = task
        try:
            return await task
        except asyncio.CancelledError as error:
            if asyncio.current_task().cancelling():
                raise
            raise problem("规划已取消，请重新发起", "LEARNING_CANCELLED") from error
        finally:
            self.plans.pop(request_id, None)

    async def _check_history(self, identities):
        try:
            for identity in identities:
                await background(self.store.get, identity)
        except DemoError as error:
            if error.code != "LEARNING_NOT_FOUND":
                raise
            raise problem("学习历史已更新，请重新拟定规划", "LEARNING_CONFLICT") from error

    async def _plan(self, scope, baseline, draft_id, instruction):
        previous = self.drafts.get(draft_id) if draft_id is not None else None
        if draft_id is not None and previous is None:
            raise problem("规划草稿已不可用，请重新拟定")
        target = await background(self.store.resolve_scope, scope)
        if previous and not _previous_target(scope, previous["target"]):
            raise problem("学习对象已经改变，请重新拟定")
        if previous and not instruction:
            raise problem("请说明你希望怎样调整规划")
        baseline = previous["baseline"] if previous else baseline
        if not baseline or not baseline.strip():
            raise problem(PROMPT, status=422)
        records = await background(
            self.store.list_records,
            document_id=target["document_id"],
            chapter_id=target["chapter_id"],
            limit=5,
        )
        scoped_history = [item for item in records["items"] if item.get("source_available")]
        history_ids = list(
            dict.fromkeys(
                [item["id"] for item in scoped_history]
                + (previous["history_ids"] if previous else [])
            )
        )
        active = await background(self.store.current, scope)
        registry_token = self.registry.register(scope, asyncio.current_task())
        try:
            if history_ids:
                async with self.registry.guard(registry_token):
                    await self._check_history(history_ids)
            state = await generation.planning(
                self.text_model,
                self.repository,
                scope,
                target,
                baseline.strip(),
                scoped_history,
                generation.compact_draft(previous),
                instruction,
            )
            async with self.registry.guard(registry_token):
                await background(self.store.resolve_scope, scope)
                # History must still be available if it informed this draft.
                await self._check_history(history_ids)
                identity = uuid4()
                self.drafts[identity] = {
                    **state,
                    "scope": scope,
                    "target": target,
                    "previous_record": active["id"] if active else None,
                    "history_ids": history_ids,
                }
                if len(self.drafts) > 64:
                    self.drafts.popitem(last=False)
                return {"id": identity, **state}
        except asyncio.CancelledError:
            if registry_token.invalid:
                raise problem("所选资料已删除，请重新选择", "SCOPE_INVALID") from None
            raise
        finally:
            self.registry.unregister(registry_token)

    async def confirm(self, draft_id, remove_stage_ids):
        draft = self.drafts.get(draft_id)
        if draft is None:
            return await self.record(draft_id)
        stages = [stage for stage in draft["stages"] if stage["id"] not in remove_stage_ids]
        if not stages:
            raise problem("请至少保留一个学习阶段", status=422)
        state = {
            "title": draft["title"],
            "baseline": draft["baseline"],
            "stages": stages,
            "phase": "planned",
            "started": False,
        }
        async with self.registry.lock:
            await self._check_history(draft["history_ids"])
            result = await background(
                self.store.confirm,
                draft["scope"],
                draft_id,
                state,
                replaces=draft["previous_record"],
            )
        self.drafts.pop(draft_id, None)
        return _record_public(result)

    async def delete(self, record_id):
        # Publication and deletion use the same lock as source invalidation.
        def invalidate():
            self.registry.invalidate_learning(record_id)
            for key, task in tuple(self.operations.items()):
                if key[0] == record_id and not task.done() and not task.cancelling():
                    task.cancel()

        async with self.registry.lock:
            deletion = asyncio.create_task(background(self.store.delete, record_id))
            try:
                await asyncio.shield(deletion)
            except asyncio.CancelledError:
                await deletion
                invalidate()
                raise
            invalidate()

    async def cancel(self, record_id, operation_id):
        key = (record_id, operation_id)
        self._remember_cancellation(key)
        task = self.operations.get(key)
        if task is not None:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

    async def cancel_plan(self, request_id):
        self._remember_cancellation(request_id)
        if task := self.plans.get(request_id):
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

    async def react_to_text(
        self,
        record_id,
        revision,
        operation_id,
        text,
        *,
        expected_scope,
        conversation_id=None,
        harness_history=(),
    ):
        record = await background(self.store.get, record_id)
        if not _previous_target(expected_scope, record):
            raise problem("当前资料范围与学习记录不一致，请重新选择", "SCOPE_INVALID")
        if record.get("rules_version") == "2.8":
            return await self.act(
                record_id,
                revision,
                operation_id,
                "document-ask",
                text=text,
                conversation_id=conversation_id,
                harness_history=list(harness_history),
            )
        return await self.act(
            record_id,
            revision,
            operation_id,
            "text",
            text=text,
            conversation_id=conversation_id,
            harness_history=list(harness_history),
        )

    async def act(self, record_id, revision, operation_id, action, **inputs):
        if action not in whole_document_session.ASSESSMENT_ACTIONS:
            return await self._act(record_id, revision, operation_id, action, inputs)
        started, outcome = monotonic(), "error"
        try:
            result = await self._act(record_id, revision, operation_id, action, inputs)
            outcome = result.get("assessment_receipt", {}).get("status", "legacy")
            return result
        except DemoError as error:
            outcome = error.code
            raise
        except asyncio.CancelledError:
            outcome = "cancelled"
            raise
        finally:
            whole_document_session.log_assessment(operation_id, started, outcome)

    async def _act(self, record_id, revision, operation_id, action, inputs):
        key = (record_id, operation_id)
        if inputs.get("retry_pending") and action != "document-answer":
            raise problem("重试标记只适用于整份资料作答", status=422)
        fingerprint = (
            whole_document_session.request_hash(action, inputs)
            if action.startswith("document-")
            else None
        )
        if key in self.cancelled and not inputs.get("retry_pending"):
            if fingerprint is not None:
                previous = await background(
                    self.store.operation_applied, record_id, operation_id, fingerprint
                )
                if previous:
                    response = _reply(previous)
                    if previous.get("rules_version") == "2.8" and action in (
                        whole_document_session.ASSESSMENT_ACTIONS
                    ):
                        response["assessment_receipt"] = whole_document_session.assessment_receipt(
                            previous, str(inputs.get("question_id")), operation_id, "replayed"
                        )
                    return response
            raise problem("本次学习操作已停止", "LEARNING_CANCELLED")
        if existing := self.operations.get(key):
            if self.operation_hashes.get(key) != fingerprint:
                raise problem("此操作标识对应不同请求，请刷新后重试", "LEARNING_CONFLICT")
            response = await asyncio.shield(existing)
            if isinstance(response, StudyReply):
                return response
            if receipt := response.get("assessment_receipt"):
                return {
                    **response,
                    "assessment_receipt": {**receipt, "status": "replayed", "auto_play": False},
                }
            return response
        deadline = None
        if action == "document-ask":
            from app.agent_harness.history import HistoryPair
            from app.agent_harness.runtime import Turn
            from app.companion_turn import current_expression

            pairs = [HistoryPair.model_validate(item) for item in inputs.get("harness_history", [])]
            turn = Turn.start(
                operation_id,
                inputs.get("conversation_id"),
                pairs,
                learning_id=record_id,
                revision=revision,
            )
            expression = current_expression()
            if expression is not None and expression.deadline is not None:
                turn = replace(turn, deadline=expression.deadline)
            inputs["_harness_turn"] = turn
            deadline = turn.deadline

        async def perform():
            try:
                async with asyncio.timeout_at(deadline):
                    return await self._perform(
                        record_id, revision, operation_id, action, inputs, fingerprint
                    )
            except TimeoutError:
                if deadline is None:
                    raise
                from app.agent_harness.runtime import timeout_error

                raise timeout_error() from None

        task = asyncio.create_task(perform())
        self.operations[key] = task
        self.operation_hashes[key] = fingerprint
        try:
            return await task
        except asyncio.CancelledError as error:
            if asyncio.current_task().cancelling():
                raise
            raise problem("本次学习操作已停止", "LEARNING_CANCELLED") from error
        finally:
            self.operations.pop(key, None)
            self.operation_hashes.pop(key, None)

    async def _perform(self, record_id, revision, operation_id, action, inputs, fingerprint):
        record = None
        if action in whole_document_session.ASSESSMENT_ACTIONS:
            record = await background(self.store.get, record_id)
            if record.get("rules_version") == "2.8":
                return await self._whole_document(
                    record, revision, operation_id, action, inputs, fingerprint
                )
            if inputs.get("retry_pending"):
                raise problem("原答案重试只适用于 V2.8 整份资料学习", status=422)
        text = inputs.get("text")
        if action == "text" and is_end_command(text):
            action = "end"
        previous = await background(
            self.store.operation_applied, record_id, operation_id, fingerprint
        )
        if previous:
            replay = (
                self._replay_message(previous, operation_id, action, inputs)
                if previous["source_available"] and previous.get("workflow") != "whole_document"
                else None
            )
            return _reply(previous, replay)
        if record is None:
            record = await background(self.store.get, record_id)
        workflow = record.get("workflow", "guided")
        if action.startswith("document-") != (workflow == "whole_document"):
            raise problem("此操作不适用于当前学习记录", status=422)
        if workflow == "whole_document":
            return await self._whole_document(
                record, revision, operation_id, action, inputs, fingerprint
            )
        waiting = self._matches_pending(record, operation_id, action)
        if not waiting and action == "end" and record["revision"] == revision + 1:
            current = _current(record)
            pending = ((current or {}).get("assessment") or {}).get("pending_answer")
            if pending:
                task = self.operations.get((record_id, UUID(pending["operation_id"])))
                waiting = task is not None and not task.done()
        if record["revision"] != revision and not waiting:
            raise problem("学习进度已更新，请刷新后重试", "LEARNING_CONFLICT")
        if record["status"] != "active" and not (
            record["status"] == "finished" and action in {"summarize", "end"}
        ):
            raise problem("本次学习已结束或已重新规划")
        scope = scope_for(record)
        token = self.registry.register(scope, asyncio.current_task(), learning_id=record_id)
        try:
            async with self.registry.guard(token):
                await background(self.store.resolve_scope, scope)
            return await self._dispatch(record, operation_id, action, inputs, scope, token)
        except asyncio.CancelledError:
            if token.learning_deleted:
                raise problem("学习记录已删除", "LEARNING_NOT_FOUND", 404) from None
            if token.invalid:
                raise problem("所选资料已删除，请重新选择", "SCOPE_INVALID") from None
            raise
        finally:
            self.registry.unregister(token)

    async def _whole_document(self, record, revision, operation_id, action, inputs, fingerprint):
        is_v28 = record.get("rules_version") == "2.8"
        is_assessment = is_v28 and action in whole_document_session.ASSESSMENT_ACTIONS
        can_open_finished = (
            is_v28
            and action in {"document-ask", "document-results"}
            and record["status"] == "finished"
        )
        if not is_assessment and (
            record["revision"] != revision
            or (record["status"] != "active" and not can_open_finished)
        ):
            raise problem("学习进度已更新，请刷新后重试", "LEARNING_CONFLICT")
        scope = scope_for(record)
        token = self.registry.register(scope, asyncio.current_task(), learning_id=record["id"])
        try:
            if not is_assessment:
                async with self.registry.guard(token):
                    await background(self.store.resolve_scope, scope, workflow="whole_document")
            async with asyncio.timeout(180):
                if is_v28:

                    async def save(update, *, current=record, identity=operation_id, **options):
                        return await self._save(
                            current, identity, token, update, request_hash=fingerprint, **options
                        )

                    if action == "document-ask":
                        from app.agent_harness.runtime import answer
                        from app.companion_turn import current_expression, expressing, memory_reply
                        from app.personality import Scene

                        turn = inputs["_harness_turn"]
                        question = (inputs.get("text") or "").strip()
                        if not question:
                            raise problem("请输入问题", status=422)
                        expression = current_expression()
                        if expression is not None and record["state"]["phase"] in {
                            "types",
                            "question",
                            "pending_review",
                            "feedback",
                            "results",
                        }:
                            expression = replace(expression, scene=Scene.DOCUMENT_QA)
                        with expressing(expression):
                            spoken = await memory_reply(
                                self.harness_state, operation_id, question, expression, scoped=True
                            )
                            if spoken is None:
                                spoken = await answer(
                                    self.harness_state.harness_provider,
                                    self.harness_state.harness_key,
                                    self.repository,
                                    question,
                                    scope,
                                    replace(turn, title=record["document_name"]),
                                    mode="hybrid",
                                    locked=False,
                                )

                        async def verify():
                            if (record["id"], operation_id) in self.cancelled:
                                raise problem("本次学习操作已停止", "LEARNING_CANCELLED")
                            await background(
                                self.store.resolve_scope, scope, workflow="whole_document"
                            )
                            current = await background(self.store.get, record["id"])
                            if current["revision"] != record["revision"]:
                                raise problem("学习进度已更新，请刷新后重试", "LEARNING_CONFLICT")
                            if (record["id"], operation_id) in self.cancelled:
                                raise problem("本次学习操作已停止", "LEARNING_CANCELLED")

                        return StudyReply(_reply(record, spoken), turn, verify)
                    if is_assessment:
                        updated, receipt = await self.whole_document_session.assess_answer(
                            record["id"], revision, operation_id, action, inputs, fingerprint, save
                        )
                        return {**_reply(updated), "assessment_receipt": receipt}
                    updated = await self.whole_document_session.act(
                        record, scope, operation_id, action, inputs, save
                    )
                    response = _reply(updated)
                    if action == "document-summary" and "summary" not in record["state"]:
                        if opening := await background(self.store.pending_opening, record["id"]):
                            response["opening"] = opening
                    return response
                if action in {
                    "document-ask",
                    "document-select",
                    "document-continue",
                    "document-retry",
                    "document-results",
                }:
                    raise problem("此操作不适用于当前学习记录", status=422)
                return await self._whole_document_action(
                    record, operation_id, action, inputs, scope, token
                )
        except TimeoutError:
            raise problem("整份资料学习操作超时，请重试", "UPSTREAM_TIMEOUT", 504) from None
        except asyncio.CancelledError:
            if token.learning_deleted:
                raise problem("学习记录已删除", "LEARNING_NOT_FOUND", 404) from None
            if token.invalid:
                raise problem("所选资料已删除，请重新选择", "SCOPE_INVALID") from None
            raise
        finally:
            self.registry.unregister(token)

    async def _whole_document_action(self, record, operation_id, action, inputs, scope, token):
        state = record["state"]
        if action == "document-answer":
            return await self._whole_document_answer(record, operation_id, inputs, token)
        field = {
            "document-summary": "summary",
            "document-plan": "plan",
            "document-assessment": "assessment",
        }[action]
        if field in state:
            return _reply(record)
        if field == "assessment" and "plan" not in state:
            raise problem("请先生成学习规划，再开始考核", "LEARNING_PLAN_REQUIRED")
        batches, coverage = await background(whole_document.read_material, self.repository, scope)
        anchors = []
        if field == "summary":
            outcome = await whole_document.summarize(self.text_model, batches, coverage)
        elif field == "plan":
            outcome, anchors = await whole_document.plan(
                self.text_model, batches, coverage, inputs.get("text") or ""
            )
        else:
            questions = await whole_document.assess(self.text_model, batches, state["plan"])
            anchors = [source for question in questions for source in question["sources"]]
            outcome = {"questions": questions, "results": {}}

        def update(saved):
            saved[field] = outcome

        return _reply(await self._save(record, operation_id, token, update, anchors=anchors))

    async def _whole_document_answer(self, record, operation_id, inputs, token):
        assessment = record["state"].get("assessment")
        if assessment is None:
            raise problem("请先生成整份资料题组")
        question_id = str(inputs.get("question_id"))
        question = next(
            (item for item in assessment["questions"] if item["id"] == question_id), None
        )
        if question is None:
            raise problem("题目不属于当前题组")
        if question_id in assessment["results"]:
            return _reply(record)
        answer = (inputs.get("text") or "").strip()
        if not answer:
            raise problem("请输入答案", status=422)
        anchors = question["sources"]
        await background(self.store.validate_anchors, anchors)
        result = await whole_document.grade(self.text_model, question, answer)

        def update(saved):
            saved["assessment"]["results"][question_id] = result

        return _reply(await self._save(record, operation_id, token, update, anchors=anchors))

    @staticmethod
    def _matches_pending(record, operation_id, action):
        state = record["state"]
        if action in {"end", "summarize"}:
            return state.get("summary_operation") == str(operation_id)
        current = _current(record)
        if current is None:
            return False
        pending = (current.get("assessment") or {}).get("pending_answer") or {}
        return action in {"answer", "text"} and pending.get("operation_id") == str(operation_id)

    @staticmethod
    def _replay_message(record, operation_id, action, inputs):
        if action in {"answer", "text"}:
            for item in record["state"]["stages"]:
                for result in (item.get("assessment") or {}).get("results", {}).values():
                    if result.get("operation_id") == str(operation_id):
                        return _result_message(result)
        stage = _stage(record["state"], inputs.get("stage_id")) or _current(record)
        if action in {"end", "summarize"}:
            return _mark(record["state"].get("summary"))
        if not stage:
            return None
        if action in {"start", "enter-stage"}:
            return _mark(stage.get("intro"))
        if action == "ask":
            explanation = stage.get("last_explanation")
            return (
                explanation if explanation and "speech_text" in explanation else _mark(explanation)
            )
        assessment = stage.get("assessment")
        if assessment:
            result = assessment["results"].get(str(inputs.get("question_id")))
            if result and result["status"] == "answered":
                return _result_message(result)
            if action in {"assessment", "skip", "text"}:
                return _question_message(_question(assessment))
        return None

    async def _save(self, record, operation_id, token, update, **options):
        async with self.registry.guard(token):
            publication = asyncio.create_task(
                background(
                    self.store.mutate,
                    record["id"],
                    record["revision"],
                    operation_id,
                    update,
                    **options,
                )
            )
            try:
                return await asyncio.shield(publication)
            except asyncio.CancelledError:
                # The PostgreSQL write may already have started in its worker.
                # Settle it before releasing the publication lock or replying.
                await publication
                raise

    async def _dispatch(self, record, operation_id, action, inputs, scope, token):
        state = record["state"]
        if action == "text":
            text = inputs.get("text")
            if not text or not text.strip():
                raise problem("请输入学习指令或作答", status=422)
            action, text_inputs = self._interpret(state, text)
            inputs = {**inputs, **text_inputs}
        if action == "remove-stages":
            return await self._remove(record, operation_id, token, inputs["remove_stage_ids"])
        if action in {"propose-stage-edit", "confirm-stage-edit"}:
            return await self._edit_stage(record, operation_id, token, scope, action, inputs)
        if action in {"end", "summarize"}:
            return await self._end(record, operation_id, token, action)
        if action in {"start", "enter-stage"}:
            return await self._enter(
                record, operation_id, token, scope, action, inputs.get("stage_id")
            )
        if not state["started"]:
            raise problem("请先主动开始学习")
        stage = _stage_or_error(state, inputs.get("stage_id") or state.get("current_stage_id"))
        if action == "assessment":
            return await self._assessment(record, operation_id, token, scope, stage)
        if action in {"answer", "skip"}:
            return await self._answer(record, operation_id, token, stage, action, inputs)
        if action in {"point-self-rating", "stage-self-rating"}:
            return await self._rate(record, operation_id, token, stage, action, inputs)
        if action == "review":
            return await self._review(record, operation_id, token, scope, stage)
        if action == "ask":
            return await self._ask(record, operation_id, token, scope, stage, inputs)
        raise problem("无法识别学习操作", status=422)

    @staticmethod
    def _interpret(state, text):
        text = text.strip()
        if match := QUIZ_COMMAND.fullmatch(text) or DIRECT_QUIZ_COMMAND.fullmatch(text):
            number = match.group(1)
            if number is None:
                return "assessment", {}
            index = int(number) if number.isascii() else CHINESE_STAGE[number]
            if index > len(state["stages"]):
                raise problem("该阶段不在当前学习规划中")
            return "assessment", {"stage_id": state["stages"][index - 1]["id"]}
        if state["phase"] == "assessment":
            stage = _stage_or_error(state, state.get("current_stage_id"))
            question = _question(stage["assessment"])
            if question and text.rstrip("。！! ") in {"跳过", "跳过这题", "跳过本题"}:
                return "skip", {"question_id": question["id"]}
            if question:
                return "answer", {"question_id": question["id"]}
        return "ask", {}

    async def _remove(self, record, operation_id, token, ids):
        current = record["state"]["stages"]
        selected = set(ids)
        removable = {record["id"] for record in current if not record["started"]}
        if not selected or not selected <= removable or len(current) == len(selected):
            raise problem("只能移除尚未开始的阶段，且至少保留一个阶段")

        def update(state):
            state["stages"] = [stage for stage in state["stages"] if stage["id"] not in selected]

        return _reply(await self._save(record, operation_id, token, update))

    async def _edit_stage(self, record, operation_id, token, scope, action, inputs):
        state = record["state"]
        if action == "propose-stage-edit":
            stage = _stage_or_error(state, inputs.get("stage_id"))
            instruction = (inputs.get("text") or "").strip()
            if stage["started"] or not instruction:
                raise problem("请选择未开始阶段并说明要调整的内容")
            target = await background(self.store.resolve_scope, scope)
            result = await generation.planning(
                self.text_model,
                self.repository,
                scope,
                target,
                state["baseline"],
                [],
                generation.compact_draft({"title": state["title"], "stages": [stage]}),
                f"只修改这一阶段。用户要求：{instruction}",
                stage_only=True,
            )
            replacement = {**result["stages"][0], "id": stage["id"]}
            async with self.registry.guard(token):
                fresh = await background(self.store.get, record["id"])
                if fresh["revision"] != record["revision"]:
                    raise problem("学习进度已更新，请刷新后重试", "LEARNING_CONFLICT")
                draft_id = uuid4()
                self.stage_drafts[draft_id] = (record["id"], record["revision"], replacement)
                if len(self.stage_drafts) > 64:
                    self.stage_drafts.popitem(last=False)
            return {**_reply(record), "stage_draft": {"id": draft_id, "stage": replacement}}

        if not inputs.get("draft_id"):
            raise problem("请先拟定调整草稿")
        draft_id = UUID(str(inputs["draft_id"]))
        draft = self.stage_drafts.get(draft_id)
        if not draft or draft[:2] != (record["id"], record["revision"]):
            raise problem("阶段草稿已不可用，请重新拟定")
        replacement = draft[2]
        stage = _stage_or_error(state, replacement["id"])
        if stage["started"]:
            raise problem("该阶段已开始，无法再修改")

        def update(state):
            state["stages"] = [
                replacement if item["id"] == replacement["id"] else item for item in state["stages"]
            ]

        updated = await self._save(record, operation_id, token, update)
        self.stage_drafts.pop(draft_id, None)
        return _reply(updated)

    async def _enter(self, record, operation_id, token, scope, action, stage_id):
        state = record["state"]
        if action == "start":
            if state["started"]:
                raise problem("本次学习已经开始，请继续现有进度")
            stage = state["stages"][0]
        else:
            if not state["started"]:
                raise problem("请先开始学习")
            stage = _stage_or_error(state, stage_id)
        assessment = stage.get("assessment")
        introduction = stage.get("intro")
        if introduction is None and assessment is None:
            introduction = await generation.narrative(
                self.text_model,
                self.repository,
                scope,
                stage,
                "简短介绍这一阶段需要理解的内容，便于用户随后自学。",
            )

        def update(state):
            opened = _stage_or_error(state, stage["id"])
            opened["started"] = True
            if introduction:
                opened["intro"] = introduction
            state["started"] = True
            state["current_stage_id"] = stage["id"]
            state["phase"] = (
                "study"
                if assessment is None
                else ("assessment" if _question(assessment) else "results")
            )

        updated = await self._save(record, operation_id, token, update)
        spoken = (
            _mark(introduction) if assessment is None else _question_message(_question(assessment))
        )
        return _reply(updated, spoken)

    async def _ask(self, record, operation_id, token, scope, stage, inputs):
        from app.agent_harness.history import HistoryPair
        from app.agent_harness.runtime import Turn, answer

        text = inputs.get("text")
        if not text or not text.strip():
            raise problem("请输入你想追问的内容", status=422)
        if record["state"]["current_stage_id"] != stage["id"]:
            raise problem("请先进入该阶段再追问")
        context = {
            "goal": stage["goal"][:400],
            "intro": (stage.get("intro") or {}).get("assistant_text", "")[:400],
            "previous_explanation": (stage.get("last_explanation") or {}).get("assistant_text", "")[
                :400
            ],
        }
        turn = Turn.start(
            operation_id,
            inputs.get("conversation_id"),
            [HistoryPair.model_validate(item) for item in inputs.get("harness_history", [])],
            learning_id=record["id"],
            revision=record["revision"],
            title=stage["title"],
            study_context=context,
        )
        content = await answer(
            self.harness_state.harness_provider,
            self.harness_state.harness_key,
            self.repository,
            text.strip(),
            scope,
            turn,
            mode="hybrid",
            locked=False,
        )

        def update(state):
            _stage_or_error(state, stage["id"])["last_explanation"] = content

        return _reply(await self._save(record, operation_id, token, update), content)

    async def _assessment(self, record, operation_id, token, scope, stage):
        state = record["state"]
        assessment = stage.get("assessment")
        previous = state.get("current_stage_id")
        notice = None
        if previous and previous != stage["id"]:
            number = next(i for i, item in enumerate(state["stages"], 1) if item["id"] == previous)
            target = next(
                i for i, item in enumerate(state["stages"], 1) if item["id"] == stage["id"]
            )
            notice = f"你原来在第 {number} 阶段，现在开始第 {target} 阶段的考核。原进度已保留。"
        if assessment is None:
            questions = await generation.assessment(self.text_model, self.repository, scope, stage)
            assessment = {"questions": questions, "position": 0, "results": {}}

        def update(state):
            opened = _stage_or_error(state, stage["id"])
            opened["started"] = True
            opened["assessment"] = assessment
            state["current_stage_id"] = stage["id"]
            state["phase"] = "assessment" if _question(assessment) else "results"

        updated = await self._save(record, operation_id, token, update)
        spoken = _question_message(_question(assessment))
        if notice:
            spoken = message(notice + "\n" + spoken["assistant_text"], spoken["citations"])
        return _reply(updated, spoken, notice)

    async def _answer(self, record, operation_id, token, stage, action, inputs):
        if record["state"].get("current_stage_id") != stage["id"]:
            raise problem("当前阶段已改变，请回到该考核再作答")
        assessment = stage.get("assessment")
        if not assessment:
            raise problem("请先主动开始该阶段考核")
        question_id = str(inputs.get("question_id"))
        if existing := assessment["results"].get(question_id):
            spoken = _result_message(existing) if existing["status"] == "answered" else None
            return _reply(record, spoken)
        question = _question(assessment)
        if question is None or question["id"] != question_id:
            raise problem("当前题目已改变，请刷新后重试")
        anchors = []
        if action == "skip":
            result = {"status": "skipped", "rating": "未作答"}
        else:
            text = (inputs.get("text") or "").strip()
            if not text:
                raise problem("请输入答案或选择跳过", status=422)
            pending = assessment.get("pending_answer")
            if pending and pending["answer"] != text:
                raise problem("这道题已有待处理的答案，请重试原答案或跳过")
            if question["basis"] == "source":
                anchors = [{**question["source"], "quote": question["quote"]}]
                await background(self.store.validate_anchors, anchors)
            if not pending:

                def save_pending(state):
                    active = _stage_or_error(state, stage["id"])["assessment"]
                    active["pending_answer"] = {
                        "question_id": question_id,
                        "answer": text,
                        "operation_id": str(operation_id),
                    }

                record = await self._save(
                    record,
                    uuid5(operation_id, "pending-answer"),
                    token,
                    save_pending,
                    anchors=anchors,
                )
            result = {
                **await generation.feedback(self.text_model, question, text),
                "answer": text,
                "operation_id": str(operation_id),
            }

        def update(state):
            stage_record = _stage_or_error(state, stage["id"])
            active = stage_record["assessment"]
            active["results"][question_id] = result
            active.pop("pending_answer", None)
            active["position"] += 1
            if active["position"] == 5:
                stage_record["review_points"] = _review_points(stage_record, active)
            state["phase"] = "results" if active["position"] == 5 else "assessment"

        updated = await self._save(record, operation_id, token, update, anchors=anchors)
        latest = _stage_or_error(updated["state"], stage["id"])["assessment"]
        spoken = (
            _result_message(result) if action == "answer" else _question_message(_question(latest))
        )
        return _reply(updated, spoken)

    async def _rate(self, record, operation_id, token, stage, action, inputs):
        rating = inputs.get("rating")
        point_id = str(inputs.get("point_id"))
        assessment = stage.get("assessment")
        if action == "point-self-rating":
            if (
                rating not in RATINGS
                or assessment is None
                or _question(assessment) is not None
                or point_id not in {point["id"] for point in stage["points"]}
            ):
                raise problem("请选择结果页中的知识点与自评状态", status=422)
        else:
            state = record["state"]
            sequence = [item["id"] for item in state["stages"]]
            if (
                rating not in {"mastered", "later"}
                or state["phase"] != "results"
                or sequence.index(stage["id"]) >= sequence.index(state["current_stage_id"])
                or (assessment is not None and _question(assessment) is None)
            ):
                raise problem("请选择前序未完成的阶段与自评状态", status=422)

        def update(state):
            item = _stage_or_error(state, stage["id"])
            if action == "point-self-rating":
                item["point_ratings"][point_id] = rating
            else:
                item["stage_rating"] = rating

        return _reply(await self._save(record, operation_id, token, update))

    async def _review(self, record, operation_id, token, scope, stage):
        assessment = stage.get("assessment")
        if not assessment or _question(assessment) is not None:
            raise problem("请先完成或跳过本阶段考核的全部题目")
        needing_review = []
        for question in assessment["questions"]:
            result = assessment["results"][question["id"]]
            if result.get("rating") != "答对":
                needing_review.append(
                    {
                        "question": question["text"],
                        "rating": result.get("rating"),
                        "detail": result.get("feedback"),
                    }
                )
        content = await generation.narrative(
            self.text_model,
            self.repository,
            scope,
            stage,
            "简短复习可巩固的内容，说明题目跳过表示未验证，避免推断掌握状态。",
            needing_review,
            scene="review",
        )

        def update(state):
            _stage_or_error(state, stage["id"])["review"] = content

        return _reply(await self._save(record, operation_id, token, update), content)

    async def _end(self, record, operation_id, token, action):
        if not record["state"]["started"]:
            raise problem("请开始学习后再结束")
        if record["status"] != "finished":
            if action == "summarize":
                raise problem("请先主动结束本次学习")

            def close(state):
                state["phase"] = "ended"
                state["summary_operation"] = str(operation_id)

            record = await self._save(
                record, uuid5(operation_id, "finish"), token, close, finish=True
            )
            for (identity, other_operation), task in tuple(self.operations.items()):
                if identity == record["id"] and other_operation != operation_id and not task.done():
                    task.cancel()
        if record["state"].get("summary"):
            return _reply(record, _mark(record["state"]["summary"]))
        state = record["state"]
        lines, sources, progress = _summary_progress(state)
        suggestion = await generation.summary_recommendation(
            self.text_model, state["title"], progress
        )
        content = {
            "assistant_text": "\n".join(
                [f"本次学习总结：{state['title']}", *lines, f"下次建议：{suggestion}"]
            ),
            "citations": sources,
            "next_suggestion": suggestion,
        }

        def save_summary(state):
            state["summary"] = content
            state.pop("summary_operation", None)

        updated = await self._save(record, operation_id, token, save_summary, allow_finished=True)
        return _reply(updated, _mark(content))
