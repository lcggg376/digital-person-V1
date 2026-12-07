from pathlib import Path

from pydantic import BaseModel, Field, FiniteFloat, SecretStr
from pydantic_settings import BaseSettings, SettingsConfigDict

BACKEND_ROOT = Path(__file__).resolve().parents[2]


class AdminTokenRate(BaseModel):
    input_cny_per_million: FiniteFloat = Field(ge=0)
    output_cny_per_million: FiniteFloat = Field(ge=0)


class Settings(BaseSettings):
    model_config = SettingsConfigDict(
        env_file=BACKEND_ROOT / ".env",
        env_file_encoding="utf-8",
        env_prefix="DIGITAL_",
        extra="ignore",
    )

    app_name: str = "Digital Person API"
    cors_origins: list[str] = []
    release_origin: str | None = None
    admin_api_origin: str = "http://127.0.0.1:8000"
    learning_build: Path = BACKEND_ROOT.parent / "digital-client" / "build" / "web"
    admin_build: Path = BACKEND_ROOT.parent / "digital-admin" / "dist"
    admin_monitoring_token_rates: dict[str, AdminTokenRate] = Field(default_factory=dict)
    mimo_api_key: SecretStr = SecretStr("")
    mimo_base_url: str = "https://api.xiaomimimo.com/v1"
    mimo_asr_model: str = "mimo-v2.5-asr"
    mimo_tts_model: str = "mimo-v2.5-tts"
    mimo_tts_voice: str = "冰糖"
    deepseek_api_key: SecretStr = SecretStr("")
    deepseek_base_url: str = "https://api.deepseek.com"
    deepseek_model: str = "deepseek-flash"
    intent_model_enabled: bool = False
