import json
from uuid import uuid4

import httpx2
import pytest
from test_knowledge_repository import repository as repository

from app import personality
from app.admin.common import AdminError, migrate_common
from app.admin.evaluation import evaluate_module
from app.admin.job_store import JobStore, migrate_jobs
from app.admin.job_worker import AdminJobWorker
from app.core.config import Settings
from app.knowledge.repository import project_connection


@pytest.mark.parametrize("module", ["voice", "personality"])
def test_controlled_evaluation_exercises_the_real_interface_without_upstreams(
    module,
    tmp_path,
    monkeypatch,
):
    def unexpected_network(*_args, **_kwargs):
        raise AssertionError("受控评测不能调用真实模型")

    monkeypatch.setattr(httpx2.AsyncHTTPTransport, "handle_async_request", unexpected_network)
    personal = personality.PersonalityStore(tmp_path / "personal-sentinel.sqlite3")
    marker = "这是个人设定的隔离哨兵。"
    before = personal.save(
        personality.UpdatePersonality(version=1, category="speech", body=marker)
    )
    monkeypatch.setattr(personality, "PERSONALITY_STORE", personal)
    settings = Settings(_env_file=None, deepseek_api_key="configured", mimo_api_key="configured")
    report = evaluate_module(
        settings, module, "controlled", tmp_path, connection=project_connection()
    )

    assert report["execution_status"] == "completed"
    assert report["cases"]
    assert all(case["passed"] for case in report["cases"])
    assert all(model["source"] != "provider" for model in report["models"])
    assert len(report["fixtures"]["sha256"]) == 64
    assert personal.load() == before
    assert marker not in json.dumps(report, ensure_ascii=False)
    if module == "voice":
        assert "asr.final" in report["events"]
        assert "tts.done" in report["events"]
        assert (tmp_path / "response.wav").stat().st_size > 44
    else:
        assert len(report["manual_review"]) == 3


def test_voice_failure_only_reports_stages_reached(tmp_path, monkeypatch):
    requested_models = []

    async def unavailable_transcription(_, request):
        requested_models.append(json.loads(request.content)["model"])
        return httpx2.Response(503)

    monkeypatch.setattr(
        httpx2.AsyncHTTPTransport, "handle_async_request", unavailable_transcription
    )
    settings = Settings(_env_file=None, deepseek_api_key="configured", mimo_api_key="configured")
    report = evaluate_module(
        settings, "voice", "real", tmp_path, connection=project_connection()
    )

    assert requested_models == [settings.mimo_asr_model]
    assert report["execution_status"] == "failed"
    assert [model["model"] for model in report["models"] if model["source"] == "provider"] == [
        settings.mimo_asr_model
    ]
    assert report["error_detail"]["code"] == "UPSTREAM_ERROR"


def test_public_module_error_is_retained_and_other_modules_continue(repository, tmp_path):
    migrate_common(repository)
    migrate_jobs(repository)
    store = JobStore(repository)
    job = store.submit_evaluation(
        str(uuid4()), ["voice", "personality"], "controlled", check_config=lambda: None
    )
    evaluated = []

    def evaluate(module, _mode, _workspace):
        evaluated.append(module)
        if module == "voice":
            raise AdminError("EVALUATION_FIXTURE_CHANGED", "固定语音样例校验失败", 503)
        return {"cases": [{"id": "personality", "passed": True}]}

    worker = AdminJobWorker(store, Settings(_env_file=None), evaluate, report_root=tmp_path)
    assert worker.run_once()
    assert evaluated == ["voice", "personality"]
    assert store.get(job["id"])["status"] == "failed"
    reference = store.report_references(job["id"])
    report_path = tmp_path / str(job["id"]) / str(reference["attempt_token"]) / "report.json"
    report = json.loads(report_path.read_text(encoding="utf-8"))
    assert report["modules"][0]["error"] == {
        "code": "EVALUATION_FIXTURE_CHANGED",
        "stage": "voice",
        "message": "固定语音样例校验失败",
    }
    assert report["modules"][1]["execution_status"] == "succeeded"
