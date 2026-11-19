## Context

动机见 proposal.md。已阅读 PRD V1.4、功能清单 V3.3、统一设计 V1.0；阶段以 DEMO-01～14 为准，不按 V0 全量开发。提案时 `digital-backend` 是 Python/FastAPI 骨架，只提供 `/health`，配置使用 `DIGITAL_` 前缀，尚无客户端；当前实现及验收状态见 tasks.md 和验证记录。

用户已确认“DeepSeek免费公皮”使用 Live2D。入口是 `DeepSeek免费公皮/DeepSeek免费公皮/DeepSeek/大肥鱼.model3.json`，引用五张 4096 贴图、moc3、physics、cdi3。入口未注册 Motions，LipSync 组为空；cdi3 有 `ParamMouthOpenY`，Animation 目录有 `IDLE.motion3.json`。参数实际范围、动作冲突和全身边界须实测，不能仅凭文件存在宣布可用。

本地使用须知要求保留来源，禁止擅自重新分发完整模型；本变更仅用于用户个人本地测试，不将模型纳入公开代码提交或可下载产物。署名：DeepSeek-chan（大肥鱼），原画及拆分神宫凉子，Live2D 建模霓虹猫_NeonNeko，来源神宫凉子免费配布模型。该说明不是对产品再分发的授权结论。

## Goals / Non-Goals

**Goals:**
- 用同一 Flutter 客户端连接现有 FastAPI，把人物、麦克风、VAD、MiMo 三类接口和播放器串成可观察、可重复的闭环。
- 在搭建管线前验证舞台和音频关键路径；配置、错误、状态和验收都有唯一语义。
- 分离无 Key 可完成的工程验证与用户填 Key 后的真实交互验证。

**Non-Goals:**
- 不构建通用 Provider 注册系统、微服务或插件市场；仅保留三个职责明确的 MiMo 调用接口。
- 不以最低延迟为本次门槛，不实现 token 级音频流水线、连续原始 PCM 输出播放器或完整生产部署。版本功能排除项见 proposal.md。

## Decisions

### 1. 桌面与移动 Web 架构与实施顺序

沿用 TD-01/03/05：新增 `digital-client/` Flutter/Dart，共用页面、状态与会话逻辑；复用 FastAPI 单进程、自建 WebSocket。顺序为 D00 环境 → D01 舞台 → Provider 独立探针/文字 → D03～D07 语音集成 → D08 桌面与移动 Web 实测。使用同一 Flutter Web 工程适配桌面和手机浏览器。用户于 2026-11-18 明确将移动端范围改为界面适配，Android 原生 SDK/APK 构建与实机验收移出本轮；保留已有 Android 工程，不作为交付门槛。移动 Web 窗口预览可以证明布局，不能证明真实手机录放音。

### 2. Live2D 适配

