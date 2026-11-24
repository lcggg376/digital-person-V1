# A 会话管理与 B 资料管理实施记录

## 基线与范围

2026-11-20，分支 `codex/work-20261120`，起始提交 `3146430`。本次以 V1.2 五批次清单为范围，沿用设计说明书 V1.1 的 Flutter/Drift SQLite WASM、FastAPI、PostgreSQL/pgvector 和独立文档 Worker 技术栈。

起始实现：DemoController 管理 HTTP/WS 话轮、录放音及取消；DemoPage 保持人物舞台；偏好使用 localStorage，会话消息仅存内存。既有后端没有资料数据库或文档 Worker。现已完成下述 A 的代码和自动化验证，真实音频验收仍待执行，B 尚未进入实现。

前次 `upgrade-v1-core-interaction` 的 6.4、6.5、6.7、6.8 实测项仍未验收，不在本次自动补勾。用户既有功能清单修改保持不动。用户于 2026-11-20 明确安排真实麦克风测试统一后置，现在先推进 B；此安排仅调整开发顺序，不降低最终验收要求。

## 验收矩阵

“待验证”不等于通过。自动化、故障注入、真实桌面音频、移动模拟视口分别记录证据。

| 功能 | 本次验收内容 | 任务 | 状态/证据 |
| --- | --- | --- | --- |
| V0-33 | 新建独立普通会话，无草稿/语音继承 | 3.3 | 控制器/widget/真实浏览器通过 |
| V0-34 | 问答和真实终态保存，TTS 不撤销完成答案 | 1.2、2.3 | 模型/仓储/控制器测试通过；引用保存属于 C |
| V0-35 | 标题、时间、当前选择列表 | 3.3 | widget/真实浏览器通过 |
| V0-36 | 切换清理旧运行、隔离上下文与迟到事件 | 3.1、3.2 | 受控异步回归通过，真实音频切换待验；资料范围属于 C |
| V0-37 | 完整历史可查看，续聊只发送限额内完整问答 | 2.3、3.3 | 上下文边界/双会话浏览器流程通过；资料恢复属于 C |
| V0-38 | 确认删除、不复活、不影响资料 | 3.4 | SQLite/协调器及浏览器删除通过；资料无会话外键，B 联合验收待实现 |
| V0-39 | 同站点安静恢复、偏好迁移、遗留 pending 修复 | 2.1～2.5 | SQLite 故障测试、浏览器刷新/关闭重开通过 |
| V1-01 | PDF/DOCX/Markdown/HTML 导入、限额及验证 | 4.1、4.2、5.1、8.2 | 待验证 |
| V1-02 | 分页资料列表与真实状态 | 4.4、8.3 | 待验证 |
| V1-03 | 正文预览、改名分类、确认删除 | 4.4、8.3、8.4 | 待验证 |
| V1-04 | 人工学科/课程/主题及组合筛选 | 4.4、8.3 | 待验证；问答范围属于 C |
| V1-06 | 四格式有序正文、目录与真实 locator | 6.1～6.5 | 待验证 |
| V1-30 | 资料库入口及正文预览 | 8.4、8.5 | 待验证；答案来源 C、知识整理 D |
| V1-32 | 持久任务、处理状态、主动重试；聊天可用 | 5.2～5.5 | 待验证 |
| V1-33 | 可靠/部分/失败质量反馈；向量成功后就绪 | 4.5、6.5、7.1、7.2 | 待验证 |
| V1-34 | 立即排除、原件/向量清理、删除竞态不复活 | 7.2～7.4 | 待验证；聊天引用 C、知识来源 D |
| V1-35 | 本机资料/索引/任务持久化及恢复 | 4.3、5.5、9.4 | 待验证；知识点与审核 D |
| V0-40 | 麦克风拒绝/中断后关闭监听并可文字操作 | 3.1、3.6、9.1 | 受控回归通过；真实硬件待验 |
| V0-41 | 无有效转写不存消息，识别失败可恢复 | 2.3、3.6 | 控制器/WS 回归通过；真实识别待验 |
| V0-42 | 模型失败终态，TTS 失败保留答案可单独朗读 | 2.3、3.6 | 故障注入回归通过；真实播报待验 |
| V0-43 | 切换/取消/后台按钮及录放音字幕口型一致 | 3.1、3.2、8.5 | A 受控异步测试通过，真实音频与 B 导航待验 |
| V0-44 | 桌面十轮混合交流与移动文字可重复流程 | 3.6、9.2、9.3 | 待真实验收 |
| V0-45 | 同一 Web 人物、面板与输入集成 | 3.5、8.5、9.3 | A widget/浏览器通过；B 待实现 |
| V0-46 | 后台/刷新安全停止，返回不自动恢复活动 | 2.5、3.1、9.4 | 控制器回归及浏览器安静恢复通过；真实音频后台待验 |
| V0-47 | 桌面/移动同规则，窄屏及键盘入口可达 | 3.5、8.5、9.3 | A widget/模拟视口通过；B 待实现，不宣称手机录放音 |

