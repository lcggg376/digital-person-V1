## Why

现有 PRD、功能清单与统一设计说明书已界定 Demo。提案时仓库只有 FastAPI 健康检查骨架，尚不能验证数字人对话。先以用户指定的 DeepSeek 免费公皮和 MiMo 语音识别、对话、语音合成跑通基础闭环，用真实交互结果决定是否推进 V0。

## What Changes

- 新建 Flutter 桌面 Web + 移动 Web 共用客户端，嵌入现有 Live2D 公皮，提供全身等比展示、待机及播放驱动的基本嘴部开合。用户已确认使用 Live2D，不做 VRM 转换。
- 复用 `digital-backend`，接入 MiMo ASR / LLM / TTS；提供文字问答、独立语音测试 API 与最小 WebSocket 编排。
- 单击开启语音模式，VAD 自动判停；处理及播放时关闭输入门控，真实播放结束后自动恢复监听，桌面 Web 完成至少三轮上下文对话，移动 Web 本轮完成界面适配。
- 实现最简文字输入、当前会话消息、字幕、麦克风状态、停止/取消与基本异常恢复。
- 对外交互名称为“小七”，保留公皮原名和作者署名；人物占据主要展示区域，空消息区不占位，底部图标及输入栏紧凑展示，手机保留可点击区域。
- 在实现阶段提供忽略提交的服务端 `.env`（Key 留空）及可提交的 `.env.example`，用户自行填写 Key；无 Key 可启动和检查舞台，但不能冒充真实模型验证通过。
- 以功能清单 DEMO-01～14 和设计 D00～D08 为验收边界；先做环境/舞台/Provider 风险验证，再集成桌面语音闭环与移动界面。
- 按用户 2026-11-18 最新指示，移动端仅实现响应式 Web 界面；Android 原生应用、SDK/APK 构建和实机验收移出本轮。
- 不包含完整历史 CRUD/持久化、主题设置、完整表情系统、精细口型、账号、跨端同步、RAG、学习管理、Agent、语音打断或 AEC；本轮不发布公网服务或分发模型。

## Capabilities

### New Capabilities

- `demo-avatar-stage`: 公皮加载、全身自适应、基础动画及实际播放驱动的嘴部表现，桌面与移动 Web UI 集成。
- `demo-mimo-api`: 服务端 MiMo 配置、ASR/LLM/TTS API、上下文和 Provider 错误处理。
- `demo-conversation-loop`: 桌面 Web 文字与持续语音闭环、VAD、半双工状态机、播放与生命周期恢复，以及移动 Web 交互界面适配。

### Modified Capabilities

无。当前无既有主规格能力需要修改。

## Impact

- 实现涉及 `digital-backend/`、新增 `digital-client/`、启动/检查脚本及运行说明；已进入实现阶段，具体完成情况以 tasks.md 和验证记录为准。
- 保留现有 `/health`；新增 `/api/v1` API 与实时协议，外部 Key 仅服务端可见。沿用 Flutter / FastAPI / 自建 WebSocket 总体设计。
- 按本次用户要求以 MiMo ASR 替代统一设计 TD-06 的 FunASR 候选；VAD 仍是本地声学判停组件，不属于云模型替换。
- 新增依赖须验证并锁定，重点验证 Cubism 兼容、桌面与移动 Web 渲染、桌面 Web 录放音；模型原文件、作者信息和使用须知保留。公开分发不属于此个人本地 PoC。
- 验证分为无 Key 自动检查与填 Key 后真实 API/桌面浏览器记录与移动界面检查；后者未通过前不宣称 Demo 完成。
