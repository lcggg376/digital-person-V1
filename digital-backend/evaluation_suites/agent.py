"""Locked Agent fixtures and the shared citation criterion."""

from pathlib import Path

PROJECT = Path(__file__).resolve().parents[2]
FIXTURES = PROJECT / "scripts/fixtures/agent-harness-v3-1"
EXPECTED_HASHES = {
    "excel-conditional-sum.md": "7d55558b96bb176bc721f880b8a74738b54436550a6c5bfd23c87b958a3201eb",
    "spreadsheet-archive.md": "eaa367096472324ef2f444f009b9e203516cadbecd743162ee5a47d42bbc6366",
}
EXCEL, ARCHIVE = EXPECTED_HASHES
QUESTION = "只依据所选资料。复制分类求和公式后，类别条件怎么固定？"


def condition_answer(answer, citations):
    return (
        isinstance(answer, str)
        and "$D$2" in answer.replace(r"\$", "$")
        and any(source["condition_rule"] for source in citations)
    )
