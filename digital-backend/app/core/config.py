from pathlib import Path

from pydantic import SecretStr
from pydantic_settings import BaseSettings, SettingsConfigDict

BACKEND_ROOT = Path(__file__).resolve().parents[2]


class Settings(BaseSettings):
    model_config = SettingsConfigDict(
        env_file=BACKEND_ROOT / ".env",
        env_file_encoding="utf-8",
        env_prefix="DIGITAL_",
        extra="ignore",
    )

    app_name: str = "Digital Person API"
    cors_origins: list[str] = []
    mimo_api_key: SecretStr = SecretStr("")
    mimo_base_url: str = "https://api.xiaomimimo.com/v1"
    mimo_chat_model: str = "mimo-v2.6-flash"
    mimo_asr_model: str = "mimo-v2.5-asr"
    mimo_tts_model: str = "mimo-v2.5-tts"
    mimo_tts_voice: str = "冰糖"
    agent_scoped_qa_enabled: bool = False
    agent_study_qa_enabled: bool = False
    deepseek_api_key: SecretStr = SecretStr("")
    deepseek_base_url: str = "https://api.deepseek.com"
    deepseek_model: str = "deepseek-flash"
