# V1 前四部分升级验收记录

变更：`upgrade-v1-core-interaction`。日期：2026-11-20。

本轮按 V1.1 清单验收前四部分 30 项功能，保留逐句字幕升级。历史会话管理、知识库与教学不在本轮范围。Demo 的历史通过记录仅作为基线，不代表本次通过。

用户本轮明确选择“先完成其余检查，语音稍后验收”。实体麦克风连续三轮、十轮混合交流及中文音质听检仍待人工验收；本记录不将固定音频、模拟通道或浏览器播放状态代作这些项目的通过证据。尚未完成整体交付验收。

## 验证边界

- **自动化：** HTTP API、WebSocket 协议、客户端控制器公共状态、浏览器偏好接口与 widget 布局。测试中的外部 MiMo 和浏览器音频通道采用受控替身；实际 Silero 样例另由已有固定音频测试覆盖。
- **真实 MiMo API：** 本机回环服务调用真实模型，保留文本回答、转写、合成 WAV 和时间边界；不采集实体麦克风，不代表声音听检。
- **桌面浏览器：** 真实 Live2D 渲染、实际播放器状态、页面交互及截图。浏览器报告“正在回答”与实际播放进度可证明播放器运行，不能单独证明中文清晰自然。
- **移动模拟视口：** 响应式文字流程、聊天返回、安全区与键盘占位；不代表真实手机录放音、键盘或设备性能。
- **证据目录：** `.cache/v1-core-interaction/`。下表引用文件均相对此目录；测试文件位于项目测试目录。未执行项目保留“待验证”或“待人工”。

## 功能矩阵

