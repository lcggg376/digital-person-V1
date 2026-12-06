# 小七 · 数字人学习伴侣

小七陪你把自己手上的讲义、培训手册或操作规程学完。选一份资料，她先用几句话讲清主要内容，再根据原文安排学习计划。你可以按自己的节奏阅读，随时打字或开口追问。学完后，小七逐题考你：每答一题就给出评阅、参考答案和复习建议，最后由你标记这份资料掌握到了什么程度。

初版面向个人本机使用，主要入口是桌面浏览器，也提供响应式移动 Web 界面。项目包含 Flutter 客户端、FastAPI 后端和本地资料库。DeepSeek 负责理解材料与教学，MiMo 负责听和说，Live2D 呈现人物和口型。

<table>
  <tr>
    <td width="50%" align="center">
      <a href="docs/screenshots/conversation.webp"><img src="docs/screenshots/conversation.webp" alt="小七和用户聊怎样记读书笔记，右侧展开两轮对话记录" width="100%"></a><br>
      <strong>日常对话</strong>
    </td>
    <td width="50%" align="center">
      <a href="docs/screenshots/study.webp"><img src="docs/screenshots/study.webp" alt="左侧列出三项学习任务，小七在舞台下方讲解当前任务" width="100%"></a><br>
      <strong>日常学习</strong>
    </td>
  </tr>
  <tr>
    <td width="50%" align="center">
      <a href="docs/screenshots/library.webp"><img src="docs/screenshots/library.webp" alt="知识库列出四份资料，右侧的 Excel 检索结果可以回看原文" width="100%"></a><br>
      <strong>知识库</strong>
    </td>
    <td width="50%" align="center">
      <a href="docs/screenshots/diagnostics.webp"><img src="docs/screenshots/diagnostics.webp" alt="运行体检中的回合统计和明细" width="100%"></a><br>
      <strong>运行体检</strong>
    </td>
  </tr>
</table>

*桌面端界面截图，资料、对话和运行记录均为演示样例。*

