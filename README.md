# 小七 · 数字人学习伴侣

小七陪你把手上的讲义、培训手册或操作规程学完。你可以打字或开口，请她解释一个概念、带你继续学习、按资料整理一份清单，或打开后台任务的确认入口。选定资料后，小七会给出摘要和学习计划，逐题评阅你的作答，并让你从引用回到对应原文。

项目面向个人本机使用。学习端由 Flutter Web 和 Live2D 构成，桌面浏览器支持连续语音，窄屏可用文字学习。同一站点下的 React-admin 管理后台提供资料、学习、人格、任务及运行状态的管理入口。

[当前能力](#当前能力) · [跟小七学一份资料](#跟小七学一份资料) · [在本机运行](#在本机运行) · [Agent 流程与系统架构](#agent-流程与系统架构) · [开发与文档](#开发与文档)

## 界面一览

<table>
  <tr>
    <td width="50%" align="center">
      <a href="docs/screenshots/intent-routing.webp"><img src="docs/screenshots/intent-routing.webp" alt="演播台在回答指定资料的问题前展示待确认的资料候选" width="100%"></a><br>
      <strong>演播台与意图识别</strong>
    </td>
    <td width="50%" align="center">
      <a href="docs/screenshots/library.webp"><img src="docs/screenshots/library.webp" alt="知识库显示已经创建索引的演示资料及操作入口" width="100%"></a><br>
      <strong>资料库</strong>
    </td>
  </tr>
  <tr>
    <td width="50%" align="center">
      <a href="docs/screenshots/admin-overview.webp"><img src="docs/screenshots/admin-overview.webp" alt="管理后台仪表盘汇总任务、资料及运行指标" width="100%"></a><br>
      <strong>本机管理后台</strong>
    </td>
    <td width="50%" align="center">
      <a href="docs/screenshots/personality.webp"><img src="docs/screenshots/personality.webp" alt="人格设定页显示可独立编辑和启停的人格条目" width="100%"></a><br>
      <strong>人格设定</strong>
    </td>
  </tr>
</table>

*本机实际界面截图，使用演示资料和记录。点击图片可看大图。* [产品展示页（下载后可在浏览器打开）](docs/showcase/小七学习伴侣产品宣传页.html)

## 当前能力

| 场景 | 可以做什么 |
| --- | --- |
| **意图识别** | 文字与桌面语音共用 `chat`、`teach`、`task` 三类路由，覆盖 17 个动作。普通问答和提纲、表格等交付物留在对话里，开始或继续学习会打开相应学习入口，重建索引等后台任务会先给出预览 |
| **人格与记忆** | 在「人格设定」编辑或启停身份、说话方式、禁说边界和学习交互等条目。当轮心情可调整表达语气，已提交的心情也会影响 Live2D 待机表情。完成整份学习后，后台可提炼与你后续学习有关的自述和偏好，供新单元开场按需回忆。记忆可在后台查看或重置 |
| **资料问答与整份学习** | 导入带可读文本的 PDF、DOCX、Markdown、HTML，按单份、多份、课程或章节圈定资料范围。引用可回看原文。整份学习保留摘要、计划、题组和评阅反馈，暂停后可以续学 |
| **本机资料与任务管理** | 仪表盘查看运行状态，知识库管理资料、整理建议及原文。后台可回看同一浏览器的会话和学习记录，检查人格、记忆、心情和审计，按任务号跟踪导入、索引重建和整体评测 |

### 用一句话试试

| 你可以说 | 小七会做什么 |
| --- | --- |
| 「按《excel-conditional-sum.md》解释为什么要固定筛选条件，并给出处」 | 没有适用范围时先给资料候选，等你确认再检索和回答 |
| 「带我学《excel-conditional-sum.md》」 | 提供可选的学习对象，确认后进入整份学习 |
| 「把这个流程整理成清单」 | 在对话中交付清单。要求基于资料时使用已确认的资料范围 |
| 「重建这份资料的索引」 | 给出任务预览，进入相应的后台表单提交后才创建任务 |

意图识别优先使用规则和当前会话状态，模型辅助默认关闭。正式考核里的口述会先转成草稿，点击题卡提交后才评阅。 [意图路由规格](openspec/specs/conversation-intent-routing/spec.md)

## 跟小七学一份资料

仓库附有一份短小的 [Excel 分类求和练习](scripts/fixtures/agent-harness-v3-1/excel-conditional-sum.md)。运行项目后，可以用它走完第一轮学习。

1. **导入资料。** 在「知识库」点「导入资料」，选择 `excel-conditional-sum.md`。等文件状态变成「可使用」，正文和检索索引就都准备好了。
2. **听摘要，看计划。** 回到演播台，点「开始学习」，也可以说「带我学《excel-conditional-sum.md》」。选中资料后，小七先概括它讲什么，再给出可以逐项完成的学习任务。学习直接从文件开始，无需预先登记主题。
3. **带着具体问题自学。** 试着问「把公式向下复制时，为什么要将条件写成 `$D$2`？」你可以听小七讲解。回答带有出处时，还能点开引用，回到「复制公式时固定筛选条件」核对原句。舞台下方一直保留语音和文字入口，右侧对话记录可随时收起。
4. **选择题型，逐题作答。** 点「学完了，开始考核」。每轮固定五题，按资料内容从概念、业务运用、取舍权衡、成本风险中选用一种或多种题型。你从本轮有题的类型中选择，每次只出现一道题。口述答案会先转为文字，确认后再提交。
5. **看反馈，留下进度。** 小七会说明判定理由，给出参考答案和本题的复习建议。五题评完后，你可以把资料标记为「已掌握」「部分掌握」或「未掌握」。途中退出会回到普通对话，之后可主动续学。新会话选回同一份资料的同一解析版本，会读回原有计划、题组和反馈。

如果只是想查一句话，可以直接进入**资料问答**，选择一份或多份资料，也可以缩小到某一章。小七在选定范围内检索，能核对的结论附出处，材料只支持部分答案时会说明缺少哪些依据。

在「知识库」打开资料详情，点击 **查看完整原文**，可以从首页翻到末页、输入页码跳转或缩放阅读。PDF 使用原文件页面；DOCX、Markdown 和 HTML 保留标题、段落、缩进、列表及文字表格，按阅读版面分页。DOCX 使用首节的纸张尺寸和页边距，浏览器字体及自动分页可能与 Word 不同；本轮不扩展图片处理。原来的「已解析正文」分段查看和检索入口继续保留，原文阅读无需等待索引完成。

## 在本机运行

以下是仓库提供的 **Windows x64 + PowerShell 7** 本机开发路径。首次克隆需要准备依赖和人物素材。已经准备好环境的工作区可以直接跳到[启动服务](#启动服务)。

### 首次准备

| 需要准备 | 用途 |
| --- | --- |
| Git、Python 3.12、PowerShell 7 | 获取代码，建立与 Windows 依赖锁匹配的后端环境 |
| Flutter 3.50.0（含 Dart 3.14.0）、Bun、Node.js、pnpm | 编译 Flutter Web、Live2D 插件和 React-admin。脚本从项目内的 `.tools/flutter/` 调用 Flutter。管理后台使用 `package.json` 指定的 pnpm 版本 |
| Conda（Windows x64） | 按仓库锁定版本为本项目安装 PostgreSQL 和 pgvector，供知识库和教学进度使用 |
| 支持 WebGL2 的桌面浏览器、原作者授权的角色素材 | 呈现小七。使用语音输入还需要麦克风权限 |

**1. 获取代码，安装后端。** 从 PowerShell 执行。示例用 Windows Python Launcher 的 `py -3.12` 选定解释器。如果你的安装只提供 `python`，确认 `python --version` 为 3.12 后，可将创建虚拟环境那一行改为 `python -m venv .venv`。代码块执行完毕后会回到仓库根目录。

```powershell
git clone https://github.com/lcggg376/digital-person-V1.git
Set-Location digital-person-V1
. .\scripts\dev-env.ps1

Push-Location digital-backend
py -3.12 -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements.lock
.\.venv\Scripts\python.exe -m pip install --no-deps -e .
Pop-Location
```

**2. 配置模型。** 在根目录运行下面的脚本。首次运行会从模板创建 `digital-backend/.env`，已存在的配置会保留。打开这个文件，把自己的密钥填在对应变量的等号右边。修改后重启 API 和使用模型的 Worker。[配置模板](digital-backend/.env.example)

```powershell
.\scripts\prepare-demo.ps1
```

| 变量 | 何时需要 |
| --- | --- |
| `DIGITAL_DEEPSEEK_API_KEY` | 文字对话、资料问答、摘要、规划、出题、评分和知识整理。仓库默认模型为 `deepseek-flash` |
| `DIGITAL_MIMO_API_KEY` | 语音转写和朗读。默认使用 `mimo-v2.5-asr`、`mimo-v2.5-tts` 和「冰糖」音色 |

只用文字学习时，配置 DeepSeek 即可。密钥由服务端读取，真实 `.env` 已加入 Git 忽略规则。

**3. 准备人物和 Web 客户端。** 将 Flutter SDK 解压到仓库内，使 `.tools/flutter/bin/flutter.bat` 存在。按原作者渠道取得 DeepSeek-chan（大肥鱼）模型包，保留使用须知，解压后核对下列入口。角色原包及运行副本均需在本地准备。[Flutter 下载与校验说明](digital-client/README.md#依赖准备)

```text
DeepSeek免费公皮/DeepSeek免费公皮/DeepSeek/大肥鱼.model3.json
```

```powershell
.\scripts\prepare-client.ps1
```

脚本会生成运行所需的角色副本，准备 Silero 语音判停模型、构建仓库适配过的 Live2D 插件，并获取 Flutter 依赖。首次准备需要联网。Web 人物加载还需要访问 Live2D 官方 Cubism Core。

**4. 准备本地资料库。** 在可以找到 `conda.exe` 的 PowerShell 中，从项目根目录运行。若 Conda 未加入 PATH，把 `-CondaExecutable` 后面的参数换成本机 `conda.exe` 的完整路径。

```powershell
.\scripts\prepare-knowledge.ps1 -CondaExecutable (Get-Command conda.exe).Source
```

该脚本准备 PostgreSQL 16.15、pgvector 0.8.6 和中文 BGE 向量模型，并核对下载文件的校验值。数据库首次启动时才创建数据目录和本地连接凭据。

### 启动服务

同站点发布版可以同时使用学习端和管理后台。下列命令从**仓库根目录**运行。若开发 Web 服务正在使用 3000 端口，先在该终端按 `Ctrl+C`。

| 顺序 | 在 PowerShell 中执行 | 正常结果 |
| --- | --- | --- |
| 1 | `.\scripts\knowledge-db.ps1 -Action start` | 本地数据库在 `127.0.0.1:55432` 就绪，命令返回 |
| 2 | `.\scripts\build-admin-release.ps1` | 构建学习端、管理后台和本地会话只读桥接 |
| 3 | `.\scripts\start-knowledge-worker.ps1` | 终端 A 保持运行，Worker 接取入库、知识整理、记忆提炼和后台任务 |
| 4 | `.\scripts\start-admin-release.ps1` | 终端 B 保持运行，FastAPI 在 `127.0.0.1:3000` 托管两个界面 |

首次运行先打开学习端创建浏览器会话库，再进入后台。已有会话的用户继续使用原浏览器和原访问地址。原地址是 `http://localhost:3000` 时，以 `-OriginHost localhost` 启动。 [学习端](http://127.0.0.1:3000/) · [管理后台](http://127.0.0.1:3000/admin/)

导入 Excel 样例前，可先检查模型配置和资料服务状态。开发模式的 API 地址为 `http://127.0.0.1:8000`，可用同样的路径检查。

```powershell
Invoke-RestMethod http://127.0.0.1:3000/health
Invoke-RestMethod http://127.0.0.1:3000/api/v1/health
(Invoke-RestMethod http://127.0.0.1:3000/api/v1/knowledge/capabilities).status
```

第一条应返回 `status = ok`。第二条的 `deepseek_configured`、`mimo_configured` 表示服务端是否读到了密钥，可通过文字或语音功能进一步验证真实调用。第三条的 `database`、`worker` 在完整学习环境就绪后均应为 `True`。 [本机 API 文档](http://127.0.0.1:3000/docs)

结束使用时，分别在常驻进程的终端按 `Ctrl+C`，再运行 `.\scripts\knowledge-db.ps1 -Action stop`。

<details>
<summary>分开启动学习端和 API（开发模式）</summary>

保持数据库与 Worker 运行，在两个终端分别执行 `.\scripts\start-api.ps1` 和 `.\scripts\start-web.ps1`。开发 API 默认监听 `8000`，Flutter Web 监听 `3000`。新增浏览器开发来源时，在 `DIGITAL_CORS_ORIGINS` 填写完整地址。需要使用 `/admin/` 时可切换到同站点发布版。

</details>

### 使用本机管理后台

从仪表盘进入待处理任务、近期失败或运行体检。资料页可检查原文、维护元数据和审核整理建议。入库、重建和整体评测由 Worker 执行，页面关闭后可用原任务号继续查看。受控评测使用固定样例和替身，真实评测将对应固定样例发给所选模块使用的已配置模型服务。 [管理后台设计与验收](docs/design/小七管理后台设计_V1.md#7-验收)

发布版验证本机 `Host` 和浏览器写请求的同源 `Origin`，已有本机命令行入口按显式业务路径放行。后台在同一浏览器配置内只读打开会话库。若提示需要建库或升级，先打开学习端，再回后台重试。 [本机管理规格](openspec/specs/local-admin-workspace/spec.md)

<details>
<summary>版本回退与发布验收</summary>

回退时停止发布 BFF 和 Worker，再启动上一版本的 API、Web 与 Worker，继续使用原浏览器站点、数据库和评测目录。验收需要旧学习端的离线 Web 构建及管理后台上线前的 Git 提交。保留旧版 `digital-client/build/web/` 到 `.cache/admin-legacy-web/`，或通过 `--legacy-build` 指向已有构建。探针使用隔离的本机测试 schema。

```powershell
. .\scripts\dev-env.ps1
node scripts/probe-admin-console.cjs --legacy-build .cache/admin-legacy-web
.\digital-backend\.venv\Scripts\python.exe scripts/probe-admin-rollback.py --baseline ecfd31c
```

</details>

## Agent 流程与系统架构

### Agent 对话流程

[![小七 Agent 流程。文字或语音转写经意图规则分流到对话、正式学习和任务，并在相应的确认及证据校验后交付结果。](docs/design/agent-flow.png)](docs/design/agent-flow.png)

当用户点名其他资料，界面先显示候选。确认后，小七按新范围处理原请求。组合请求先交付对话内容，再根据当前范围解析后续任务。 [Agent 流程图源](docs/design/agent-flow.html) · [意图路由设计](docs/design/小七意图路由方案_V1.md)

### 系统架构

[![小七系统架构。浏览器中的 Flutter 学习端和 React-admin 经本机 FastAPI 同源接入，业务服务和 Worker 读取本机存储，按功能调用 DeepSeek 与 MiMo。](docs/design/system-architecture.png)](docs/design/system-architecture.png)

同一个 FastAPI 服务提供 HTTP 与教学端的实时语音 WebSocket。DeepSeek 负责文字问答、证据检索决策和教学，MiMo 负责语音转写与合成。Worker 处理原文入库和长任务，本机 Silero 负责连续语音判停。 [系统架构矢量图](docs/design/system-architecture.svg) · [系统架构图源](docs/design/system-architecture.html) · [Excel 示例原文](scripts/fixtures/agent-harness-v3-1/excel-conditional-sum.md#复制公式时固定筛选条件)

| 环节 | 实际处理方式 |
| --- | --- |
| 资料入库 | 接收可读文本的 PDF、DOCX、Markdown、HTML。Worker 提取正文和位置，切分并在本机生成向量，发布索引后资料才可用于问答。经知识库或后台上传时单文件上限为 5 MiB，PDF 最多 200 页 |
| 资料问答 | DeepSeek Agent 可用 `search_material` 在所选资料内检索片段，按需用 `read_source` 补读上下文。后端核对原文位置，DeepSeek 判断引文是否支持结论，用户可从回答回看出处 |
| 整份学习 | 教学工具读取当前版本的资料。DeepSeek 概括、规划、组卷及评阅。正文超过单次读取范围时，小七选取有代表性的内容概括主线。考题允许围绕材料知识点推导，适合逐字引用时附原文，必要时以知识点说明交代依据 |
| 知识整理 | 用户主动选定整份资料或章节，小七生成概要、知识点和关系等建议。用户逐条接受、修改或拒绝，可把自己的想法标为「个人补充」 |
| 语音与人物 | 本机 Silero 检测说话结束，MiMo 转写，DeepSeek 生成答复，MiMo 合成语音。连续语音按“听完一轮、播完再听”工作，客户端驱动 Live2D 口型。打字可与语音交替使用 |

### 数据保存在哪里

- **浏览器站点存储**保存本浏览器的会话历史，使用 Drift / SQLite WASM。浏览器配置、协议、主机、端口都会影响能看到哪一份历史。请固定用同一个访问地址。
- **本机文件和数据库**保存资料原件、正文、索引、学习记录、已审核的知识、心情和记忆。人格条目保存在服务端本机 SQLite，评测报告保存在 `.data/admin-evaluation/`。删除原资料后，保留的已确认整理会标记为「来源已失效」。
- **备份**可用 `.\scripts\knowledge-backup.ps1 -Action backup` 将资料库及原件保存到 `.data/backups/`。浏览器会话、人格数据库和评测目录分别保存在各自位置，备份范围可在后台维护页核对。
- **模型服务**会接收完成当前请求所需的内容。DeepSeek 可能收到当前问题和必要上下文。资料问答提供已确认范围内所需的片段，整份学习可能提供整份可读材料以及作答。使用语音时，MiMo 接收判停后的语音或待朗读文本。配置和密钥保存在本机。

## 常见问题

| 现象 | 检查方法 |
| --- | --- |
| 页面可以打开，但文字提问或出题失败 | 在 `/api/v1/health` 核对 `deepseek_configured`。若已为真，检查 DeepSeek 账户、模型名称和网络。修改配置后重启相关服务，可在学习界面重试当前环节 |
| 刚上传的资料一直待处理 | 查 `/api/v1/knowledge/capabilities` 的 `status`。数据库未就绪时启动 PostgreSQL，Worker 未就绪时启动独立 Worker。资料已显示失败时，先查看失败原因，再按提示重试 |
| 打开 `/admin/` 看不到后台 | 先运行 `build-admin-release.ps1`，再在 3000 端口启动 `start-admin-release.ps1`。若运行着开发 Web 服务，先停止该进程以释放端口 |
| 扫描 PDF 提取不到正文 | 当前解析器提取可读文字。扫描图片先做 OCR，再导入带文本层的文件。遇到复杂公式或图表，建议同时提供文字说明 |
| 人物加载失败或只有舞台背景 | 核对原模型的目录层级和 `prepare-client.ps1` 的运行结果，再检查浏览器 WebGL2 与官方 Cubism Core 是否可用 |
| 可以打字，无法听写或朗读 | 检查 `mimo_configured`、浏览器麦克风权限和音频输出。正式考核中，口述转写后还需要本人提交 |
| 换浏览器或换网址后看不到旧对话 | 回到原浏览器配置和原地址。即使都在本机，`localhost:3000` 和 `127.0.0.1:3000` 也会使用独立的站点存储 |

默认脚本仅监听本机回环地址，手机上的 `127.0.0.1` 指向手机自身。当前移动界面为响应式 Web。跨设备访问需要可达的服务地址，麦克风还受浏览器安全上下文要求约束。 [客户端运行说明](digital-client/README.md)

## 开发与文档

| 位置 | 内容 |
| --- | --- |
| [digital-client/](digital-client/) | Flutter 工作区、人物舞台、浏览器会话、资料库及学习界面 |
| [digital-admin/](digital-admin/) | React-admin 的本地仪表盘、知识库、任务中心、人格与审计页面 |
| [digital-backend/](digital-backend/) | FastAPI、共享意图路由、语音会话、学习接口、Agent 工具和后台 Worker |
| [scripts/](scripts/) | 环境准备、启动、备份与验证脚本。[自编示例资料](scripts/fixtures/) |
| [docs/design/](docs/design/) | [学习与教学](docs/design/小七学习与教学方案_V2.8.md)、[人格设定](docs/design/小七人格设定集设计_V1.md)、[用户长期记忆](docs/design/小七用户长期记忆设计_V1.md)和 [Agent 工具](docs/design/小七Agent%20Harness完整方案_V3.1.md) |
| [docs/poc/](docs/poc/) | 各阶段的验证记录，含所用模型、样例和测试范围 |
| [openspec/specs/](openspec/specs/) | [意图路由](openspec/specs/conversation-intent-routing/spec.md)、[资料问答](openspec/specs/document-question-answering/spec.md)、[人格](openspec/specs/companion-personality/spec.md)、[管理后台](openspec/specs/local-admin-workspace/spec.md)及[任务](openspec/specs/admin-background-jobs/spec.md) |
| [GLOSSARY.md](GLOSSARY.md) · [docs/adr/](docs/adr/) | 产品术语与架构决策，包括知识整理成果和审核记录的保留规则 |

在准备好环境后，可从仓库根目录运行以下检查。全量后端测试还会用到运行中的本机 PostgreSQL、本地 BGE 和 Silero 模型，以及用于语音测试的 WAV 样例。`prepare-probe-audio.ps1` 使用 Windows 的 Microsoft Huihui 中文语音生成该样例。

```powershell
. .\scripts\dev-env.ps1
.\scripts\prepare-probe-audio.ps1
.\digital-backend\.venv\Scripts\python.exe -m pytest digital-backend/tests -q
.\digital-backend\.venv\Scripts\python.exe -m ruff check digital-backend

Push-Location digital-client
..\scripts\flutter.ps1 analyze
..\scripts\flutter.ps1 test
Pop-Location

Push-Location digital-admin
pnpm run test
Pop-Location

openspec validate --specs
```

**人物署名。** 小七使用神宫凉子配布的 DeepSeek-chan（大肥鱼）角色。原画及拆分由神宫凉子完成，Live2D 建模由霓虹猫_NeonNeko 完成。角色使用与再分发请遵循原作者随包提供的使用须知，Cubism SDK 的使用遵循其许可。
