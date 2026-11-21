## Context

动机与范围见 proposal.md，验收行为见三个 capability 的增量规格。本设计以 2026-11-20 的 V1.2 五批次清单为准，先实现 A，再实现 B。用户已明确将真实麦克风/扬声器实测统一后置；A 的人工验收不阻塞 B 开发，但所有未实测项保持待验，不因此宣称 A/B 完整交付。

- 客户端目前只有一个 DemoController；conversation 为构造时生成的 UUID，messages 为内存列表。已有 epoch、话轮身份、播放所有权和取消链路可复用；history 已按完整问答对裁剪至 20 条、16,000 字符。主题与播报偏好单独保存在 localStorage。
- 服务端现有 FastAPI、MiMo HTTP/WS 及语音接口，没有资料仓储和解析器。HTTP 活跃话轮按 conversation_id 管理，WS session_id 是连接身份，不能充当持久会话身份。
- 原第 1～4 部分按用户确认作为基础。upgrade-v1-core-interaction 尚未归档，部分人工证据待补；本变更不改其任务勾选或主规格。
- 技术栈按用户本次确认采用《统一产品与技术设计说明书 V1.1》7.1、7.2、8.1 与 TD-07：浏览器 SQLite + Drift、本机 PostgreSQL + pgvector、文件存储、Embedding 与独立文档 Worker。功能和交付批次仍以 V1.2 清单为准，替代此前提案中的直接 IndexedDB 仓储和服务端 SQLite/FTS5 简化路线。
- Flutter Web、FastAPI 模块化单体、HTTP/WebSocket、Live2D 及已完成人物/语音链路继续复用。原说明书的 FunASR 等条目标为候选，A/B 不据此重做已完成的 MiMo ASR/TTS；未冻结的 Provider 版本和模型通过实施验证锁定，不额外引入 Redis、消息中间件或 Agent 框架。

## Goals / Non-Goals

**Goals:**

- 将持久数据与录音、播放、网络连接等运行状态分离，用最少的新模块提供恢复能力。
- 让会话终态、资料发布、删除和后台任务提交有明确的一致性边界。
- 给 C 留下稳定文档/块标识、可查询索引与分页原文接口，不依赖未来问答代码才能验收 B。

**Non-Goals:**

- 不建立通用工作流引擎、独立微服务、用户体系或跨设备聊天同步。
- 不引入完整事件溯源、聊天音频归档、任意文件版本替换或原排版还原；C/D/E 的字段随相应变更新增，不提前造空页面。

## Decisions

### 1. 浏览器会话仓储与不变的运行身份