优先验证 `live2d_flutter`，依赖准备时固定候选版本，验收仍须通过桌面 Web 加载、透明叠加、动态尺寸、嘴部参数与动作控制探针，以及移动 Web 渲染与布局检查；固定版本不等于上述验证已通过。[包作者说明](https://pub.dev/packages/live2d_flutter)列出 WebGL2，且 Web 启动依赖在线 Cubism Core；这些限制须结合本项目实测记录。插件不能满足时，在同一 Flutter 舞台接口下适配 Cubism Web，不更换产品框架，也不扩成 VRM。

实现阶段从源目录生成本地忽略提交的模型副本及运行入口，保留原目录结构、须知和作者信息；递归声明嵌套资源。只在生成入口注册已有 Idle、EyeBlink 和 `ParamMouthOpenY`；原素材不修改。控制参数在动画更新之后写入，结束播放清零，避免 Idle/物理覆盖嘴部。五张大贴图先验证实际内存/FPS，不预先改图或降质。

布局按人物实际可见边界、舞台尺寸和控件预留区计算统一缩放；不使用非等比拉伸。交互名称为“小七”，公皮原名仅用于来源及作者署名。人物占主要空间，空消息区不占位；有消息时按内容展示并限制高度，字幕与消息可滚动。底部图标和输入栏紧凑，手机保留44px按钮点击区域；手机输入字号16px，避免输入时页面自动放大。竖屏上下布局，低矮横屏采用左人物、右对话控件；横竖切换保留同一 Live2D 视图，避免人物重建后消失。页面处理安全区和键盘压缩可用高度；本轮允许以缩小视口验证键盘占位布局，记录为模拟而非真实手机操作。无需实现 V0 侧栏与主题系统。

### 3. MiMo 模型及调用契约

截至 2026-11-18 核对的官方资料支持以下初始配置；账号是否可用仍须实测。

| 用途 | 默认值 | 调用方式 |
|---|---|---|
| API 基址 | `https://api.xiaomimimo.com/v1` | 服务端发送 Bearer Key |
| 对话 | `mimo-v2.6-flash` | chat/completions，先用完整回答 |
| ASR | `mimo-v2.5-asr` | 完整 WAV 转 Base64 input_audio，中文 |
| TTS | `mimo-v2.5-tts` | assistant 消息携带目标文本，WAV 音频响应 |
| 音色 | `冰糖` | 预设中文女声，可由服务端配置替换 |

依据：[模型列表](https://mimo.mi.com/docs/quick-start/model)、[ASR 接口](https://mimo.mi.com/docs/en-US/api/audio/Speech-Recognition)、[ASR 使用约束](https://mimo.mi.com/docs/en-US/quick-start/usage-guide/audio/Speech-Recognition)、[TTS 接口](https://mimo.mi.com/docs/en-US/api/audio/tts-post)。ASR 接口要求完整音频，不把输出 SSE 误认为可持续增量上传；本轮采用 VAD 后批量识别。TTS 解析 `choices[0].message.audio.data` 为音频，禁止假定 `/audio/speech` 兼容。不使用声音克隆或声音设计，不为“全套”增加未被闭环使用的模型。

本次替换 TD-06 中 FunASR 候选，保留 Silero VAD；对话默认 flash 是偏向频繁调用的工程起点。所有模型 ID 可配置，若账号不支持则报告错误，禁止静默切换其他厂商。正式低延迟分句/SSE/PCM 流式输出延后，本次以完整回答+单个 WAV 片段保持最小管线；该实现细化不改变连续语音行为。

### 4. 配置和 HTTP 边界

扩展已有 Settings，实施时更新 `digital-backend/.env.example`，生成不存在时的 `.env`，已有文件不覆盖；Key 为空。字段计划：

```dotenv
DIGITAL_MIMO_API_KEY=
DIGITAL_MIMO_BASE_URL=https://api.xiaomimimo.com/v1
DIGITAL_MIMO_CHAT_MODEL=mimo-v2.6-flash
DIGITAL_MIMO_ASR_MODEL=mimo-v2.5-asr
DIGITAL_MIMO_TTS_MODEL=mimo-v2.5-tts
DIGITAL_MIMO_TTS_VOICE=冰糖
DIGITAL_CORS_ORIGINS=[]
```

保留原 app_name 字段。增加本地 `.env`、生成模型、SDK/构建产物的忽略规则，并验证密钥不会进入客户端配置。客户端只配置 API URL。默认只绑定 loopback；手机访问需显式配置可达的 API 地址。Web localhost 可收音，远端页面须提供可信 HTTPS/WSS；不把普通 LAN HTTP 页面作为可收音交付。

| 接口 | 输入 | 输出 |
|---|---|---|
| `GET /health` | 无 | 保留现有响应 |
| `GET /api/v1/health` | 无 | 进程状态、配置是否齐全；不泄密，不自动调用付费模型 |
| `POST /api/v1/chat/respond` | conversation_id、turn_id、user_text、history | 同标识、assistant_text |
| `POST /api/v1/chat/cancel` | conversation_id、turn_id | 同标识、cancelled=true；确认旧任务已取消并释放当前会话 |
| `POST /api/v1/speech/transcribe` | multipart WAV 文件 | text |
| `POST /api/v1/speech/synthesize` | text | audio/wav；校验容器有效 |
| `WS /api/v1/realtime` | 控制 JSON + 二进制输入 | 状态/文字 JSON + 二进制 WAV |

HTTP 测试接口不自动触发其余阶段。错误统一 `{error:{code,message,retryable},turn_id?}`；无 Key=503、无效请求=422、并发冲突=409、上游认证/响应错误=502、限流=429、超时=504。消息脱敏，Key 不回显。文本单条最多 4000 字符，history 最多 20 条、总计 16000 字符，允许 user/assistant，system 人格由服务端固定。客户端仅携带已完成有效上下文；服务端无持久历史，不信任客户端覆盖人格。

音频输入暂只支持 PCM16 单声道 16 kHz WAV，最长 30 秒、文件上限 1 MiB，校验容器与实际样本数。该保守限制也用于 WS，低于上游编码限制。输出 WAV 最多 16 MiB；超限报错且保留文字。一次仅一个活跃话轮；每阶段超时（ASR/LLM/TTS 初值各 60 秒），队列阻塞或连接断开均清理资源。拒绝自动重试付费话轮。日志只记关联 ID、阶段、时长和错误类别。

文字取消细化（代码审查修复）：服务端将上游文字调用作为可取消任务，以会话和话轮双标识匹配。客户端停止等待时先丢弃旧答案，再调用取消接口，收到对应确认后恢复发送；不能只改变本地状态而保留服务端会话锁。取消幂等，旧话轮的取消及finally清理不得影响新话轮；用至多1024项的运行期取消标记拒绝先取消、后到达的旧请求，不增加持久历史。

### 5. 收音、端点与播放

客户端优先验证 `record` PCM 采集，真实设备采样率须显式重采样至 16 kHz，不能只改元信息。客户端每帧 512 样本、1024 字节、32 ms，服务端 Silero ONNX 使用 CPU。选择服务端 VAD 避免引入桌面与移动 Web ONNX 运行时；依据[上游实现](https://github.com/snakers4/silero-vad/blob/master/src/silero_vad/utils_vad.py)按 512 样本切块，并给每连接独立 VAD 状态。

初始参数：概率阈值 0.5、前置缓冲约 300 ms、最短有效发声 250 ms、静音端点 800 ms、最大话轮 30 秒、播放后保护 300 ms。它们是可调整起点，不是已证实的性能承诺。持续无声只保留有界前置缓冲；达到 30 秒仍未判停则丢弃本轮、关闭模式并提示。端点确认后关闭门控，整段 WAV → MiMo ASR → 非空文本 → LLM → TTS。

先使用完整 WAV 播放，解析文件采样率/声道等容器信息，不假设输出为 24 kHz。选择能在 Web 提供真实播放完成信号的文件/内存播放器；Web 必须处理用户手势解锁及播放拒绝。嘴部可用 WAV 振幅包络+真实播放位置实现简单开合；字幕在播放期间展示本轮答案，不做精细逐字对齐。

### 6. 最小实时协议

协议 v1：JSON 包含 `version,event,session_id,conversation_id,turn_id,seq,payload`；握手前由服务端建立 session_id，空闲 turn_id 可为 null；seq 各方向连接内独立递增。业务命令额外携带唯一 command_id，重复命令只确认、不重跑；重连创建新连接，模式关闭，不重放输入。客户端运行期保存 conversation_id 与最近有效上下文，每轮唯一 turn_id。

客户端先 `session.init`（conversation_id），服务端 `session.ready` 返回固定音频参数。开启语音先 `voice.start`（新 turn_id、history），收到 `capture.resume` 后才发 PCM。服务端依序发 `vad.speech_start`、`vad.speech_end`、`turn.input_committed` 与 `capture.pause`，随后 `asr.final`、`llm.done`、`tts.segment_start`、二进制片段、`tts.segment_end`、`tts.done`。无有效 ASR 时不发 llm.done，发可恢复错误并关闭模式。

语音一轮只输出一个完整 WAV 片段，segment_id=1；`tts.segment_start` 带格式、总字节数与正文。二进制帧头固定 32 字节：magic ASCII `DP01`（4）、turn UUID 原始字节（16）、segment_id（uint32）、chunk_seq（uint32）、payload_length（uint32），整数统一大端。上行 segment_id=0、payload 为固定 PCM 帧；下行 segment_id=1，WAV 拆为最多 64 KiB 块，chunk_seq 从 0 递增。连接方向区分上下行；长度、顺序或 turn 不匹配则拒绝，不播放损坏片段。

客户端完整收齐后播放，真实结束发 `playback.finished`；服务端完成本轮清理发 `turn.completed`。客户端在两者及保护期均满足后，模式仍开才以新 turn_id 发下一次 `voice.start`，无需用户再点击。`tts.done` 单独不能重开门控。输入队列上限 64 帧、输出队列上限 8 块；单 Sender 写 socket，背压超时结束话轮而非无限积压。

失败关联细化（代码审查修复）：命令入口验证UUID字符串、对象payload等字段类型，畸形命令返回结构化协议错误。新话轮初始化/校验失败的错误必须携带请求话轮标识，使客户端结束等待并可重试；不能因错误发生在绑定话轮之前而发出被客户端忽略的旧/null标识。客户端的旧连接回调及旧录音/播放启动结果只处理自身资源，不能终止当前文字请求或新音频。

取消用 `turn.cancel`，停止播放用 `playback.stopped`，关闭模式用 `voice.stop`；服务端发送 `turn.error` 或确认事件。单独 voice.stop 丢弃未提交收音，不取消已经提交的回答。停止播放则取消余下 TTS、保留完整答案与用户语音模式意图；收到停止确认及 `turn.completed`、清理旧音频并经过尾音保护后，模式仍开启且前台权限有效才恢复监听。本次完整 LLM 先于播放，避免边播边生成的语义分叉。取消、断线、页面后台及浏览器播放中断均使旧 turn 失效，双方拒绝迟到事件。错误、断线及系统中断后模式关闭、显示重试或文字替代，用户决定重启；显式取消等待后保留模式意图，清理确认与保护期完成才可恢复。

### 7. 状态与验收证据

共享协调器分别持有 VoiceMode OFF/ON、Capture STOPPED/CAPTURING/GATED、Turn IDLE/SPEECH_ACTIVE/ENDPOINTING/PROCESSING/SPEAKING/REARMING/ERROR。人物状态由实际播放/话轮派生。语音模式 ON 不等于正在上传。文字发送也执行忙碌互斥与话轮校验。

自动检查用可控 Provider/音频样本覆盖协议、端点、状态与失败分支；外部实测不伪装成自动检查。实现后在 `docs/poc/mimo-live2d-demo.md` 记录桌面 Web DEMO-01～14、浏览器版本、依赖锁定、Key 配置情况（只记有无）、模型 ID、三轮上下文结果、录放音/口型、异常恢复与时延基线；移动 Web 单独记录人物、控件、横竖屏和键盘可用高度的界面检查。移动端本轮验收以界面、横竖屏和键盘适配为限；真实 MiMo 三轮闭环仍在桌面浏览器验证，无 Key 时标待验证。

## Risks / Trade-offs

- [插件、moc3 和参数接口不兼容] → D01 优先桌面与移动 Web探针，在小范围适配层解决后再推进语音集成；不能以截图替代舞台。
- [五张大贴图内存较高、Web Core 网络受限] → 记录两端内存/FPS与加载故障，先解决可用性再考虑授权允许的资源优化。
- [完整回答及 WAV 带来更长等待] → 接受作为最小闭环取舍，显示阶段状态、限制输出长度并记录延迟，V0 再优化流式链路。
- [中文停顿被误判、重采样丢头尾] → 用短句、长停顿、噪声样例调参数并记录，不把声学 VAD 宣称为语义判停。
- [模型权限、额度或 Key 类型不匹配] → 用户填 Key 后分开实测三类模型；报告实际失败，不静默换模型或假装成功。
- [模型及 SDK 公开分发许可未覆盖] → 仅本地个人 PoC，运行素材不进入公开提交；公开发布另行明确授权。

## Migration Plan

无数据库迁移。按 D00～D08 增量添加客户端、Provider 和 API，保留 `/health`；原素材不改。全部工具缓存与验证证据留在本项目，运行前加载 `scripts/dev-env.ps1`，复用现有工具。回退时停止新增客户端和实时路由、恢复已改代码即可保留原健康服务；不删除用户 `.env` 或源模型。不部署公网，不提交/推送素材或密钥。

## Open Questions

- 最终测试浏览器版本及移动视口以实际记录填写；移动端本轮验收界面，真实手机录放音不作为门槛。
- 音色“冰糖”的主观效果、VAD 阈值和尾音保护时长依实测微调，不改变交互或三轮验收要求。
