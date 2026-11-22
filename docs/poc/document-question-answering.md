# C 批资料问答验收记录

## 验收范围

| 功能 | 验证内容 | 状态 |
| --- | --- | --- |
| V1-07、V1-08 | 多资料范围、普通聊天不检索资料库 | 数据库与受控上游验证通过 |
| V1-09、V1-10 | 回答中直接显示资料名称及真实页序、段落或内容块 | 四格式定位与界面测试通过 |
| V1-11、V1-12、V1-13 | 一般知识补充、证据不足和资料冲突 | 非私人样本的真实 MiMo 验证通过 |
| V1-14 | 单份、多份、课程快照和章节范围 | 数据库、受控上游和选择界面测试通过 |
| V1-29、V0-34 | 资料范围、学习主题、引用的保存与历史续聊 | 持久化及移动浏览器流程测试通过 |
| V1-34 | 删除后停止未完成回答、历史出处失效 | 受控跨客户端与语音协议测试通过，真实录放音待验 |
| 桌面语音 | 真实麦克风、扬声器、范围切换、取消和引用朗读 | 待人工实测 |
| 移动文字 | 响应式选资料、提问、阅读出处与恢复历史 | Chrome 移动视口和模拟 API 已验证 |

## 验证记录

- 后端在项目环境运行全量测试，139 项通过，包含资料删除及取消时的 HTTP、语音并发测试。
- 实际 PostgreSQL 的范围与来源仓储测试通过。受控上游的引用验证与删除竞态测试通过。
- 以隔离测试 schema、实际 PostgreSQL/pgvector、本机 Embedding 和受控上游验证单份、多份、课程确认快照和章节四种范围，检查了模型收到的证据不包含范围外内容。结果与复现脚本位于 `.cache/c-scope-proof.json` 和 `.cache/c-scope-proof.py`。
- 本机 BGE 向量模型使用非私人中文样本测得首次加载并查询 164.64 ms，热查询 2.60 ms，均为 512 维。计时不包含数据库查询或模型回答。查询运行及排队总数上限为 8，满载、取消、超时和槽位释放均有定向测试。
- 使用项目 PostgreSQL、本机 Embedding 和真实 MiMo，对非私人中文 Markdown 样本验证过资料支持的回答、证据不足、一般知识、两份资料冲突和连续追问，第二轮均得到预期结果，耗时约 5～22 秒。此前一次格式错误已复现为模型用代码围栏包裹 JSON，修复后回放该响应成功，并以受控仓储和非私人样本在线调用 3 次均成功。脱敏样本输出保存在项目 `.cache/c-batch-live-provider-output.jsonl`。
- 文字和桌面语音协议测试验证使用同一范围及问答服务，语音只朗读正文，屏幕保留出处。该测试使用受控转写和音频，不代表真实麦克风或扬声器验收。
- 资料范围切换 A→B→A、迟到答案隔离、同范围追问和学习主题修改通过 Flutter 集成测试。当前范围没有历史且用户使用「它为什么成立」等无明确对象的指代时，系统先要求澄清。
- Chrome 移动视口使用受控 API 验证 390×844 的选资料、两轮提问、文字出处和刷新恢复，原写入租约到期后可继续追问，844×390 可操作。截图和请求证据保存在 `.cache/c-mobile-answer.png`、`.cache/c-mobile-landscape.png` 和 `.cache/c-mobile-requests.json`。这一结果使用模拟 API。
- 四格式样本在实际 PostgreSQL 和本机向量模型中验证了来源位置、改名、章节过滤与重新读取。PDF 提取文字的空行不能可靠代表原文件的视觉段落，PDF 出处使用物理页序和解析文本块，供用户核对原文。
- Flutter 全量测试 129 项通过，静态分析和 Web 构建通过。真实 MiMo 和浏览器体验按各自记录核对。
- 验证命令包括 `python -m pytest digital-backend/tests -q -p no:cacheprovider --basetemp=.cache/tmp/c-resume-final`、`ruff check digital-backend`、`ruff format --check digital-backend/app digital-backend/tests`、`scripts/flutter.ps1 test`、`scripts/flutter.ps1 analyze`、`scripts/flutter.ps1 build web --no-web-resources-cdn --dart-define=API_URL=http://127.0.0.1:8001` 和 `openspec validate add-document-question-answering --type change --strict`。Flutter 命令在 `digital-client` 目录通过 `../scripts/flutter.ps1` 运行。PDF 出处调整后又定向执行后端 31 项和 Flutter 界面 8 项，均通过。
- A/B 既有真实录放音验收按 [会话与资料管理验收记录](conversation-and-document-management.md) 单独跟踪。
