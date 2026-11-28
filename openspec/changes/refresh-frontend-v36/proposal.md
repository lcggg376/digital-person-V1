## Why

V3.6 统一演播台、知识库与运行体检的布局。当前页面仍沿用偏暗的全身舞台，原文查找和回合诊断缺少独立入口。

## What Changes

- 改用浅蓝色板和日间书房，人物默认显示完整身高的上半段。
- 左栏从已保存的学习记录读取进度与计划，右栏提供出处、本轮状态、摘要和对话记录。
- 知识库提供确认版本范围后的原文检索与已有上传流程共用的拖放入口。
- 运行体检提供近七天本地回合、服务端诊断与按回合查看已采集步骤。

## Capabilities

### New Capabilities

- `runtime-diagnostics` 接入只读回合诊断、工具统计与 Token 覆盖率。

### Modified Capabilities

- `demo-avatar-stage` 更新人物默认取景、字幕衔接和响应式工作区。
- `document-library` 增加原文检索及桌面拖放入口。

## Impact

影响 Flutter Web、Live2D Web 渲染器初始化脚本、知识库检索路由和 Agent 诊断链路。独立检索运行现有本地索引，服务端诊断使用 PostgreSQL。
