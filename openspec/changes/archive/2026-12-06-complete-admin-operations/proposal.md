## Why

在本机管理后台集中核对会话、学习、知识库、人格和运行状态，并提供有审计的运营操作。

## What Changes

- 在现有 React-admin 后台提供 15 个中文入口。长期记忆和心情分别提供入口。
- 增加题目作答、检索调试、学习计划、监控图表、人格预览及已确认重置。
- 管理写入统一带请求头，长任务在任务中心跟踪。

## Capabilities

### Modified Capabilities

- `admin-resource-management`：补齐资源页、管理写入和真实运行监控。

## Impact

同站 BFF 托管 `/admin` 构建产物，现有数据库、Worker、浏览器会话库负责各自数据。
