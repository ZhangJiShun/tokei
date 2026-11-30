# Tokei 架构治理进度与任务池

> 工作树：`/Users/jason/worktrees/Tokei-arch-governance`（分支：`arch/entropy-reduction`，起点：`45865cd`）

## 基线记录（2026-11-30）
- 纯 Python 测试（88 模块）：`1,035 passed, 8 skipped`（34.5s）
- Swift 集成测试（48 模块）：`140 passed, 2 skipped`（252.0s）
- 总计：`1,175 passed, 10 skipped`（286.5s）
- Swift 文件循环依赖：17 对双向依赖，3 个强连通分量（28 文件 + 2 文件 + 2 文件）
- 已清理历史遗留：4 个旧 worktree（~1.45 GB）与 5 个废弃分支

## 阶段进度总表

| 阶段 | 状态 | 提交 | 关键变化与实测结果 |
|---|---|---|---|
| Wave 0 · 档案与高速测试底座 | 已完成 | `71fc02a` | 建立 `docs/architecture/`；46 个 Swift 测试迁至 `tests/_swift_harness.py`（净删 420 行样板），热缓存 252s → 131.7s（单测 0.15s），1,175 测试全绿 |
| Wave 1 · 斩断循环依赖与拆 `main.swift` | 已完成 | `5f20de7` | 17 对双向依赖与 28 文件强连通分量全部清零；`main.swift` 1,984 → 115 行（拆出 `AppStore`/`AppDelegate`/`AppShotHarness`）；抽出 `DashboardModels`/`DashboardRepository`/`ToolIcons`/`QuotaDialModel`/`AccountCardPrimitives`/`AccountsPageView`；删 4 套假 `DailyCost`/`WrappedData` 测试桩和假 `AppDelegate` 桩；新增 `tests/test_architecture_boundaries.py` 永久锁死 DAG |
| Wave 2 · 四大 SSOT 与漂移 Bug 根治 | 已完成 | `5b7e197` | 落地 `TokeiPaths`/`AppPreferences`/`ToolRegistry`/`QuotaPolicy`/`UsageMetrics` 五个零 UI 真相源，迁移全仓配色/路径/偏好/聚合与 `Fmt`，修复 `workbuddy_ai` 别名失配、`kimicode`/`workbuddy` 色值漂移、`DashboardView` 漏计 `prime_agent` 与误算 `copilot`、3 个 Antigravity 死提醒开关、`heatColors` 冻结、`AutoWake`/`CodexWake` 通配刷新定时器抖动；新增 `tests/test_ssot_invariants.py`（1,180 测试全绿） |
| Wave 3 · 基础设施归一与并发清零 | 已完成 | `283abfb` | 落地 `SubprocessRunner`/`CryptoDigest`、`AtomicFileStore`/`TokeiLog`、`FSEventWatcher`、`SystemEventTap`、`FullscreenCoverWindow`；修复 `AppDelegate.autoFetchPricing` ObjC 崩溃隐患、`ClaudeCacheWatcher`/`WipeScreen`/`MonitorKeyControl` 缺 `deinit`、`SyncManager` 线程竞争与 4 处重复开关写入、`QuotaHistoryStore` 刷盘/重读竞态及单测偶发抖动、`GrokBotQuotaBridge` 全局钥匙串竞态、`KeepAwake` 断言状态检查与 `.common` 定时器、`.command` 单引号转义；新增 `tests/test_infra_concurrency.py` 与架构守卫（1,182 测试全绿） |
| Wave 4 · 合并平行栈与中文唯一化 | 已完成 | `49842d6` | 落地 `WakeSchedulerRuntime`（统一双唤醒栈活动探针、定时、离线安全通知、登录脚本）与 `ImageExport`（消除 TIFF→PNG 冗余中转）；合并双唤醒卡片共享控件；删除 7 个零引用死 UI 符号与 `Shot.loadUsage()` 透传；按产品决策删除 4 份 `.lproj`（~3,850 行），`L10n.swift` 收敛为纯中文透传，移除设置语言项与打包 `.lproj` 复制（1,178 测试全绿） |
| Wave 5 · `TokeiCore` 与巨型视图瘦身 | 已完成 | `47865b9` | 拆出独立 SwiftPM 零 UI 库目标 `TokeiCore`（13 个本地核心模块，编译器强制单向依赖）；按无环三层拆 `Design.swift` → `Theme.swift` + `LiquidGlass.swift` + `Design.swift`；抽出 `SyncSetupService.swift`（522 行同步脚本）与纯逻辑 `DashboardAggregator.swift`（350 行）；合并 `PanelView` 27 个模型展开布尔状态为 `openModelSections`；删 `PanelView+ToolCards` 重复 `FlowLayout`；修复诊断漏传 `--no-sync-snapshot`、`ArcToolCarousel`/`WrappedView` 动效管控与两个编译器警告（1,179 测试全绿） |
| Wave 6 · Python 采集器与脚本边界内治理 | 已完成 | `e7bc08f` | `_atomic_write_json` 补 `0o600` + `fsync` 并被 `_save_quota_anchors` 复用；合并 `_cached_provider_quota`/`_latest_cached_provider_quota` 为单一 `_read_cached_provider_quota`；配置读统一到 `_tokei_config()`、全仓后置 `.tokei` 路径统一到 `_USER_DIR`/`_user_dir()`；修复 `build_daily_costs` 中 `prime_agent` 与账本双计 Bug 及 `build_wrapped` 越界 `hours` 崩溃隐患；`DataLoader` 剥离 `_` 字段前记录 `_errors` 到 `TokeiLog`；补齐 `scripts/ledger_check.py` 与 `_validate_ledger` schema 一致性并新增 `tests/test_collector_contracts.py`（1,186 测试全绿） |
| Wave 7 · 构建/打包/文档卫生 | 已完成 | `6b8c5e8` | 移除 `scripts/publish-public.sh` 失效的 `Tokei/Localization`；`scripts/sync-claude-sessions` 与 `AccountSync.swift` 清除个人 `~/.agents/` 路径并迁入 `TokeiPaths.claudeSessionsBackupDir`（`~/.tokei/backups/claude-code-sessions`）；修复 `scripts/render_review_matrix.py` 拆文件后失效的守卫与语言矩阵；`AppShotHarness` 复用 `ImageExport`；同步更新 `AGENTS.md`（保留 `CLAUDE.md` 软链接）、`CONTEXT.md`、`docs/architecture/ARCHITECTURE_MAP.md`（1,186 测试全绿） |
| Wave 8 · 架构守卫固化与终验合入 | 已完成 | Wave 8 | `test_architecture_boundaries.py` 新增 7 条机械守卫（`dlsym` 防回归、macOS 13 API 禁令、`0o700` 权限守卫、`APP_PATHS` 存在性、禁止交付个人 `.agents/` 路径、全仓 Shell `bash -n` 语法检查、`CLAUDE.md` 软链接守卫）；`test_panel_typography.py` 升级为全仓自动覆盖（仅豁免 5 个非面板文件）；完成 `swift build -c release`、离屏 `--shot` 多页深浅色视觉核查与 1,193 条全量测试 |

