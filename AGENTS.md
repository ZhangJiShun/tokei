# Tokei（知度）项目规则

全局规则（`~/.agents/GLOBAL_RULES.md`）优先；本文件只补充这个项目特有的情况和约定，不豁免全局的「必须先问」。
开工前先读这份文件，再读 `CONTEXT.md`（术语表）和 `README.md`。

---

## 1. 项目是什么

macOS 菜单栏 AI 用量工具：**Python 采集器**（`usage.30s.py`，读各 AI 工具的本地会话日志和额度，输出 JSON）+ **SwiftUI/AppKit 界面**（`Tokei/`，只用 SwiftPM，不依赖 Xcode）。
最低系统 macOS 13（SwiftPM `platforms: [.macOS(.v13)]`），所以只能用 macOS 13 就有的 API（没有 `phaseAnimator`、`scrollTransition`、渐变插值动画等）。

这是 **`cclank/tokei`（作者 Lank）的 fork**，由 Jason 个人使用：**界面是整体重做的**，功能和采集器与上游保持同步。
上游 1.0.45 时约 413★、GitHub 上未声明许可证，所以不要公开分发带改动的安装包。

### 代码地图（`Tokei/Sources/Tokei/`）

| 文件 | 作用 |
|---|---|
| `main.swift` | `Store`（数据与刷新）、`AppDelegate`（菜单栏项、面板、定时器、动态显示接线）、离屏截图模式 `Shot` |
| `PanelView.swift` | 面板主体：标题栏、底部标签栏、总览、各工具详情块、设置页 |
| `PanelWindow.swift` / `PanelPlacement.swift` | 面板窗口（无边框 `NSPanel` + 窗口级毛玻璃）、定位、鼠标移开自动收起的状态机 |
| `Design.swift` | `Theme` 配色、卡片/分段控件/开关等基础控件 |
| `Motion.swift` | **全部动效的唯一出处**：曲线、卡片依次浮现、数字滚动、骨架屏 |
| `OverviewComponents.swift` | 面板背景（跟着工具变色的渐变 + 光斑）、总览头卡、工具列表、底部标签栏 |
| `QuotaDial.swift` / `QuotaPace.swift` | 额度表盘（同心环、刻度、配速竖线、工具切换）与配速计算（纯函数） |
| `MenuBarDynamic.swift` | 菜单栏「正在用某工具」：图标环 + 剩余 %、图标加载、`brandMark` |
| `MenuBarIdle.swift` / `MenuBarQuota.swift` | 菜单栏「空闲」：同一套环的静音版；数据层（额度来源、信息量、`MenuBarIdlePlan`） |
| `ToolActivity.swift` / `ActivityWatcher.swift` | 判断「正在用哪个工具」：会话日志文件事件（FSEvents）+ token 增量兜底、45 秒粘滞、启动时用日志 mtime 恢复 |
| `StatusHoverCard.swift` | 菜单栏项的悬停卡片（用全局鼠标移动监视，见 §4） |
| `DashboardView.swift` / `WrappedView.swift` / `ProjectTrailView.swift` / `QuotaHistory*.swift` | 数据页、回顾、项目页、额度页（周期卡、轨迹曲线、每天用量） |
| `Model.swift` / `DataLoader.swift` / `UsageSummaryBuilder.swift` / `SubscriptionQuotaState.swift` | 数据模型与汇总（多为上游文件，改动要克制） |
| `ActivityReporter.swift` / `Updater.swift` / `SyncManager.swift` | 匿名安装心跳、检查更新、多设备同步（上游文件，见 §5 禁止项） |

---

## 2. 界面演进（为什么是现在这个样子）

全部发生在 2026-09-30 ～ 10-01，决定都由用户在 HTML 效果图上逐步确认，**不要回退到旧方案**：

