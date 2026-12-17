# Tool（个人公开工具合集）项目交接

> 最后更新：2026-12-17 CST
> 交接状态：ready（原 `CaiQingsong8/Personal` 已重命名为公开仓库 `CaiQingsong8/Tool`，迁入 `touch-bar-super-version` 与通用 `git-hooks`；原公司用 `mcp-servers` 与 `db_query.py` 已迁入私有仓 `Work/Aohua`）

## 仓库定位

- 代码仓库：`CaiQingsong8/Tool`（PUBLIC · `main`，原 `CaiQingsong8/Personal` 改名而来，保留全部历史标签）
- 本地路径：`/Users/apple/Qingsong/Work/Tool`
- 历史发布基线：`v1.6.13`（历史标签 `v1.6.0`–`v1.6.13` 保留）
- 桌面清单版本：`1.6.15`（build `33`），详细交接：[`桌面清单/HANDOFF.md`](桌面清单/HANDOFF.md)
- Touch Bar 歌词：[`touch-bar-super-version/README.md`](touch-bar-super-version/README.md)（本机部署 `/Applications/TouchBarLyrics.app`）

## 当前状态与已验证基线

- 已完成 `1.6.14`（build `32`）事项联动 Google Tasks Webhook 开发（`GoogleTasksWebhookService.swift`、`Models.swift`、`AppStore.swift`、`MonthView.swift`、`TaskListView.swift`、`RootView.swift`、`DeskFlowApp.swift`、`build.sh`）。
- 隔离测试 `SelfTest.swift`、`tests/CalendarSemanticsTests.swift`、`tests/TaskLunchMigrationTests.swift` 及 `./build.sh` Universal 2 构建校验全部通过，未触碰真实用户数据。
- 详细功能清单与近期迭代记录见 [`桌面清单/HANDOFF.md`](桌面清单/HANDOFF.md) 与 [`桌面清单/桌面清单-使用说明.md`](桌面清单/桌面清单-使用说明.md)。

## 外部依赖与未验证项

- 真实 iCloud / EventKit 授权弹窗、Mac 日历互传、Mac 提醒事项双向同步与删除传播。
- 本地定时事项与番茄钟真实系统通知、凌晨 `01:00` 自动切回今日及睡眠唤醒补切。
- 配偶 macOS 13 实机安装与旧版提醒事项授权链路实测。

## 重要约束

- 保留既有 Git 时间线与历史标签，不覆盖远端历史。
- 真实数据位于 `~/Library/Application Support/DeskFlow`，升级或测试时不得删除；自动化测试必须通过 `DESKFLOW_DATA_DIR` 指向临时目录。
- Mac 日历日程、本地清单任务（单向同步日历）与提醒事项（双向同步提醒列表）保持独立模型、同步服务、标识与删除队列。
