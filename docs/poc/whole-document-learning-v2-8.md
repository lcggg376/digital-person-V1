# 整份资料学习 V2.8 验收记录

本次变更从 `34de387` 的旧阶段学习和整份资料原型出发。用户确认新版摘要、规划、出题、评分及复习建议都使用 DeepSeek，并授权向该服务发送固定自编样本。真实出题使用两份自编业务资料，真实判分使用《新客户资料入驻试点》十条固定作答及事件，人工预期及理由已按 V2.8 §4.4 确认。 [业务样本与校准清单](../../scripts/fixtures/learning-v2-8) · [学习与教学 V2.8](../design/小七学习与教学方案_V2.8.md)

## 真实模型验收入口

```powershell
. .\scripts\dev-env.ps1
.\digital-backend\.venv\Scripts\python.exe .\scripts\probe-learning-v2-8.py fixtures
.\digital-backend\.venv\Scripts\python.exe .\scripts\probe-learning-v2-8.py generate
.\digital-backend\.venv\Scripts\python.exe .\scripts\probe-learning-v2-8.py calibrate
```

`generate` 走实际入库、主题登记及 DeepSeek 摘要、规划和整组发布。使用项目 PostgreSQL 的隔离测试 schema，将题型、来源及判定要点保存到 `.cache/learning-v2-8/generate.json`，并在 `.cache/learning-v2-8/question-review.md` 生成逐题复核表。评审需统计题型准确和必须理解的比例，门槛各为 `8 / 10`，并逐题检查业务或产品场景和真实出处。每个失败步骤最多额外重试两次，报告保留失败阶段和错误码。

`calibrate` 调用 DeepSeek，生成 `.cache/learning-v2-8/calibrate.json`。校准期望、理由和源段随样本清单保存，模型收到题目、作答、判定要点、原文和对应位置。两个跳题样本使用校准专用事件。总分母固定为十，无效输出与超时计为不一致。报告提供四类的分别统计，判分门槛为 `6 / 10`。若出现分歧，调整口径前先核对逐条记录。

DeepSeek 使用服务端 `DIGITAL_DEEPSEEK_API_KEY`，可用 `DIGITAL_DEEPSEEK_MODEL` 和 `DIGITAL_DEEPSEEK_BASE_URL` 指定服务。密钥保存在本地配置，出题报告和校准报告保留样本校验值及运行基线。 [DeepSeek JSON 模式](https://api-docs.deepseek.com/zh-cn/guides/json_mode/)

## 真实判分结果

`deepseek-flash` 与已锁定的 V2.8 人工标签一致 **10 / 10**，达到 `6 / 10` 门槛。答对 `3 / 3`、部分答对 `3 / 3`、答错 `2 / 2`、未作答 `2 / 2`。十条均有有效响应，无分歧。锁定样本和人工理由可逐条核对。 [判分样本](../../scripts/fixtures/learning-v2-8/calibration.json)

## 真实出题结果

`deepseek-flash` 在《新客户资料入驻试点》和《售后分流试点》分别发布五题，覆盖四种题型。十题的资料版本、原文块和逐字引文定位共 `10 / 10` 通过。售后样本的摘要有一次结构化结果无效，同一步骤重试后继续。早期试跑曾拒绝无法支持规划描述的引文和可直接复述原文的题组，复测采用补强后的原文覆盖和题目复核提示。

抽检初核为题型准确 `10 / 10`、必须理解 `8 / 10`、业务或产品视角 `10 / 10`。入驻第 2 题的候选动作和售后第 3 题的适用条件近似复述原文，按「必须理解」未通过记录。人工结论待逐题确认。锁定输出 `.cache/learning-v2-8/generate.json` 的 SHA-256 为 `26739dc43c7136c690850291bc59c8544a7b93ea186c68063db04c4125db7d49`，逐题原文、判定要点和初核理由位于同目录的 `question-review.md`。

## 回归结果

- 后端共 395 个用例，首次分组执行通过 392 个。其中两个用例遇到本地 PostgreSQL 连接超时，一个用例在变更合入过程中失败。使用最终代码复跑三个用例及 V2.8 整份学习主流程，四项均通过。
- Flutter 194 个测试全部通过，覆盖移动布局、建议播报失败后主动重播、独立题卡、待评原答恢复、知识库进度和旧记录。Flutter 静态分析、Web 构建、Ruff 和 OpenSpec 严格校验通过。
- 桌面 Chrome 和 Pixel 7 触屏视口分别跑通学习入口、建议播报失败与重播、当前题朗读、主动提交、刷新后待评恢复及重试反馈。浏览器在点击时授权 Web Audio，语音由本机预生成 WAV 提供，学习服务返回受控响应。移动实体设备的扬声器、麦克风和浏览器行为仍待实测。
