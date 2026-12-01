# Tokei 本地界面演进、新增功能与设计细则

本文件记录本地 fork 相对上游的界面演进决策、新增功能和详细视觉约定。改动对应模块或同步上游解冲突时按需查阅，不要回退到旧方案。

---

## 1. 界面演进（2026-09-30 ～ 10-01 定稿，不要回退）

1. 旧版：深色强制 + 不透明深灰底（用户觉得「土」）→ 先做了苹果原生毛玻璃版，用户觉得和原版区别不大。
2. 要求「整体页面重构、功能不改」，并参考 CodexBar、ClaudeBar、Stats 等同类项目：共同规律是**先回答「会不会用完」**（配速）、有一个明确的主视觉。
3. 设计分三个维度让用户选：布局（表盘 / 配速 / 账本）× 皮肤 × 背景效果。**定稿：表盘 × 背景渐变（跟着当前工具变色）+ 动效开**。
4. 皮肤先定了「曜石」（香槟金），宽 640 → 用户嫌太宽改 440，设置页改为分组标签。后来**又改回「玻璃」，宽 380**，保留「切换不同 AI 的表盘，背景色跟着变」。
5. 菜单栏：新增**动态显示**（方案 B：图标环 + 剩余 %），图标统一用 LobeHub（MIT）。
6. 弹窗：NSPopover 换成无边框 NSPanel，顶边**贴着菜单栏**；顶角曾做过「外扩圆角」，玻璃皮肤下会露出残留，**已改为四角同一圆角**（2026-11-02 起 20pt，主面板和悬停卡片一致；原 14pt）。
7. 删除 7 种旧的菜单栏图标样式（经典白/彩色/刻度/圆点/数字/星轨/椰影），空闲时用同一套环的静音版。
8. 全面板统一过渡动画（`Motion.swift`），首次加载用骨架屏。

---

## 2. 新增功能（相对上游）

- **额度表盘**：同心环（每环一个额度窗口）、外圈 60 格刻度 = 窗口已过去的时间、环上竖线 = 匀速消耗应有的位置（配速）、中央 = 重置倒计时；下方可切换工具。
  - **悬停轨道标签**（2026-12-01 效果图方案 B）：鼠标在某圈上移动时，环上小圆点跟住鼠标角度，「窗口名 + 剩余 %」胶囊沿表盘外侧同步滑动（`OrbitPlacement` 让角度连续动画、沿圆弧走），被指的圈加粗变亮、其余变淡。装在所有工具共用的 `QuotaDialView` 里，命中按 `QuotaDialGeometry`（与画图同一套半径，1～4 圈自动适配），新工具有表盘就自动带上；标签上下不越出表盘边框（顶部会被滚动区裁掉）。
- **菜单栏动态显示**：用某个工具时换成它的图标环 + 剩余 %；文件事件为主、token 增量兜底；当前显示的工具 45 秒内有活动就不让位（避免来回跳）；设置里可选「停手多久恢复」（1/3/10 分钟）、显示哪个窗口、参与哪些工具（Claude/Codex/Kimi/Grok/豆包）；启动时用会话日志最后修改时间恢复，第一帧就是在用的样子。
- **菜单栏空闲环**：灰色的图标环，额度 ≤30% 变橙、≤15% 变红；同一工具显示两个窗口时环旁标 5h/周；保留「信息」（双额度/单额度/仅图标）和「额度来源」。
- **悬停卡片 / 固定面板 / 收起与刷新**：悬停卡片、固定面板（图钉）、鼠标移开自动收起（设置里可关）、刷新按钮**只在手动点击时转**。
- **额度页**：tokens 用万/亿、「额度轨迹」新增 Grok（只能从装新版起累积）、数据页回顾统计 3+2 等宽。
- **Claude 多账号额度**（2026-10-24）：桌面版轮流登录两个以上账号时，按缓存里的组织 ID 区分，用数字角标 ①② 标示（`AccountBadge`，默认实心圆点样式）。
  - 记账：`ClaudeAccounts.swift`（`~/.tokei/claude_accounts.json`：各账号最后读数、编号、换号时间线）；`DataLoader` 每次额度扫描后记账、每 6 小时去缓存里找别的账号；`claude.accounts` 只在两个以上账号时输出，顶层 `claude.q5/q7…` 仍是最新读到的账号，所以菜单栏、通知、同步不用改。
  - 界面：总览表盘切换块按账号拆、标题行带角标与「当前登录/未登录」；**工具列表里 Claude 仍是一行**（左边圆点、名字后的会话数不能被占位），展开后额度按账号分块；账号页 Claude 卡「账号管理」里管理编号、邮箱 / 订阅与隐藏未登录；额度页周期卡、额度轨迹、每天用量按账号拆。
  - 用量/成本/速度仍是两个账号合计（日志里没有账号标记）；只有额度页的周期 token 按换号时间线估算，换号记录开始之前的周期 token 显示「—」。
  - 采集器 `usage.30s.py`：锚点键 `claude@<组织ID>`，周期输出带 `account`、`tokens_known`；两个以上账号时不再输出混在一起的 `claude` 周期。
  - 额度轨迹的点位带 `claudeOrg`（`QuotaHistoryPoint`），只记当前登录账号的读数，旧点位没有标记，画不进账号视图。