1. 旧版：深色强制 + 不透明深灰底（用户觉得「土」）→ 先做了苹果原生毛玻璃版，用户觉得和原版区别不大。
2. 要求「整体页面重构、功能不改」，并参考 CodexBar、ClaudeBar、Stats 等同类项目：共同规律是**先回答「会不会用完」**（配速）、有一个明确的主视觉。
3. 设计分三个维度让用户选：布局（表盘 / 配速 / 账本）× 皮肤 × 背景效果。**定稿：表盘 × 背景渐变（跟着当前工具变色）+ 动效开**。
4. 皮肤先定了「曜石」（香槟金），宽 640 → 用户嫌太宽改 440，设置页改为分组标签。后来**又改回「玻璃」，宽 380**，保留「切换不同 AI 的表盘，背景色跟着变」。
5. 菜单栏：新增**动态显示**（方案 B：图标环 + 剩余 %），图标统一用 LobeHub（MIT）。
6. 弹窗：NSPopover 换成无边框 NSPanel，顶边**贴着菜单栏**；顶角曾做过「外扩圆角」，玻璃皮肤下会露出残留，**已改为四角同一圆角 14pt**。
7. 删除 7 种旧的菜单栏图标样式（经典白/彩色/刻度/圆点/数字/星轨/椰影），空闲时用同一套环的静音版。
8. 全面板统一过渡动画（`Motion.swift`），首次加载用骨架屏。

### 新增功能（相对上游）

- **额度表盘**：同心环（每环一个额度窗口）、外圈 60 格刻度 = 窗口已过去的时间、环上竖线 = 匀速消耗应有的位置（配速）、中央 = 重置倒计时；下方可切换工具。
- **菜单栏动态显示**：用某个工具时换成它的图标环 + 剩余 %；文件事件为主、token 增量兜底；当前显示的工具 45 秒内有活动就不让位（避免来回跳）；设置里可选「停手多久恢复」（1/3/10 分钟）、显示哪个窗口、参与哪些工具（Claude/Codex/Kimi/Grok）；启动时用会话日志最后修改时间恢复，第一帧就是在用的样子。
- **菜单栏空闲环**：灰色的图标环，额度 ≤30% 变橙、≤15% 变红；同一工具显示两个窗口时环旁标 5h/周；保留「信息」（双额度/单额度/仅图标）和「额度来源」。
- **悬停卡片**、**固定面板**（图钉）、**鼠标移开自动收起**（设置里可关）、刷新按钮**只在手动点击时转**。
- **额度页**：tokens 用万/亿、「额度轨迹」新增 Grok（只能从装新版起累积）、数据页回顾统计 3+2 等宽。
- **玻璃面板**：窗口级 `NSVisualEffectView`，背景渐变随当前工具变色（告急时变橙/红）。
- **动画**：切页淡入淡出 + 卡片依次浮现、数字滚动、环和条生长、工具切换时背景色渐变、标签条/分段控件弹簧滑块、骨架屏；系统「减少动态效果」时降级为 0.12 秒淡入。

---

## 3. 仓库与同步

- 远程：
  - `origin` = `ZhangJiShun/tokei`（Jason 的 fork，**公开**；GitHub 不允许把公开 fork 改成私有）。**不要往它推送重构分支。**
  - `private` = `ZhangJiShun/tokei-glass`（**私有**，非 fork，2026-10-01 新建，作为重构成果的备份）。
  - `upstream` = `cclank/tokei`（只读，拿上游更新用）。
- 分支：
  - **`glass-redesign`**：日常开发都在这里（界面重构 + 已合并的上游）；跟踪 `private/glass-redesign`。
  - `main`：停在 `f381f62`（重构之前），不要动。
- 备份：`git push private glass-redesign`（每次推送仍要先问用户；推之前确认 `gh api repos/ZhangJiShun/tokei-glass --jq .visibility` 还是 `private`）。
- 同步上游（越勤越省事，别攒）：
  ```bash
  git fetch upstream
  git switch glass-redesign && git merge upstream/main
  ```
- 冲突原则：**界面取本地，功能取上游**；上游新增的可见改动，按玻璃皮肤重做。
  - 上游的 `.font(.system(size: …, design: .monospaced))` 换成本地的 `.num(...)`（标识符、路径除外）。
  - 上游若又改了 `MenuBarStyle.swift`：该文件已拆成 `MenuBarQuota.swift`（数据）+ `MenuBarIdle.swift`（绘制），把逻辑移植过去，不要恢复旧样式。
  - 上游的顶栏入口（如「额度曲线」按钮）在本地是底部标签栏，对应词条删掉；词表四份要一起改。
  - 多语言词表冲突按「取并集，再删本地已废弃的词条」处理，最后跑 `test_localization`。
