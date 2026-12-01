# Tokei（知度）项目规则

全局规则（`~/.agents/GLOBAL_RULES.md`）优先；本文件只补充这个项目特有的情况和约定，不放宽全局的「先问清单」。
开工前先读这份文件，再读 `CONTEXT.md`（术语表）和 `README.md`。

> `CLAUDE.md` 是指向本文件的软链接（Claude Code 读 `CLAUDE.md`，Codex 读 `AGENTS.md`，两边内容一致）。**只改 `AGENTS.md`**，不要把软链接换成复制出来的文件。

---

## 1. 项目是什么

macOS 菜单栏 AI 用量工具：**Python 采集器**（`usage.30s.py`，读各 AI 工具的本地会话日志和额度，输出 JSON）+ **SwiftUI/AppKit 界面**（`Tokei/`，只用 SwiftPM，不依赖 Xcode）。
最低系统 macOS 13（SwiftPM `platforms: [.macOS(.v13)]`），所以只能用 macOS 13 就有的 API（没有 `phaseAnimator`、`scrollTransition`、渐变插值动画等）。

这是 **`cclank/tokei`（作者 Lank）的 fork**，由 Jason 个人使用：**界面是整体重做的**，功能和采集器与上游保持同步。
上游 1.0.45 时约 413★、GitHub 上未声明许可证，所以不要公开分发带改动的安装包。

### 代码地图（`Tokei/Sources/`）

**`Tokei/Sources/TokeiCore/`**（独立 SwiftPM 零 UI 库目标，编译器强制禁止依赖 SwiftUI / AppKit）：

| 文件 | 作用 |
|---|---|
| `ToolRegistry.swift` / `TokeiPaths.swift` / `AppPreferences.swift` / `QuotaPolicy.swift` | 四大领域单一真相源（SSOT）：工具元数据/配色/ID/别名、目录与路径、强类型偏好键与默认值、额度过期与告急阈值 |
| `SubprocessRunner.swift` / `AtomicFileStore.swift` / `FSEventWatcher.swift` | 统一子进程超时与 SHA-256、原子写盘与轮转日志 `TokeiLog`、FSEvents 目录监听原语 |
| `AccountQuotaLogic.swift` / `WakeCore.swift` / `AutoWakeCore.swift` / `ClaudeDesktopSwitcher.swift` / `CodexWakeCore.swift` / `BrightnessLogic.swift` / `DisplayLayoutLogic.swift` / `WipeScreenGuard.swift` | 账号额度计算、通用凭据健康/后台刷额度/自动唤醒状态机与呈现模型、Claude/Codex CLI 解析、Claude 桌面端本地登录态热切与备份回滚、DDC 亮度协议、主显示器坐标平移、擦屏解锁等纯 Foundation 逻辑 |

**`Tokei/Sources/Tokei/`**（macOS 菜单栏应用层，严格无环 DAG，见 `docs/architecture/ARCHITECTURE_MAP.md` 与 `ADR.md`）：

| 文件 | 作用 |
|---|---|
| `main.swift` / `AppDelegate.swift` / `AppStore.swift` / `AppShotHarness.swift` | 薄入口启动装配、AppDelegate 生命周期与菜单栏接线、`Store` 数据状态与刷新、离屏截图 `Shot` |
| `PanelView.swift` / `PanelView+ToolCards.swift` / `PanelView+Tools.swift` / `PanelView+Settings.swift` / `PanelView+Actions.swift` / `SyncSetupService.swift` | 面板主体、工具详情卡、小工具页、设置页、交互动作与 Linux 同步脚本生成 |
| `PanelWindow.swift` / `PanelPlacement.swift` | 面板窗口（无边框 `NSPanel` + 窗口级毛玻璃）、定位、鼠标移开自动收起的状态机 |
| `Theme.swift` / `LiquidGlass.swift` / `Design.swift` | 配色与字号 token、液态玻璃适配、卡片/分段控件/开关等基础控件（三层无环） |
| `Motion.swift` / `Disclosure.swift` | **全部动效的唯一出处**（曲线、卡片依次浮现、数字滚动、骨架屏）与统一折叠展开组件 |
| `OverviewComponents.swift` / `ToolIcons.swift` / `QuotaDial.swift` / `QuotaDialModel.swift` / `QuotaPace.swift` | 面板渐变背景、总览头卡、工具列表、底部标签栏、图标渲染、额度表盘与配速纯函数 |
| `AccountsPageView.swift` / `AccountCardPrimitives.swift` / `AccountQuotaCards.swift` / `AccountSync.swift` / `WakeSchedulerRuntime.swift` / `WakeOrchestrator.swift` / `ClaudeWakeProvider.swift` / `CodexWakeProvider.swift` / `WakeSectionView.swift` | 账号页、卡片原子组件、Claude 会话同步与一键换号、统一自动唤醒编排器与工具适配器、通用唤醒折叠组件 |
| `MenuBarDynamic.swift` / `MenuBarIdle.swift` / `MenuBarQuota.swift` | 菜单栏「正在用」图标环 + 剩余 %、「空闲」静音环与数据层 |
| `ToolActivity.swift` / `ActivityWatcher.swift` / `SystemEventTap.swift` / `FullscreenCoverWindow.swift` / `ImageExport.swift` | 活动工具识别、全局事件钩子原语、全屏遮罩窗口、直接 CGImage→PNG 导出 |
| `StatusHoverCard.swift` / `MiniPanel.swift` | 菜单栏项悬停卡片（全局鼠标移动监视，见 §4）与迷你面板 |
| `DashboardView.swift` / `DashboardModels.swift` / `DashboardRepository.swift` / `DashboardAggregator.swift` / `WrappedView.swift` / `ProjectTrailView.swift` / `QuotaHistory*.swift` | 数据页及纯逻辑聚合器、年度回顾、项目页、额度页 |
| `Model.swift` / `UsageMetrics.swift` / `DataLoader.swift` / `UsageSummaryBuilder.swift` / `SubscriptionQuotaState.swift` / `L10n.swift` | 数据模型、统一指标聚合与汇总（多为上游共有路径，改动克制） |
| `ActivityReporter.swift` / `Updater.swift` / `SyncManager.swift` | 匿名安装心跳、检查更新、多设备同步（上游文件，见 §5 禁止项） |