- **额外重置提醒**（2026-10-27 起只有 Codex，上游先加后删、本地保留；2026-12-01 扩到 Codex / Antigravity / Claude / Grok Bot 四家，改用 AIHOT 文档化的 `/api/v1/<slug>-resets/recent` 接口）：`ResetFeed/Monitor/AnnouncementView.swift`，标题栏胶囊 + 四家一览 + 工具行角标 + 工具卡紧凑块；外部服务依赖 `aihot.news`，每家在「AI 工具」里单独可关；离屏截图用 `--reset-feed <slug>=<json>`、`TOKEI_RESET_SHOT=open`。详见 `docs/reset-announcements.md`。
- **资讯页**（2026-12-01，HTML 效果图 v1→v4 确认「头条榜 × 热度条」合并版 + 细节优化版）：底部标签栏第 3 格「资讯」（`PanelMode.news`，`NewsPageView.swift` / `NewsStore.swift` / `NewsFeed.swift`），顶部「热点 | 日报」切换（切换与翻天自动回顶，右上角刷新联动检查更新）。热点 = AIHOT 热点榜 Top 10：第 1 名大卡（整张可点展开）、第 2、3 名并排小卡（展开不重复打印标题）、第 4–10 名一行一条；正文用「柔和次文字色导读段 + 按句号/问号/感叹号拆分的圆点要点 + 数字金额高亮」，热点「AIHOT ↗」优先跳事件汇总页（`/story/`）；热度只用「多少个账号在讨论」（`participantCount`）。日报 = 日期刊头 + ‹ › 翻天、头条大卡（右上角展开与热点对齐，自动补齐来源与原文链接；全天仅 1 条且与头条重复时只显头条卡）、「今天共 N 条」分类比例条 + 分类筛选（「全部」下去重头条，单分类保留并标「头条」微标；AIHOT `highlights` 标「精选」微标；无摘要快讯右侧外链 `↗` 直达原文）；当天没大事显示 AIHOT 原话。「新」= 上次看资讯页之后新进榜（覆盖第 1–10 名）。外部服务依赖 `aihot.news`，设置 › 隐私与网络 › Tokei 自己里可关（关掉后底栏不显示）；联网规则见 `docs/runtime-side-effects.md`。离屏截图用 `--mode news --news-fixture <目录>`。
- **玻璃面板**：窗口级 `NSVisualEffectView`，背景渐变随当前工具变色（告急时变橙/红）。
- **小工具标签页**（2026-11-08，HTML 效果图上确认）：底部标签栏的「小工具」（2026-12-01 加了「资讯」后是第 6 格，共 7 格）（`PanelMode.tools`，`PanelView+Tools.swift`），放外接显示器、清洁键盘、擦屏幕、防休眠（时长记住上次选择）、久坐提醒，后续新增的小工具都加在这页（「更多工具」空占位卡 2026-11-26 删了）。标题栏图标顺序固定为：亮度 · 清洁键盘 · 擦屏幕 · 复制本页图（设置页隐藏；工具页 2026-11-09 起显示）· 固定 · 刷新；电源键已移除，「退出 Tokei」在设置页「系统」分区（菜单栏图标右键菜单也有）。叫「小工具」是为了不和总览的工具列表、设置的「AI 工具」重名；`KeepAwakeMenu` 组件已不在标题栏使用。离屏截图用 `--mode tools`。
- **一键切换主显示器**（2026-11-13，HTML 效果图上确认 A+B）：A = 小工具页「外接显示器」卡最上面的「主显示器」分段选择（当前主屏高亮，点另一块即切）；B = 标题栏相机与固定之间的 `rectangle.2.swap` 图标，恰好两块屏时一点互换。只接一块屏时都不出现。
  - 实现：`DisplayLayoutLogic.swift`（纯逻辑：选中屏挪到原点 `(0,0)`，其余整体平移，相对位置不变，`tests/test_display_layout.py` 单测）、`MainDisplay.swift`（`CGConfigureDisplayOrigin` + `.permanently`，和系统设置里改一样且重启后保留；`TOKEI_BRIGHTNESS_DEMO=1`/离屏模式用假数据）。
