from test_knowledge_repository import repository as repository

from app.admin.eval_learning import evaluate_learning
from app.core.config import Settings


def test_controlled_learning_runs_fixed_workflow_and_calibrates_assessment(repository, tmp_path):
    report = evaluate_learning(
        Settings(_env_file=None, deepseek_api_key="configured-but-unused"),
        repository,
        tmp_path,
        controlled=True,
    )
    assert report["execution_status"] == "completed"
    assert report["models"] == [
        {
            "stage": "teaching-and-grading",
            "mode": "controlled",
            "source": "fixture",
            "model": "fixed-learning-fixture",
        }
    ]
    generated = [row for row in report["cases"] if row["id"].startswith("generated/")]
    assert {row["id"]: len(row["questions"]) for row in generated} == {
        "generated/onboarding-pilot.md": 5,
        "generated/support-triage.md": 5,
    }
    assert all(row["passed"] and row["manual_review"] for row in generated)
    assert len(report["manual_review"]) == 10
    assert report["summary"] == {"matched": 10, "total": 10, "calibration_passed": True}
