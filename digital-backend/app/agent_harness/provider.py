"""Official SDK adapter for DeepSeek non-streaming tool turns."""

from openai import APIConnectionError, APIStatusError, APITimeoutError, AsyncOpenAI

from app.agent_harness import diagnostics
from app.demo import DemoError

TOOL_DESCRIPTIONS = {
    "search_material": {
        "description": "在本轮已确认的资料范围内搜索。可换说法，返回有限的原文片段。",
        "parameters": {
            "type": "object",
            "properties": {
                "query": {"type": "string", "minLength": 1, "maxLength": 512},
                "mode": {"type": "string", "enum": ["keyword", "vector", "hybrid"]},
            },
            "required": ["query"],
            "additionalProperties": False,
        },
    },
    "read_source": {
        "description": "用本轮证据标识补读原文及同范围内相邻段落。",
        "parameters": {
            "type": "object",
            "properties": {"evidence_id": {"type": "string"}},
            "required": ["evidence_id"],
            "additionalProperties": False,
        },
    },
}


def protocol_error():
    return DemoError("AGENT_PROTOCOL_ERROR", "查证服务返回格式无效，请重试", 502, True)


class DeepSeekAgent:
    def __init__(self, settings):
        self.settings = settings

    async def complete(self, messages, *, allow_tools, timeout):
        key = self.settings.deepseek_api_key.get_secret_value().strip()
        if not key:
            raise DemoError("CONFIG_MISSING", "请配置服务端 DIGITAL_DEEPSEEK_API_KEY", 503)
        options = {}
        if allow_tools:
            options["tools"] = [
                {"type": "function", "function": {"name": name, **definition}}
                for name, definition in TOOL_DESCRIPTIONS.items()
            ]
        else:
            options["response_format"] = {"type": "json_object"}
        try:
            async with AsyncOpenAI(
                api_key=key,
                base_url=self.settings.deepseek_base_url,
                max_retries=0,
                timeout=timeout,
            ) as client:
                result = await client.chat.completions.create(
                    model=self.settings.deepseek_model,
                    messages=messages,
                    stream=False,
                    max_tokens=4096,
                    extra_body={"thinking": {"type": "disabled"}},
                    **options,
                )
            usage = getattr(result, "usage", None)
            if usage is not None:
                diagnostics.model_usage.set(
                    diagnostics.token_usage(
                        getattr(usage, "prompt_tokens", None),
                        getattr(usage, "completion_tokens", None),
                    )
                )
            choice = result.choices[0]
            reply = choice.message.model_dump(exclude_none=True)
            expected = "tool_calls" if reply.get("tool_calls") else "stop"
            if choice.finish_reason != expected:
                raise protocol_error()
            return reply
        except APITimeoutError:
            raise DemoError("UPSTREAM_TIMEOUT", "DeepSeek 请求超时，请重试", 504, True) from None
        except APIConnectionError:
            raise DemoError(
                "UPSTREAM_NETWORK", "无法连接 DeepSeek，请检查网络", 502, True
            ) from None
        except APIStatusError as error:
            if error.status_code == 429:
                raise DemoError("RATE_LIMITED", "DeepSeek 额度不足或请求受限", 429, True) from None
            if error.status_code in (401, 403):
                raise DemoError("UPSTREAM_AUTH", "DeepSeek Key 无效或无模型权限") from None
            raise DemoError("UPSTREAM_ERROR", "DeepSeek 请求失败，请重试", 502, True) from None
        except (AttributeError, IndexError, ValueError, TypeError):
            raise protocol_error() from None