[跟小七学一份资料](#跟小七学一份资料) · [在本机运行](#在本机运行) · [系统如何工作](#系统如何工作) · [常见问题](#常见问题) · [开发与文档](#开发与文档)

## 跟小七学一份资料

仓库附有一份短小的 [Excel 分类求和练习](scripts/fixtures/agent-harness-v3-1/excel-conditional-sum.md)。运行项目后，可以用它走完第一轮学习。

1. **导入资料。** 在「知识库」点「导入资料」，选择 `excel-conditional-sum.md`。等文件状态变成「可使用」，正文和检索索引就都准备好了。
2. **听摘要，看计划。** 回到人物舞台，点「开始学习」并选中这份资料。小七先概括它讲什么，再给出可以逐项完成的学习任务。学习直接从文件开始，无需预先登记主题。
3. **带着具体问题自学。** 试着问「把公式向下复制时，为什么要将条件写成 `$D$2`？」你可以听小七讲解。回答带有出处时，还能点开引用，回到「复制公式时固定筛选条件」核对原句。舞台下方一直保留语音和文字入口，右侧对话记录可随时收起。
4. **选择题型，逐题作答。** 点「学完了，开始考核」。每轮固定五题，按资料内容从概念、业务运用、取舍权衡、成本风险中选用一种或多种题型。你从本轮有题的类型中选择，每次只出现一道题。口述答案会先转为文字，确认后再提交。
5. **看反馈，留下进度。** 小七会说明判定理由，给出参考答案和本题的复习建议。五题评完后，你可以把资料标记为「已掌握」「部分掌握」或「未掌握」。途中退出会回到普通对话，之后可主动续学。新会话选回同一份资料的同一解析版本，会读回原有计划、题组和反馈。

如果只是想查一句话，可以直接进入**资料问答**，选择一份或多份资料，也可以缩小到某一章。小七在选定范围内检索，能核对的结论附出处，材料只支持部分答案时会说明缺少哪些依据。

## 在本机运行

以下是仓库提供的 **Windows x64 + PowerShell 7** 本机开发路径。首次克隆需要准备依赖和人物素材。已经准备好环境的工作区可以直接跳到[启动服务](#启动服务)。

### 首次准备

| 需要准备 | 用途 |
| --- | --- |
| Git、Python 3.12、PowerShell 7 | 获取代码，建立与 Windows 依赖锁匹配的后端环境 |
| Flutter 3.50.0（含 Dart 3.14.0）、Bun、Node.js | 编译 Flutter Web 和 Live2D 插件。脚本从项目内的 `.tools/flutter/` 调用 Flutter，从 PATH 调用构建工具 |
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

下列命令都从**仓库根目录**运行。先启动数据库，再分别启动三个常驻进程。

| 顺序 | 在 PowerShell 中执行 | 正常结果 |
| --- | --- | --- |
| 1 | `.\scripts\knowledge-db.ps1 -Action start` | 本地数据库在 `127.0.0.1:55432` 就绪，命令返回 |
| 2 | `.\scripts\start-api.ps1` | 终端 A 保持运行，FastAPI 在 `127.0.0.1:8000` 监听 |
| 3 | `.\scripts\start-knowledge-worker.ps1` | 终端 B 保持运行，Worker 接取资料入库和知识整理任务 |
| 4 | `.\scripts\start-web.ps1` | 终端 C 保持运行，Flutter Web 在 `127.0.0.1:3000` 提供界面 |

打开 [小七工作区](http://127.0.0.1:3000)。首次启动可以先检查后端，再导入上面的 Excel 示例。

```powershell
Invoke-RestMethod http://127.0.0.1:8000/health
Invoke-RestMethod http://127.0.0.1:8000/api/v1/health
(Invoke-RestMethod http://127.0.0.1:8000/api/v1/knowledge/capabilities).status
```

第一条应返回 `status = ok`。第二条的 `deepseek_configured`、`mimo_configured` 表示服务端是否读到了密钥，真实调用成功与否需通过相应功能验证。第三条的 `database`、`worker` 在完整学习环境就绪后均应为 `True`。HTTP 接口可在本机 [Swagger 文档](http://127.0.0.1:8000/docs) 中查看。

使用结束后，在 Web、Worker 和 API 终端分别按 `Ctrl+C`，再运行 `.\scripts\knowledge-db.ps1 -Action stop`。下次从启动服务这一步继续。

### 使用本机管理后台

准备项目依赖后，从仓库根目录构建联合发布版。先停止占用原学习端地址的开发 Web 服务，保留已启动的本机数据库，并启动当前版本的资料 Worker。

```powershell
.\scripts\build-admin-release.ps1
.\scripts\start-admin-release.ps1
```

打开 [管理后台](http://127.0.0.1:3000/admin/) 或 [原学习工作区](http://127.0.0.1:3000/)。同一 FastAPI BFF 托管两端和现有 HTTP、WebSocket。若原先使用 `http://localhost:3000`，使用 `-OriginHost localhost` 保留同一浏览器站点。会话正文仍保存在原浏览器配置，后台提示需要建库或升级时，先打开学习端，再回后台重试。

正式后台只接受配置的本机 Host 和同源浏览器写入。无 `Origin` 和浏览器 Fetch Metadata 的本机脚本只沿用已支持的既有业务路径，包括聊天、实时语音、人格、资料入库与整理、学习记录和主题。管理写接口需要同源 `Origin`。开发模式沿用 `start-api.ps1` 中的 `DIGITAL_CORS_ORIGINS`，管理端开发来源有变动时按完整地址添加。 [写入边界与既有脚本路径](digital-backend/app/admin/deployment.py)

资料重建和整体评测在 Worker 执行，关闭页面后可用原任务号继续查看。受控评测使用固定样例和替身。真实评测的固定样例会发到所选模块使用的已配置模型服务。新增审计、任务和报告由本机数据库及 `.data/admin-evaluation/` 保存。现有资料备份覆盖以后台的数据维护页面所列清单为准。

回退时停止本次发布的 BFF 和 Worker，再启动上一版本的 API、Web 与 Worker，并继续使用原浏览器站点和数据库。管理数据采用独立迁移版本。保留 `.data/admin-evaluation/`，后续重新启用管理后台时可检查原有任务和报告。现有资料备份命令覆盖资料数据库和原件，评测产物目录由本机单独保存。两套版本切换和四条长任务的预期结果见发布验收。 [管理后台设计与验收](docs/design/小七管理后台设计_V1.md#7-验收)

联合发布的自动化验收需要旧学习端的离线 Web 构建及管理后台上线前的 Git 提交。在构建新版之前，把旧版 `digital-client/build/web/` 保留到 `.cache/admin-legacy-web/`，或通过 `--legacy-build` 指向已有的旧版构建。两个探针都使用隔离的本机测试 schema。

```powershell
. .\scripts\dev-env.ps1
node scripts/probe-admin-console.cjs --legacy-build .cache/admin-legacy-web
.\digital-backend\.venv\Scripts\python.exe scripts/probe-admin-rollback.py --baseline ecfd31c
```

## 系统如何工作

[![小七系统架构。左侧展示浏览器、FastAPI、本机 Worker 和存储，右侧展示 MiMo 语音与 DeepSeek 语言模型。右下以 Excel 公式为例，展示 Agent 如何在所选资料内查找依据并返回带出处的回答。](docs/design/system-architecture.png)](docs/design/system-architecture.svg)

[放大架构图](docs/design/system-architecture.svg) · [查看图中 Excel 示例的原文依据](scripts/fixtures/agent-harness-v3-1/excel-conditional-sum.md#复制公式时固定筛选条件)

| 环节 | 实际处理方式 |
| --- | --- |
| 资料入库 | 接收可读文本的 PDF、DOCX、Markdown、HTML。Worker 提取正文和位置，切分并在本机生成向量，发布索引后资料才可用于问答。单文件上限 20 MiB，PDF 最多 200 页 |
| 资料问答 | DeepSeek Agent 可用 `search_material` 在所选资料内检索片段，按需用 `read_source` 补读上下文。后端核对原文位置，DeepSeek 判断引文是否支持结论，用户可从回答回看出处 |
| 整份学习 | 教学工具读取当前版本的资料。DeepSeek 概括、规划、组卷及评阅。正文超过单次读取范围时，小七选取有代表性的内容概括主线。考题允许围绕材料知识点推导，适合逐字引用时附原文，必要时以知识点说明交代依据 |
| 知识整理 | 用户主动选定整份资料或章节，小七生成概要、知识点和关系等建议。用户逐条接受、修改或拒绝，可把自己的想法标为「个人补充」 |
| 语音与人物 | 本机 Silero 检测说话结束，MiMo 转写，DeepSeek 生成答复，MiMo 合成语音。连续语音按“听完一轮、播完再听”工作，客户端驱动 Live2D 口型。打字可与语音交替使用 |

### 数据保存在哪里

- **浏览器站点存储**保存本浏览器的会话历史，使用 Drift / SQLite WASM。浏览器配置、协议、主机、端口都会影响能看到哪一份历史。请固定用同一个访问地址。
- **本机文件和数据库**保存资料原件、正文、索引、学习记录及已审核的知识。删除原资料后，保留的已确认整理会标记为「来源已失效」。资料库和原件可用 `.\scripts\knowledge-backup.ps1 -Action backup` 备份到 `.data/backups/`。浏览器会话由站点另行保存。
- **模型服务**会接收完成当前请求所需的内容。DeepSeek 可能接收问题、上下文、作答和资料正文，整份学习时可包含整份可读材料。使用语音时，MiMo 接收判停后的语音或待朗读文本。本地文件、数据库连接凭据和 API 密钥应保存在自己的工作区。

## 常见问题

| 现象 | 检查方法 |
| --- | --- |
| 页面可以打开，但文字提问或出题失败 | 在 `/api/v1/health` 核对 `deepseek_configured`。若已为真，检查 DeepSeek 账户、模型名称和网络。修改配置后重启相关服务，可在学习界面重试当前环节 |
| 刚上传的资料一直待处理 | 查 `/api/v1/knowledge/capabilities` 的 `status`。数据库未就绪时启动 PostgreSQL，Worker 未就绪时启动独立 Worker。资料已显示失败时，先查看失败原因，再按提示重试 |
| 扫描 PDF 提取不到正文 | 当前解析器提取可读文字。扫描图片先做 OCR，再导入带文本层的文件。遇到复杂公式或图表，建议同时提供文字说明 |
| 人物加载失败或只有舞台背景 | 核对原模型的目录层级和 `prepare-client.ps1` 的运行结果，再检查浏览器 WebGL2 与官方 Cubism Core 是否可用 |
| 可以打字，无法听写或朗读 | 检查 `mimo_configured`、浏览器麦克风权限和音频输出。正式考核中，口述转写后还需要本人提交 |
| 换浏览器或换网址后看不到旧对话 | 回到原浏览器配置和原地址。即使都在本机，`localhost:3000` 和 `127.0.0.1:3000` 也会使用独立的站点存储 |

默认脚本仅监听本机回环地址。手机上的 `127.0.0.1` 指向手机自身。移动端目前交付响应式 Web 界面，手机连接和麦克风访问还涉及可达的 API 地址与可信 HTTPS/WSS。仓库保留 Android 工程，初版的验收范围为 Web。[客户端运行说明](digital-client/README.md)

## 开发与文档

| 位置 | 内容 |
| --- | --- |
| [digital-client/](digital-client/) | Flutter 工作区、人物舞台、浏览器会话、资料库及学习界面 |
| [digital-backend/](digital-backend/) | FastAPI、语音会话、资料与学习接口、Agent 工具和后台 Worker |
| [scripts/](scripts/) | 环境准备、启动、备份与验证脚本。[自编示例资料](scripts/fixtures/) |
| [docs/design/](docs/design/) | 产品与技术方案，包括[学习与教学](docs/design/小七学习与教学方案_V2.8.md)、[入库与检索](docs/design/小七知识入库与检索管线优化方案_V2.md)、[Agent 工具调用](docs/design/小七Agent%20Harness完整方案_V3.1.md) |
| [docs/poc/](docs/poc/) | 各阶段的验证记录，含所用模型、样例和测试范围 |
| [openspec/](openspec/) | 功能规格与变更记录。[对话式学习规格](openspec/changes/unify-conversational-learning/specs/conversational-learning/spec.md) |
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
```

**人物署名。** 小七使用神宫凉子配布的 DeepSeek-chan（大肥鱼）角色。原画及拆分由神宫凉子完成，Live2D 建模由霓虹猫_NeonNeko 完成。角色使用与再分发请遵循原作者随包提供的使用须知，Cubism SDK 的使用遵循其许可。
