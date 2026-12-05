from fastapi import FastAPI
from fastapi.testclient import TestClient

from app.personality import PersonalityStore, Scene, load_personality, router


def personality_client(path):
    application = FastAPI()
    application.state.personality_store = PersonalityStore(path)
    application.include_router(router)
    return TestClient(application)


def test_personality_defaults_survive_reopening_and_appear_only_in_scope(tmp_path):
    path = tmp_path / "personality.sqlite3"
    with personality_client(path) as client:
        first = client.get("/api/v1/personality").json()
        assert first["name"] == "小七"
        assert len(first["entries"]) == 15
        assert len({entry["id"] for entry in first["entries"]}) == 15
        assert all(entry["enabled"] for entry in first["entries"])

        snapshot = load_personality(client.app.state.personality_store)
        assert "数字阅读室" in snapshot.prompt(Scene.CHAT)
        assert "数字阅读室" not in snapshot.prompt(Scene.DOCUMENT_QA)
        assert "今天的任务规则" in snapshot.prompt(Scene.DOCUMENT_QA, "今天的任务规则")

    with personality_client(path) as client:
        assert client.get("/api/v1/personality").json() == first
        saved = client.put(
            "/api/v1/personality",
            json={
                "id": "identity-origin",
                "version": first["version"],
                "category": "identity",
                "body": "小七最早在一座虚构的博物馆整理展品。",
            },
        )
        assert saved.is_success and saved.json()["name"] == "小七"
        updated = load_personality(client.app.state.personality_store).prompt(Scene.CHAT)
        assert "博物馆整理展品" in updated
        assert "最早在一间数字阅读室里整理讲义" not in updated


def test_new_scene_and_later_switch_leave_inflight_snapshot_intact(tmp_path):
    path = tmp_path / "personality.sqlite3"
    with personality_client(path) as client:
        change = {
            "category": "speech",
            "body": "她喜欢用做饭解释抽象概念。",
            "enabled": True,
            "scenes": ["self_study"],
            "version": client.get("/api/v1/personality").json()["version"],
        }
        saved = client.put("/api/v1/personality", json=change)
        assert saved.status_code == 200
        snapshot = saved.json()
        custom = snapshot["entries"][-1]
        assert custom["preset"] is False
        in_flight = load_personality(client.app.state.personality_store)
        assert change["body"] in in_flight.prompt(Scene.SELF_STUDY)
        assert change["body"] not in in_flight.prompt(Scene.CHAT)

        disabled = client.put(
            "/api/v1/personality",
            json={
                **change,
                "id": custom["id"],
                "enabled": False,
                "version": snapshot["version"],
            },
        )
        assert disabled.status_code == 200
        assert client.put("/api/v1/personality", json=change).status_code == 409
        assert change["body"] in in_flight.prompt(Scene.SELF_STUDY)
        assert change["body"] not in load_personality(client.app.state.personality_store).prompt(
            Scene.SELF_STUDY
        )


def test_invalid_edits_are_rejected_and_boundaries_cover_every_scene(tmp_path):
    with personality_client(tmp_path / "personality.sqlite3") as client:
        original = client.get("/api/v1/personality").json()
        change = {
            "category": "boundary",
            "body": "她对同桌学习的人说话有分寸。",
            "scenes": ["chat"],
            "banned_phrases": ["这也太菜了"],
            "version": original["version"],
        }
        for invalid in (
            {"body": "一句。二句。三句。四句。"},
            {"category": "learning", "scenes": ["chat"], "banned_phrases": []},
            {"category": "speech"},
            {"name": "其他名称"},
        ):
            assert client.put("/api/v1/personality", json={**change, **invalid}).status_code == 422
        assert client.get("/api/v1/personality").json() == original

        result = client.put("/api/v1/personality", json=change)
        assert result.status_code == 200
        assert set(result.json()["entries"][-1]["scenes"]) == set(Scene)
        saved = load_personality(client.app.state.personality_store)
        assert all(change["body"] in saved.prompt(scene) for scene in Scene)
        assert saved.blocked("算错了？这也太菜了。")
        assert not saved.blocked("我们从这一步再算一遍。")
        assert "这也太菜了" in saved.rewrite_instruction("这也太菜了。")


def test_all_entries_can_be_disabled_without_removing_fixed_identity_or_discipline(tmp_path):
    path = tmp_path / "personality.sqlite3"
    with personality_client(path) as client:
        snapshot = client.get("/api/v1/personality").json()
        for entry in snapshot["entries"]:
            response = client.put(
                "/api/v1/personality",
                json={
                    **{
                        field: entry[field]
                        for field in ("id", "category", "body", "scenes", "banned_phrases")
                    },
                    "version": snapshot["version"],
                    "enabled": False,
                },
            )
            assert response.status_code == 200
            snapshot = response.json()
        loaded = load_personality(client.app.state.personality_store)
    assert load_personality(PersonalityStore(path)) == loaded
    assert "角色描述" not in loaded.prompt(Scene.CHAT)
    assert "小七" in loaded.prompt(Scene.CHAT)
    assert "没有把握就明确说不知道" in loaded.prompt(Scene.CHAT)
    assert not loaded.blocked("你连这都不会")


def test_unreadable_personality_database_does_not_block_chat(tmp_path):
    path = tmp_path / "corrupt.sqlite3"
    path.write_text("corrupt file")
    active = load_personality(PersonalityStore(path))
    assert "小七" in active.prompt(Scene.CHAT)
    assert len(active.entries) == 15
    with personality_client(path) as client:
        assert client.get("/api/v1/personality").status_code == 503
