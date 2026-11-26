# Agent Harness V3.1 验收记录

以 `a66e702` 的知识管线和学习 V2.8 为基线。通过正常接口导入两份经授权的自编资料，锁定文件校验值。脚本记录当次资料 ID、解析版本、实际段落、固定问题和可见回执。两份资料均在隔离 PostgreSQL schema 中测试。 [实施清单](../../openspec/changes/add-agent-harness-v3-1/tasks.md) · [固定资料](../../scripts/fixtures/agent-harness-v3-1)

## 真实模型与公开入口

`mimo-v2.6-flash` 经 `api.xiaomimimo.com` 完成无业务数据的非流式工具调用和 `tool_call_id` 回执往返。项目锁定官方 SDK `openai==3.59.0`，关闭该适配器的自动重试。真实资料问答使用自编资料和固定问题。 [SDK 版本](https://pypi.org/project/openai/3.59.0/)

| 入口 | 首轮成功验收 |
| --- | --- |
| HTTP 旧派发 | 资料 A 回答引用第 2 段，资料 B 正常提示缺证。分别耗时 5.53 秒、2.83 秒。 |
| HTTP 新派发 | 资料 A 返回 `answered`，两条引用均可读取第 2 段，其中一条包含 `$D$2`。资料 B 返回 `insufficient_evidence` 且无引用。分别耗时 15.70 秒、9.84 秒。 |
| HTTP 回退 | 关闭开关后的新回合使用旧响应结构，仍指向资料 A 第 2 段，耗时 4.36 秒。 |
| 桌面 WebSocket | 固定转写进入真实 MiMo 查证，约 19.74 秒收到 `llm.done`。出处可逐字核对，播报文本省略出处标签，事件、PCM 帧与结束回执完整。转写和音频由本机受控服务提供。 |
| 自学 `document-ask` | 独立打开自学开关，真实 MiMo 在 15.45 秒左右回答并引用资料 A 第 2 段。前后读回保持 `study` 和修订号 `2`。摘要和规划使用本机受控模型。 |

详细公开回执保存为 `.cache/agent-harness-v3-1/real-http.json`、`real-ws.json` 和 `real-study.json`。另有 `*-diagnostics.json`，使用同一话轮标识对照首次模型请求耗时、整轮 P95、工具超时和额度耗尽，以及正常缺证与调用故障。诊断只收录元数据。每条路径的样本量很小，时间用于本轮对照。 [验收脚本](../../scripts/probe-agent-harness-v3-1.py)

2026-11-26 一次文字复跑通过 `1 / 5`。其中新派发 A 在语义核验时发生上游网络错误，B 的最终模型响应未通过协议校验，回退 A 也发生上游网络错误。旧派发 B 有一条可定位的归档说明和缺证提示，未达到脚本要求的纯缺证指标。再次复跑通过 `5 / 5`，A 引用资料第 2 段，B 正常缺证，关闭开关回到旧路径。两轮回执和诊断均保留。

最新成功诊断中，旧派发的整轮样本 P95 为 18.922 秒，新派发为 22.922 秒，每路径各 2 轮。新版首个模型往返为 6.063 秒和 6.156 秒，工具超时 `0 / 7`，预算耗尽 `1 / 2`，正常缺证 `1 / 2`，服务故障 `0 / 2`。这些数值只用于比较本轮固定样本。

## 评阅、浏览器与历史兼容

- 同库重启验收真实停止并重新启动了 Uvicorn 进程。第 4 题评阅超时时公开接口返回 HTTP 504，数据库保留原题、原答案、原提交标识和 `3 / 5` 进度。新进程的显式重试只推进一次至 `4 / 5`。普通重放与读回只展示反馈，反馈标识保持一致。另用并发请求验证相同作答回显待评、冲突答案被拒绝。进程报告保存在 `.cache/agent-harness-v3-1/restart-assessment.json`。
- 用受控的消息和实际入库的资料验证与原文不符的引用会被拒绝、批量调用超过第 4 次无法访问「青梧-17」、第 5 次模型请求禁用工具，以及没有效正文或调用标识无效时返回明确错误。缩短时钟复验整轮期限覆盖最后的范围校验，取消回执阻止旧回答发送。
- 编译后的 Flutter Web 在桌面 Chrome 与 Pixel 7 触屏模拟中播放本机 WAV。显式重试在反馈延迟 6.5 秒后自动播报一次。刷新反馈卡保持静音，手动朗读只播放音频。知识库完整历史的手动播报和退出停止由 Flutter 测试覆盖。
- 在 Chromium 中回放真实 MiMo 的 A/B HTTP 回执，核对资料 A 的出处动作请求对应的版本和原文块并打开原文弹框，已记录的引用区间与自编资料第 2 段相符。切换到 B 后，新会话显示「资料依据不足」。结构化记录位于 `.cache/agent-harness-v3-1/browser-scoped-answer.json`。
- Flutter 静态检查通过，199 项测试通过。该轮使用本机受控音频和实体桌面浏览器，实体手机及实际麦克风转写仍待实测。V2.8 出题的人工复核和实机语音验收继续记录在原验收页，沿用此前锁定的 DeepSeek 判分样本和 10 / 10 的结果。 [V2.8 验收记录](whole-document-learning-v2-8.md)

## 完整回归

- 后端全量分片执行 411 项。知识管线 114 项、知识整理 133 项全部通过，应用分片 161 项通过。两处旧的 ASGI 发布守卫用例在恢复兼容构造入口后通过，资料掌握度用例隔离复跑通过。另增加三项工具标识和发布期限用例并通过，共覆盖 414 项。Ruff、Python 编译、依赖和 OpenSpec 严格检查通过。
- 按代码规范与 V3.1 规格分别审查。阻断了最终范围校验期间的迟到发布，实际传输使用统一的期限与验证入口，并补齐受限问答的澄清、仅依资料的回答范围及完整历史手动播报。

## 本地复验

```powershell
. .\scripts\dev-env.ps1
.\digital-backend\.venv\Scripts\python.exe .\scripts\probe-agent-harness-v3-1.py fixtures
.\digital-backend\.venv\Scripts\python.exe .\scripts\probe-agent-harness-v3-1.py real-http
.\digital-backend\.venv\Scripts\python.exe .\scripts\probe-agent-harness-v3-1.py real-ws
.\digital-backend\.venv\Scripts\python.exe .\scripts\probe-agent-harness-v3-1.py real-study
openspec validate add-agent-harness-v3-1 --strict
```