| 编号 | 功能 | 本轮状态 | 证据与边界 |
| --- | --- | --- | --- |
| V0-01 | 模型加载、全身展示及署名 | 桌面浏览器通过 | `desktop-main.jpg`、`credits.jpg`；真实模型头脚可见，原作者信息保留 |
| V0-02 | 眨眼、呼吸及已有待机 | 桌面参数观察通过 | `desktop-stage.json` 中双眼参数覆盖 0～1、呼吸覆盖接近 0～1；未新增表情系统 |
| V0-04 | 五类交互状态 | 自动化通过；实体倾听仍待人工 | 控制器测试；真实页面观察到合成、回答及待机，实体语音状态链待复验 |
| V0-05 | 实际音频口型与复位 | 自动化与实际播放器复位通过 | `v1_controller_test.dart`、生命周期测试；`player-complete.json`、`player-stop.json` |
| V0-07 | 人物自适应 | 桌面、模拟视口和 widget 布局通过 | `desktop-stage.json`、`demo_layout_test.dart`；不以 widget 占位证明真实人物渲染 |
| V0-08 | 持续语音 | 受控闭环通过；实体三轮待人工 | 控制器/实时协议回归；未重用 Demo 实体三轮作为本轮结果 |
| V0-09 | 中文转写、无效输入过滤 | 固定中文音频真实转写及受控过滤通过；实体待人工 | `mimo-realtime.json`；静音/短噪声样例测试 |
| V0-10 | 中文语音回答 | 真实合成、浏览器起播通过；音质待人工 | `mimo-speech.json`、`auto-speech.json`；清晰自然需听检 |
| V0-11 | 文字自动播报偏好 | 控制器、偏好及真实浏览器自动播报通过 | `companion_preferences_test.dart`、`v1_controller_test.dart`、`preferences-after-reload.jpg` |
| V0-12 | 语音提问默认播报 | 自动化与固定音频 WS 合成通过；实体播放待人工 | `mimo-realtime.json`；不等同于真实收音播放闭环 |
| V0-13 | 停止播放 | 自动化、真实页面停止和本地播放器末帧通过 | 根代理在真实朗读后点击停止观察到待机、取消等待禁用及全文保留；`real-read-stop.json` 仅含停止前采样 |
| V0-14 | 半双工与尾音保护 | 协议/控制器自动化通过；实体门控待人工 | 固定 WS 合成后新轮被 `TURN_BUSY` 拒绝；300ms 保护和条件恢复由控制器测试覆盖 |
| V0-15 | 生成与合成取消 | 自动化通过 | HTTP 生成/合成取消、重复/先到取消、断连/超时清理及迟到隔离；未宣称本轮实体异常全部实测 |
| V0-16 | 首次主动交流回应 | 真实 API 首答/后续样例及策略测试通过 | `mimo-chat.json`、`mimo-short-recheck.json`；页面操作不触发问候由状态测试覆盖 |
| V0-17 | 输入、发送与草稿 | widget、桌面及模拟视口文字流程通过 | `demo_layout_test.dart`、`silent-answer.jpg`；折叠/切页草稿及忙碌编辑已测试 |
| V0-18 | 五轮上下文、实例隔离 | 真实 HTTP 五轮及独立会话、客户端上下文测试通过 | `mimo-chat.json`；真实五轮采用 HTTP 文本，不冒充五轮实体混合输入 |
| V0-19 | 文字语音切换 | 自动化通过；实体切换待人工 | 启录中转文字、旧连接和已提交答案隔离回归；界面展开输入调用关闭监听 |
| V0-20 | 自适应回答 | 真实样例及提示契约测试通过 | 五轮中的例子/详细解释/只给代码；首答简短要求已单独复验 |
| V0-21 | 统一小七人格 | 真实文字样例及共用提示契约通过 | `mimo-chat.json`、`mimo-realtime.json`；语音音色自然度待人工 |
| V0-22 | 静音阅读与全文 | 桌面浏览器及 widget 通过 | `silent-answer.jpg`、`real-read-playing.jpg`、静音全文测试；音频清理不删有效回答 |
| V0-23 | 人物优先主视图 | 桌面浏览器通过 | `desktop-main.jpg`；默认人物主视图、无空回答占位、输入折叠 |
| V0-24 | 四种背景 | 四选项/偏好自动化与四种背景浏览器操作通过 | `desktop-main.jpg`、`settings-warm.jpg`、`desktop-dark.jpg`；浅蓝见 `settings-blue.jpg`、`desktop-blue.jpg` |
| V0-25 | 设置入口 | 桌面浏览器及 widget 通过 | `settings-warm.jpg`、设置测试；主舞台不常驻主题选择器 |
| V0-26 | 紧凑控制栏 | 自动化、桌面与模拟视口可操作检查通过 | 44px 命中区、移动音频禁用、桌面窄窗口不按宽度禁音频；见布局测试 |
| V0-27 | 实际播放逐句字幕 | 真实合成句界、正式应用两句实际播放与探针位置切换通过 | `mimo-speech.json`、`mimo-realtime.json`、`auto-speech.json`、`player-complete.json`、控制器测试 |
| V0-28 | 桌面侧栏、移动聊天返回 | 桌面、模拟窄屏浏览器及 widget 通过 | `desktop-panel.jpg`、布局往返测试 |
| V0-29 | 侧栏推移人物且尺寸保持 | 桌面浏览器及 widget 通过 | `desktop-stage.json`：610×610 画布不变，left 335→169；截图证实人物全身同时可见 |
| V0-30 | 折叠输入 | widget 及桌面浏览器通过 | 默认折叠、展开/收起保留草稿；`desktop-main.jpg` 与 `silent-answer.jpg` |
| V0-31 | 偏好刷新/重开恢复 | 偏好重新实例化、浏览器刷新与新页面恢复通过 | `preferences-after-reload.jpg` 保留深蓝灰/自动播报开启；新页面保留浅蓝/静音见 `preferences-new-tab.jpg`；不宣称操作系统级浏览器退出重启 |
| V0-32 | 横竖屏、安全区、键盘占位 | 六类 widget 尺寸/安全区和浏览器模拟视口通过 | 390×240、320×568、390×440、390×844、844×390、844×240；仅键盘占位模拟 |

## 本轮检查结果

### 自动化与代码检查

- 后端完整测试 **69 项通过**；包含句子切分、PCM 拼接/真实帧时长、合成边界及失败、受管 render/cancel、WS 能力协商、原有取消与异常路径。`ruff check`、`ruff format --check` 通过。
- 最终客户端完整测试 **59 项通过**（22 秒），包含新增握手阶段转文字取消回归；定向复跑结果不重复计数。`flutter analyze --no-pub` 无问题，正式应用与独立播放器探针 Web 构建成功。
- UI/偏好测试 **13 项通过**，包含默认折叠/草稿、六种尺寸/安全区、桌面同尺寸推移、设置重开/移动音频禁用、静音阅读/忙碌编辑和偏好损坏/不可保存。这些检查在真实页面 widget 上运行，模型渲染由不支持平台占位替代，音频通道是替身。
- 新增 390×240 极低竖屏场景先复现控制栏右侧溢出 1.6px，限制低矮横向分区至少需要 600px 可用宽度后通过；不因此增加手机录放音范围。
- 启录等待期间展开文字的边界已修复：界面无条件调用 `closeVoice`，控制器区分未完成启动与已提交话轮，保留关闭麦克风不取消已提交回答的语义。

可复核自动检查命令（从项目根目录启动；仅测试和构建，不调用真实 MiMo）：

