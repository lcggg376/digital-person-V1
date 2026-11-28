import asyncio
import json
from types import SimpleNamespace
from uuid import NAMESPACE_URL, uuid4, uuid5

from app.knowledge import answer as knowledge
from evaluation import fixed_answer as answer


class Repository:
    def __init__(self, sources):
        self.sources = sources
        self.searches = []

    def validate_scope(self, scope):
        return {"valid": True, "documents": [{"display_name": "讲义.md"}]}

    def search_scope(self, vector, scope, limit):
        self.searches.append((vector, scope))
        return self.sources


class Mimo:
    settings = SimpleNamespace(deepseek_model="test")

    def __init__(self):
        self.payload = None

    async def call(self, body):
        self.payload = json.loads(body["messages"][1]["content"])
        return {
            "choices": [
                {
                    "message": {
                        "content": json.dumps({"claims": [], "insufficient": True, "general": ""})
                    }
                }
            ]
        }

    @staticmethod
    def message(result):
        return result["choices"][0]["message"]


def test_long_question_queries_final_question_and_earlier_background(monkeypatch):
    queries = []

    def vectorize(text):
        queries.append(text)
        return text

    monkeypatch.setattr(answer, "_vectorize", vectorize)
    question = "背景内容" * 70 + "请解释最终问题的特征？"
    history = [{"role": "user", "content": "已有上下文"}]
    repository = Repository([])
    mimo = Mimo()
    asyncio.run(answer.answer(mimo, repository, question, history, {}))
    assert "最终问题的特征" in queries[0]
    assert any("背景内容" in query for query in queries)
    assert all("已有上下文" in query for query in queries)
    assert mimo.payload["question"] == question


def test_short_final_remainder_does_not_become_a_punctuation_only_query(monkeypatch):
    queries = []
    monkeypatch.setattr(answer, "_vectorize", lambda text: queries.append(text) or text)
    question = "资料背景" * 59 + "什么是栈？"
    asyncio.run(answer.answer(Mimo(), Repository([]), question, [], {}))
    assert "什么是栈？" in queries[0]
    assert len(queries[0]) >= 200


def test_maximum_length_question_covers_every_part_with_bounded_searches(monkeypatch):
    queries = []
    monkeypatch.setattr(answer, "_vectorize", lambda text: queries.append(text) or text)
    question = "".join(str(index) * 400 for index in range(10))
    document, version = uuid4(), uuid4()

    class LongQuestionRepository(Repository):
        def search_scope(self, vector, scope, limit):
            self.searches.append((vector, scope))
            return [
                {
                    "document_id": document,
                    "block_id": uuid5(NAMESPACE_URL, vector),
                    "parse_version": version,
                    "display_name": "讲义.md",
                    "locator": {"kind": "markdown", "paragraph": 1},
                    "text": f"证据 {vector[0]}",
                    "start_offset": 0,
                    "end_offset": 4,
                }
            ]

    repository = LongQuestionRepository([])
    mimo = Mimo()
    asyncio.run(answer.answer(mimo, repository, question, [], {}))
    assert len(queries) == 10
    assert queries[0] == "9" * 400
    assert queries[-1] == "0" * 400
    assert "".join(reversed(queries)) == question
    assert {item["text"] for item in mimo.payload["evidence"]} == {
        f"证据 {index}" for index in range(10)
    }


def test_long_chinese_question_keeps_each_window_and_prior_in_token_budget(monkeypatch):
    inputs = []

    class CharacterTokenizer:
        def encode(self, text):
            return SimpleNamespace(ids=list(text))

    class Model:
        tokenizer = CharacterTokenizer()

        def embed(self, texts, *, query):
            assert query
            inputs.extend(texts)
            return [[1]]

    monkeypatch.setattr(knowledge, "_model", Model())
    question = "".join(str(index) * 400 for index in range(10))
    prior = "背景" * 37
    mimo = Mimo()
    asyncio.run(
        answer.answer(mimo, Repository([]), question, [{"role": "user", "content": prior}], {})
    )
    assert len(inputs) == 10
    assert all(len(knowledge.QUERY_PREFIX + text) <= knowledge.MAX_TOKENS for text in inputs)
    assert "".join(text[-400:] for text in reversed(inputs)) == question
    assert all(prior[-50:] in text for text in inputs)


def test_followup_query_keeps_previous_context_and_pronoun(monkeypatch):
    queries = []
    monkeypatch.setattr(answer, "_vectorize", lambda text: queries.append(text) or text)
    history = [
        {"role": "user", "content": "解释光合作用"},
        {"role": "assistant", "content": "植物利用光能合成有机物"},
    ]
    asyncio.run(answer.answer(Mimo(), Repository([]), "它为什么成立？", history, {}))
    assert len(queries) == 1
    assert "光合作用" in queries[0]
    assert "植物利用光能" in queries[0]
    assert "它为什么成立" in queries[0]


def test_distinct_offsets_in_same_block_survive_and_duplicate_chunk_does_not(monkeypatch):
    monkeypatch.setattr(answer, "_vectorize", lambda query: [1])
    document, block, version = uuid4(), uuid4(), uuid4()
    common = {
        "document_id": document,
        "block_id": block,
        "parse_version": version,
        "display_name": "讲义.md",
        "locator": {"kind": "markdown", "paragraph": 1},
    }
    first = {**common, "text": "段落开头的证据", "start_offset": 0, "end_offset": 350}
    last = {**common, "text": "段落末尾的证据", "start_offset": 620, "end_offset": 970}
    scope = {"documents": [{"document_id": str(document), "parse_version": str(version)}]}
    repository = Repository([first, first.copy(), last])
    mimo = Mimo()
    asyncio.run(answer.answer(mimo, repository, "比较段首和段尾", [], scope))
    assert mimo.payload["evidence"] == [
        {"id": "E1", "text": "段落开头的证据"},
        {"id": "E2", "text": "段落末尾的证据"},
    ]
    assert all(request_scope == scope for _, request_scope in repository.searches)
