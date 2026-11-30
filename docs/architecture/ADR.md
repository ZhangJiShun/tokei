# 架构决策记录（ADR）

## ADR-001：双区治理（上游契约隔离 + 本地核心深度演进）
- **状态**：已确认（2026-11-30）
- **背景**：Tokei 是 `cclank/tokei` 的个人重构 fork，`usage.30s.py` 受限于 Linux 单文件 `curl`、`CollectorScriptInstaller`、`package.sh`、`DataLoader` 动态导入、81 个测试对 442 个私有符号的引用及持续 `git merge upstream/main`。
- **决策**：
  1. 保留 `usage.30s.py` 单文件形态及上游共有 Swift 核心文件的路径，不做破坏 3-way merge 的拆文件或重命名。
  2. 本地主导层（~61 个本地 Swift 文件及深度分叉视图层）按 Day-1 理想架构深度解耦与归一。
  3. 采集器内部仅做低冲突、高收益的收口（统一配置读、原子写+`fsync`、`_USER_DIR`、修明确统计缺陷与脚本漂移），并保持 `_load_tokei_config` 等跨语言入口兼容。
- **后果**：后续 `git merge upstream/main` 冲突面可控；同时本地层实现 0 循环依赖、高内聚、可并行开发。

## ADR-002：拆出 `TokeiCore` SwiftPM 库目标与共享高速测试底座
- **状态**：已确认（2026-11-30）
- **背景**：全部 90 个 Swift 文件平铺在单个 `.executableTarget(name: "Tokei")` 中，导致无法在编译期强制依赖方向；且 48 个 Python 测试各自冷启动 `swiftc` 重建系统模块缓存，耗时 252 秒。
- **决策**：
  1. 先抽出 `tests/_swift_harness.py` 提供持久化模块缓存与内容哈希二进制缓存，将 Swift 测试耗时压低一个数量级。
  2. 将纯本地、零 SwiftUI 的核心领域模型、注册表与基础设施迁入 `Tokei/Sources/TokeiCore/` 独立 SwiftPM 库目标，由编译器强制单向依赖。
  3. 在无 Xcode（仅 Command Line Tools）约束下继续使用 Python `unittest` + `_swift_harness.py` 驱动原生 Swift 校验程序。

## ADR-003：仅保留中文界面，移除非中文多语言词表
- **状态**：已确认（2026-11-30，用户明确决定“只需要中文语言，其他不需要”）
- **背景**：`Tokei/Localization/{en,fr,ja,ko}.lproj` 共维护 3,850+ 行词表，其中 fr/ja/ko 滞后 171 条且每次合并上游都造成大面积词表冲突。
- **决策**：
  1. 保留 `L(_ key: String, _ args: CVarArg...) -> String` 及 `L10n.data(_:)` 公开签名，使上游代码无需修改即可零冲突编译；实现精简为纯中文直出 + 安全的 `%@` / `%N$@` / `%%` 格式化。
  2. 删除 `Tokei/Localization/` 下 `en/fr/ja/ko` 词表文件，移除设置页的语言切换控件与 `package.sh` / `dev-install.sh` 的 `.lproj` 拷贝逻辑。
  3. `test_localization.py` 转为守卫 `L()` 格式化行为、占位符一致性与禁止残留多余 `.lproj`。
  4. 后续同步上游遇到 `Tokei/Localization/*.lproj` 冲突时直接删除即可（同 `windows/` 原则）。

## ADR-004：四大单一权威来源（SSOT）
- **状态**：已确认（2026-11-30）
- **决策**：建立 `ToolRegistry`（工具元数据/配色/ID/Token 口径）、`AppPreferences`（强类型 UserDefaults 键与默认值）、`TokeiPaths`（`~/.tokei/` 与 `Application Support/Tokei/` 路径）、`QuotaPolicy`（过期判定与告警/色阶规则），淘汰全部散落平行定义。

## ADR-005：可执行的架构守卫（Enforceable Architecture）
- **状态**：已确认（2026-11-30）
- **决策**：新增 `tests/test_architecture_boundaries.py` 并扩展现有护栏测试，机器强制校验 0 文件循环依赖、禁止跨层反向依赖、禁止新增 `NSApp.delegate as? AppDelegate`、禁止视图 `body` 同步磁盘 I/O、禁止 `MonitorBrightness` 使用 `@_silgen_name`、全仓字体与动效约束、脚本与采集器 schema 一致性。