```powershell
. .\scripts\dev-env.ps1
.\digital-backend\.venv\Scripts\python.exe -m pytest digital-backend/tests
.\digital-backend\.venv\Scripts\python.exe -m ruff check digital-backend/app digital-backend/tests
.\digital-backend\.venv\Scripts\python.exe -m ruff format --check digital-backend/app digital-backend/tests
Push-Location digital-client
..\scripts\flutter.ps1 test --no-pub
..\scripts\flutter.ps1 analyze
..\scripts\flutter.ps1 build web --no-wasm-dry-run
Pop-Location
openspec validate upgrade-v1-core-interaction --strict
```

Windows 受限执行环境中，Flutter 的子进程曾返回 `CreateFile failed 5`；使用经工具权限审查允许的执行后可运行。这是执行环境限制，不作为业务功能测试失败或成功的依据。

### 真实 MiMo API 联调

- 使用本机已配置 MiMo，未输出密钥；首次受限环境调用返回 `UPSTREAM_NETWORK`，保留 `mimo-speech-network-blocked.json`。以联网权限启动同一本机回环服务后执行以下联调，不自动重试付费调用。
- 合成 1/3/6 句中文样例全部返回 200；耗时分别 **1.500/5.094/10.344 秒**，实际 WAV 时长 **1.600/6.240/12.000 秒**，均为 PCM16、24kHz、单声道。句界单调连续并覆盖实际帧时长。样例见 `mimo-short.wav`、`mimo-medium.wav`、`mimo-multi.wav`；它们证明生成与句界，不等于播放或音质听检。
- 五轮 HTTP 问答依次介绍小林/Python for 循环、输出 1 到 3、解释 range、改成 2 到 4、回忆姓名/主题/输出，末轮回答“小林、Python for 循环、2/3/4”；独立会话明确不知道姓名和练习，未混入前文。详见 `mimo-chat.json`。
- 五轮首答对“简短回应”仍偏长，随后收紧人格提示并单独实测首答，4.790 秒返回简短说明及代码格式，见 `mimo-short-recheck.json`。五轮记录来自收紧前版本，最终版本的简短首答复验与该五轮记录分别保留，不声称最终提示已重新跑完整五轮。
- 固定中文 WAV 的真实 WS VAD→ASR→LLM→句段合成通过；ASR 约 8.953 秒、LLM 约 16.313 秒、完整合成收齐约 28.625 秒（均从连接开始累计）。合成后新轮得到 `TURN_BUSY`，发送 `playback.stopped` 后结束；未播放该份 WS 音频，未发送伪造的 `playback.finished`。不替代实体三轮语音闭环。
- 本次实现保持 4,000 字符输入、64 自然句段、16 MiB 合并音频及 60 秒合成任务上限；超限行为有受控测试。三个真实样例未达到边界，不将其视为最大容量实测。首音、播放完成和长答案内存观察仍需补记。

以下为真实 API 复核入口，会调用已配置的 MiMo 服务（需先启动本机 API）：

```powershell
. .\scripts\dev-env.ps1
.\digital-backend\.venv\Scripts\python.exe scripts/probe-v1.py --mode chat
.\digital-backend\.venv\Scripts\python.exe scripts/probe-v1.py --mode speech
.\digital-backend\.venv\Scripts\python.exe scripts/probe-realtime.py --sentence-cues
```

### 桌面浏览器已观察结果

- 1280×720 下，人物由头至脚完整可见，打开聊天后右侧显示当前会话；画布保持 **610×610**，横向 left 由 **335** 变为 **169**，纵向 top=40 不变。见 `desktop-main.jpg`、`desktop-panel.jpg`、`desktop-stage.json`。画布尺寸不代替人物比例判断，两张实际截图同时提供全身观察。
- 同一参数探针记录左右眼开合 0～1、呼吸近 0～1，待机嘴部为 0；模型署名弹窗显示原画/建模作者及来源，见 `credits.jpg`。
- 已保存灰白主视图、暖白设置、深蓝灰主视图截图；刷新后设置仍显示深蓝灰及文字自动播报开启，页面保持安静待机。见 `settings-warm.jpg`、`desktop-dark.jpg`、`preferences-after-reload.jpg`。
- 关闭文字自动播报后，桌面输入获得真实回答，主视图可读文字且有“查看全文”，见 `silent-answer.jpg`。主动朗读等待合成时没有播放字幕；约 7.192 秒采样出现“正在回答”和当前第一句字幕，完整答案同时保留，见 `real-read-stop.json`、`real-read-playing.jpg`。
- 根代理随后在同一真实页面点击停止，实时观察到安静待机、取消等待按钮禁用及全文保留。现有 `real-read-stop.json` 只保存停止前循环采样，不能据此文件单独复核停止后的末帧；后续播放器专项将补充结构化终态证据。

