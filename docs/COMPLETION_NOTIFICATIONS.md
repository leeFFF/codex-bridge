# 任务完成通知（DSH 桌面）

服务端在任务完成时留下持久化通知记录，可由操作者显式启用，通过受控的私有管道交给外部通知 sidecar。该能力默认关闭：数据目录中没有 `notification-integration.json` 时，服务不会创建通知记录，也不会启动任何子进程。

## 行为

- 数据库迁移 `ServiceStoreSchema.createVersionThirtyOne`（v31）新增：
  - `bridge_service_notification_scopes`：允许通知的项目白名单。
  - `bridge_service_notification_outbox`：按 `(project_id, task_id)` 去重的待投递通知。
  - 触发器 `bridge_service_notification_on_completion`：在 `task.completed` 事件写入且任务状态为 `completed`、提供者为 `deepseek-harness-desktop`、任务号以 `tsk-` 开头时写入 outbox；范围外项目不捕获。
- 通知记录只有在接收方返回并确认后才删除；失败按 1–60 秒退避重试，服务重启后继续投递（持久化 outbox）。
- 投递方式为短生命周期的隔离子进程：`<python> -I -B <notification_ingest_stdio.py> --settings <dataRoot>/notification-settings.json --runtime-dir <dataRoot>/notification-runtime`，通知 JSON 经 stdin 写入，stdout 返回一条 ack。无新增监听端口、无共享密钥、无 shell。
- 接收方必须在提交自己的队列后才返回 ack；ack 丢失时源记录保留并会重试，接收方按 `event_id` 幂等去重。

## 启用

在服务数据目录放置 `notification-integration.json`（上限 16 KB）：

```json
{
  "project_ids": ["prj-xxxxxxxxxxxxxxxxxxxxxxxx"],
  "python_path": "C:\\path\\to\\python.exe",
  "receiver_path": "G:\\0_xpos4\\poc\\mcp-events\\notification-dev\\notification_ingest_stdio.py",
  "settings_path": "C:\\Users\\<user>\\AppData\\Local\\CodexBridgeService\\notification-settings.json",
  "runtime_path": "C:\\Users\\<user>\\AppData\\Local\\CodexBridgeService\\notification-runtime"
}
```

约束：

- `project_ids` 非空、最多 50 个、不重复，形如 `prj-…`，且这些项目必须已登记并允许读取。
- `settings_path` 必须位于数据目录根下且文件名为 `notification-settings.json`；其 `project_ids` 必须与清单完全一致。
- `runtime_path` 必须位于数据目录根下且目录名为 `notification-runtime`。
- `receiver_path` 文件名必须为 `notification_ingest_stdio.py`。所有路径须为规范化绝对路径、真实存在、不经过符号链接/重解析点。
- 修改清单或通知范围需要重启服务；启动时或任务准入前，存储层会按当前项目授权重新校验白名单。

示例 `notification-settings.json`：

```json
{"project_ids": ["prj-xxxxxxxxxxxxxxxxxxxxxxxx"]}
```

## 通知内容

```json
{
  "kind": "task.completed",
  "project_id": "prj-…",
  "task_id": "tsk-…",
  "provider_id": "deepseek-harness-desktop",
  "status": "completed",
  "completed_at": "2026-12-14T12:34:56.789Z"
}
```

接收方 ack 示例（`eventId` 为 `evt_` 加 32 位小写十六进制）：

```json
{"accepted": true, "eventId": "evt_0123456789abcdef0123456789abcdef", "project_id": "prj-…", "task_id": "tsk-…", "deduplicated": false, "enqueued": 1}
```

## 与 OpenAI Work 回调的配合

本仓库只负责生产持久化通知并投递到本地 sidecar。把通知转成签名 webhook 并发送到 OpenAI 平台的接收方可在 `G:\0_xpos4\poc\mcp-events` 的原型中看到（`notification-dev` 的 stdio 接收器 + `serve` 工作进程）。该链路目前只通过本地模拟验证，真实 OpenAI webhook 投递与 Work 唤醒尚未实测。

## 回滚

- 升级前备份 `service.sqlite`。v31 迁移不可被 v3.5.0 及更早版本读取；回退旧版二进制时需同时恢复升级前的数据库备份。
- 删除 `notification-integration.json` 并重启服务即可停止捕获与投递；已写入 outbox 的行会保留在数据库中，但不会再被投递。
- 旧 EXE、配置与数据备份的保留与替换步骤见部署说明。
