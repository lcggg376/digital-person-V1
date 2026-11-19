# 技能与工具配置

项目目录：`G:\AGI\A-digital-person`。本目录中的 7 个 ZIP 是用户提供的原始安装包，保留不动。

| 工具包 | 安装方式 | 本项目配置 |
| --- | --- | --- |
| Matt skills | 复用用户级 `mattpocock-skills` 插件 | `docs/agents/`、`CLAUDE.md` |
| gstack | 复用 `C:\Users\86130\.codex\skills\gstack*` | 按任务调用；运行状态使用 `.gstack/` |
| OpenSpec | 复用化学项目已安装的 CLI 1.10.0 | `openspec/` 和 6 个 `.agents/skills/openspec-*` 入口 |
| GBrain 0.60.588.0 | 全局运行程序及 71 个用户级技能入口 | `.gbrain/`、`.codex/config.toml`；conservative、无 embedding、仅明确请求才记忆 |
| Graphify 0.9.103 | 全局 Python 环境及 `graphify` 技能 | 按需生成 `graphify-out/` |
| no-mistakes v1.106.1 | 全局程序及 `no-mistakes` 技能 | `.no-mistakes/` 和同名本地 Git remote |
| LJ v2.8.2 | 7 个用户级 `lj-*` 技能 | 按需创建 `.lj-skills/`，产出保存在当前项目 |

新增工具的共享运行目录是 `G:\AGI\.agent-tools`，技能入口在 `C:\Users\86130\.codex\skills`。用户 PATH 已登记共享程序目录；现有终端加载下列环境脚本即可使用：

```powershell
. .\scripts\dev-env.ps1
openspec list
gbrain engine status --json
graphify --version
no-mistakes doctor
gh repo view lcggg376/digital-person
```

OpenSpec 的既有 CLI 实体位于 `G:\AGI\A-ChemAI-mvp\.tools\npm-global\node_modules\@fission-ai\openspec`。共享命令入口引用它，未修改化学项目。移动该目录前需调整共享入口。

GitHub 任务仓库为 `lcggg376/digital-person`，已配置默认 triage 标签。本次初始化不提交或推送项目文件。

重新打开 Codex 聊天以加载新增的全局技能和项目 MCP。GBrain 的 CLI 写入/读回验证与新聊天中的原生 MCP 召回是两个独立检查；后者需在重新加载后验证。