### 实际播放器与模拟视口

- 正式应用开启自动播报后，真实 MiMo 回答“你好，我是小七。今天一起学习吧。”经历生成→合成→实际播放→待机。浏览器采样在提交后约 3.670 秒得到文字、6.299 秒进入第一句、8.433 秒切到第二句、9.948 秒恢复待机。全文始终保留，播放前没有字幕，结束清除字幕。见 `auto-speech.json`、`auto-speech-complete.jpg`；这些时间含浏览器采样误差，不是音质听检。
- 独立探针使用本地固定 4 秒 PCM16/22050Hz/双声道音轨、真实浏览器播放器及产品控制器。`player-complete.json` 记录起播约 461ms、播放器位置 2034ms 切至第二句、4000ms 清空字幕、4977ms 收到实际完成事件。最大口型约 0.871，八次静音范围观察到闭嘴，终态 `playing=false`、`busy=false`、`mouth=0`、空字幕。
- `player-stop.json` 的第二次播放在请求播放后约一秒执行停止（当时播放器位置 651ms），未进入第二句；停止后 `playing=false`、`busy=false`、`mouth=0`、字幕清空且无错误。音轨是明确标注的本地样例，不能替代中文听检。
- 390×844、844×390、320×568、390×440、844×240 五种模拟视口均通过真实服务文字提问；独立聊天/返回、设置打开关闭和旋转保留草稿已操作。截图为 `viewport-<尺寸>.jpg`，另补 390×240 极低视口。窄桌面仍保留语音能力；这些是桌面浏览器视口模拟，不宣称手机录放音或真实软键盘通过。
- 非零安全区与输入/发送/返回命中由 `demo_layout_test.dart` 验证，浏览器截图没有伪造安全区。低矮横屏使用人物与文字横向分区，确保输入、发送和设置留在可见区域。

三档已保存的真实 MiMo 音频随后通过独立探针实际播放，使用产品播放器和控制器，未再次调用模型。播放计时从本地音轨已就绪开始，排除文件下载和先前合成；“起播”是播放器状态事件，不是扬声器声学首音测量。各轨均到达准确末位置并清空字幕/口型，无播放错误。

| 样例 | WAV 字节数 | WAV 时长 | 起播事件 | 完成事件 | 字幕段数 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 短回答 | 76,844 | 1,600ms | 485ms | 2,511ms | 1 |
| 中等回答 | 299,564 | 6,240ms | 333ms | 6,540ms | 3 |
| 多句回答 | 576,044 | 12,000ms | 355ms | 12,342ms | 6 |

明细为 `player-mimo-short.json`、`player-mimo-medium.json`、`player-mimo-multi.json`，汇总为 `playback-summary.json`。六句音轨在播放器位置 0/1962/3712/5482/7861/9941ms 依次更新字幕。短轨首次解码与启动成本较高，数据不足以承诺固定延迟指标。

重复播放六句样例时，画布诊断公开的 Chromium JS 堆采样由 186,924,126 字节变为 164,969,104 字节，见 `player-heap.json`。这只反映两次 JS 堆采样，受垃圾回收及同页渲染影响；不涵盖音频/GPU/进程总内存，不能证明最大长度播放或无内存泄漏。当前 64 句/16 MiB/60 秒限制属于实现与受控边界测试，真实样例没有压满上限。

### 证据索引与当前状态

- 自动化：后端 `tests/test_speech_render.py`、`test_demo.py`、`test_realtime.py`；客户端 `test/v1_controller_test.dart`、原控制器/生命周期/取消测试、`demo_layout_test.dart`、`companion_preferences_test.dart`。
- 真实服务：`mimo-chat.json`、`mimo-short-recheck.json`、`mimo-speech.json`、`mimo-realtime.json` 及对应 WAV。
- 真实浏览器播放：`auto-speech.json`、`real-read-stop.json`、`player-complete.json`、`player-stop.json`、`player-mimo-*.json`、`playback-summary.json`、`player-heap.json`。
- 页面和布局：`final-desktop.jpg`、`desktop-stage.json`、`credits.jpg`、`viewport-*.jpg`、`settings-*.jpg`、`preferences-after-reload.jpg`、`preferences-new-tab.jpg`。
- 严格校验：`openspec validate upgrade-v1-core-interaction --strict` 通过，`git diff --check` 无空白错误。OpenSpec 实施进度为 **27/31**；代码与可自动执行的集成检查已完成，剩余四项包含用户选择稍后进行的实体语音、音质及最终总体验收。变更未归档。
- 本机预览为 `http://127.0.0.1:3000/`，API 监听 `127.0.0.1:8000`。验收用 3001 探针服务已关闭，正常预览仍保留。