- **外接显示器亮度**（2026-11-08，HTML 效果图上确认）：标题栏最左的太阳按钮（有外接显示器且 DDC 读得通时才出现），点开面板内的液态玻璃弹层：胶囊滑块 + 0/25/50/75/100 分段档位。
  - 文件：`BrightnessLogic.swift`（DDC 数据包、回包解析、百分比与档位换算，纯逻辑，`tests/test_brightness.py` 单测）、`MonitorBrightness.swift`（`DDCChannel` 经苹果私有的 `IOAVService` 发 DDC 指令 + `BrightnessModel` 状态，拖动时只发最新值）、`BrightnessPopover.swift`（叠层、定位、胶囊、档位、玻璃）；`PanelView` 只加了按钮、叠层和设置里的开关（`brightnessControlEnabled`）。
  - 弹层**必须画在面板窗口里面**（SwiftUI 叠层），不能另开浮窗：独立窗口会让鼠标一移上去就触发「鼠标移开自动收起」。
  - 三个 `IOAVService*` 私有符号必须走 `dlsym` 运行时查找（`AVServiceAPI`，由 `tests/test_architecture_boundaries.py` 守卫），不能改回 `@_silgen_name` 直接链接。只在面板打开、插拔显示器时探测，不联网。目前只控第一台外接显示器。
  - 离屏截图不碰硬件：`TOKEI_BRIGHTNESS_DEMO=1` 假装有一台 DELL，`TOKEI_BRIGHTNESS_SHOT=open` 让弹层展开。
- **设置与入口梳理**（2026-11-26，效果图 `~/Downloads/tokei-redesign-设置与入口梳理-v2.html`，二级样式选 B）：
  - 设置目录 6 行分三组（`SettingsPage.groups`）：显示（外观与皮肤、菜单栏与提醒）/ 数据来源（AI 工具、隐私与网络）/ 数据（多设备同步、数据与维护），目录底部「系统」卡 = 版本与更新 + 登录时启动 + 退出。
  - **一样东西只有一个家**：每个 AI 工具一行（「显示在总览」开关），点开是它的全部二级设置（联网查询、授权、密钥，各自「保存」）；二级一律小一号（`PanelSwitchStyle(size: .mini)`、`settingsChildToggle`），左边工具色细线（`settingsDisclosureRow(child: true)`）。Claude 的编号、邮箱 / 套餐、隐藏未登录在账号页 Claude 卡「账号管理」。
  - 「隐私与网络」是联网一览：Tokei 自己的开关（应用活跃统计、模型价格自动核对）+ 各工具联网查询的开 / 关，点一行跳到 AI 工具里那一行。
  - 深链：`openSettings(_:row:)` 进子页、展开那一行、滚过去闪一下；工具卡「去设置」、账号页 Grok、同步失败三角都走它（`tests/test_settings_links.py` 守卫）。
- **动画**：切页淡入淡出 + 卡片依次浮现、数字滚动、环和条生长、工具切换时背景色渐变、标签条/分段控件弹簧滑块、骨架屏；系统「减少动态效果」时降级为 0.12 秒淡入。

---

## 3. 界面设计细则

- **玻璃皮肤**：窗口是 `NSVisualEffectView`（`.popover`，`maskImage` 裁轮廓）+ SwiftUI 内容；面板宽 `Theme.panelWidth = 380`，四角同一圆角 20pt（`PanelContainerView.cornerRadius`，取自 `Theme.panelCornerRadius`），顶边贴菜单栏。悬停卡片在 macOS 26 起用液态玻璃（`PanelContainerView(liquid: true)`，`NSGlassEffectView`）；主面板保持普通毛玻璃；悬停卡片不抢焦点所以比 Dimble 面板略深，保持现状。
- **动效与折叠**（`Motion.swift`、`Disclosure.swift`，由 `tests/test_motion.py` 部分守卫）：
  - 动效统一引用 `Motion.swift`，不要各处手写 `.easeInOut(duration:)`。
  - 折叠/展开只用 `Disclosure.swift`（`DisclosureReveal(open:)` + `DisclosureChevron` + `Disclosure.toggle`），不要写 `if open { … }.transition(.opacity)` 或上下箭头互换。放进带 spacing 的 VStack 时，标题行和内容包一层 `spacing: 0` 的 VStack、间距写在内容的 `.padding(.top)` 里，收起时才不留空。
  - **窗口的大小和位置永远不做动画**（窗口是固定画布），后台每 10 秒的自动刷新只让数字、环、条动，不让整页排版晃。
- **液态深色分层**（由 `tests/test_liquid_dark_surfaces.py` 守卫）：内容卡片走 `LiquidContentSurface`，分段控件槽走 `LiquidTrackSurface`，独立小控件走 `LiquidControlSurface`；液态玻璃质感只留在选中镜片和标签栏上，视图里不许直接用 `LiquidGlassSurface`。
- **多窗口额度配色（通用规则，表盘环、额度条、图例圆点一律照此）**：同一工具的多个额度窗口用**工具色的深浅**区分，按窗口从短到长（5h → 周 → 月）不透明度 `1 / 0.68 / 0.46`；标签前的小圆点与条同色同浅。告急不分层：≤30% 橙、≤15% 红，一律满色；过期读数再 ×0.45。新增多窗口额度显示统一走 `Theme` 里的同一个函数。
- **菜单栏**：`MenuBarDynamic`（「在用」图标环 + 剩余 %）与 `MenuBarIdle`（「空闲」静音环）；过期读数变淡、窗口已重置写「—」。