---

## 2. 界面演进（为什么是现在这个样子）

全部发生在 2026-09-30 ～ 10-01，决定都由用户在 HTML 效果图上逐步确认，**不要回退到旧方案**：

1. 旧版：深色强制 + 不透明深灰底（用户觉得「土」）→ 先做了苹果原生毛玻璃版，用户觉得和原版区别不大。
2. 要求「整体页面重构、功能不改」，并参考 CodexBar、ClaudeBar、Stats 等同类项目：共同规律是**先回答「会不会用完」**（配速）、有一个明确的主视觉。
3. 设计分三个维度让用户选：布局（表盘 / 配速 / 账本）× 皮肤 × 背景效果。**定稿：表盘 × 背景渐变（跟着当前工具变色）+ 动效开**。
4. 皮肤先定了「曜石」（香槟金），宽 640 → 用户嫌太宽改 440，设置页改为分组标签。后来**又改回「玻璃」，宽 380**，保留「切换不同 AI 的表盘，背景色跟着变」。
5. 菜单栏：新增**动态显示**（方案 B：图标环 + 剩余 %），图标统一用 LobeHub（MIT）。
6. 弹窗：NSPopover 换成无边框 NSPanel，顶边**贴着菜单栏**；顶角曾做过「外扩圆角」，玻璃皮肤下会露出残留，**已改为四角同一圆角**（2026-11-02 起 20pt，主面板和悬停卡片一致；原 14pt）。
7. 删除 7 种旧的菜单栏图标样式（经典白/彩色/刻度/圆点/数字/星轨/椰影），空闲时用同一套环的静音版。
8. 全面板统一过渡动画（`Motion.swift`），首次加载用骨架屏。

### 新增功能（相对上游）

- **额度表盘**：同心环（每环一个额度窗口）、外圈 60 格刻度 = 窗口已过去的时间、环上竖线 = 匀速消耗应有的位置（配速）、中央 = 重置倒计时；下方可切换工具。
  - **悬停轨道标签**（2026-12-01 效果图 `/mnt/project-files/ring-hover/index.html` 方案 B）：鼠标在某圈上移动时，环上小圆点跟住鼠标角度，「窗口名 + 剩余 %」胶囊沿表盘外侧同步滑动（`OrbitPlacement` 让角度连续动画、沿圆弧走），被指的圈加粗变亮、其余变淡。装在所有工具共用的 `QuotaDialView` 里，命中按 `QuotaDialGeometry`（与画图同一套半径，1～4 圈自动适配），新工具有表盘就自动带上；标签上下不越出表盘边框（顶部会被滚动区裁掉）。
- **菜单栏动态显示**：用某个工具时换成它的图标环 + 剩余 %；文件事件为主、token 增量兜底；当前显示的工具 45 秒内有活动就不让位（避免来回跳）；设置里可选「停手多久恢复」（1/3/10 分钟）、显示哪个窗口、参与哪些工具（Claude/Codex/Kimi/Grok）；启动时用会话日志最后修改时间恢复，第一帧就是在用的样子。
- **菜单栏空闲环**：灰色的图标环，额度 ≤30% 变橙、≤15% 变红；同一工具显示两个窗口时环旁标 5h/周；保留「信息」（双额度/单额度/仅图标）和「额度来源」。
- **悬停卡片**、**固定面板**（图钉）、**鼠标移开自动收起**（设置里可关）、刷新按钮**只在手动点击时转**。
- **额度页**：tokens 用万/亿、「额度轨迹」新增 Grok（只能从装新版起累积）、数据页回顾统计 3+2 等宽。
- **Claude 多账号额度**（2026-10-24）：桌面版轮流登录两个以上账号时，按缓存里的组织 ID 区分，用数字角标 ①② 标示（`AccountBadge`，默认实心圆点样式）。
  - 记账：`ClaudeAccounts.swift`（`~/.tokei/claude_accounts.json`：各账号最后读数、编号、换号时间线）；`DataLoader` 每次额度扫描后记账、每 6 小时去缓存里找别的账号；`claude.accounts` 只在两个以上账号时输出，顶层 `claude.q5/q7…` 仍是最新读到的账号，所以菜单栏、通知、同步不用改。
  - 界面：总览表盘切换块按账号拆、标题行带角标与「当前登录/未登录」；**工具列表里 Claude 仍是一行**（左边圆点、名字后的会话数不能被占位），展开后额度按账号分块；设置「数据」组有账号区块（对调编号、隐藏未登录）；额度页周期卡、额度轨迹、每天用量按账号拆。
  - 用量/成本/速度仍是两个账号合计（日志里没有账号标记）；只有额度页的周期 token 按换号时间线估算，换号记录开始之前的周期 token 显示「—」。
  - 采集器 `usage.30s.py`：锚点键 `claude@<组织ID>`，周期输出带 `account`、`tokens_known`；两个以上账号时不再输出混在一起的 `claude` 周期。
  - 额度轨迹的点位带 `claudeOrg`（`QuotaHistoryPoint`），只记当前登录账号的读数，旧点位没有标记，画不进账号视图。
