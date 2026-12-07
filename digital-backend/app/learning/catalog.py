"""Material topics and read models for saved, versioned learning records."""

from collections import defaultdict
from contextlib import nullcontext
from datetime import datetime
from fractions import Fraction
from secrets import choice
from uuid import uuid4

from app.knowledge.repository import KnowledgeError
from app.knowledge.sources import source_statuses

RATINGS = ("答对", "部分答对", "答错")
ASSESSMENT_QUESTION_COUNT = 5
_AVAILABLE = "d.deleted_at IS NULL AND d.status='ready' AND d.active_parse_version IS NOT NULL"
_TOPIC_COLUMNS = "id,document_id,name,enabled"
_CANDIDATES = f"""
    SELECT t.id AS topic_id,t.name AS topic_name,t.document_id,d.display_name AS document_name,
           d.active_parse_version AS parse_version
    FROM learning_topics t JOIN documents d ON t.document_id=d.id
    WHERE t.enabled AND {_AVAILABLE}
"""
_DOCUMENT_ROUNDS = """
    SELECT r.id,r.status,r.state,r.updated_at FROM learning_records r
    WHERE r.document_id=d.id AND r.parse_version=d.active_parse_version
    AND r.workflow='whole_document' AND r.rules_version='2.8' AND r.status IN ('active','finished')
"""
_LATEST_ROUND = " ORDER BY r.created_at DESC,r.id DESC LIMIT 1"
_CURRENT_ROUND = _DOCUMENT_ROUNDS + _LATEST_ROUND


def normalize_topic_name(value):
    name = value.strip()
    if not name or "\x00" in name:
        raise KnowledgeError("LEARNING_TOPIC_NAME", "请填写有效的主题名称", 422)
    return name


def _graded_at(value):
    if not isinstance(value, str):
        return None
    try:
        timestamp = datetime.fromisoformat(value)
    except ValueError:
        return None
    return timestamp if timestamp.utcoffset() is not None else None


def assessment_distribution(assessment):
    """Count valid saved grades for questions in this assessment."""
    distribution = dict.fromkeys(RATINGS, 0)
    assessment = assessment or {}
    results = assessment.get("results") or {}
    for question in assessment.get("questions") or []:
        result = results.get(question.get("id")) or {}
        rating = result.get("rating")
        if rating in RATINGS and _graded_at(result.get("graded_at")) is not None:
            distribution[rating] += 1
    return distribution


def _suggestion(topic, history, *, fallback=False):
    if history and history[0]["rating"] != "答对":
        reason, action = "weak", "复习"
        description = f"你上次在这个主题的判定是「{history[0]['rating']}」。"
    elif history:
        reason, action = "lowest", "回顾"
        correct = sum(result["rating"] == "答对" for result in history)
        description = f"这个主题已评阅 {len(history)} 题，其中答对 {correct} 题。"
    else:
        reason, action = "start", "学习"
        description = "这项主题还没有有效评阅，可以从所属资料开始。"
        if fallback:
            description = "从当前可学习的主题随机选取，还没有有效评阅。"
    return {
        **topic,
        "reason": reason,
        "mode": "review" if history else "study",
        "description": description,
        "speech_text": f"今天建议先{action}『{topic['topic_name']}』。{description}",
    }


