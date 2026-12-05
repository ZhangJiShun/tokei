# Tokei 架构地图（Architecture Map）

> 架构治理分支：`arch/entropy-reduction`（起点：`glass-redesign` @ `45865cd`，上游 `merge-base` = `v1.0.56`）。
> 最后更新：2026-11-30（Waves 0–8 收敛后现状）。

## 1. 仓库定位与双区边界（ADR-001）

Tokei 是 `cclank/tokei` 的个人 macOS 重构分支（macOS 13+，SwiftPM / Command Line Tools 无 Xcode）。

- **Zone A · 本地主导层（深度治理区，0 上游合并冲突）**
  - **独立核心库 `Tokei/Sources/TokeiCore/`**（15 个纯 Foundation 文件，SwiftPM 编译器强制零 UI 依赖）：
    - 四大领域单一真相源：`TokeiPaths.swift`、`AppPreferences.swift`、`ToolRegistry.swift`、`QuotaPolicy.swift`
    - 统一基础设施原语：`SubprocessRunner.swift`（含 `CryptoDigest`）、`AtomicFileStore.swift`（含 `TokeiLog`）、`FSEventWatcher.swift`
    - 纯算法与协议逻辑：`AccountQuotaLogic.swift`、`WakeCore.swift`、`AutoWakeCore.swift`、`ClaudeDesktopSwitcher.swift`、`CodexWakeCore.swift`、`BrightnessLogic.swift`、`DisplayLayoutLogic.swift`、`WipeScreenGuard.swift`
  - **本地应用与表现层 `Tokei/Sources/Tokei/`**：
    - 入口与生命周期：`main.swift`（115 行）、`AppDelegate.swift`、`AppStore.swift`、`AppShotHarness.swift`、`TokeiCoreImports.swift`
    - 设计系统三层无环：`Theme.swift` ← `LiquidGlass.swift` ← `Design.swift`、`Motion.swift`、`Disclosure.swift`、`ChartHoverLayer.swift`（图表悬停层，滚动时不重建）、10 个 `Skin*.swift`
    - 页面与组件：`PanelView.swift`、`PanelView+{ToolCards,Tools,Settings,Actions}.swift`、`OverviewComponents.swift`、`ToolIcons.swift`、`QuotaDial.swift`、`QuotaDialModel.swift`、`QuotaPace.swift`、`AccountsPageView.swift`、`AccountCardPrimitives.swift`、`AccountQuotaCards.swift`、`AccountSync.swift`、`WakeSectionView.swift`、`DashboardView.swift`、`DashboardModels.swift`、`DashboardRepository.swift`、`DashboardAggregator.swift`、`WrappedView.swift`、`ProjectTrailView.swift`、`QuotaHistory*.swift`
    - 运行时与硬件：`MenuBar{Dynamic,Idle,Quota}.swift`、`ToolActivity.swift`、`ActivityWatcher.swift`、`ClaudeCacheWatcher.swift`、`WakeSchedulerRuntime.swift`、`WakeOrchestrator.swift`、`ClaudeWakeProvider.swift`、`CodexWakeProvider.swift`、`SyncSetupService.swift`、`SystemEventTap.swift`、`FullscreenCoverWindow.swift`、`ImageExport.swift`、`MonitorBrightness.swift`、`MonitorKeyControl.swift`、`MainDisplay.swift`、`KeyboardLock.swift`、`WipeScreen.swift`、`KeepAwake.swift`、`PanelWindow.swift`、`PanelPlacement.swift`、`StatusHoverCard.swift`、`MiniPanel.swift`、`Reset{Feed,Monitor,AnnouncementView}.swift`、`AIHotClient.swift`（AIHOT 公开接口的匿名安全请求，重置提醒与资讯共用）、`News{Feed,Store,PageView}.swift`（资讯页）、`BrightnessPopover.swift`、`UsageMetrics.swift`
