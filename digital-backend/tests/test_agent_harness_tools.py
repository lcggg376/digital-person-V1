import asyncio
import threading
from concurrent.futures import ThreadPoolExecutor
from io import BytesIO
from uuid import uuid4

import pytest
from test_knowledge_repository import repository as repository

from app.demo import DemoError
from app.knowledge import answer
from app.knowledge.api import KnowledgeService
from app.knowledge.files import KnowledgeFiles
from app.knowledge.harness_tools import MaterialTools
from app.knowledge.worker import DocumentWorker


@pytest.fixture
def materials(repository, tmp_path):
    service = KnowledgeService(repository, KnowledgeFiles(tmp_path))
    worker = DocumentWorker(repository, service.files)
    contents = (
        (
            "分类求和.md",
            "# 定义\n\nSUMIF 用于按条件求和。\n\n# 固定条件\n\n"
            "复制时用 `$D$2` 固定条件单元格。\n\n下一段说明表格范围。\n\n"
            "# 复核\n\n青梧-17 用于标记复核。",
        ),
        ("表格归档.md", "# 归档\n\nSUMIF 分类求和表需按月归档。"),
    )
    documents = []
    for name, source in contents:
        entry = service.accept(BytesIO(source.encode()), name, "text/markdown", uuid4())
        assert worker.run_once()
        chapters = repository.chapters(entry["id"])
        documents.append((entry["id"], chapters["parse_version"], chapters["items"]))
    return tuple(documents)


def test_only_selected_chapter_supplies_search_evidence(repository, materials):
    document, version, chapters = materials[0]
    scope = {
        "documents": [
            {"document_id": document, "parse_version": version, "chapter_id": chapters[1]["id"]}
        ]
    }

    async def search():
        tools = MaterialTools(repository, scope, default_mode="keyword", locked_mode=True)
        args = tools.normalize("search_material", {"query": " 固定条件 "})
        assert args == {"query": "固定条件", "mode": "keyword"}
        found = await tools.execute("search_material", args, timeout=12)
        assert 0 < len(found) <= 6
        assert any("$D$2" in item.get("text", "") for item in found)
        assert all("青梧-17" not in item.get("text", "") for item in found)
        assert all("归档" not in item.get("text", "") for item in found)
        assert (
            await tools.execute(
                "search_material", {"query": "nowhere007", "mode": "keyword"}, timeout=12
            )
            == []
        )
        for arguments in (
            {"query": " "},
            {"query": "查询", "path": "test.md"},
            {"query": "查询", "mode": "vector"},
        ):
            with pytest.raises(DemoError) as error:
                tools.normalize("search_material", arguments)
            assert error.value.code == "INVALID_ARGUMENT"

        unlocked = MaterialTools(repository, scope)
        for mode in ("vector", "hybrid"):
            matches = await unlocked.execute(
                "search_material", {"query": "复制时怎样固定条件单元格？", "mode": mode}, timeout=12
            )
            assert matches
            assert all(row["location"] in {"第 2 段", "第 3 段", "正文块 3"} for row in matches)

    asyncio.run(search())


def test_read_reuses_current_evidence_and_checks_exact_anchors(repository, materials):
    document, version, chapters = materials[0]
    scope = {
        "documents": [
            {"document_id": document, "parse_version": version, "chapter_id": chapters[1]["id"]}
        ]
    }

    async def read():
        tools = MaterialTools(repository, scope, default_mode="keyword")
        hits = await tools.execute("search_material", {"query": "固定条件"}, timeout=12)
        hit = next(item for item in hits if "$D$2" in item.get("text", ""))
        identity = hit["evidence_id"]
        rows = await tools.execute("read_source", {"evidence_id": identity}, timeout=12)
        assert len(rows) == 2
        assert rows[0] == {"evidence_id": identity, "location": "第 2 段"}
        assert rows[1]["location"] == "第 3 段"
        assert tools.citation(identity, "杜撰片段") is None
        citation = tools.citation(identity, "$D$2")
        assert citation["quote"] == "$D$2"
        assert citation["end_offset"] - citation["start_offset"] == 4
        assert citation["locator"]["paragraph"] == 2
        assert citation["parse_version"] == str(version)

        reopened = MaterialTools(repository, scope, default_mode="keyword")
        with pytest.raises(DemoError) as error:
            await reopened.execute("read_source", {"evidence_id": identity}, timeout=12)
        assert error.value.code == "INVALID_ARGUMENT"
        prior = {key: value for key, value in citation.items() if key != "quote"}
        [seed] = await reopened.seed([prior, {**prior, "parse_version": str(uuid4())}], timeout=12)
        assert seed["evidence_id"] != identity
        assert seed["text"] == "$D$2"
        await asyncio.to_thread(repository.update_metadata, document, {"display_name": "新版名称"})
        current, forged = await tools.revalidate(
            [citation, {**citation, "quote": "ABCD"}], timeout=12
        )
        assert current["display_name"] == "新版名称"
        assert forged is None
        await asyncio.to_thread(repository.delete, document)
        with pytest.raises(DemoError) as error:
            await tools.revalidate([citation], timeout=12)
        assert error.value.code == "SCOPE_INVALID"

    asyncio.run(read())


