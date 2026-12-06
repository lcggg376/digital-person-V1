# admin-resource-management Specification

## Purpose

为本机管理后台定义可读取的资料、学习记录、维护信息和后台任务，以及明确的写入权限与审计范围。后台沿用原业务数据及保留规则，让维护者能核对操作结果和历史记录。

## Requirements

### Requirement: 按资源提供读取和明确的写入权限

系统 SHALL 提供下表所列后台资源。HTTP 路径均相对于 `/api/v1/admin`。列表 SHALL 支持 `page`、`per_page`、`sort`、`order` 和资源声明的筛选项并返回 `{ items, total }`，详情返回单条记录。每条记录 SHALL 有稳定 `id`，单例使用 `current`。关联目标的批量读取 SHALL 支持 `ids`，反向关联列表 SHALL 支持相应外键筛选，并遵循同一读取权限。仅表中列出的写操作 SHALL 由管理接口受理，其他直接写请求 MUST 被拒绝且不改变数据。

| 资源 | 读取 | 允许写入 |
| --- | --- | --- |
| 仪表盘 `dashboard` | `GET /dashboard/current` | 只读 |
| 管理任务 `jobs` | `GET /jobs`、`GET /jobs/{id}`、`GET /jobs/{id}/items` | `POST /jobs/ingestion`、`POST /jobs/rebuild`、`POST /jobs/evaluation`、`POST /jobs/{id}/retry` |
| 资料 `documents` | `GET /documents`、`GET /documents/{id}`、`GET /documents/{id}/content`、`GET /documents/{id}/chapters` | `PATCH /documents/{id}`、`DELETE /documents/{id}` |
| 资料主题 `learning-topics` | `GET /learning-topics?document_id={id}`、`GET /learning-topics/{id}` | `POST /learning-topics`、`PATCH /learning-topics/{id}` |
| 知识整理任务 `organization-jobs` | `GET /organization-jobs`、`GET /organization-jobs/{id}` | `POST /organization-jobs`、`POST /organization-jobs/{id}/stop` |
| 整理建议 `organization-suggestions` | `GET /organization-suggestions?document_id={id}`、`GET /organization-suggestions/{id}` | `PATCH /organization-suggestions/{id}` |
| 删除清理 `deletion-cleanups` | `GET /deletion-cleanups`、`GET /deletion-cleanups/{document_id}` | `POST /deletion-cleanups/{document_id}/retry` |
| 会话 `conversations` | 当前浏览器会话库列表和话轮 | 只读 |
| 学习进度 `learning-progress` | `GET /learning-progress`、`GET /learning-progress/{document_id}` | 只读 |
| 学习记录 `learning-records` | `GET /learning-records`、`GET /learning-records/{id}` | 只读 |
| 题目与作答 `questions` | `GET /questions`、`GET /questions/{id}` | 只读 |
| 学习计划 `learning-plans` | `GET /learning-plans/{id}` | `POST /learning-plans/{id}/draft`、`PUT /learning-plans/{id}` |
| 人格 `personality` | `GET /personality/current`、`GET /personality-preview/current` | `PUT /personality/current`、`POST /personality/current/reset` |
| 角色资源 `companion-assets` | `GET /companion-assets`、`GET /companion-assets/{id}` | 只读 |
| 长期记忆 `memories` | `GET /memories`、`GET /memories/{id}` | `POST /memories/reset` |
| 记忆提炼 `memory-jobs` | `GET /memory-jobs`、`GET /memory-jobs/{id}` | 只读 |
| 小七心情 `mood` | `GET /mood/current` | 只读 |
| 检索调试 | `POST /search/debug` | 只读 |
| 运行体检 `runtime-health` | `GET /runtime-health/current` | 只读 |
| 项目监控 | `GET /monitoring/dashboard`、`GET /monitoring/health` | `POST /monitoring/health/probe` |
| 回合诊断 `runtime-turns` | `GET /runtime-turns`、`GET /runtime-turns/{id}` | 只读 |
| 审计日志 `audit-events` | `GET /audit-events`、`GET /audit-events/{id}` | 只读 |
| 评测报告 `evaluation-reports` | `GET /evaluation-reports`、`GET /evaluation-reports/{id}` | 只读 |
| 数据维护 `backups` | `GET /backups`、`GET /backups/{id}` | 只读 |

管理任务的提交、执行及状态以后台任务规范为准。评测通过任务提交，评测执行及报告读取以整体评测规范为准。后台的写操作 SHALL 复用现有业务校验，既有学习端的业务接口和操作 SHALL 继续可用。

#### Scenario: 通过列表和稳定标识定位同一记录
- **WHEN** 用户按条件读取资料列表并打开其中一条记录，同时批量查看关联的资料主题
- **THEN** 列表返回匹配记录及总数，详情和关联读取沿用稳定 ID 及同一份读取限制