- **Codex 额外重置动态**（2026-10-27，上游先加后删，本地保留）：`CodexResetFeed/Monitor/AnnouncementView.swift`，Codex 卡底部显示 AIHOT 整理的重置公告；这是新增的外部服务依赖（`aihot.news`），设置「隐私与额度」可关；离屏截图用 `--reset-feed <json>`。
- **玻璃面板**：窗口级 `NSVisualEffectView`，背景渐变随当前工具变色（告急时变橙/红）。
- **小工具标签页**（2026-11-08，HTML 效果图上确认）：底部标签栏第 6 项「小工具」（`PanelMode.tools`，`PanelView.toolsContent`），放外接显示器、清洁键盘、擦屏幕、防休眠（时长记住上次选择）、久坐提醒，后续新增的小工具都加在这页（「更多工具」空占位卡 2026-11-26 删了）。标题栏图标顺序固定为：亮度 · 清洁键盘 · 擦屏幕 · 复制本页图（设置页隐藏；工具页 2026-11-09 起显示）· 固定 · 刷新；电源键已移除，「退出 Tokei」在设置页「系统」分区（菜单栏图标右键菜单也有）。叫「小工具」是为了不和总览的工具列表、设置的「AI 工具」重名（标签和页名 2026-11-26 起都写「小工具」）；`KeepAwakeMenu` 组件已不在标题栏使用。离屏截图用 `--mode tools`。
- **一键切换主显示器**（2026-11-13，HTML 效果图上确认 A+B）：A = 小工具页「外接显示器」卡最上面的「主显示器」分段选择（当前主屏高亮，点另一块即切）；B = 标题栏相机与固定之间的 `rectangle.2.swap` 图标，恰好两块屏时一点互换。只接一块屏时都不出现。
  - 实现：`DisplayLayoutLogic.swift`（纯逻辑：选中屏挪到原点 (0,0)，其余整体平移，相对位置不变，`tests/test_display_layout.py` 单测）、`MainDisplay.swift`（`CGConfigureDisplayOrigin` + `.permanently`，和系统设置里改一样且重启后保留；`TOKEI_BRIGHTNESS_DEMO=1`/离屏模式用假数据）。已在真机上切过去再切回，坐标完全还原。
- **外接显示器亮度**（2026-11-08，HTML 效果图上确认）：标题栏最左的太阳按钮（有外接显示器且 DDC 读得通时才出现），点开面板内的液态玻璃弹层：胶囊滑块 + 0/25/50/75/100 分段档位。
  - 文件：`BrightnessLogic.swift`（DDC 数据包、回包解析、百分比与档位换算，纯逻辑，`tests/test_brightness.py` 单测）、`MonitorBrightness.swift`（`DDCChannel` 经苹果私有的 `IOAVService` 发 DDC 指令 + `BrightnessModel` 状态，拖动时只发最新值）、`BrightnessPopover.swift`（叠层、定位、胶囊、档位、玻璃）；`PanelView` 只加了按钮、叠层和设置里的开关（`brightnessControlEnabled`）。
  - 弹层**必须画在面板窗口里面**（SwiftUI 叠层），不能另开浮窗：独立窗口会让鼠标一移上去就触发「鼠标移开自动收起」。
  - 用的是私有接口，macOS 大版本升级后可能失效：失效时读不到亮度，按钮不出现，其余功能不受影响。三个 `IOAVService*` 函数必须用 `dlsym` 运行时查找（`AVServiceAPI`），不要改回 `@_silgen_name` 直接链接：那样系统删掉符号时整个 App 会启动即退出。只在面板打开、插拔显示器时探测，不联网。目前只控第一台外接显示器。
  - 离屏截图不碰硬件：`TOKEI_BRIGHTNESS_DEMO=1` 假装有一台 DELL，`TOKEI_BRIGHTNESS_SHOT=open` 让弹层展开（截图里液态玻璃退回普通毛玻璃，真实液态玻璃要装包后看）。
- **设置与入口梳理**（2026-11-26，效果图 `~/Downloads/tokei-redesign-设置与入口梳理-v2.html`，二级样式选 B）：
  - 设置目录 6 行分三组（`SettingsPage.groups`）：显示（外观与皮肤、菜单栏与提醒）/ 数据来源（AI 工具、隐私与网络）/ 数据（多设备同步、数据与维护），目录底部「系统」卡 = 版本与更新 + 登录时启动 + 退出。
  - **一样东西只有一个家**：每个 AI 工具一行（「显示在总览」开关），点开是它的全部二级设置（联网查询、授权、密钥，各自「保存」）；二级一律小一号（`PanelSwitchStyle(size: .mini)`、`settingsChildToggle`），左边工具色细线（`settingsDisclosureRow(child: true)`）。Claude 的编号、邮箱 / 套餐、隐藏未登录在账号页 Claude 卡「账号管理」。
  - 「隐私与网络」是联网一览：Tokei 自己的开关（应用活跃统计、模型价格自动核对）+ 各工具联网查询的开 / 关，点一行跳到 AI 工具里那一行。
  - 深链：`openSettings(_:row:)` 进子页、展开那一行、滚过去闪一下；工具卡「去设置」、账号页 Grok、同步失败三角都走它。`tests/test_settings_links.py` 拦住提示里写已改名的分组、深链指向不存在的工具。
- **动画**：切页淡入淡出 + 卡片依次浮现、数字滚动、环和条生长、工具切换时背景色渐变、标签条/分段控件弹簧滑块、骨架屏；系统「减少动态效果」时降级为 0.12 秒淡入。

---

## 3. 仓库与同步

- 远程：
  - `origin` = `ZhangJiShun/tokei`（Jason 的 fork，**公开**；GitHub 不允许把公开 fork 改成私有）。**只通过 `scripts/publish-public.sh` 往它推送 `glass-redesign`**（只快进、不强推、不动它的 `main`），朋友从它的发布页下载安装包。
  - `private` = `ZhangJiShun/tokei-glass`（**私有**，非 fork，2026-10-01 新建，作为重构成果的备份）。
  - `upstream` = `cclank/tokei`（只读，拿上游更新用）。
- 分支：
  - **`glass-redesign`**：日常开发都在这里（界面重构 + 已合并的上游）；跟踪 `private/glass-redesign`。
  - `main`：停在 `f381f62`（重构之前），不要动。
- 提交、备份、同步上游、恢复的具体步骤见下面的「操作手册」：**用户不需要会 git，说一句触发语，由我来做。**
- 冲突原则：**界面取本地，功能取上游**；上游新增的可见改动，按玻璃皮肤重做。
  - 上游的 `.font(.system(size: …, design: .monospaced))` 换成本地的 `.num(...)`（标识符、路径除外）。
  - 上游若又改了 `MenuBarStyle.swift`：该文件已拆成 `MenuBarQuota.swift`（数据）+ `MenuBarIdle.swift`（绘制），把逻辑移植过去，不要恢复旧样式。
  - 上游的顶栏入口（如「额度曲线」按钮）在本地是底部标签栏，对应文案按本地取舍。
  - **纯中文策略（ADR-003）**：本 fork 仅保留简体中文，不维护 `Tokei/Localization/{en,fr,ja,ko}.lproj`。合并上游时遇到 `Tokei/Localization/` 改动直接删除，保留 `L10n.swift` 纯中文透传实现，最后跑 `test_localization`。