## 测试边界

依照 tasks.md 约定，通过数据契约序列化、ConversationRepository 公共接口、DemoController/协调器、widget、知识库 HTTP API 和真实浏览器验证行为。数据仓储集成使用实际 SQLite/PostgreSQL；模型和音频替身只用于受控故障/迟到测试，不作为真实模型或音频验收。

## 实施与验证记录

### A 实现

- `digital-client/lib/conversations/`：稳定 ID/状态模型、Drift SQLite 仓储、串行存储与重试、会话协调器。数据库保存会话、结构化话轮、最后选择、偏好及版本，不保存录音、播放器、连接或临时草稿。
- 上下文只从当前会话完整问答对生成，限额保持 20 条消息/16000 字符；界面历史不按此限额删除。新建、自动标题、列表、确认删除、返回及草稿隔离共用同一套协调逻辑。
- 同会话使用数据库事务、owner/revision/父记录存在性校验；45 秒租约、10 秒心跳。刷新或关闭导致旧 owner 未释放时，可先查看历史，租约过期后主动重试接管。活跃 pending 不被旁观页面修改，已删除记录不允许 upsert 复活。
- 切换保留旧运行实例的取消身份，覆盖录音授权/启动、LLM、合成、播放器启动与尾音阶段；清理失败保留主动重试入口，未释放硬件前不允许新会话复用。存储重试只写数据，不重新请求模型。
- 原 localStorage 偏好在事务中一次迁入数据库，成功后数据库为准；失败保留旧值及当前设置，未知版本/坏记录不清空历史。没有安全并发存储时只读，没有持久存储时明确提示临时状态。
- Web 资源固定 Drift 2.35.4 / sqlite3 3.9.1；同源部署 `drift_worker.js` 和 `sqlite3.wasm`，来源、许可与 SHA256 见 `digital-client/web/database-resources.md`。SQLite WASM 使用 `application/wasm`，COOP `same-origin`、COEP `credentialless`；真实 Chrome 验证跨源隔离和既有人物均正常。
- `digital-backend/app/knowledge/contracts.py` 仅实现任务 1.2 的资料/版本/块/任务稳定契约；尚未安装或启动 B 的数据库、解析、Embedding 或 Worker，不存在“资料已可用”的实现声明。

### 自动化结果（2026-11-20）

