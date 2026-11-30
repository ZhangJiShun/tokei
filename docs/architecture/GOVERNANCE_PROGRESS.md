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
| Wave 0 · 档案与高速测试底座 | 已完成 | Wave 0 | 建立 `docs/architecture/`；46 个 Swift 测试迁至 `tests/_swift_harness.py`（净删 420 行样板），热缓存 252s → 131.7s（单测 0.15s），1,175 测试全绿 |
| Wave 1 · 斩断循环依赖与拆 `main.swift` | 进行中 | - | 0 双向依赖 / 0 SCC；拆分 `main.swift` |
| Wave 2 · 四大 SSOT 与漂移 Bug 根治 | 待办 | - | `ToolRegistry` / `AppPreferences` / `TokeiPaths` / `QuotaPolicy` / `Fmt` |
| Wave 3 · 基础设施归一与并发清零 | 待办 | - | `SubprocessRunner` / `AtomicFileStore` / `FSEventWatcher` / `SystemEventTap` / `TokeiLog` |
| Wave 4 · 合并平行栈与中文唯一化 | 待办 | - | `WakeSchedulerRuntime`、`ImageExport`、中文唯一化、清理死代码 |
| Wave 5 · `TokeiCore` 与巨型视图瘦身 | 待办 | - | 拆出 `TokeiCore`；瘦身 `PanelView*` / `DashboardView` / `Design`；零视图同步 I/O |
| Wave 6 · Python 采集器与脚本边界内治理 | 待办 | - | 统一 config / 原子写 / `_USER_DIR` / 透传 `_errors` / 修 `ledger_check` & `backfill` |
| Wave 7 · 构建/打包/文档卫生 | 待办 | - | `forkRevision` 进 `Info.plist`、清个人路径、同步 `AGENTS.md`/`CONTEXT.md`/`README.md` |
| Wave 8 · 架构守卫固化与终验合入 | 待办 | - | 全量护栏测试 + 离屏视觉回归 + 合回 `glass-redesign` + 装机 + 备份 `private` |

## Deletion Test 记录

（每轮删除的旧实现、重复模块与抽象层在此逐条登记）
