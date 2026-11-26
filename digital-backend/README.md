# Digital Backend

学习伴侣数字人的 Python 3.12+ / FastAPI 后端，提供 MiMo 文字、语音接口与半双工 WebSocket 管线。

## 本地开发（PowerShell）

已有虚拟环境位于本目录的 `.venv/`。从项目根目录运行：

```powershell
. .\scripts\dev-env.ps1
Set-Location digital-backend
.\.venv\Scripts\python.exe -m uvicorn app.main:app --reload --host 127.0.0.1 --port 8000
```

无需激活环境，也无需更改 PowerShell 执行策略。浏览器访问：

- 健康检查：<http://127.0.0.1:8000/health>，返回 `{"status":"ok"}`。
- Swagger 文档：<http://127.0.0.1:8000/docs>。
- OpenAPI：<http://127.0.0.1:8000/openapi.json>。

服务绑定本机地址；需要 Android 真机访问时，按调试网络设置监听地址。

## 配置

```powershell
..\scripts\prepare-demo.ps1
```

配置优先级为环境变量、`.env`、代码默认值。无 `.env` 时也能启动。
Flutter Web 需要跨域访问时，将 `.env` 的 `DIGITAL_CORS_ORIGINS` 设为实际页面地址的 JSON 数组，例如 `DIGITAL_CORS_ORIGINS=["http://localhost:3000"]`。修改后重启服务。

Agent Harness V3.1 默认使用旧派发。可先在验证环境中将 `DIGITAL_AGENT_SCOPED_QA_ENABLED` 设为 `true`，测试限定资料的文字和桌面语音问答，再用 `DIGITAL_AGENT_STUDY_QA_ENABLED` 独立开启自学追问。将对应开关恢复为 `false` 并重启即可回退新回合。 [验收记录](../docs/poc/agent-harness-v3-1.md)

## 检查

在 `digital-backend/` 中执行：

```powershell
.\.venv\Scripts\python.exe -m pytest
.\.venv\Scripts\python.exe -m ruff check .
.\.venv\Scripts\python.exe -m ruff format --check .
```

## 重建环境

先在项目根目录加载 `scripts/dev-env.ps1`，确保 pip 缓存与临时文件留在项目内，再进入本目录：

```powershell
python -m venv .venv  # 使用 Python 3.12 或更新版本
.\.venv\Scripts\python.exe -m pip install -r requirements.lock
.\.venv\Scripts\python.exe -m pip install --no-deps -e .
```

`requirements.lock` 记录本次 Windows / Python 3.12 安装的完整依赖版本。
在其他平台或主动更新依赖时，改用 `python -m pip install -e '.[dev]'`，验证后更新锁定文件。

## 目录

```text
app/main.py           应用入口与工厂
app/core/config.py    环境配置
app/api/router.py     路由汇总
app/api/routes/       HTTP 路由
tests/                HTTP 集成测试
```

普通问答与语音使用 `.env` 中的 `DIGITAL_MIMO_API_KEY`。学习 V2.8 的摘要、规划、出题、评阅和复习建议使用 `DIGITAL_DEEPSEEK_API_KEY`。将相应密钥填在等号右边，修改后重启服务。可选的 `DIGITAL_DEEPSEEK_BASE_URL` 与 `DIGITAL_DEEPSEEK_MODEL` 已给出默认值。密钥由后端读取。 [配置模板](.env.example)

| 接口 | 用途 |
|---|---|
| `GET /api/v1/health` | 进程状态、Key 是否已配置，不调用模型 |
| `POST /api/v1/chat/respond` | UUID 会话/话轮、问题、最近有效上下文 → 答案 |
| `POST /api/v1/chat/cancel` | UUID 会话/话轮 → 同标识、`cancelled: true`；取消对应文字任务并确认会话已释放 |
| `POST /api/v1/speech/transcribe` | multipart `file`：单声道 PCM16 / 16kHz / 最长30秒 WAV → 文字 |
| `POST /api/v1/speech/synthesize` | `{text}` → 完整 PCM16 WAV |
| `WS /api/v1/realtime` | 协议 v1、服务端 Silero VAD、ASR → LLM → TTS、播放完成确认 |

保留 `/health`；完整 HTTP 请求结构见 Swagger。默认对话 `mimo-v2.6-flash`、识别 `mimo-v2.5-asr`、合成 `mimo-v2.5-tts`，音色“冰糖”。调用各阶段最长60秒，不自动重试；错误响应仅含脱敏类别和提示。WS 使用有界队列和单 Sender；处理/播放期间关闭收音门控，客户端确认实际播完后才能进入下一轮。

文字取消必须使用原请求的`conversation_id`和`turn_id`，等待取消确认后再发下一问。重复取消安全，旧话轮取消不会影响新话轮；服务端保留有界的运行期取消标记，避免取消先到而旧请求随后仍启动。取消仅结束尚未完成的任务，不保证云服务撤销已产生的用量。

人物和 VAD 准备、Web/Android 调试网络、客户端操作见 `digital-client/README.md`。本地快速启动建议从根目录执行 `scripts/start-api.ps1`，其 CORS 仅增加本机3000端口页面。真实模型与设备验证记录见 `docs/poc/mimo-live2d-demo.md`。

## 知识管线接入

- 出处状态使用 `POST /api/v1/knowledge/sources/status`。`document_ids` 继续返回资料层状态。新调用以 `sources` 提交 `document_id`、`parse_version` 和 `block_id`，可附 `locator`、`start_offset`、`end_offset` 或 `quote`。偏移按原文块字符计数，包含起始位置，排除末尾。结果按输入顺序返回，状态为 `available`、`deleted`、`missing`、`not_ready`、`version_changed` 或 `invalid_location`。预览按 `blockId` 和 `parseVersion` 一起读取。
- `GET /api/v1/knowledge/documents/{id}/ingestion-jobs` 查询任务代次、处理阶段、已观测耗时及计数。文字和语音资料问答在服务日志中按 `turn_id` 记录检索方式、候选数、通过核验的引用数和终态。
- 学习与教学 V2.8 可用 `POST /api/v1/learning/whole-documents` 携带单份资料和有效解析版本建立或取得整份资料记录。通过 `POST /api/v1/learning/records/{id}/actions` 提交 `document-summary`、`document-plan`、`document-assessment` 和 `document-answer`。考核取用已核验规划中的主主题。提交带记录 `revision` 和 `operation_id`，评阅另带 `question_id` 和作答文字。`GET /api/v1/learning/records?workflow=whole_document` 返回对应历史。整份资料界面就绪后联测独立重试、跨会话回看、五题评阅和材料失效。
- Harness V3.1 可消费 `KnowledgeRepository.search_hybrid` 的原文、定位和块内偏移，并用 `app.knowledge.retrieval.revalidate_evidence` 在当前资料范围重新验证历史出处及签发本轮证据 ID。接入工具循环后在同一组评测语料上补跑调用次数、超时和迟到结果用例。

参考：[FastAPI 模块化应用](https://fastapi.tiangolo.com/tutorial/bigger-applications/)、[Pydantic Settings](https://docs.pydantic.dev/latest/concepts/pydantic_settings/)。