| 检查 | 结果与边界 |
| --- | --- |
| 完整 `flutter test` | **97 通过**；含原有控制器/语音/UI 回归，新会话模型、真实 SQLite、存储故障、协调器及六种布局测试。日志 `.cache/conversations/flutter-final.log` |
| `flutter analyze` | 无问题 |
| `flutter build web --no-web-resources-cdn --dart-define=API_URL=http://127.0.0.1:8001` | 通过，生成 `digital-client/build/web` |
| 后端完整 `pytest` | **72 通过**，含既有取消/WS 回归及新增资料数据契约 |
| 后端 `ruff check` / `ruff format --check` | 通过；预览/故障服务脚本亦单独检查 |
| 实际 Chrome + SQLite OPFS | 两会话、自己的上下文、草稿往返、只读旁观页面、刷新无重复请求、删除/取消删除通过；HTTP 模型回复为受控替身 |
| 关闭/重开恢复 | 待租约失效后 pending 变 interrupted，主题/自动播报保留，模型请求总数 1、播报请求 0；未自动开麦 |
| 双页活跃话轮/删除竞态 | 旁观页面保留活跃 pending，删除后旧页面迟到回答不能复活记录，发送禁用；模型受控回复仅 1 次 |
| 缺失 API 故障注入 | 同时禁用 Web Locks/OPFS，实际共享 IndexedDB 保存并双页读取成功；再禁用 SharedWorker，已有历史可读、发送禁用且明确只读提示 |
| 桌面与移动布局 | widget 覆盖 1280×720、390×844、844×390、320×568、390×440、844×240；后两种为键盘占位模拟，真实浏览器亦保存五种小视口截图 |

浏览器证据均在项目忽略目录 `.cache/conversations/`，避免提交测试浏览器数据：

- `browser-flow.json`、`browser-persistence.json`：请求、自己的上下文、草稿、双页冲突、刷新结果；`two-conversations.png`、`two-tabs-read-only.png` 和 `sessions-*.png` 为对应截图。
- `browser-lifecycle.json`、`recovered-interrupted.png`：确认删除、偏好、关闭重开、失效 pending 和安静恢复。
- `browser-conflicts.json`、`deleted-old-page.png`：双页活跃 pending 与删除后迟到回复保护。
- `browser-storage-fallback.json`、`unsafe-storage-read-only.png`：缺失 Web Locks/OPFS/SharedWorker 的故障注入结果，不能当作所有浏览器兼容性声明。
- `wasm-headers.json`、`browser-inspection.json`：实际响应头及 OPFS/跨源隔离检查。

### 运行与复现

先在项目根目录执行 `. .\scripts\dev-env.ps1`。通常开发入口仍为 `scripts/start-api.ps1`（8000）和 `scripts/start-web.ps1`（3000）。这次单独预览使用 API 8001 / Web 3011，不修改原服务或 `.env`：

```powershell
# API 终端
.\scripts\start-api.ps1 -Port 8001 -WebPort 3011
# 构建终端（项目根目录）
Push-Location digital-client
..\scripts\flutter.ps1 build web --no-web-resources-cdn --dart-define=API_URL=http://127.0.0.1:8001
Pop-Location
python scripts/serve-web.py --port 3011
```

浏览器打开 `http://127.0.0.1:3011`。保持同一浏览器配置和站点地址：`localhost`、`127.0.0.1` 或不同端口各有自己的历史，不会自动相互迁移。测试 Chrome 使用 `.cache/conversations/browser-profile` 和本机 CDP 9310；自动化复用已安装的 Playwright，可用 `PLAYWRIGHT_MODULE` 指定其模块路径。

```powershell
node scripts/probe-conversations.cjs --open --flow
node scripts/probe-conversations.cjs --open --lifecycle
node scripts/probe-conversations.cjs --open --conflicts
# 仅用于故障测试，另开终端运行，不能代替正常站点
python scripts/probe-storage-server.py --port 3012
node scripts/probe-storage-fallback.cjs
```

### 数据、迁移与回滚边界

数据库逻辑名称为 `xiaoqi.conversations.v1`，schema 版本为 1，实际文件由浏览器站点存储（OPFS 或 IndexedDB）管理。项目测试浏览器的数据在上述专用 profile；普通用户浏览器的数据遵循该浏览器配置，不是后端项目目录里的 SQLite 文件。清除站点数据、切换浏览器配置或站点地址会使原历史不可见；当前 A 不含历史导出/云备份。