- 提交、推送、改写历史、动 `main`、推到任何远程：**都要先问**。不要提交别的工具留下的未跟踪文件：`.workbuddy/`、`redesign/`、`docs/tokei-redesign-design-tokens.md`。

### 同步记录（每次同步后追加一行）

| 日期 | 上游版本 | 本地提交 | 说明 |
|---|---|---|---|
| 2026-10-01 | v1.0.45（`ebd197f`，领先 12 个提交） | `f667c2c` 重构 → `2738aa9` 合并 | 11 个文件冲突已解决；上游「过期读数保留 / 已重置写 —」移植进 `MenuBarQuota`/`MenuBarIdle`；`QuotaHistoryProjection.dailyConsumption` 补了显式类型（上游原写法在本机 swiftc 下类型检查超时） |

---

## 4. 工作方式（用户的要求）

- **界面改动：先出 HTML 效果图 → 用户确认 → 再改 Swift。** 用户明确要求过，不要跳过。效果图做成自包含单文件，放 `~/Downloads/` 用新文件名（不覆盖旧的）。
- 「尽量保证不改原有功能」：重构界面时功能必须原样保留，删功能（如旧的菜单栏样式）要用户明确同意。
- 回复用中文，结论先行；明确说清哪些**已验证**、哪些**没验证**。
- 离屏渲染验证不了的（真实毛玻璃模糊、动画手感、真实菜单栏下的观感、悬停卡片、设置页输入框）要如实标成「未验证，需要用户装包后看」。
- **悬停卡片的坑**：macOS 26/27 上状态栏项的窗口**收不到** `NSTrackingArea` 和系统 toolTip 事件，只有全局 `NSEvent.addGlobalMonitorForEvents(.mouseMoved)` 能用。不要换回 tracking area。
- `NSHostingView.sizingOptions = []` 会让 `fittingSize` 变 0：需要靠 `fittingSize` 量尺寸的视图（如悬停卡片）不能设。
- FSEvents 的路径要用 `realpath`；枚举目录得到的是 `/private/var/...` 真实路径，不能拿它和 `/var/...` 前缀比较（只按文件名判断）。

## 5. 禁止项

- **不要运行 `release.sh`**：它是上游作者的发布脚本，会往他的存储、GitHub Release 和下载站发布。
- **不要为了验证而启动完整 App**：启动时会发匿名安装心跳、自动检查更新、可能触发多设备同步。要看界面用离屏截图；要装到本机用 `scripts/dev-install.sh`（由用户运行或明确让我运行）。
- 不要读写含密钥的 `.env`，不要 `git reset --hard`（同全局规则）。

> App 默认会向 `tokei-ops.lanshuagent.com`（上游作者的服务器）发送匿名安装心跳（安装 ID、版本号、系统版本，不含用量数据），
> 设置里 `shareBasicActivity` 可关闭。这是上游原有行为，不是我们加的。

---

## 6. 验证与本地迭代

- 测试（改完必须全绿）：`python3 -m unittest discover -s tests`
- 离屏截图（不启动 App 的窗口）：
  - `Tokei --shot out.png --mode cards|quota|dashboard|projects|settings --scheme light|dark [--tab general|data|sync] [--expand claude,codex]`
  - `Tokei --panel-shape --scheme dark --shot out.png`：按真实窗口轮廓裁出面板，看四角
  - `Tokei --menubar-sample` / `--menubar-idle-sample`：菜单栏「在用」/「空闲」各种状态
  - `Tokei --usage /path/usage.json`：不跑采集器，直接渲染这份数据（看过期、空态）
  - 离屏渲染画不出 AppKit 控件（下拉、输入框显示成黄色禁止图标）、毛玻璃模糊和动画。