- 改完一批直接「装机 → 提交 → 推送 `private` 备份」，不用再问（见操作手册的「改完一条龙」）。**仍要先问**：推到 `origin` 或 `private` 以外的远程、改写历史、动 `main`、同步上游；往 `origin` 推送只能走 `scripts/publish-public.sh`，不手敲 `git push origin`。不要提交别的工具留下的未跟踪文件：`.workbuddy/`、`redesign/`、`docs/tokei-redesign-design-tokens.md`。

### 操作手册（用户不用会 git，说触发语，我来做）

改完一批后我会自动按下面的「改完一条龙」做完装机、提交、备份；用户也可以说下面这些话单独触发某一项。往公开的 `origin` 推送只走 `scripts/publish-public.sh`，不手敲 `git push origin`，任何时候都不动 `main`。

| 用户说 | 我做什么 |
|---|---|
| 「提交」 | 只在本地 `glass-redesign` 上提交：先 `git status`，**只加这次我改的文件**（不加 `.workbuddy/`、`redesign/`、`docs/tokei-redesign-design-tokens.md` 这类别的工具留下的文件），提交信息用中文、写清楚改了什么和为什么，末尾带 Claude 的 `Co-Authored-By` 行。 |
| 「备份」或「提交并推送备份」 | 先「提交」（如果有未提交的改动），再 `git push private glass-redesign`；推送前确认私有仓库可见性（`gh api repos/ZhangJiShun/tokei-glass --jq .visibility` 必须是 `private`），推送后用 `git ls-remote private` 核对远端 HEAD 和本地一致。 |
| 「公开」 | 先确认已备份到 `private`，再运行 `scripts/publish-public.sh`：安全检查（密钥、个人邮箱、证书文件）后把 `glass-redesign` 快进推到公开仓库 `origin`。 |
| 「发版」 | **只在用户说了才做，改完不自动发。** 运行 `scripts/publish-public.sh --auto`（同步公开仓库；自上次发版后有影响 App 的改动〔清单见脚本里的 `APP_PATHS`〕就自动把 `Updater.forkRevision` 加 1、提交、备份到 `private`、在不含用户名的目录里打 Apple 芯片安装包、扫个人信息、发 GitHub 发布页，标签 = 上游版本.forkRevision，如 `v1.0.56.3`）。今天已发过一次会先攒着，要再发加 `--now`；只改了文档 / 测试 / 脚本就只同步源码。脚本检查不过就停下并汇报原因，不绕过。打包会弹出 Finder 安装窗口，属正常。发布页「这个版本改了什么」取自自上次发版以来影响 App 的提交标题，所以这类提交的标题要写给使用者看：说变化和好处，别写「朋友」「发版」、内部文件名和脚本名。 |
| 「同步上游」 | 见下面的同步步骤。合并提交、合并后的装机和备份都算在这句话里。 |
| 「装」「安装」 | 运行 `scripts/dev-install.sh`（会退出并替换正在运行的 Tokei，旧版本先备份）。 |
| 「回退」 | 运行 `scripts/dev-install.sh --rollback`。 |

**改完一条龙（我主动做，不问）**：一批改动（一个功能或一次修复）做完，`python3 -m unittest discover -s tests` 全绿、`swift build` 通过之后，依次：
1. 「装」：`scripts/dev-install.sh`（Tokei 会退出并自动重开一次），确认新版本起来了；装失败就停下，不提交，汇报原因。
2. 「提交」：只加这次我改的文件。
3. 「备份」：推送 `private` 并核对远端（步骤同上表）。
汇报里写清装了、提交了哪个、备份核对结果，以及哪些只能等用户在真机上看（动画手感、真实毛玻璃等）。测试或编译没过不进入这一步。别攒到一天结束。**一条龙到备份为止，不自动公开、不自动发版**：公开仓库和发布页只在用户说「公开」「发版」时才动。

**同步上游的步骤**（用户说「同步上游」）：
1. `git status` 确认工作区干净：我改的先按一条龙提交并备份；有别的工具留下、不归我管的改动就停下问，不要带着未提交的改动去合并。
2. `git fetch upstream`，`git log HEAD..upstream/main --oneline` 看上游多了什么，汇报给用户（几个提交、改了哪些文件）。
3. `git switch glass-redesign && git merge upstream/main`；有冲突按上面的冲突原则逐个解决。
4. 跑全部测试和 `swift build -c release`，再用离屏截图（`--shot`，必要时用 `--usage` 喂过期/空态数据）看一眼受影响的页面。
5. 提交合并，在上面的「同步记录」表追加一行（日期、上游版本和提交、本地提交、做了什么），再提交一次。
6. 装机并推送 `private` 备份（同一条龙），再汇报：合并了什么、哪些冲突怎么解的、哪些**未验证**。

**什么在 git 里、什么不在（换电脑或硬盘坏了怎么办）**

| 东西 | 在哪里 | 怎么保住 |
|---|---|---|
| 代码、测试、`AGENTS.md`、脚本 | `glass-redesign` 分支 | 推到 `private`（见上） |
| 别的工具留下的 `.workbuddy/`、`redesign/` | 仅本机，未入库 | 不重要，不备份 |
| 效果图 HTML（`~/Downloads/tokei-redesign-*.html`，源码在会话临时目录，会丢） | 仅本机 | 需要长期保留的定稿，复制到 `docs/design/` 并提交（先问用户） |
| 已安装 App 的旧版本 | `~/.tokei-dev-backups/` | 只在本机；需要时 `scripts/dev-install.sh --rollback` |
| 本地签名证书「Tokei Local Dev」 | 登录钥匙串 | **只在本机**；丢了就按 §6 重建（重建后第一次安装要重存 Provider 密钥一次）。想保住可在钥匙串访问里右键证书「导出」成 `.p12` 并设密码，**由用户自己保管，不要放进仓库** |
| 用户的用量数据与设置 | `~/.tokei/`、App 偏好设置 | 不属于仓库，不备份 |