旧内存会话没有既存磁盘历史可迁移；当前页面的临时消息在存储恢复后按原 ID 保存，失败继续保留原内存内容。旧 localStorage 偏好成功迁移后不再覆盖数据库。未来迁移必须事务化，未知 schema 拒绝打开而不重建。回退代码前保留浏览器配置和站点数据；回退到本次之前的版本只能使用旧偏好/内存聊天，不会读取新数据库，也不应删除它。需要本机备份时先关闭该测试浏览器，再复制完整测试 profile 到项目内备份目录，不能在运行中只复制某个 OPFS 文件。

B 已建立项目专用 PostgreSQL/pgvector、原件存储、独立文档 Worker 和备份恢复；A 的浏览器会话历史与 B 的本机资料分别保存，删除会话不删除资料。

### 待人工完成的 A 验收（任务 3.6）

自动化使用音频替身和模型受控回复，不构成真实麦克风、扬声器、口型与十轮混合交流通过。请在桌面 Chrome 的正常预览地址执行下列十轮，并逐轮记录问题、实际回答、是否能听见、字幕/口型是否一致及异常：

| 轮次 | 实际操作与应观察结果 |
| --- | --- |
| 1 | 会话 A 文字提问，关闭自动播报，只有文字答案 |
| 2 | A 开启连续语音并口述问题，真实转写、回答、播报、字幕与口型正常 |
| 3 | A 文字追问，开启自动播报；能使用 A 上下文 |
| 4 | A 语音提问，在回答播放中切到新会话 B；A 立即停播/停口型，B 不自动开麦 |
| 5 | B 文字提问另一个主题，无 A 上下文 |
| 6 | B 语音提问，确认录音/播报正常；停止后仍保留完成答案 |
| 7 | 回到 A 文字续聊，历史恢复且只用 A 上下文 |
| 8 | A 语音提问，在等待生成时切 B；旧结果不操作 B，A 终态清楚 |
| 9 | B 文字提问后刷新，历史及设置保留，不自动问/播/开麦；若提示原页占有，等 45 秒后主动重试 |
| 10 | B 语音提问，完成后关闭/重开浏览器，安静恢复；删除 B 需确认且 A 仍在 |

补充手动检查：浏览器拒绝麦克风后仍可文字聊天；390×844、844×390、320×568 模拟视口完成新建/续聊/删除和返回；真实硬件上验证切后台停止。记录前次 1–4 的遗留实测项时单独标注，不能凭本轮自动化补勾。

按用户最新安排，A 人工音频验收不再作为 B 开发的前置阻塞。3.6 继续保持未完成；B 任务按各自实际实现与验证勾选，包含真实音频的联合验收项仍待实测，全部必需项完成前本变更不归档。

## B 实现与验证记录（2026-11-20）

实现：PDF/DOCX/Markdown/HTML 文件选择与接收、requestId 幂等、排队/解析/向量化/就绪/失败状态、人工学科/课程/主题筛选、改名、目录与分页正文、真实来源位置、确认删除和持久待清理记录。就绪必须正文与全部真实向量在同一事务提交。资料库尚未接入聊天资料选择、资料问答或引用答案（C～E）。

### 固定运行组件和数据位置

| 组件 | 版本/约束 | 项目内位置 |
| --- | --- | --- |
| PostgreSQL + pgvector | 16.15 + 0.8.6；仅 127.0.0.1:55432 | `.tools/knowledge-postgres`、`.data/postgres` |
| PostgreSQL Python 驱动 | psycopg[binary] 3.3.9 | `digital-backend/.venv` |
| 解析 | pypdf 7.1.1、python-docx 1.2.0、markdown-it-py 4.3.0；Python 3.12 | 同上 |
| 本机 Embedding | Xenova/bge-small-zh-v1.5 ONNX INT8，revision `75c43b069aac4d136ba6bc1122f995fedcfd2781` | `.cache/embeddings/bge-small-zh-v1.5` |
| 向量 | 512 维、CLS + L2 归一化、cosine；每块 350 字符，重叠 40；最多 512 tokens、batch 8 | PostgreSQL `knowledge.document_chunks` |
| 原件/暂存 | UUID 生成路径，不使用用户文件名构造路径 | `.data/knowledge/originals`、`staging`、`uploads` |
| 连接设置 | 本机随机密码；禁止加入 Git 或贴入日志 | `.data/knowledge-connection.json` |
| 备份/恢复 | pg_dump custom archive + 原件 + SHA256 清单；恢复新数据库 | `.data/backups`、`.data/restores` |