- **Zone B · 上游同步边界层（路径稳定，边界内降熵）**
  - 单文件采集器：`usage.30s.py`（统一 `_USER_DIR`/`_user_dir()`、`_tokei_config()`、`_atomic_write_json` 补 `0o600` + `fsync`、`_read_cached_provider_quota` 去重，修复 `prime_agent` 双计与 `hours` 越界）
  - 上游共有 Swift 文件：`Model.swift`、`DataLoader.swift`、`SyncManager.swift`、`UsageSummaryBuilder.swift`、`QuotaDetail.swift`、`QuotaHistoryStore.swift`、`QuotaHistoryProjection.swift`、`Updater.swift`、`ProviderCredentialStore.swift`、`DoubaoWorkQuotaBridge.swift`、`GrokBotHelperManager.swift`、`UsageShareImage.swift`、`UsageCardOrdering.swift`、`UsageEmptyState.swift`、`SubscriptionQuotaState.swift`、`ActivityReporter.swift`、`LoginItemManager.swift`、`L10n.swift`（纯中文直出）

## 2. 治理前后架构度量对照

| 维度 | 治理前基线 | 治理后现状 | 固化方式 |
|---|---:|---:|---|
| Swift 文件双向循环依赖 | **17 对 / 3 个 SCC（最大 28 文件）** | **0 对 / 0 个 SCC（严格无环 DAG）** | `test_architecture_boundaries.py` |
| 独立零 UI 核心库 `TokeiCore` | 0 文件（90 文件全平铺） | **13 个纯 Foundation 模块** | `Package.swift` 编译器强制 + 守卫 |
| `main.swift` 行数 / 反向引用 | 1,984 行 / 46 文件扇出 | **115 行 / 0 个反向依赖** | `test_architecture_boundaries.py` |
| `NSApp.delegate as? AppDelegate` | 14 处全局服务定位器 | **0 处（显式回调注入）** | `test_architecture_boundaries.py` |
| `PanelView` 模型展开布尔状态 | 27 个重复 `@State Bool` | **1 个 `openModelSections: Set<String>`** | 单一状态容器 |
| 工具配色 / Token 口径 / 过期判定 | 10 处配色、4 处汇总、5 处过期（多处漂移） | **各自唯一权威源（4 大 SSOT + `UsageMetrics`）** | `test_ssot_invariants.py` |
| 子进程 / FSEvents / CGEventTap / 遮罩 / 日志 | 6 种 `Process` 写法、多套重复原语、3 处缺 `deinit` | **统一 5 套标准原语，全部补齐生命周期清理** | `test_infra_concurrency.py` + 边界守卫 |
| 多语言词表维护负担 | 4 份 `.lproj`（~3,850 行，缺 171 条） | **0 外部词表（纯中文 `L()` 兼容透传）** | `test_localization.py` |
| Swift 测试热缓存总耗时 | 252.0 秒（51 次冷 `swiftc`） | **~132 秒全量 / 0.15 秒单测** | `tests/_swift_harness.py` |
| 自动化守卫与契约覆盖 | 1,175 tests | **1,190+ tests（全自动边界/SSOT/并发/跨语言守卫）** | `python3 -m unittest discover -s tests` |

## 3. 实际分层依赖拓扑（单向无环）

```
Tokei App 装配层 (main / AppDelegate / AppShotHarness)
  └── 表现层 (PanelView+* / OverviewComponents / DashboardView / QuotaHistoryView / AccountsPageView / MenuBar* / Skins / Theme←LiquidGlass←Design / Motion / Disclosure)
        └── 应用服务与上游契约层 (AppStore / DataLoader / SyncManager / Model / UsageMetrics / WakeSchedulerRuntime / SyncSetupService / DashboardRepository / DashboardAggregator / SystemEventTap / FullscreenCoverWindow / ImageExport)
              └── 独立零 UI 核心库 TokeiCore (TokeiPaths / AppPreferences / ToolRegistry / QuotaPolicy / SubprocessRunner / AtomicFileStore / FSEventWatcher / 纯领域与协议算法)
                    └── Python 单文件采集器 (usage.30s.py) & 运维脚本 (scripts/)
```