def test_evidence_limit_shares_fragments_and_text_across_queries():
    document, version = uuid4(), uuid4()
    spans = [
        {
            "document_id": document,
            "parse_version": version,
            "block_id": uuid4(),
            "start_offset": 0,
            "end_offset": 1204,
            "locator": {"paragraph": number},
            "display_name": "练习",
            "text": "字" * 1200 + "多余正文",
        }
        for number in range(1, 13)
    ]

    class SearchResults:
        def search_hybrid(self, query, vector, scope, *, mode, limit):
            starts = {"first": 0, "next": 6, "last": 11}
            start = starts[query]
            return spans[start : start + limit]

    async def search():
        tools = MaterialTools(SearchResults(), {}, default_mode="keyword")
        first = await tools.execute("search_material", {"query": "first"}, timeout=12)
        references = await tools.execute("search_material", {"query": "first"}, timeout=12)
        assert references == tools.references(first)
        following = await tools.execute("search_material", {"query": "next"}, timeout=12)
        assert len(first) == 6 and len(following) == 4
        assert sum(len(row["text"]) for row in [*first, *following]) == 12000
        assert tools.citation(first[0]["evidence_id"], "多余正文") is None
        assert tools.exhausted
        with pytest.raises(DemoError) as limit:
            await tools.execute("search_material", {"query": "last"}, timeout=12)
        assert limit.value.code == "EVIDENCE_LIMIT"

    asyncio.run(search())


def test_timed_tool_slot_stays_occupied_until_real_retrieval_ends(monkeypatch):
    started, release = threading.Event(), threading.Event()
    executor = ThreadPoolExecutor(max_workers=1)
    monkeypatch.setattr(answer, "_executor", executor)
    monkeypatch.setattr(answer, "_local_slots", threading.BoundedSemaphore(1))
    late = {
        "document_id": uuid4(),
        "parse_version": uuid4(),
        "block_id": uuid4(),
        "locator": {"paragraph": 1},
        "start_offset": 0,
        "end_offset": 4,
        "text": "延迟证据",
        "display_name": "练习",
    }

    class SlowRepository:
        def search_hybrid(self, query, vector, scope, *, mode, limit):
            if query == "slow":
                started.set()
                assert release.wait(4)
            return [late] if query in {"slow", "new"} else []

    async def search():
        late_reports = asyncio.Queue()
        report = late_reports.put_nowait
        tools = MaterialTools(SlowRepository(), {}, default_mode="keyword", on_late=report)
        slow = asyncio.create_task(tools.execute("search_material", {"query": "slow"}, timeout=0.2))
        assert await asyncio.to_thread(started.wait, 2)
        with pytest.raises(DemoError) as timeout:
            await slow
        assert timeout.value.code == "TOOL_TIMEOUT"
        assert late_reports.empty()
        with pytest.raises(DemoError) as busy:
            await tools.execute("search_material", {"query": "replacement"}, timeout=12)
        assert busy.value.code == "TOOL_UNAVAILABLE"
        release.set()
        assert await asyncio.wait_for(late_reports.get(), 2) == "search_material"
        await asyncio.to_thread(executor.submit(lambda: None).result, 2)
        assert await tools.execute("search_material", {"query": "replacement"}, timeout=12) == []
        [new] = await tools.execute("search_material", {"query": "new"}, timeout=12)
        assert new["text"] == "延迟证据"

    try:
        asyncio.run(search())
    finally:
        release.set()
        executor.shutdown(wait=True, cancel_futures=True)