**从备份恢复**（新电脑或重装系统后）：
```bash
gh auth login                       # 用 ZhangJiShun 账号登录
git clone https://github.com/ZhangJiShun/tokei-glass.git Tokei && cd Tokei
git remote add upstream https://github.com/cclank/tokei.git
git switch glass-redesign           # 默认分支就是它
scripts/dev-install.sh              # 先按 §6 重建「Tokei Local Dev」证书，否则用 ad-hoc 签名
```

> 2026-11-28 公开前改写过一次历史：作者邮箱统一成 GitHub 匿名邮箱、历史里的示例邮箱换成占位地址，提交编号随之变化（下表已按新编号更正；更早写下的编号以 `git log` 为准）。改写前的完整历史留在本机分支 `backup/before-email-rewrite-20261128`（不推送）。

### 同步记录（每次同步后追加一行）

| 日期 | 上游版本 | 本地提交 | 说明 |
|---|---|---|---|
| 2026-10-01 | v1.0.45（`ebd197f`，领先 12 个提交） | `6c00971` 重构 → `e6afbea` 合并 | 11 个文件冲突已解决；上游「过期读数保留 / 已重置写 —」移植进 `MenuBarQuota`/`MenuBarIdle`；`QuotaHistoryProjection.dailyConsumption` 补了显式类型（上游原写法在本机 swiftc 下类型检查超时） |
| 2026-10-09 | v1.0.46（`6da2b5d`，领先 19 个提交，含 PR #112/#113/#114） | `d7c8d75` 合并 | 10 个文件冲突已解决，界面取本地；采纳采集器提速、速度/首字数据层、Pi/WorkBuddy 口径、多设备 Claude 额度、Usage 大栈解码修复；面板跟随锚点移植到 NSPanel；表头检查更新按钮不做（有新版本时提示，由人工叫我同步）；底部文字精简（未检测行移到设置「数据」，表盘图例改悬停提示）；暂缓：卡片速度/首字展示、首页高度按最长页签、Grok Bot 重新授权提示（待效果图）。681 个测试通过，swift build 通过，未做截图与真机验证 |
| 2026-10-09 | 无（未同步上游，仍为 v1.0.46） | `7d12898` 账本校验修复 → `1a3fc9e` 项目页切换优化 | 修复项目页空白：账本保护校验接受 OpenCode、Hermes、Devin、Grok 的按项目分桶明细（此前每轮刷新 LedgerReadError）；项目页列表改为按需构建、排序只做一次、日期格式器复用，切回项目页从约 0.9 秒降到 0.12 秒即显示（3 次 AppleScript 截图，人工判断，非精确计时）。682 个测试通过，swift build 通过。删除仓库内旧构建 `Tokei/Tokei.app`（1.0.45，已被忽略、未跟踪） |
| 2026-10-17 | v1.0.47（`6116c6b`，领先 13 个提交） | 见 `git log` 的合并提交 | 不引入 `windows/`、Windows CI 和 Windows 专属测试（下次同步这些文件会显示「本地已删、上游改动」，直接删除即可）；保留本地账本保护（按项目分桶校验、加锁失败不写入）；采纳 Pi 速率口径、Grok 日志内容校验、Grok Bot 额度缓存修复、指标网格稳定标识；卡片速度/首字展示仍暂缓；`test_localization` 的采集器解析器保留 ast 版并支持传入源码。721 个测试通过，swift build 通过，真实数据跑 `--json`/`--projects` 无报错，截图核对总览 |
| 2026-10-27 | v1.0.48（`d4054e4`，领先 75 个提交） | 见 `git log` 的合并提交 | 不引入 `windows/` 与 Windows 专属测试；不移植 `PopoverAnchor`（本地用 NSPanel，上游的「菜单栏自动收起时面板不跟着跑」「切 Space/拔屏幕关闭面板」未做）；采纳「本周期已花」（总览额度行 + 额度页周期卡 + 过去周期金额，多账号按账号找周期，采集器给账号周期补 `cost`/`window`）、月额度周期、「最近回满」提示、Cursor/z.ai/Grok Bot 分享图复制、GitHub Copilot（仅输出）、额度耗尽后降频复查、Antigravity/Grok Bot 修复、定价自动更新。**捡回上游又删掉的「Codex 额外重置动态」**（`f8797d7` 版本，Codex 卡底部，默认开，每 10 分钟请求 `aihot.news`，设置可关；下次同步会显示「上游已删、本地有」，保留即可）。滚动输出速度未取。自动检查更新间隔 6 小时 → 1 小时。912 个测试通过，swift build 通过，离屏截图核对总览（单账号/双账号假数据）和额度页 |
| 2026-10-29 | v1.0.49（`c8b10a8`，领先 3 个提交） | `04957ba` 合并 | 全是修复：不再在后台弹 Grok Bot 和其他服务的系统授权窗口、已授权助手保留授权、跳过没打开的额度查询。不引入 `windows/` 与 Windows CI（本地已删，直接删除上游的改动）；Grok Bot 卡上的「重新授权」提示仍不做（本地没有这个视图，上游改过的那块取本地），设置里的 Grok Bot 说明采用上游新文案、保留本地字号；词表取并集后删掉 4 条不再使用的词条。927 个测试通过，swift build 通过，离屏截图核对设置页；未在真机上验证后台不再弹窗 |
| 2026-10-30 | v1.0.50（`af32945`，领先 3 个提交） | `6b06319` 合并 | 新增豆包工作（本机缓存会话统计 + 默认关的官网额度连接）。不引入 `windows/`、Windows CI 与 Windows 专属测试（下次同步显示「本地已删」直接删除）；不取上游的「紧凑弹窗/箭头」改动（本地用 NSPanel）。豆包卡片、设置块按玻璃皮肤重做（效果图 `~/Downloads/tokei-redesign-豆包工作-v2.html`）；菜单栏「参与的工具」加入豆包（`ActivityTool.doubaowork`，监听 `Application Support/DoubaoWork/IndexedDB` 的 `.log` 写入；连了额度画剩余 %，没连只画图标 + 今日新建会话数；图标从本机 `DoubaoWork.app` 裁出）。**新增外部服务依赖：豆包官网额度查询，默认关**。豆包不进表盘、额度页、额度轨迹。955 个测试通过，swift build 通过，离屏截图核对卡片四态与设置页；**未验证**：真实使用豆包时菜单栏能否及时切换、登录连接流程 |
| 2026-11-09 | v1.0.52（`a22bcf0`，领先 17 个提交） | `86e74f1` 合并 | 采纳 Claude Code 辅助模型（Haiku 等）补采、按模型行的「搜索 ×N / 网页读取 ×N」标记（效果图 `~/Downloads/tokei-redesign-按模型搜索标记-v1.html`）、Copilot 每日费用进同步快照、登录项死锁修复；菜单栏过期读数加深（图标 0.62、文字 0.55）。不引入 `windows/`、Linux 打包与 `.github/workflows/linux.yml`（下次同步显示「本地已删」直接删除）；不取弹窗箭头衔接与菜单栏两列样式选项（本地已无这些）；`MenuBarStyle.swift` 仍保持删除。1054 个测试中 2 个 `test_ledger_protection` 失败，合并前的本地提交上同样失败（与同步无关，待查）；swift build 通过，真实数据 `--json` 里 Haiku 5.5 已出现，离屏截图核对标记。**未验证**：浅色菜单栏真实观感、辅助模型补采后的费用与旧版逐项对账 |
| 2026-11-20 | v1.0.53（`3fee305`，领先 6 个提交） | 见 `git log` 的合并提交 | 采纳采集器修复（DeepSeek Harness 无 App 平台直接流式读 zstd、SQLite 工具退出后读被 checkpoint 的 WAL、Grok Bot 用量说明、Gemini 今日用量并入 Gemini CLI、Gemini 4 价格映射）和 **Antigravity 额度历史**（周额度池分窗口记录、额度页新增 Antigravity 轨迹与周期卡，按本地多账号界面合并）。**不取菜单栏「显示用量」**（`MenuBarTokens.swift`、`MenuBarContent` 等设置，与本地环形菜单栏冲突，用户决定不做；下次同步会显示「本地已删」，保留即可）；不引入 `windows/`；Grok Bot「重新授权」提示仍不做、卡片速度/首字文案不取。`QuotaHistoryStoreCheck` 补了「写盘有节流，重读前先 flushNow」和工具列表含 Antigravity。1081 个测试通过，swift build 通过，真实数据 `--json` 无报错，离屏截图核对额度页。**未验证**：真机上 Antigravity 额度历史（没有 Antigravity 额度读数时看不到）、Antigravity 周期卡的显示 |
| 2026-11-26 | v1.0.55（`e23aff0`，领先 5 个提交） | 见 `git log` 的合并提交 | 上游两个版本：Antigravity Hub 额度修复、卡片滚动更流畅。**Antigravity 不取上游做法**（上游读别的进程环境变量拿口令，本地 2026-11-23 起刻意不读），保留本地 `hub_<端口>.json` 兜底，并删掉上游依赖环境变量的 3 个测试；采集器版本号取 19。**滚动优化不取**：后台合并多设备数据、额度历史节流写盘本地早已有，卡片按需生成也有，本地没有 `EqualHeightGrid` 和卡片悬停放大；界面与存储冲突文件全取本地。不引入 `windows/`。`Updater.releaseTag` 改 v1.0.55。1162 个测试通过（跳过 10），swift build 通过。**未验证**：真机 Hub 版 Antigravity 额度能否读到 |
| 2026-11-27 | v1.0.56（`4ea46c0`，领先 17 个提交） | 见 `git log` 的合并提交 | **采纳**：Claude Code 重复统计修复（`[1m]` 后缀合并、跨文件续接沿用累计值，`5b97953` 单独打补丁）、价格更新结果与多设备同步提示跟随界面语言（词表取并集）、菜单栏额度新增 Antigravity 的 Claude/GPT 5h、Claude/GPT 周、Gemini 4 Argon 周三项（默认关，环旁标 C/G 5h、C/G 周、Argon）。**不取**：T3 Code 会话去重与保留历史（`1932c25`，改的是账本合并，本地账本有保护，且本地已支持读 T3 会话目录）、Antigravity Hub 守护文件新逻辑（上游那段仍夹带读环境变量路径，与本地不读别的进程环境变量的方针冲突）、点图标收起面板（上游改的是已删的 `PopoverAnchor`；本地面板由 `PanelController` 管，**未在真机上验证**点图标能否收起）、菜单栏「显示用量」相关词条、Claude 缓存额度条色与「已重置」（待对照本地表盘）、`windows/`。采集器版本号 20。1168 个测试通过 |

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