## Deletion Test 记录

- **Wave 0**：删除 46 个测试文件中重复的 `swiftc` 临时目录编译样板（净删 420 行），收敛到单一 `tests/_swift_harness.py`。
- **Wave 1**：删除 14 处 `NSApp.delegate as? AppDelegate` 全局服务定位器、5 个挂在 `AppDelegate` 的重复色值常量、4 个 Swift 测试里的假 `DailyCost`/`WrappedData` 桩、1 个假 `AppDelegate` 桩；补齐 `KeepAwake` / `KeyboardLock` 的 `deinit` 资源释放。
- **Wave 2**：删除 6 处重复工具色值 `switch` 表、60 行手写 27 工具状态栏累加逻辑、`MenuBarQuotaSource.activityTool` 重复映射、`AutoWakeCardBlock`/`CodexWakeCardBlock` 重复 `resetText(_:)`、`DashboardView.firstDayString` 重复日期格式器、`AppStore` 3 处临时 `DateFormatter()` 以及各文件散落的 `~/.tokei/` 路径拼接与过期 TTL 常量。
- **Wave 3**：删除 9 处手写 `Process()`/管道读取样板、2 处重复 `FSEventStreamCreate` + `realpath`、3 处重复 `CGEvent.tapCreate`、2 处重复全屏 `NSPanel` 遮罩、2 处重复 200 KB 轮转日志器、4 处拷贝粘贴的 `SyncManager.set*Enabled` 写入逻辑，并用 `tests/test_architecture_boundaries.py` 永久禁止回流。
- **Wave 4**：删除 `Tokei/Localization/{en,fr,ja,ko}.lproj`（约 3,850 行词表）及设置语言切换入口、`L10n.swift` 正则查表引擎、7 个零引用 UI 符号（`DisclosureSection`、`OverviewSectionTitle`、`ToggleChip`、`LiquidTint`、`settingsQuotaNote`、`settingsStackedValue`、`DashboardView.runScript`）、`Shot.loadUsage()` 转发别名、双自动唤醒管理器重复的活动探针/定时/通知/脚本写入、4 处重复 TIFF→PNG 编码逻辑。
- **Wave 5**：删除 `PanelView` 27 个重复的 `*ModelsOpen` 状态字段与 `PanelView+ToolCards` 重复的 `FlowLayout` 布局实现；把 `Design.swift`、`PanelView+Actions.swift`、`DashboardView.swift` 按真实依赖方向无环拆解，并用 `TokeiCore` 独立 SwiftPM 目标从编译层彻底锁死核心零 UI 边界。
- **Wave 6**：删除 `_latest_cached_provider_quota` 重复缓存判定体、`_save_quota_anchors` 重复临时文件写入逻辑、2 处手写 `config.json` 重复解析与 10 处散落 `os.path.join(HOME, ".tokei", ...)`；补齐 `scripts/ledger_check.py` 与采集器校验口径并落盘跨语言契约测试 `tests/test_collector_contracts.py`。
- **Wave 7**：删除 `scripts/publish-public.sh` 中已废弃的 `Tokei/Localization` 路径、`scripts/sync-claude-sessions` 与 `AccountSync.swift` 里的个人 `~/.agents/` 硬编码路径、`AppShotHarness.swift` 中重复的 `NSBitmapImageRep` PNG 编码，并修复 `scripts/render_review_matrix.py` 失效的守卫检查与旧多语言配置。
- **Wave 8**：将 `test_panel_typography.py` 从易漏文件的手工白名单升级为全仓自动扫描（仅豁免 5 个非面板文件），并在 `test_architecture_boundaries.py` 固化 13 项可执行架构守卫，实现全仓零死角防回归。
