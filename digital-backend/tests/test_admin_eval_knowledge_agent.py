from test_knowledge_repository import repository as existing_repository

from app.admin.eval_knowledge_agent import evaluate_agent, evaluate_knowledge
from app.agent_harness.provider import DeepSeekAgent
from app.core.config import Settings
from app.demo import DeepSeekText

repository = existing_repository


def test_controlled_knowledge_uses_all_retrieval_modes_without_contacting_models(
    repository, tmp_path, monkeypatch
):
    async def unexpected_call(*args, **kwargs):
        raise AssertionError("Controlled knowledge must not call the remote provider")

    monkeypatch.setattr(DeepSeekText, "call", unexpected_call)
    settings = Settings(_env_file=None, deepseek_api_key="unused-test-text")
    result = evaluate_knowledge(settings, repository, tmp_path, controlled=True)

    assert result["execution_status"] == "succeeded"
    assert {case.get("mode") for case in result["cases"] if case.get("mode")} == {
        "vector",
        "keyword",
        "hybrid",
    }
    assert any(
        row["id"] == "negative/injected-timeout/hybrid" and row["passed"] for row in result["cases"]
    )
    assert all(model["mode"] != "real" for model in result["models"])


def test_controlled_agent_reads_source_and_cannot_cite_the_other_fixture(
    repository, tmp_path, monkeypatch
):
    async def unexpected_completion(*args, **kwargs):
        raise AssertionError("Controlled Agent must not call the remote provider")

    monkeypatch.setattr(DeepSeekAgent, "complete", unexpected_completion)
    settings = Settings(_env_file=None, deepseek_api_key="unused-test-agent")
    result = evaluate_agent(settings, repository, tmp_path, controlled=True)

    assert result["execution_status"] == "succeeded"
    positive, negative = result["cases"]
    assert positive["passed"] and positive["citations"][0]["condition_rule"]
    assert {step["name"] for step in positive["tool_steps"]} == {"search_material", "read_source"}
    assert negative["passed"] and negative["answer_status"] == "insufficient_evidence"
    assert negative["citations"] == []
