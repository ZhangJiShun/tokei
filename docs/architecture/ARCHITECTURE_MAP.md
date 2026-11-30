# Tokei 架构地图（Architecture Map）

> 维护于隔离分支 `arch/entropy-reduction`，每完成一个阶段同步更新。
> 初始基线：`glass-redesign` @ `45865cd`（上游 `merge-base` = `v1.0.56`）。

## 1. 仓库定位与双区边界（ADR-001）

Tokei 是 `cclank/tokei` 的个人 macOS 重构分支（macOS 13+，SwiftPM / Command Line Tools 无 Xcode）。

- **Zone A · 本地主导层（深度治理区，0 上游合并冲突）**
  - Swift 本地业务与界面（约 61 个文件，~24K LOC）：`PanelView+*.swift`、10 个 `Skin*.swift`、`MenuBar*`、`ToolActivity`、`ActivityWatcher`、`AccountQuota*`、`AccountSync`、`ClaudeAccounts`、`ClaudeCacheWatcher`、`AutoWake*`、`CodexWake*`、`CodexReset*`、`Brightness*`、`MonitorBrightness`、`MonitorKeyControl`、`MainDisplay`、`DisplayLayoutLogic`、`KeyboardLock`、`WipeScreen*`、`Motion`、`Disclosure`、`PanelWindow`、`PageShareImage`、`OverviewComponents`、`QuotaDial`、`QuotaPace`、`ArcToolCarousel`、`StatusHoverCard`、`MiniPanel`、`QuotaFeatures`、`QuotaAlertPolicy`、`RefreshPolicy`、`StoreGate`、`LedgerBackup`、`JSONIntegrity`、`SettingsDirectory`。
  - 深度分叉的界面壳层（7 个文件，冲突取本地）：`main.swift`、`PanelView.swift`、`Design.swift`、`DashboardView.swift`、`QuotaHistoryView.swift`、`ProjectTrailView.swift`、`WrappedView.swift`。
  - 新增编译器强制核心库：`Tokei/Sources/TokeiCore/`（Wave 7 随边界稳定逐步迁入纯本地、零 SwiftUI 模块）。
- **Zone B · 上游同步边界层（路径稳定，边界内降熵）**
  - 单文件采集器：`usage.30s.py`（23,685 行，5 重分发/测试硬契约）。
  - 上游共有 Swift 核心（~14 个文件）：`Model.swift`、`DataLoader.swift`、`SyncManager.swift`、`UsageSummaryBuilder.swift`、`QuotaDetail.swift`、`QuotaHistoryStore.swift`、`QuotaHistoryProjection.swift`、`Updater.swift`、`ProviderCredentialStore.swift`、`DoubaoWorkQuotaBridge.swift`、`GrokBotHelperManager.swift`、`UsageShareImage.swift`、`UsageCardOrdering.swift`、`UsageEmptyState.swift`、`SubscriptionQuotaState.swift`、`ActivityReporter.swift`、`LoginItemManager.swift`、`L10n.swift`。

## 2. 初始基线度量（2026-11-30）

| 维度 | 基线值 | 目标值 |
|---|---:|---:|
| Swift 文件双向循环依赖 | **17 对 / 3 个 SCC（最大 28 文件）** | **0 对 / 0 个 SCC（自动化守卫）** |
| `main.swift` 行数 / 扇出 | 1,984 行 / 46 文件 | < 250 行（极薄启动装配） |
| `PanelView` 存储属性 | ~115 个（73 `@AppStorage` + 28 `*ModelsOpen` + 6 `static var`） | 去 `static var` 传参，28 布尔归并，偏好对象化 |
| 工具配色定义点 | 10 处（2 处已漂移） | 1 处权威来源（`ToolRegistry`） |
| Token 汇总口径计算点 | 4 处（7 个工具漂移） | 1 处权威来源 |
| Claude 额度过期实现点 | 5 处（30m / 2h 漂移） | 1 处权威来源 |
| `Process()` 启动模式 | 15 处 / 6 种风格（7 处无超时） | 统一 `SubprocessRunner`（全量带超时） |
| Swift 测试总耗时 | **252.0 秒**（48 模块，51 次冷 `swiftc`） | < 45 秒冷态 / < 10 秒热缓存 |
| 多语言词表维护负担 | 4 份词表（3,850+ 行，缺 171 条） | 仅中文直出（0 外部词表，兼容 `L()` 接口） |
| 自动化架构守卫覆盖 | 无依赖环/单向层/`dlsym`/全仓字体守卫 | 纳入 `unittest` 全自动拦截 |

## 3. 目标分层拓扑

```
Tokei (App 装配: main / AppDelegate / AppShotHarness)
  └── 表现层 (Panels / ToolCards / Settings / Dashboard / QuotaHistory / Accounts / MenuBar / Design / Skins)
        └── 领域与核心层 (TokeiCore: ToolRegistry / AppPreferences / TokeiPaths / QuotaPolicy / WakeSchedulerRuntime / SubprocessRunner / AtomicFileStore / FSEventWatcher / SystemEventTap / TokeiLog / 纯算法)
              └── 上游契约层 (Model / DataLoader / SyncManager / UsageSummaryBuilder / ...)
                    └── Python 单文件采集器 (usage.30s.py)
```