class LearningCatalog:
    def __init__(self, repository):
        self.repository = repository

    def topics(self, document_id):
        with self.repository.transaction() as connection:
            self.repository._document(connection, document_id)
            return connection.execute(
                f"SELECT {_TOPIC_COLUMNS} FROM learning_topics WHERE document_id=%s ORDER BY id",
                [document_id],
            ).fetchall()

    def create_topic(self, document_id, name, *, connection=None):
        context = self.repository.transaction() if connection is None else nullcontext(connection)
        with context as connection:
            self.repository._document(connection, document_id, lock=True)
            return connection.execute(
                f"""INSERT INTO learning_topics(id,document_id,name) VALUES(%s,%s,%s)
                RETURNING {_TOPIC_COLUMNS}""",
                [uuid4(), document_id, normalize_topic_name(name)],
            ).fetchone()

    def change_topic(self, topic_id, name, enabled, *, record_change=None):
        with self.repository.transaction() as connection:
            row = connection.execute(
                "SELECT document_id FROM learning_topics WHERE id=%s", [topic_id]
            ).fetchone()
            if row is None:
                raise KnowledgeError("LEARNING_TOPIC_NOT_FOUND", "学习主题不存在", 404)
            self.repository._document(connection, row["document_id"], lock=True)
            updated = connection.execute(
                f"""UPDATE learning_topics SET name=COALESCE(%s,name),enabled=COALESCE(%s,enabled)
                WHERE id=%s RETURNING {_TOPIC_COLUMNS}""",
                [normalize_topic_name(name) if name is not None else None, enabled, topic_id],
            ).fetchone()
            if record_change is not None:
                record_change(connection, updated)
            return updated

    def candidates(self):
        with self.repository.transaction() as connection:
            return connection.execute(
                _CANDIDATES + " ORDER BY document_name,topic_name,topic_id"
            ).fetchall()

    @staticmethod
    def _ratings(connection, topics):
        if not topics:
            return {}
        rows = connection.execute(
            """SELECT q.item AS question,r.id AS record_id,result.item AS result
            FROM learning_records r
            CROSS JOIN LATERAL jsonb_each(COALESCE(r.state#>'{assessment,results}','{}'))
                result(id,item)
            JOIN LATERAL jsonb_array_elements(r.state#>'{assessment,questions}') q(item)
                ON q.item->>'id'=result.id
            JOIN learning_topics t ON t.id::text=q.item->>'topic_id' AND t.document_id=r.document_id
            WHERE r.workflow='whole_document' AND r.rules_version='2.8' AND r.status<>'deleted'
              AND t.id=ANY(%s) AND result.item->>'topic_id'=t.id::text
              AND result.item->>'question_id'=result.id AND result.item->>'rating'=ANY(%s)""",
            [[topic["topic_id"] for topic in topics], list(RATINGS)],
        ).fetchall()
        histories = defaultdict(list)
        for row in rows:
            result = row["result"]
            timestamp = _graded_at(result.get("graded_at"))
            if timestamp is not None:
                histories[result["topic_id"]].append(
                    {
                        **result,
                        "graded_at": timestamp,
                        "record_id": row["record_id"],
                        "question": row["question"]["text"],
                        "sources": row["question"].get("sources") or result.get("sources", []),
                    }
                )
        for history in histories.values():
            history.sort(
                key=lambda result: (
                    result["graded_at"],
                    str(result["record_id"]),
                    result["question_id"],
                ),
                reverse=True,
            )
        return histories

    @staticmethod
    def _choice(topics, histories):
        examined = [
            (topic, histories[str(topic["topic_id"])])
            for topic in topics
            if str(topic["topic_id"]) in histories
        ]
        weak = [(topic, results) for topic, results in examined if results[0]["rating"] != "答对"]
        if weak:
            topic, results = max(
                weak, key=lambda item: (item[1][0]["graded_at"], -item[0]["topic_id"].int)
            )
        elif examined:
            topic, results = min(
                examined,
                key=lambda item: (
                    Fraction(sum(result["rating"] == "答对" for result in item[1]), len(item[1])),
                    item[1][0]["graded_at"],
                    item[0]["topic_id"],
                ),
            )
        else:
            return _suggestion(choice(topics), [], fallback=True)
        return _suggestion(topic, results)

    def recommendation(self, topic_id=None, *, confirm_mode=None):
        with self.repository.transaction() as connection:
            connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
            if topic_id is None:
                topics = connection.execute(_CANDIDATES).fetchall()
            else:
                topics = connection.execute(_CANDIDATES + " AND t.id=%s", [topic_id]).fetchall()
                if not topics:
                    raise KnowledgeError(
                        "LEARNING_SUGGESTION_STALE", "主题或资料已失效，请更换建议", 409
                    )
            if not topics:
                return {"suggestion": None, "message": "请先导入可用资料或在资料详情登记主题。"}
            histories = self._ratings(connection, topics)
            if topic_id is None:
                return {"suggestion": self._choice(topics, histories)}
            history = histories.get(str(topic_id), [])
            suggestion = _suggestion(topics[0], history)
            if confirm_mode is not None and suggestion["mode"] != confirm_mode:
                raise KnowledgeError(
                    "LEARNING_SUGGESTION_STALE", "主题进度已更新，请重新获取建议", 409
                )
            response = {"suggestion": suggestion}
            if confirm_mode == "review":
                response["review"] = self._review(connection, suggestion, history)
            return response

    @staticmethod
    def _review(connection, suggestion, history):
        feedback = [
            {
                **{
                    key: row.get(key)
                    for key in (
                        "record_id",
                        "question_id",
                        "question",
                        "answer",
                        "rating",
                        "reason",
                        "reference_answer",
                        "graded_at",
                    )
                },
                "sources": [
                    {
                        key: source[key]
                        for key in (
                            "document_id",
                            "parse_version",
                            "block_id",
                            "locator",
                            "display_name",
                            "start_offset",
                            "end_offset",
                            "quote",
                        )
                        if key in source
                    }
                    for source in row.get("sources", [])
                ],
            }
            for row in history[:10]
        ]
        sources = [source for row in feedback for source in row["sources"]]
        for source, info in zip(sources, source_statuses(connection, sources), strict=True):
            source["available"] = info["status"] == "available"
            if not source["available"]:
                source.pop("quote", None)
            source["status"] = info["status"]
            source["display_name"] = info["display_name"] or source.get("display_name")
        resume = connection.execute(
            """SELECT id FROM learning_records WHERE document_id=%s AND parse_version=%s
            AND workflow='whole_document' AND rules_version='2.8' AND status='active'
            ORDER BY updated_at DESC,created_at DESC,id DESC LIMIT 1""",
            [suggestion["document_id"], suggestion["parse_version"]],
        ).fetchone()
        return {
            "feedback": feedback,
            "resume_record_id": resume["id"] if resume else None,
        }

    def progress(self, *, document_id=None, offset=0, limit=20):
        where = _AVAILABLE
        params = []
        if document_id is not None:
            where += " AND d.id=%s"
            params.append(document_id)
        with self.repository.transaction() as connection:
            connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
            total = connection.execute(
                f"SELECT count(*) AS total FROM documents d WHERE {where}", params
            ).fetchone()["total"]
            rows = connection.execute(
                f"""SELECT d.id AS document_id,d.display_name AS document_name,
                r.id AS record_id,r.status,r.state,r.updated_at AS last_learning_at,m.mark
                FROM documents d LEFT JOIN LATERAL ({_CURRENT_ROUND}) r ON TRUE
                LEFT JOIN learning_mastery m ON m.document_id=d.id WHERE {where}
                ORDER BY d.display_name,d.id LIMIT %s OFFSET %s""",
                [*params, limit, offset],
            ).fetchall()
        for row in rows:
            state, status = row.pop("state"), row.pop("status")
            assessment = (state or {}).get("assessment", {})
            distribution = assessment_distribution(assessment)
            count = sum(distribution.values())
            row["phase"] = (
                "completed"
                if count == ASSESSMENT_QUESTION_COUNT
                else "assessment"
                if assessment
                else "study"
                if row["record_id"]
                else "not_started"
            )
            row["graded_count"] = count
            row["distribution"] = distribution
            row["can_resume"] = status == "active" or (
                status == "finished"
                and state.get("phase") in {"feedback", "results"}
                and "review" not in state
            )
        return {"items": rows, "total": total}

    def mark_mastery(self, document_id, mark, record_id=None):
        with self.repository.transaction() as connection:
            document = self.repository._document(connection, document_id, lock=True)
            if document["status"] != "ready" or document["active_parse_version"] is None:
                raise KnowledgeError("SCOPE_INVALID", "资料尚不可学习", 409)
            round_ = connection.execute(
                f"""SELECT r.status,r.state FROM documents d
                JOIN LATERAL ({_DOCUMENT_ROUNDS} AND r.id=COALESCE(%s,r.id) {_LATEST_ROUND}) r
                ON TRUE WHERE d.id=%s""",
                [record_id, document_id],
            ).fetchone()
            if (
                not round_
                or round_["status"] != "finished"
                or sum(assessment_distribution(round_["state"].get("assessment", {})).values())
                != ASSESSMENT_QUESTION_COUNT
            ):
                raise KnowledgeError(
                    "LEARNING_MASTERY_NOT_READY", "请在整份资料学完后标记掌握程度", 409
                )
            return connection.execute(
                """INSERT INTO learning_mastery(document_id,mark) VALUES(%s,%s)
                ON CONFLICT(document_id) DO UPDATE SET mark=excluded.mark
                RETURNING document_id,mark""",
                [document_id, mark],
            ).fetchone()