- 编译：`swift build -c release`（在 `Tokei/` 下）。

### 一条命令装到本机

```bash
scripts/dev-install.sh            # 编译 → 退出旧的 → 备份并替换 /Applications/Tokei.app → 重新打开
scripts/dev-install.sh --rollback # 回到上一次被替换掉的版本
scripts/dev-install.sh --no-launch
```

- 在 `~/Library/Caches/tokei-dev-build` 里编译（保留编译缓存，不碰仓库里的 `Tokei.app`）；默认只编 Apple 芯片（`TOKEI_ARCHS=arm64`），`TOKEI_SKIP_DMG=1` 跳过 DMG。
- 旧版本 `mv` 到 `~/.tokei-dev-backups/`（不会自动清理，需要时自己删）。
- 攒一批改动、我这边验证过再装一次；不用每个小改动都装。
- 要出可分发的 DMG（本地验证用）：`TOKEI_LOCAL_BUILD=1 TOKEI_ARCHS=arm64 ./package.sh`，产物复制到 `~/Downloads/` 用新文件名。

### 本地签名证书（已建好）

证书名 **`Tokei Local Dev`**（自签名、代码签名类型；`security find-identity -p codesigning` 里会显示 `CSSMERR_TP_NOT_TRUSTED`，这是自签名的正常状态，不影响本地签名）。
脚本自动用它签名，签名要求固定为 `identifier "com.tokei.app" and certificate leaf = H"0a713c4b…"`，所以重装后钥匙串里存的 Provider 密钥不用重新保存。
没有这个证书时脚本退回 ad-hoc 签名（每次重编译签名都变，可能要重存密钥）。重建证书：钥匙串访问 → 证书助理 → 创建证书，名称 `Tokei Local Dev`，身份类型「自签名根证书」，证书类型「代码签名」。

---

## 7. 界面约定

- 玻璃皮肤：窗口是 `NSVisualEffectView`（`.popover`，`maskImage` 裁轮廓）+ SwiftUI 内容；面板宽 `Theme.panelWidth = 380`，四角同一圆角（`PanelContainerView.cornerRadius = 14`），顶边贴菜单栏。
- 动效只引用 `Motion.swift`（`Motion.page/value/ring/tint/expand/spring`、`.staggerIn(_)`、`.numberTransition(_)`、`SkeletonBlock`），不要各处自己写 `.easeInOut(duration:)`。
  **窗口的大小和位置永远不做动画**（窗口是固定画布），动的只是画布里的内容；后台每 10 秒的自动刷新只让数字、环、条动，不让整页排版晃。
- 字体用 `Theme.fontSize(...)` 和 `.num(...)`，不要写裸的 `.font(.system(size: 数字…))`（`tests/test_panel_typography.py` 会拦）。
- 颜色用 `Theme` 里的 token；卡片用 `.glassCard()`；开关、分段控件用 `Design.swift` 里现成的。
- 新增文案一律过 `L()`，并补齐 en / fr / ja / ko 四份词表（`Tokei/Localization/`）；删文案要把四份里的词条一起删（`test_localization` 会查）。
- 菜单栏：「在用」是图标环 + 剩余 %（`MenuBarDynamic`），「空闲」是同一套环的静音版（`MenuBarIdle`）；过期读数变淡、窗口已重置写「—」。
- 单独编译的测试（`swiftc` 直接编几个源文件）：新增被它们依赖的源文件时，要把文件加进对应的 `tests/test_*.py` 编译清单。

## 8. 已知未验证 / 待办

- 真实窗口里的毛玻璃模糊与阴影、真实菜单栏下的顶角观感、动画手感（离屏与截图工具看不到 Tokei 自己的窗口，只能用户装包后确认）。
- 悬停卡片在真实菜单栏上的表现、不抢焦点的面板里设置页输入框能否打字。
- 项目页在连接鼠标时系统滚动条槽可能是白底。
- 备份：fork 是公开的、不能转私有，所以重构成果备份在私有仓库 `private`（`ZhangJiShun/tokei-glass`）。**未经用户同意不要往公开的 `origin` 推送重构分支。**