> 其他有外部副作用或权限偏大的行为（2026-11-23 体检登记，改动时保持说明准确）：
> - **统一自动唤醒与后台刷额度**（`WakeCore.swift` + `WakeOrchestrator.swift` + `ClaudeWakeProvider.swift` + `CodexWakeProvider.swift` + `WakeSectionView.swift`）：
>   - **Claude**：默认开；动态管理 `~/.tokei/claude-acct1`、`claude-acct2`… 独立配置目录，定时探测 `claude auth status`（识别 `loggedIn: false` 与 `loginExpiresAt`，提前 3 天预警、过期立刻停发并通知，一键 `claude auth login --claudeai --email` 重登且 FSEvents 自愈），后台刷额度与自动唤醒解耦（关唤醒默认保留每 30 分钟只读 `/usage` 刷新，35 分钟宽限防边界闪烁），唤醒沿用最小化 Haiku 请求（约 800 token）。
>   - **Codex**：默认开；5 小时窗口结束 2 分钟后本机没用过 Codex，用 `~/.codex` 执行 `codex exec --ephemeral --ignore-user-config -s read-only "Reply with the single word: ok"`（不写会话记录、不进用量统计），同时感知采集器 401/403 `auth_expired` 与 `codex login status`。统一日志 `~/.tokei/wake.log`，状态 `~/.tokei/wake_state.json`（首次自动迁移旧 `autowake_state.json` / `codex_autowake_state.json`）。
> - **Grok Bot 额度**授权时会改写 Grok Bot 自己的钥匙串项「Grok Bot Safe Storage」的访问控制，把 Tokei 的 helper 加进信任名单；撤销要在「钥匙串访问」里手动删掉该信任项。
> - **更新检查**：本地验证版（`TokeiLocalBuild`）每小时只查 GitHub Releases 的版本号，不连 `dl.lanshuagent.com`、不下载；正式版仍两处都查。查哪个仓库由安装包里的 `TokeiUpdateRepo` 决定：`scripts/dev-install.sh` 给自己装的包写 `cclank/tokei`（提示「上游有新版本」，提醒同步上游）；`package.sh` 默认写 `ZhangJiShun/tokei`（发给朋友的包：查到更高版本时面板上出现升级箭头，点「升级」就在 App 里下载、校验 SHA-256、替换并自动重启，下载地址只认这个仓库的发布页；版本号 = 上游版本.`Updater.forkRevision`）。
> - **联网开关**在设置「AI 工具」各工具那一行：Codex 实时额度（`codexLiveQuotaEnabled` → `TOKEI_CODEX_LIVE_QUOTA=0`）、Codex 订阅到期日、Codex 额外重置动态、Grok 实时额度、Grok Bot 额度、豆包额度、千问办公额度（只连本机）；模型价格自动核对（`autoPricingEnabled` → `TOKEI_AUTO_PRICING=0`）和应用活跃统计在「隐私与网络」。「隐私与网络」同时列出全部联网查询的开 / 关（`privacyNetworkItems`），新增联网查询要加进这张表。Kimi 实时额度目前只有环境变量开关。
> - App 启动时把 `~/.tokei` 收紧到 0700（`AppDelegate.restrictTokeiDirectory`），里面的文件不论各自权限如何，其他用户都读不到。