运行库下载 URL 和 SHA256 锁定于 `digital-backend/knowledge-runtime-lock.json`。模型 ONNX SHA256 为 `15b717c382bcb518ba457b93ea6850ede7f4f1cd8937454aa06972366cd19bcc`，tokenizer SHA256 为 `48cea5d44424912a6fd1ea647bf4fe50b55ab8b1e5879c3275f80e339e8fae26`。缺文件、哈希不符、空/异常向量均明确失败，无虚构向量降级。

许可与能力依据：[pgvector 官方](https://github.com/pgvector/pgvector)（PostgreSQL License）、[pypdf 提取说明](https://pypdf.readthedocs.io/en/stable/user/extract-text.html)（BSD-3-Clause，无 OCR）、[python-docx API](https://python-docx.readthedocs.io/en/latest/api/document.html)（MIT）、[markdown-it-py](https://markdown-it-py.readthedocs.io/en/latest/using.html)（MIT）、[BAAI 基础模型](https://huggingface.co/BAAI/bge-small-zh-v1.5)（MIT）及 [Xenova ONNX 转换](https://huggingface.co/Xenova/bge-small-zh-v1.5)。依赖版本保存在 pyproject，模型和数据库运行时有额外哈希锁。

### 样本、质量和限额依据

`scripts/probe-knowledge.py` 生成课程内容样本，正文是人工构造的中文生物/物理知识，不包含用户私人文件。每格式正常、受限和失败样本以及 100/201 页 PDF、约 3.8 万字 Markdown 均保存在 `.cache/knowledge/samples`；测量原始结果为 `.cache/knowledge/measurements.json`。这些是合成文档的实际解析/真实模型运行结果，不是外部教材整体识别率或所有格式文档的性能承诺。

| 样本 | 体积 | 实际输出 | 解析 / 向量化耗时（秒，单次本机） |
| --- | --- | --- | --- |
| 中文 PDF 正常页 | 1,230 B | 2 块 / 34 字符；物理页 1，标题与正文分开 | 0.10 / <0.01 |
| DOCX 标题、正文、表格 | 36,902 B | 4 块 / 56 字符；段落与表格行顺序 | 0.02 / 0.01 |
| Markdown 标题、列表、代码、表格 | 287 B | 7 块 / 84 字符；标题路径及原始行位置 | <0.01 / 0.01 |
| HTML 标题、正文、表格 | 153 B | 3 块 / 26 字符；源行和块位置 | <0.01 / <0.01 |
| 100 页 PDF | 50,037 B | 101 块 / 3,096 字符 | 0.07 / 0.22 |
| 300 段中文课程 | 113,604 B | 301 块 / 37,994 字符 | 0.02 / 2.35 |

上述一次解析+向量测量进程峰值 working set 181,534,720 B（约 173 MiB）。模型 CPU 线程 2、并发任务 1。三个中文查询（同义光合作用、短词“细胞膜”、牛顿第二定律释义）在四段课程正文中 Top-1 均正确，正确分数及所有候选分数留在 measurements.json。基线选择精确 cosine 查询，不建近似向量索引；因此允许文档/版本过滤后不会出现近似索引的候选召回损失。本批不设置用于问答可信度的分数阈值。

统一硬限额位于 `app/knowledge/limits.py` 并由能力接口直接返回：文件 20 MiB；PDF 200 页、单页解压流 32 MiB；DOCX 2,000 内部项、总解包 100 MiB、单项压缩比 100；正文 100 万字符/5,000 块；staging JSON 12 MiB；分块 5,000；解析 60 秒、Embedding 180 秒；每个子进程内存 1 GiB。限额是结合实测留出余量的保护预算，达到有效大小不保证任意复杂文档都能在时间预算内完成；超时/超内存明确失败，不能变成就绪。Worker 的 Windows Job Object 保证 Worker 退出时子进程同时退出。

质量规则：无可读文本失败；替换字符/私用或代理字符占块字符超过 10% 的块排除并告警；仅剩 PDF 目录时仍失败。扫描页不做 OCR；混合 PDF 只发布可读页并标出遗漏物理页；旋转/图像复杂对象告警。DOCX 不虚构页码，公式/嵌入对象/嵌套表格/页眉脚注限制明确。Markdown 图片和内嵌活动 HTML 不抓取；HTML script/style/iframe/事件处理器被排除，远程资源不加载，前端只呈现纯文本。正常与受限内容在预览中分别显示“正文已解析”和“部分解析”。

### 恢复、并发和删除

API 只接收/查询，解析和 Embedding 在独立进程运行。任务认领锁资料行，30 秒租约，每 2 秒心跳；API 重启不影响活 Worker。失效 running 转失败并提示主动重试；重试递增 generation，同一次重试不重复排队。旧 owner/generation、已删除记录均不能发布。事务同时提交正文、来源、向量和 ready；模型推理不持有长数据库事务。

删除先 tombstone，清除正文/向量并取消任务，立即从列表/读取/检索排除；原件被占用时持久保留 cleanupPending，可分页查找/重试。后台清理等待旧 Worker 撤销确认或租约到期；Worker 不能重新创建删除资料的暂存。恢复扫描在与原件提交共用的锁下回收数据库回滚留下的孤儿原件；不触碰活跃租约 staging，只回收无主暂存和超过一小时的上传残片。

已执行真实 PostgreSQL 的幂等、租约过期、新服务重连、发布失败回滚、删除竞态、清理失败重试、未知 schema 保留数据及备份恢复测试。故障注入测试和浏览器真实流程分别记录，均不代表真实麦克风/扬声器验收。

### 启动、备份与回滚

```powershell
. .\scripts\dev-env.ps1
# 仅首次准备；复用现有 Conda，下载到项目，校验固定哈希
.\scripts\prepare-knowledge.ps1
.\scripts\knowledge-db.ps1 -Action start
# 单独终端运行（同一数据库并发 1）
.\scripts\start-knowledge-worker.ps1
# API 与 Web 沿用上文启动方式；主界面右上角“资料库”
.\scripts\knowledge-backup.ps1 -Action backup
.\scripts\knowledge-backup.ps1 -Action restore -Source 'G:\AGI\A-digital-person\.data\backups\具体备份目录'
```

备份先取得资料写入锁，pg_dump 与原件拷贝期间保持一致；建议无导入任务时运行，缩短锁等待。恢复校验清单后创建 `learning_companion_restore_<UUID>` 新数据库及独立 originals，绝不覆盖当前库。隔离恢复测试已核对资料 ID 和原件正文。需切换恢复库时，先停止本项目 API/Worker，保留当前 `.data/knowledge` 和连接文件备份，采用恢复目录内 connection.json，并将恢复的 originals 放到 `.data/knowledge/originals`；重新启动后检查列表、正文与来源。不要删除现有库来“修复”迁移问题。

schema 当前版本 1，迁移在事务内进行；未知版本拒绝迁移，旧数据保留。代码回退到 B 之前不会读取资料库，但应保留 `.data`、模型缓存和数据库运行时；不能将 B 资料数据当作浏览器会话备份。

### B 最终自动化结果与人工边界

- 完整后端：`digital-backend/.venv/Scripts/python.exe -m pytest digital-backend/tests -q`，**107 passed**；日志 `.cache/conversations/backend-with-library-final.log`。测试临时目录通过 `--basetemp=.cache/tmp/library-final-suite` 留在项目内。
- 后端 `ruff check` 与 `ruff format --check` 通过（41 个 Python 文件）；新增测量/恢复脚本独立 lint 通过。
- 完整 Flutter test：**113 passed**；最后的关闭轮询修复又通过资料控制器 4 项定向测试。`flutter analyze` 无问题；最终 Web 构建通过。日志为 `.cache/conversations/flutter-with-library.log`、`library-controller-final.log`、`build-library-final.log`。
- OpenSpec 本变更 `validate --strict` 通过。任务 **39/42**：B 开发任务全部完成；3.6、9.2、9.5 保留未勾选，等待真实音频及最终验收，不归档。

真实集成证据（生成于项目 `.cache/knowledge`，不提交私人运行数据）：

| 证据 | 已验证 |
| --- | --- |
| `browser-library.json`、`preview-{pdf,docx,md,html}.png` | 桌面 Chrome 实际选择四格式文件→独立 Worker/真实模型/PG→目录与正文→改名分类→组合筛选→服务重启后来源读回→取消删除与确认删除；删除后内容 404、cleanupPending=false |
| `browser-quality.json`、`quality-*.png` | 受限 HTML 明确部分解析，扫描 PDF 明确失败；预览没有请求文档中的 `example.invalid` 外部资源 |
| `library-390x844.png`、`library-844x390.png`、`library-320x568.png`、`library-390x300.png`、`library-844x240.png` | 模拟手机/键盘占位视口：预览、来源、取消删除、返回聊天；不代表真机录放音 |
| `navigation.json` | 资料页往返输入草稿和已挂载画布保留；没有真实开麦 |
| `service-restart.json` | 实际重启项目 PostgreSQL 和 Worker：queued 继续、过期 running 失败且不自重试、ready 向量逐值相同、cleanupPending 自动继续清理 |
| `pgvector-query.json` | 真正 PG 精确向量查询，三个受允许文档过滤的中文查询来源正确；查询约 64–91 ms（含本机连接），查询向量化约 2.9–5.0 ms |

额外故障/受控协议证据：`test_knowledge_runtime.py` 在实际解析及实际本机向量化期间强制退出 Worker，等待真实 30 秒租约到期，确认旧任务未发布、暂存已回收，只有主动重试才完成。解析、Embedding 和发布阶段均执行普通文字、语音协议及取消，响应小于 3 秒；发布阶段用数据库 trigger 延时 2 秒制造观测窗口，语音端点/上游模型使用替身，**不是实际麦克风或真人音频测试**。Windows 子进程 64 MiB 测试预算下申请 256 MiB 被拒绝。真实数据库提交失败由 deferred unique constraint 在 COMMIT 时触发；错误维度/缺块、删除并发、文件占用和重开后的清理状态均有针对性测试。

人工统一验收时，除前文十轮 A 清单，还需在资料解析、Embedding、发布与删除清理期间分别实际开麦提问/取消，核对扬声器、字幕、口型、资料页停播与返回不自动开麦。9.2 的资料浏览器流程已完成，真实桌面语音部分待补；9.5 的文档与严格校验已完成，整体实施完成仍等待这些必需实测项。

## 2026-11-23 真实语音补验

用户确认连续语音播报期间新建会话，旧声音立即停止，新会话安静且未自动开麦；在新会话设定学习英语并语音追问，再返回原 Excel 会话文字追问，两会话分别记住英语和 Excel，没有混淆。刷新后两个会话与聊天记录保留，页面安静且没有自动开启麦克风。这些是用户亲自操作的部分情形，详见 [E 批补验记录](guided-learning.md)。

A 的完整十轮清单仍需逐项核验；B 的资料解析、Embedding、发布及删除清理期间的真实开麦与取消、资料页停播及返回行为仍待分别实测。相关任务不因上述部分结果而勾选。