### 待补证据与人工验收

- 实际录音的语音默认回答、真实中文声音观察，以及实体环境下 TTS 失败后的独立朗读重试仍待人工；受控故障、默认播报和重试不调用 LLM 均已自动化覆盖。
- 实体麦克风一次开启连续三轮、十轮语音/文字混合交流、播报中插话门控、权限拒绝、后台/断线返回及声音清晰自然：按用户选择待后续人工验收；自动化与固定 WAV 结果仅作辅助。
- 因上述缺口，实施任务 6.4、6.5、6.7、6.8 不能据本记录标为完成；整体 V1 前四部分尚未宣称完全验收通过。

## 主视图布局反馈修复（2026-11-20）

- 根据用户截图，取消短回答和单行输入的固定大块预留高度，按实际换行测量并保留限高滚动。主视图阅读区与输入区使用一致的限宽。
- 主视图展示最近一轮提问和回答，等待回复时立即显示问题，不把上一轮回答配到新问题下面；全文仍在聊天视图中保留。
- 11 项布局测试通过，包含新增问答配对/间距检查及原有窄屏、安全区、侧栏同尺寸回归；Flutter analyze 和 Web 构建通过。

- 问答卡片支持完全收起：隐藏整张卡片且不预留卡片高度，底部工具栏提供“显示最近对话”入口。播放字幕独立保留，消息不删除，本次页面内收到新消息不会自动展开。布局回归覆盖卡片移除、320px 窄屏恢复入口可点击、恢复问答和字幕保留。

## 2026-11-21 实体语音验收准备

用户将 6.5 的混合交流门槛由十轮调整为三轮；tasks、design 与 conversation-loop spec 已同步。旧记录中的十轮是当时计划，不代表已执行。连续三轮语音及取消、权限、后台/断线等独立检查仍待实际结果。本次仅准备，不预先勾选通过。

版本边界：本地 codex/work-20261120，基线提交 3146430，另有会话管理/资料库等未提交改动；现有 Web 构建时间为 2026-11-20 21:51:10，本次测试使用该构建及当前后端。

- 用户确认本次执行：一次开启连续 3 轮语音，再补 1 轮文字，共 4 轮。尚未收到实体测试结果，6.4/6.5/6.7/6.8 继续保持未完成。

### 首次连接失败与环境修正

- 用户首次尝试时出现 `WebSocketChannelException: WebSocketException: Failed to connect WebSocket`。检查发现旧网页构建指向 `127.0.0.1:8001`，而本次启动的后端监听 `127.0.0.1:8000`；后端未收到该次 WebSocket 请求。
- 已使用 `--dart-define=API_URL=http://127.0.0.1:8000` 重新构建当前工作区网页，构建通过，并确认产物中的本地地址为 8000。本次后续测试改用此构建（main.dart.js SHA256：`89a0e9218f699e611b04ca30c39f8c7d4599e6623d63d7da0aa6627126175a1e`）。
- 后端健康检查及网页访问通过；分别使用 localhost:3000、127.0.0.1:3000 来源完成 WebSocket 握手、`session.init` 与 `voice.start`，收到 `session.ready` 和 `capture.resume`。证据：`.cache/v1-core-interaction/ws-readiness-20261121.json`。这仅证明协议就绪，未发送麦克风音频，不能替代实体语音验收。
- 待用户刷新页面后重试连续 3 轮语音与 1 轮文字，相关验收任务仍未勾选。

## 2026-11-23 真实语音补验

用户确认一次开启连续三轮语音正常，自动继续并记住姓名与 Excel 学习内容，随后切换文字追问正常。用户另确认播报期间插话未触发新提问；主动朗读中途停止后声音停止、人物闭嘴且文字保留。安静约 10 秒未提交空问题；切换浏览器标签返回后麦克风已停止且未自动开启。阻止麦克风权限后有提示、文字问答正常，验收后已恢复允许。关闭文字自动播报时没有声音，重新开启后正常播报。用户亦确认一次语音回答可听懂，扬声器、字幕与人物口型正常。以上为用户亲自操作和听看的反馈，详见 [E 批补验记录](guided-learning.md)。

取消生成或合成、断线返回、实体环境 TTS 失败后的重试，以及短、中、多句的完整分阶段时延、音频大小和听感记录仍需单独核验。上述观察不代表 6.4、6.5、6.7、6.8 已整体完成。
