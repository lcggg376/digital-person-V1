# 工具初始化记录

日期：2026-11-18。

用户确认新增 GBrain、Graphify、no-mistakes、LJ 使用全局安装；Matt skills 和 gstack 复用现有用户级安装，OpenSpec 复用化学项目的既有 CLI。项目配置和运行数据留在本项目。

## 已验证

- OpenSpec 1.10.0 能读取项目；项目保留 6 个对应版本的技能入口，当前没有待实施变更。
- GitHub CLI 登录账号为 `lcggg376`；目标仓库 `lcggg376/digital-person` 可访问，5 个默认 triage 标签存在。
- GBrain 已初始化本地 PGLite，使用 conservative 模式、无 embedding、database-only，自动记忆关闭。真实记忆写入后，独立 CLI 进程与独立 MCP 连接均能读回项目约束。
- GBrain MCP 协议初始化、工具列表和 recall 均通过；Codex 重新加载后的原生调用尚未验证。
- Graphify 0.9.103 命令和 MCP 模块可用。
- no-mistakes v1.106.1 的门禁、数据库、后台进程和 Codex 可执行入口通过 doctor 检查；未执行推送或发布流水线。
- 全局新增 71 个 GBrain、7 个 LJ、1 个 no-mistakes 和 1 个 Graphify 技能入口；LJ Shell 脚本语法检查通过。
- 已有全局 gstack 的 browse 可执行文件可运行帮助命令。

GBrain 的共享内容发布与备份属于另外的可选配置，当前仅使用本地数据库记忆；未配置付费模型或自动采集。相关检查会提示尚未设置共享内容发布，这不阻止本地记忆使用。

## 清理

已删除本次创建的项目 `.tools/`、重复 gstack 源码及其安装状态、39 个 Matt 技能副本和 6 个多余 OpenSpec 入口。用户提供的 7 个 ZIP 及原有需求文档保留。

新安装程序已移至 `G:\AGI\.agent-tools`，全局技能位于 `C:\Users\86130\.codex\skills`。项目内不保留重复程序依赖。

## 后续安装注意事项

- 初始化新项目之前先检查已有工具的实际路径。用户级插件、项目技能入口与 CLI 程序是三种不同的安装对象；名为 `npm-global` 的目录本身不证明 CLI 是系统全局安装。
- GBrain 的 `GBRAIN_HOME` 是 `.gbrain` 的父目录；本项目将其设为项目根目录，避免重复嵌套。
- Windows MSYS 需要保持 `usr/bin` 目录结构；仅把 `sh.exe` 改名复制到任意 `bin` 目录会导致路径识别错误。
- 全局工具安装不代表每个项目都需要重装依赖。项目通常只创建配置与状态目录。