使用版本化 ConversationRepository，以 Drift 定义表、查询和迁移，SQLite WASM 在浏览器数据库 Worker 中执行，数据保存在当前站点存储内；不会把聊天历史上传到 PostgreSQL。Web 发布物包含与依赖版本匹配的 sqlite3.wasm 和 drift_worker.js，并验证资源路径、响应头及存储能力。Drift 可依据环境使用 OPFS 或 IndexedDB 作为底层持久介质；这是 SQLite 的存储适配，不是另建直接 IndexedDB 业务仓储。按[Drift Web 官方说明](https://drift.simonbinder.eu/platforms/web/)验证目标浏览器的持久模式、多标签兼容及配额边界，内存回退不得伪报持久化成功。

| 记录 | 最小字段 | 规则 |
| --- | --- | --- |
| conversations | id、title、createdAt、updatedAt、revision | UUID 稳定；初始“新会话”，首个非空问题生成截断标题，无模型调用；按最近活动排序 |
| turns | conversationId、turnId、ordinal、source、userText、assistantText、generationStatus、error、时间戳 | 按话轮原子保存成对消息；pending/completed/failed/cancelled/interrupted；文字与语音共用 |
| metadata | schemaVersion、lastConversationId | 最后访问指针不指向已删除记录；不可读的指针安全回到列表 |
| preferences | key、value、updatedAt | 主题、文字自动播报及迁移标记；首次成功迁移后以 SQLite 为准 |

录音状态、WS session_id、epoch、音频字节、字幕位置和播放器不落盘。未发送草稿按会话 ID 在内存隔离，聊天/资料页面切换保留，不承诺刷新后恢复草稿。完整历史可分页展示；模型上下文仍只取 completed 问答对并遵守当前条数/字符限制。TTS 失败或停止只影响播放状态，不撤销已成功生成的答案。

保留每个运行实例的 conversationId 不可变；由上层会话协调器切换实例，人物 View 和偏好不随之重建。旧实例保留捕获的取消身份直到清理完成，不能把现有 final conversation 简单改成可变字段。实例间复用的硬件资源须经清理交接，旧播放器回调只处理自身所有权。

### 2. 写入、恢复与切换顺序

文字流程在发起请求前提交 pending 话轮；语音流程在收到有效 asr.final 时保存问题，空静音不保存消息。现有 WS 服务端可能随即开始生成，客户端按话轮串行应用转写、答案和终态写入，不能让较慢的 pending 写入覆盖已完成状态，也不为此新增一次模型调用。完成生成后在一次事务中提交答案与 completed。每次写入验证会话仍存在、版本匹配且写入者有效，不使用可重新创建会话的无条件 upsert。写失败保留可见内容并明确标记“未保存”；用户可继续临时聊天，但系统不得保证这部分在刷新后恢复，存储重试不得再次调用模型。读取异常保留已有数据，不自动清空数据库。

切换或删除当前会话时：先使旧 epoch 失效并关闭语音门控 → 捕获旧 HTTP/WS/合成身份 → 停录、停播、清字幕/口型，取消旧任务和连接 → 将未完成话轮记为 cancelled → 激活目标会话。取消超时不能让界面永久忙碌，但旧任务结果永久失去提交和播放资格；协调器保留清理未确认的旧身份，展示提示和主动清理重试，不能把重试发给新会话。浏览和不冲突的文字操作可继续，未确认释放的录放音硬件不得交给新任务。重新打开同一持久会话也创建全新运行实例及 WS 连接。

恢复只读取已提交记录；确认没有活跃写入者后，遗留 pending 转为 interrupted，提示上次未完成，等待用户主动再提问。不重放录音、音轨或请求。HTTP/WS 不增加自动重试；手动再次提问使用新 turnId，避免复用旧取消身份。

同源多标签采用“每个会话一个写入者”，通过 Drift 支持的共享数据库连接与数据库内运行所有权记录协调，写入仍校验 revision、会话存在性及所有权；广播仅更新显示。所有权包含运行实例标识和心跳/过期信息，续期及接管使用事务条件更新，失去所有权的旧实例立即停止生成提交与录放音。只有取得所有权且旧运行已失效，才能把遗留 pending 修复为 interrupted；不能把另一页面正常运行的话轮误判为中断。删除同样校验所有权。Web Locks 可辅助协调，不能仅因该 API 不可用就清空历史或否认存储可用；底层模式不能安全支持并发时明确限制多标签写入，并保留可安全读取的历史。正式验收锁定支持的浏览器/来源配置，真实测试获取、释放、崩溃接管和旧写入拒绝。

### 3. 资料本机仓储与稳定来源

使用本机 PostgreSQL 与 pgvector 扩展保存资料元数据、解析块、任务及向量，独立文件目录保存原件和暂存。默认文件根为 G:/AGI/A-digital-person/.data/knowledge/（originals/、staging/），PostgreSQL 的 PGDATA、WAL、日志、备份与模型缓存均配置在本项目内，例如 .data/postgres/、.data/backups/、.cache/embeddings/；不得复用其他项目数据库或容器默认外部数据卷。实施时先检查本机安装再确定可复用的 PostgreSQL/pgvector 兼容版本和启动方式，仅绑定本机地址，连接凭据留在服务端配置且不进入日志/提交。客户端只访问 FastAPI，不直接连接数据库。

选择 PostgreSQL/pgvector 是为了遵循已确认的原技术路线，让 B 完成向量入库基础，C 直接复用其范围过滤、向量检索和来源契约。B 尚不提供 RAG 回答、聊天资料选择或答案引用，也不把向量检索结果等同于可靠答案；这些由 C 验收。资料不含 conversation 外键，删除会话不级联删资料。

| 表/记录 | 主要内容 |
| --- | --- |
| documents | UUID、原文件名、显示名、格式、大小、哈希、上传/更新时间、subject/course/topic、状态、quality、warnings、generation、activeParseVersion、deletedAt、cleanupStatus |
| document_blocks | documentId、parseVersion、blockId、order、kind、headingPath、text、locator；目录节点引用块 |
| document_chunks | chunkId、documentId、parseVersion、文本及块 ID/偏移、embedding、embeddingModelId、modelRevision、dimensions、distanceMetric；不得丢掉来源映射 |
| ingestion_jobs | jobId、documentId、generation、attempt、状态/阶段、错误、启动/完成时间 |
| import_requests | requestId、内容哈希、documentId、结果；同一次用户上传重试幂等 |

分类以学科、课程、主题三个可选文本字段开始，去除首尾空白、设置长度上限、支持按各字段组合过滤；不建立分类树或自动分类。空字段显示“未分类”。显示名与原件存储路径分离，改名不修改来源身份。B 不提供替换原件或对 ready 资料重新解析；同一原件失败重试保留 documentId，只有成功发布才获得有效 parseVersion，旧失败尝试的块不能被当作正式来源。

locator 是带格式的值：PDF 使用从 1 开始的物理页序号和页内块；DOCX 使用章节路径、段落或表格/行列；Markdown、HTML 使用标题路径和块序号，Markdown 可补行范围。PDF 印刷页码若能识别仅作另一个标签，其他格式不制造页码。blockId 在已发布版本内稳定，重命名/分类不改变它。

### 4. 解析、质量与可用索引

四格式解析器只输出统一正文块、目录、定位和质量报告；客户端渲染这些结构化数据，不直接执行上传的 HTML。初选以下依赖，在 B 开始时检查本机安装、许可与 Python 版本兼容并锁定版本，样本验证属于实施任务：

| 格式 | 方案及依据 | 限制处理 |
| --- | --- | --- |
| PDF | pypdf 按物理页提取文字，利用可识别目录/标题；[官方提取说明](https://pypdf.readthedocs.io/en/stable/user/extract-text.html) | 不执行 OCR；扫描/加密/复杂排版/异常解压量失败或部分可用；不保证阅读顺序完全还原 |
| DOCX | python-docx 顺序遍历段落和常见表格；[Document API](https://python-docx.readthedocs.io/en/latest/api/document.html) | 复杂嵌套、修订、嵌入对象/公式有提示，不假定所有文档对象都会被遍历 |
| Markdown | markdown-it-py token 树并启用表格规则；[官方用法](https://markdown-it-py.readthedocs.io/en/latest/using.html) | 保留列表/代码/表格文本，内嵌 HTML 不执行，外链和图片不抓取 |
| HTML | 标准库 HTMLParser 提取正文、标题、列表、表格，丢弃活动内容；[官方解析说明](https://docs.python.org/3/library/html.parser.html) | 自行维护容错栈，畸形结构给限制提示；移除 script/style/iframe/object，禁用网络抓取和外部实体，不输出可执行原始标记 |

任务状态与质量分开：queued/running/ready/failed 映射为待处理/处理中/可使用/失败；ready 可伴随 partial 警告，必须指出可用页/块及遗漏类型。完全空白、严重乱码或没有可靠正文为 failed。只索引有效块；提取成功但索引失败也不得 ready。质量判定基于可解释规则与样本，不以模型自行宣称完整替代检查。

入库链路固定为“校验 → 结构/来源提取 → 分块 → Embedding → pgvector 向量入库与索引准备 → 发布可检索版本”。Embedding 使用可替换适配器，默认在本机 Worker 运行；实施起步以中文课程样本锁定模型、revision、维度、长度限制和距离度量，模型缓存保存在项目内，不假定 MiMo 聊天接口提供向量能力。原说明书未指定模型，因此具体型号是验证项，向量化步骤本身不能省略。模型未就绪、向量数量/维度不符或生成失败时记录明确阶段错误，不能用零向量、随机向量或全文索引冒充成功。

pgvector 提供向量存储与相似度查询，[官方说明](https://github.com/pgvector/pgvector)列出精确与近似检索能力。B 以精确向量检索作为正确性基线，并按样本容量验证是否建立 HNSW 等物理索引；不把近似索引类型当成功能承诺。查询向量与文档向量必须属于相同模型版本和维度，查询必须限定允许资料、有效解析版本及未删除状态，再返回 chunk 与 locator；近似索引启用后也不能漏掉范围过滤或悄然扩大范围。B 用仓储级查询验证真实向量、同义问法、中文短词、来源和重启恢复，暂不开放聊天检索入口。C 可按原设计逐步加中文关键词混合检索；切换模型须显式重建独立索引版本，不能把不同模型向量混查。

### 5. 有界后台处理、发布与删除

保留单一 FastAPI 主服务，文档处理作为独立启动/停止的本机 Worker 进程。API 将任务持久写入 PostgreSQL，Worker 通过事务认领 queued 任务并记录 owner/lease/heartbeat；初始一个 Worker、并发 1，不引入 Redis/Celery。Worker 内可终止的解析子进程只写独立 staging，Worker 负责分块、Embedding、数据库提交及物理清理。数据库和文件的批量工作使用有界连接/执行资源，不能占用 FastAPI 事件循环；HTTP/WS 聊天、桌面语音及取消请求在解析、向量化、建索引、清理各阶段均应可响应。文件、解包、文本输出、块数、向量批次、内存预算与阶段超时通过样本冻结。

上传流式计数；扩展名、声明类型和实际结构联合校验，不能只信 Content-Type。服务器生成路径并验证处于数据根内，DOCX 不按压缩包路径直接解压到任意位置。先暂存并校验，再落原件与 documents/job；崩溃遗留通过启动协调处理。前端从服务端读取能力与限额，提示与 API 拒绝一致；数值在代表样本测量后冻结，不能无限制上线。

解析和 Embedding 在数据库长事务之外执行。发布事务锁定对应资料行，校验 documentId + generation + Worker 所有权 + 未删除，确认所有有效 chunk 的向量、模型版本和来源完整后，原子提交正文/目录/向量记录及 activeParseVersion，再设为 ready。删除事务锁同一资料行，使删除与发布有确定顺序；不能仅在计算开始前检查一次删除标记。失败只写错误，不暴露暂存结果为有效来源。每次主动重试创建新 generation/attempt，正在运行时重复重试返回既有任务；完成或删除的资料不能被旧请求重新入队。

删除先以事务置 tombstone、撤销 generation 并排除所有读取/检索，再取消任务并清理原件、暂存、块及索引。物理文件与数据库不能用同一事务覆盖，因此 cleanupStatus 持久记录；失败显示“已移出资料库，文件清理待重试”，允许重试并在重启时续做，不能谎报全部清理完成。最小墓碑不保留正文/文件，防止晚到任务复活；这不承诺磁盘取证级擦除。

恢复以 Worker 运行所有权为准：API 重启不能把仍由存活 Worker 执行的任务误记中断；Worker 重启或租约失效后，旧 running 转为 failed/interrupted 并提供主动重试，迟到旧 Worker 不能发布结果。queued 在 Worker 可用后调度，ready 直接可读，cleanupPending 续清理；只回收可证明不再被任务引用的 staging/孤儿原件。数据库、Worker 或本机模型不可用时显示各自状态，资料路径不返回伪成功，既有普通聊天不因知识库组件不可用而被整体阻断。覆盖 API 单独重启、Worker 单独退出及数据库重启，不能永久显示处理中。

### 6. API 与界面连接

新增路由统一在 /api/v1/knowledge 下，沿用现有 error.code/message/retryable 错误结构。接口返回稳定 ID 和分页信息，不在列表加载全部正文；读取和上传响应使用 no-store。

| 接口 | 用途 |
| --- | --- |
| GET /capabilities | 支持格式、上传/处理限额及限制说明 |
| POST /documents | multipart 原件 + requestId；返回 documentId/jobId/queued；同 requestId 同内容返回既有结果，异内容冲突 |
| GET /documents | 分页列表、subject/course/topic 过滤 |
| GET /documents/{id} | 元信息、状态、质量及最近任务错误 |
| GET /documents/{id}/content | 目录与分页正文，可按 blockId 定位已发布版本 |
| PATCH /documents/{id} | 修改显示名和人工分类 |
| POST /documents/{id}/retry | 主动重试失败/中断任务 |
| DELETE /documents/{id} | 幂等移除；返回清理完成或待清理状态 |
| GET /deletions?status=pending | 分页查询待清理记录的最小标识、显示名及原因；供刷新后的清理状态入口使用，不返回正文或文件路径 |
| GET /documents/{id}/deletion、POST /documents/{id}/cleanup | 查看/主动重试清理，仅返回最小墓碑状态，不再提供正文 |
| GET /imports/{requestId} | 上传响应不明时查已有提交，不自动重传原件 |

上传进行中禁重复提交；确认服务端已接收后轮询状态，断线只恢复查询，不自动重复上传或模型请求。主动再次导入相同文件可生成独立资料，幂等键只约束同一次提交，不用内容哈希暗中合并用户资料。

会话管理放在桌面聊天侧栏及移动聊天页；资料库用主视图的一个入口，桌面内容面板/窄屏独立页提供文件选择、列表、详情、分类和确认删除。两种视口使用相同仓储和控制器，单一人物实例保留。正文预览始终可返回资料库和聊天。

进入资料内容页会关闭持续监听并停止当前播放，以免页面遮挡停止控件；已提交的文字或语音话轮继续归属于原会话，正常答案继续保存，但离开聊天后的该轮不新启动自动播报。对于已提交语音，关闭收音和语音模式不能立即销毁仍在生成答案的 WS：接受有效 llm.done，丢弃该轮后续音频并完成协议清理，不恢复监听；用户仍可返回聊天主动取消。返回不自动开麦或重播，播报偏好值不修改。后台入库与聊天任务各自独立，返回聊天可正常提问；仅开关聊天面板、切主题或改变视口不等于切会话。

资料库提供“清理未完成”状态入口，通过待清理查询恢复条目；即使普通列表已移除该资料，刷新或重启后用户仍可查看原因并主动重试清理。该入口只显示必要状态，不允许预览、恢复或重新使用已删除资料。

## Risks / Trade-offs

- 浏览器配额、隐私模式或清站点数据导致历史不可用 → 真实显示保存错误，禁止自动清空损坏记录；明确当前站点的恢复边界，资料库独立保存。
- 同一会话多标签的 pending 与旧快照冲突 → 单写者锁 + 事务版本检查；未获得锁不修复别的页面正在执行的话轮。
- 模块拆分影响现有语音清理 → 使用不变会话身份、现有异步测试设施，覆盖 HTTP、WS、合成、播放启动及尾音等待各阶段切换。
- 解析库对异常 PDF、DOCX 的资源消耗与丢内容 → 可终止进程、输入/解包/输出预算、格式样本和 partial 质量报告，不承诺 OCR/保真排版。
- PostgreSQL、Worker 与 API 生命周期分离 → 持久任务所有权和租约、短事务、行锁、可恢复清理；API 重启不误中断活跃 Worker，旧 Worker 不能覆盖重试结果。
- 本机 Embedding 资源消耗及语义召回质量未知 → B 初期验证中文样本、峰值内存、耗时及模型许可，锁定模型版本/维度；C 继续验收检索与答案质量，不能将向量相似度当作事实依据。
- SQLite WASM/Drift Web 存储适配与原偏好迁移 → 发布匹配版本 Worker/WASM、验证目标浏览器持久模式与多标签，迁移成功前保留原偏好键；不把内存回退当作已保存。
- 限额尚无实测依据 → 在 B 解析实施起步阶段建立样本、冻结数值和界面提示后才开展最终验收，不用随意默认值宣称容量保证。

## Migration Plan

1. A 创建 Drift/SQLite 浏览器 schema；现有版本没有持久聊天可迁移。将 localStorage 中有效主题/播报值一次性迁入 preferences，事务成功才写迁移标记，以后只读新库；迁移失败保留原值并提示，禁止清空旧偏好。不得声称恢复升级前已丢失的内存消息。
2. A 代码与自动化验证完成后进入 B；按用户安排，真实音频实测统一稍后完成。实施项目专用 PostgreSQL 数据目录与 pgvector 扩展、服务端连接配置、独立 Worker 启停/状态及本机模型准备；新增受控数据库迁移和忽略规则，不覆盖其他项目数据库/服务。
3. 浏览器和 PostgreSQL schema 分别版本化，迁移失败保留原数据，禁止删除重建；PostgreSQL 使用一致性备份/恢复流程并在项目内保存，文件与数据库通过清单关联，不将运行中数据目录的随意拷贝当作可靠备份。未知新版本拒绝写入。
4. 回滚应用代码时保留浏览器库和服务端数据目录，旧版本只是暂不展示新增能力，不执行数据删除；需要回退数据格式时从匹配版本备份恢复并单独确认。
5. 在 docs/poc/conversation-and-document-management.md 记录 A/B 验收矩阵、样本、最终限额、真实桌面音频与移动模拟视口证据；未做的检查保持待验收，不改写前次证据。

## Open Questions

- 各格式文件字节数、页数、解包/输出量、解析超时及分页大小的具体数值，由 B 的代表样本和本机性能测试确定；规则和冻结时点已确定，不改变功能范围。
- 解析依赖的锁定版本及可接受的质量告警阈值，由同一轮样本验证决定；如初选工具无法满足已定义格式能力，须先更新实现设计，不悄然缩减规格。
- Drift/SQLite WASM、PostgreSQL/pgvector 的兼容版本及本机 Embedding 模型/revision/维度由实施起步验证锁定；默认本机向量化，若必须改为云端传输资料片段，应先明确该数据流并更新方案。原技术路线、向量化步骤和验收责任不因具体版本待定而省略。