#### Scenario: 直接尝试未开放的写入
- **WHEN** 用户向管理接口直接尝试删除会话或学习记录、编辑评测报告、修改单条长期记忆或变更心情
- **THEN** 管理接口拒绝操作，相关记录内容和状态保持原值

### Requirement: 管理接口稳定返回可处理的错误

管理接口 SHALL 保留现有 `error` 错误信封及 `code`、`message`、`retryable` 字段。版本、状态或幂等冲突 SHALL 返回 `409` 和可区分原因的错误码。输入校验错误可定位到表单字段时，附带的字段错误 SHALL 仅使用相应管理表单中允许返回的字段名和可公开的提示。客户端 SHALL 保留表单输入，遇到版本或状态冲突时允许重新读取当前记录，遇到字段错误时提示修正相应字段。既有学习端业务接口 SHALL 沿用各自的错误响应契约。

#### Scenario: 区分陈旧版本和表单校验失败
- **WHEN** 用户提交陈旧版本的人格设定，或提交名称不合规则的资料主题
- **THEN** 前者返回 `409` 和版本冲突错误码，允许重新读取当前设定，后者返回输入校验错误并在可定位时标出允许返回的名称字段，两次失败均保留表单内容

### Requirement: 资料与资料主题使用现有稳定身份

资料详情 SHALL 展示原文件信息、当前处理状态、可用正文及章节位置。用户 SHALL 能在后台提交四格式资料摄取、改名、维护学科课程主题分类以及发起明确选中资料的索引重建。改名、改分类及同版重建 SHALL 保留资料身份和可用来源定位。导入、预览和浏览整理入口 MUST NOT 自动生成知识整理建议。资料详情 SHALL 允许登记、改名或启停资料主题，改名和启停 SHALL 保留主题 ID 和历史考题关联，停用主题不参与后续推荐和组卷。

#### Scenario: 改名后可核对旧引用
- **WHEN** 用户在后台修改已就绪资料的名称及分类，再从已有学习记录打开引用
- **THEN** 系统使用同一资料 ID、解析版本及原文位置展示正文，并使用已保存的新名称和分类

#### Scenario: 停用已参与考核的资料主题
- **WHEN** 用户改名并停用一个已有考题关联的资料主题
- **THEN** 历史作答和反馈继续关联同一主题 ID，新推荐和新组卷不使用已停用的主题

### Requirement: 后台登记资料主题具有持久回执

后台 `POST /learning-topics` SHALL 以 `Idempotency-Key` 和按现有资料主题校验规则归一化后的 `document_id`、`name` 绑定持久创建回执。首次受理 SHALL 在同一事务中写入主题、回执和受理审计。相同标识和等价输入重发时 SHALL 返回原创建回执及主题 ID，即使该主题或所属资料状态随后变化。此类重发 SHALL 复用原受理记录。相同标识用于不同归一化输入时 SHALL 返回 `409`。使用新标识的有效请求 SHALL 可创建同名主题。这一回执契约适用于后台登记入口，学习端原登记接口沿用现有契约。

#### Scenario: 主题创建回执丢失后按原标识重发
- **WHEN** 后台登记资料主题已成功但客户端未收到回执，主题随后改名或停用，客户端以同一标识和等价输入重发
- **THEN** 后台返回原创建回执及主题 ID，主题之后的变更保留，主题和受理审计各只有一条创建记录

#### Scenario: 区分请求标识冲突与新建同名主题
- **WHEN** 用户以已有标识提交不同资料或不同归一化名称，随后以新标识提交合法的同名主题
- **THEN** 前一请求返回 `409` 且原创建记录保持可查，后一请求创建具有独立 ID 的同名主题

#### Scenario: 主题创建事务失败后重试
- **WHEN** 首次登记的主题、回执或审计写入未能全部提交，用户以同一标识和输入重试
- **THEN** 第一次尝试没有留下主题、受理审计或成功回执，重试成功时三者一并可查

### Requirement: 从后台发起知识整理并逐条审核

资料详情 SHALL 允许用户选定整份资料或可识别的章节后主动发起整理，并在有对应状态时停止排队或运行中的任务。整理任务详情 SHALL 展示实际批次结果、已有错误和可用原文位置。整理建议 SHALL 显示待审核、已确认或已拒绝状态。用户 SHALL 能查阅原文后执行确认、修改并确认或拒绝。未通过原文核对的建议只允许拒绝。知识关系仅在其两端知识点均已确认时可确认。分类建议在确认后才更新资料分类。用户修改内容时 SHALL 明确选择可保留的原文依据，并能将新增想法标为个人补充。