> App 默认会向 `tokei-ops.lanshuagent.com`（上游作者的服务器）发送匿名安装心跳（安装 ID、版本号、系统版本，不含用量数据），
> 设置里 `shareBasicActivity` 可关闭。这是上游原有行为，不是我们加的。

---

## 6. 验证与本地迭代

- 测试（改完必须全绿）：`python3 -m unittest discover -s tests`
  - Swift 测试统一走 `tests/_swift_harness.py` 共享模块/二进制缓存，不要在单个测试里手写临时目录冷编 `swiftc`。
  - 架构与契约守卫随全量测试自动运行：`tests/test_architecture_boundaries.py`（0 文件循环依赖、`TokeiCore` 零 UI、禁止 `as? AppDelegate`、禁止绕过 `FSEventWatcher`/`SystemEventTap`/`SubprocessRunner`、`dlsym` 与权限守卫）、`tests/test_ssot_invariants.py`、`tests/test_infra_concurrency.py`、`tests/test_collector_contracts.py`、`tests/test_motion.py`、`tests/test_panel_typography.py`。
- 采集器的兜底约定（2026-11-22 体检后加，改动时保持）：
  - 账本 `~/.tokei/ledger.json` 写盘前轮转备份成 `ledger.json.bak.1~3`（最新一份不到 1 小时不轮转）。账本读不出来时采集器只读日志、输出 `_errors.ledger`、不写账本，也不自动用备份恢复，恢复由用户决定。
  - 扫描锁最多等 60 秒（`_LOCK_WAIT_SECONDS`），超时不加锁继续并输出 `_errors.scan_lock`；供应商额度查询整体限时 30 秒。这两个值都必须小于 App 端的采集超时（`DataLoader.routineScanTimeout`）。
  - App 端采集器超时：先 SIGTERM，2 秒后 SIGKILL，再等 5 秒读管道就放弃，保证排队锁一定放开。
  - 同步快照（`_sync_safe_usage_payload`）不带任何账号身份：新增带邮箱、组织 ID 的字段时，要同时在这里剔除并补测试。
- 离屏截图（不启动 App 的窗口）：
  - `Tokei --shot out.png --mode cards|quota|dashboard|projects|settings --scheme light|dark [--settings-page appearance|menubar|aiTools|privacy|sync|data] [--settings-open 折叠行名,…] [--expand claude,codex]`
  - `Tokei --panel-shape --scheme dark --shot out.png`：按真实窗口轮廓裁出面板，看四角
  - `Tokei --menubar-sample` / `--menubar-idle-sample`：菜单栏「在用」/「空闲」各种状态
  - `Tokei --usage /path/usage.json`：不跑采集器，直接渲染这份数据（看过期、空态）
  - 离屏渲染画不出 AppKit 控件（下拉、输入框显示成黄色禁止图标）、毛玻璃模糊和动画。
  - **皮肤**：不加 `--skin` 时，截图自动照装好的 Tokei 当前皮肤画（读 `com.tokei.app` 的 `panelSkin`，只读）。原因：`swift build` 出来的裸程序不在 `.app` 包里，默认读的是另一份空设置 `~/Library/Preferences/Tokei.plist`，曾按「每日轮换」画成别的皮肤、和用户看到的不一致。用户在用的皮肤以 `defaults read com.tokei.app panelSkin` 为准（2026-11-18 是 `liquid` 液态玻璃）；效果图和截图都按这套做，要看别的皮肤才显式加 `--skin`。
  - 用假数据验证、不碰真数据：`--usage` 指向假的 usage.json；额度页另用环境变量 `TOKEI_QUOTA_DETAIL_FILE`、`TOKEI_QUOTA_HISTORY_FILE` 指向假的周期详情和历史点位；`TOKEI_CLAUDE_ACCOUNTS_FILE` 指向假的账号记录（采集器和 App 都认）。
- 编译：`swift build -c release`（在 `Tokei/` 下）。

### 一条命令装到本机

```bash
scripts/dev-install.sh            # 编译 → 退出旧的 → 备份并替换 /Applications/Tokei.app → 重新打开
scripts/dev-install.sh --rollback # 回到上一次被替换掉的版本
scripts/dev-install.sh --no-launch
```

- 在 `~/Library/Caches/tokei-dev-build` 里编译（保留编译缓存，不碰仓库里的 `Tokei.app`）；默认只编 Apple 芯片（`TOKEI_ARCHS=arm64`），`TOKEI_SKIP_DMG=1` 跳过 DMG。
- 旧版本 `mv` 到 `~/.tokei-dev-backups/`，只留最近 10 个（`TOKEI_BACKUP_KEEP`），更旧的移到废纸篓。
- 攒一批改动、我这边验证过再装一次；不用每个小改动都装。
- 要出可分发的 DMG（本地验证用）：`TOKEI_LOCAL_BUILD=1 TOKEI_ARCHS=arm64 ./package.sh`，产物复制到 `~/Downloads/` 用新文件名。本地构建的 `.app` 落在 `~/Library/Caches/tokei-package/`（不进项目目录）。**项目里（`Tokei/Tokei.app`）和 `~/Downloads/` 里不要留 `.app`**：Spotlight/启动台会把它收录成第二个 Tokei；`Tokei/.metadata_never_index` 已让 Spotlight 跳过该目录。

