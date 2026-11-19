from fastapi.testclient import TestClient

from app.core.config import Settings
from app.main import create_app


def test_health_and_openapi():
    with TestClient(create_app(Settings(_env_file=None, cors_origins=[]))) as client:
        response = client.get("/health")
        assert response.status_code == 200
        assert response.json() == {"status": "ok"}
        schema = client.get("/openapi.json").json()
        assert "/health" in schema["paths"]
        assert client.get("/docs").status_code == 200


def test_dotenv_configures_app_and_allows_selected_origin(tmp_path, monkeypatch):
    monkeypatch.delenv("DIGITAL_APP_NAME", raising=False)
    monkeypatch.delenv("DIGITAL_CORS_ORIGINS", raising=False)
    env_file = tmp_path / ".env"
    env_file.write_text(
        'DIGITAL_APP_NAME="Test Companion"\nDIGITAL_CORS_ORIGINS=["http://localhost:3000"]\n',
        encoding="utf-8",
    )
    with TestClient(create_app(Settings(_env_file=env_file))) as client:
        assert client.get("/openapi.json").json()["info"]["title"] == "Test Companion"
        response = client.options(
            "/health",
            headers={
                "Origin": "http://localhost:3000",
                "Access-Control-Request-Method": "GET",
            },
        )
        assert response.status_code == 200
        assert response.headers["access-control-allow-origin"] == "http://localhost:3000"
        denied = client.get("/health", headers={"Origin": "https://unconfigured.example"})
        assert "access-control-allow-origin" not in denied.headers


def test_no_cross_origin_access_by_default():
    with TestClient(create_app(Settings(_env_file=None, cors_origins=[]))) as client:
        response = client.get("/health", headers={"Origin": "https://unconfigured.example"})
        assert "access-control-allow-origin" not in response.headers