确认或修改并确认后 SHALL 在同一建议详情显示已确认状态。拒绝后 SHALL 从待审核列表移除且不进入已确认整理，原建议 ID SHALL 仍可读到已拒绝状态。重新生成 SHALL 遵循已有审核决定保留规则。建议已被他处审核时，客户端 SHALL 按服务端返回结果读取最新状态，不覆盖已有审核。

#### Scenario: 核对原文后修改并确认
- **WHEN** 用户从后台打开待审核建议和原文位置，修改文本后点「修改并确认」
- **THEN** 同一建议详情显示已确认内容及用户保留的依据，刷新后结果可读，审计按该建议标识可查

#### Scenario: 拒绝未经核验的建议并打开原详情
- **WHEN** 用户从后台查看未通过原文核对的建议并选择拒绝，之后按原 ID 刷新
- **THEN** 拒绝是唯一开放审核操作，原详情显示已拒绝，该建议不再进入待审核列表、已确认整理或后续取材

### Requirement: 删除资料立即失效并独立查看清理

后台 SHALL 只提供单份资料删除。确认前 SHALL 提示原件、索引和引用的影响。取消确认 SHALL 保持资料和任务状态。删除受理后，该资料 SHALL 立即退出有效列表、预览和检索，页面按资料 ID 进入删除清理详情。清理详情 SHALL 区分等待或正在清理、失败与已完成，失败时允许重新清理。清理失败 MUST NOT 使资料重新可用。按 ADR 0001，已确认或经编辑的整理及独立学习记录 SHALL 保留并显示「来源已失效」，原文跳转 SHALL 关闭。未审核且未经用户编辑的草稿 SHALL 移出待审核列表。

后台及学习端 SHALL 复用同一资料删除流程。该流程 SHALL 与正在引用资料的 HTTP 和实时语音回合共用发布保护，使资料删除和回合最终发布有明确顺序。资料先删除时，引用该资料且尚未发布的回合 SHALL 失效。管理删除的失效状态与已提交删除的审计结果 SHALL 在同一事务内写入。原件清理 SHALL 在删除提交后独立执行和查询。客户端断开后若删除事务已提交，回合失效和清理状态追踪 SHALL 继续生效。

#### Scenario: 删除已受理但原件清理失败
- **WHEN** 用户在后台确认删除有已审核整理和学习记录的资料，服务端受理后原件清理失败
- **THEN** 资料不可查阅或检索，删除结果可从审计查到，整理和学习记录仍可回看并标记失效来源，页面通过独立清理记录确认失败及发起重试

#### Scenario: 后台删除先于引用该资料的回合发布
- **WHEN** 学习端的 HTTP 或语音回合引用某资料并仍待发布，后台先提交对该资料的删除
- **THEN** 待发布回合被标记为资料范围失效，资料引用及相关结果无法继续发布，删除审计和清理状态可按资料 ID 查找

#### Scenario: 回合已进入受保护的发布步骤时发起后台删除
- **WHEN** 引用资料的 HTTP 或语音回合已进入受保护的发布步骤，后台同时发起删除
- **THEN** 服务端完成该次受保护的发布步骤后再提交删除，随后使该资料失效并独立跟踪原件清理

#### Scenario: 删除审计写入失败时保留资料
- **WHEN** 后台删除执行中的删除审计写入失败且事务无法提交
- **THEN** 后台报告删除失败，资料保持原状态，进行中的回合不因该次删除而失效，原件清理未启动

### Requirement: 只读查看全局进度及已评阅历史

学习进度 SHALL 按资料展示已保存环节、已评阅题数、最近学习时间、资料掌握标记以及可读取的复盘或主题推荐摘要。学习记录详情 SHALL 按原保存规则版本展示摘要、计划和历史结果。后台历史接口只提供已评阅题目的题干、作答、判定与理由、参考答案和可用原文依据，MUST NOT 返回尚未评阅的题目及参考答案。后台会话和学习记录 SHALL 只读。学习端原入口 SHALL 兼容，用户仍可查看该资料的历史、保存掌握标记、删除单次学习记录及继续有效轮次。删除原资料后独立学习记录 SHALL 仍可读，失效出处不得跳回原文。

#### Scenario: 从后台回看不同规则版本的学习
- **WHEN** 维护者打开含已评阅及尚未评阅题目的现行学习记录，再查看一条旧阶段规则的历史记录
- **THEN** 后台按各自规则展示已评阅题目的作答和反馈，未评阅题目及参考答案既不显示也不由后台接口返回

#### Scenario: 从学习端使用已有操作
- **WHEN** 用户从学习端的原入口查看单份资料进度，保存掌握标记或确认删除某一次学习记录
- **THEN** 原操作按现有业务规则生效，后台重新读取后展示同一份资料的更新状态，其他轮次和独立掌握标记按原规则保留

### Requirement: 复用人格编辑并只读展示角色及记忆状态