### 本地签名证书（已建好）

证书名 **`Tokei Local Dev`**（自签名、代码签名类型；`security find-identity -p codesigning` 里会显示 `CSSMERR_TP_NOT_TRUSTED`，这是自签名的正常状态，不影响本地签名）。
脚本自动用它签名，签名要求固定为 `identifier "com.tokei.app" and certificate leaf = H"0a713c4b…"`，所以重装后钥匙串里存的 Provider 密钥不用重新保存。
没有这个证书时脚本退回 ad-hoc 签名（每次重编译签名都变，可能要重存密钥）。重建证书：钥匙串访问 → 证书助理 → 创建证书，名称 `Tokei Local Dev`，身份类型「自签名根证书」，证书类型「代码签名」。

---

## 7. 界面约定

- 玻璃皮肤：窗口是 `NSVisualEffectView`（`.popover`，`maskImage` 裁轮廓）+ SwiftUI 内容；面板宽 `Theme.panelWidth = 380`，四角同一圆角 20pt（`PanelContainerView.cornerRadius`，取自 `Theme.panelCornerRadius`），顶边贴菜单栏。
  悬停卡片在 macOS 26 起用液态玻璃（`PanelContainerView(liquid: true)`，`NSGlassEffectView`，内容交给玻璃托管）；主面板试过液态版后按用户要求保持普通毛玻璃。卡片不是焦点窗口所以比 Dimble 面板略深，已决定保持现状（让它成焦点会吞掉用户在别处的键盘输入）。
- 动效只引用 `Motion.swift`（`Motion.page/value/ring/tint/expand/spring`、`.staggerIn(_)`、`.numberTransition(_)`、`SkeletonBlock`），不要各处自己写 `.easeInOut(duration:)`。
  **折叠 / 展开只用 `Disclosure.swift`**（2026-11-18 效果图 v8 定稿「A 平滑」）：内容包进 `DisclosureReveal(open:)`（高度从 0 长开并裁切，从没展开过的不搭建），箭头用 `DisclosureChevron`（右箭头转 90°），切换用 `Disclosure.toggle`（曲线 `Motion.disclose(opening:)`：平滑弹簧，展开 0.42 秒、收起 0.30 秒）；不要再写 `if open { … }.transition(.opacity)` 或上下箭头互换。放进带 spacing 的 VStack 时，标题行和内容包一层 `spacing: 0` 的 VStack、间距写在内容的 `.padding(.top)` 里，收起时才不留空。离屏截图里它退回直接按开 / 关画（ImageRenderer 画不了自定义 Layout，也画不了带 `@State` 的 ButtonStyle）。
  **窗口的大小和位置永远不做动画**（窗口是固定画布），动的只是画布里的内容；后台每 10 秒的自动刷新只让数字、环、条动，不让整页排版晃。
- 字体用 `Theme.fontSize(...)` 和 `.num(...)`，不要写裸的 `.font(.system(size: 数字…))`（`tests/test_panel_typography.py` 会拦）。
- 颜色用 `Theme` 里的 token；卡片用 `.glassCard()`；开关、分段控件用 `Design.swift` 里现成的。
  液态皮肤深色下按苹果 HIG 分层（2026-11-30 效果图 `~/Downloads/tokei-redesign-深色卡片-全页适配-v1.html`）：内容卡片（`Card` / `CardChrome` / `glassCard`）走 `LiquidContentSurface`（暗底 + 0.5pt 细边，无光泽投影），分段控件的槽走 `LiquidTrackSurface`（浅凹槽），单独的小控件（筛选胶囊、下拉按钮、图标按钮悬停）走 `LiquidControlSurface`（淡底 + 细边）；液态玻璃质感只留在选中镜片和标签栏上。视图里不许直接用 `LiquidGlassSurface`（`tests/test_liquid_dark_surfaces.py` 会拦）。
- **多窗口额度的配色（通用规则，表盘环、额度条、图例圆点一律照此）**：同一工具的多个额度窗口用**工具色的深浅**区分，按窗口从短到长（5h → 周 → 月）不透明度 1 / 0.68 / 0.46；标签前的小圆点与条同色同浅。告急不分层：≤30% 橙、≤15% 红，一律满色；过期读数再 ×0.45。新增任何带多个窗口的额度显示，都走 `Theme` 里同一个函数，不要各自写颜色。
- 新增文案仍统一过 `L()`（保持与上游源码兼容以及安全的 `%@`/`%N$@`/`%%` 格式化）；本 fork 按 ADR-003 仅交付简体中文，不再维护 `Tokei/Localization/*.lproj`（`test_localization` 守卫格式化行为与禁止残留多余 `.lproj`）。
- 菜单栏：「在用」是图标环 + 剩余 %（`MenuBarDynamic`），「空闲」是同一套环的静音版（`MenuBarIdle`）；过期读数变淡、窗口已重置写「—」。
- 单独编译的测试统一调用 `tests/_swift_harness.py`（自动按符号解析 `TokeiCore` 与纯模型依赖）；如引入新的纯核心文件或符号映射，同步更新 `tests/_swift_harness.py`。

## 8. 已知未验证 / 待办

- 真实窗口里的毛玻璃模糊与阴影、真实菜单栏下的顶角观感、动画手感（离屏与截图工具看不到 Tokei 自己的窗口，只能用户装包后确认）。
- 悬停卡片在真实菜单栏上的表现、不抢焦点的面板里设置页输入框能否打字。
- 项目页在连接鼠标时系统滚动条槽可能是白底。
- 备份：fork 是公开的、不能转私有，所以重构成果备份在私有仓库 `private`（`ZhangJiShun/tokei-glass`）。公开仓库 `origin` 的 `glass-redesign` 分支和发布页只由 `scripts/publish-public.sh` 更新。