后台 SHALL 使用现有字段、校验和版本冲突规则读取及编辑人格设定，管理端和学习端设置读取同一已保存设定。角色资源 SHALL 提供 Live2D 模型、动作、表情和每日生活素材的只读清单。长期记忆 SHALL 显示已有记忆条目、可用来源及回忆记录，并允许通过独立入口确认后重置。记忆提炼 SHALL 显示既有任务、所属学习记录、状态和尝试次数。心情 SHALL 显示小七当前舒适度和劲头。角色资源、记忆提炼和心情 SHALL 只提供读取。

#### Scenario: 从另一入口更新后检测人格版本冲突
- **WHEN** 用户打开后台人格编辑，随后从学习端设置保存同一人格的新版本，再提交后台旧版本
- **THEN** 后台请求报告版本冲突，已保存的新版本保持可读，后台可重新读取该版本后提交

#### Scenario: 查看角色资源与记忆提炼
- **WHEN** 用户打开角色资源、长期记忆和一条提炼任务
- **THEN** 界面展示已有资源和可追溯信息，提炼任务可按其关联学习记录定位，无修改、重试或删除入口

### Requirement: 运行与数据维护视图展示已有事实

仪表盘 SHALL 展示待处理任务、近期失败和服务异常。运行体检 SHALL 各自显示 API、数据库、Worker 和模型配置的状态。模型配置和实际调用结果 SHALL 分开显示，模型密钥 MUST NOT 返回。回合诊断 SHALL 保持现有采集范围及口径，按回合 ID 展示已采集阶段、状态和耗时，对未采集信息给出缺失提示。评测报告只提供读取，并通过已存在的标识关联相应任务及模块结果。数据维护 SHALL 展示现有备份的时间、覆盖范围及资料当前索引状态，并区分无备份与读取失败。备份与隔离恢复 SHALL 继续通过现有命令执行。

#### Scenario: 配置齐全但近期调用失败
- **WHEN** 模型配置齐全，但最近一条已采集的模型调用失败
- **THEN** 运行体检分别显示配置齐全和实际失败结果，用户可打开该回合查看真实的诊断步骤

#### Scenario: 区分备份覆盖与现有数据存储
- **WHEN** 用户打开一份现有知识库备份详情
- **THEN** 页面按其清单展示备份时间、所含数据库数据及原件，明确浏览器会话和独立人格存储的覆盖范围

### Requirement: 审计后台发起的写操作及实际结果

系统 SHALL 持久化自后台启用以来由后台发起的写操作，记录时间、本机用户、操作、对象类型及 ID、结果及可用的任务或请求 ID。用户 SHALL 能按对象、动作、结果和任务号查询，并定位仍可访问的对象或任务。资料名称和分类可记录前后值，正文类字段 SHALL 以对象和字段标识，MUST NOT 复制资料原文、会话正文、作答、长期记忆正文或密钥。长任务受理时 SHALL 记录受理结果，最终执行结果从关联任务读取。审计日志只读，既有学习端读写继续沿用原业务记录。

#### Scenario: 审计展示已受理任务及后续执行失败
- **WHEN** 管理后台发起的资料摄取已受理，随后执行失败
- **THEN** 审计记录保留受理结果及任务 ID，关联详情展示实际失败阶段和原因，审计不把受理标为执行成功

#### Scenario: 只审计管理入口写操作并保留对象标识
- **WHEN** 用户分别在学习端和后台修改资料元数据，之后在后台删除该资料
- **THEN** 管理审计可查到后台写入和删除的结果，资料删除后仍能按对象 ID 查这些记录，学习端操作未混入后台审计

### Requirement: 中文运营资源页

后台 SHALL 在同站 `/admin` 提供仪表盘及十四个资源入口。只读资源 SHALL 只展示和查询真实数据。外部资料 SHALL 明示未实现。所有后台写入 SHALL 要求 `X-Admin-Request: 1` 并记录审计。

#### Scenario: 缺少管理请求头
- **WHEN** 在正确本机来源提交缺少管理请求头的写入
- **THEN** BFF 拒绝写入，已有记录保持原值

### Requirement: 实际运营工作流

后台 SHALL 支持有确认的长期记忆与人格重置、教学和闲聊人格注入预览、人工确认且检查版本的学习计划保存，以及真实片段和引用校验。

#### Scenario: 并发提交计划
- **WHEN** 用户试图保存基于旧版当前计划的草案
- **THEN** 系统反馈冲突并保留当前计划

### Requirement: 真实监控和任务进度

仪表盘 SHALL 用 ECharts 呈现六项实际监控，每 10 秒刷新且隐藏时暂停。后台任务 SHALL 在任务中心轮询并显示状态、进度、失败原因和适用的重试。

#### Scenario: 浏览器返回仪表盘
- **WHEN** 用户从后台标签切回仪表盘
- **THEN** 页面主动读取实际指标并恢复轮询
