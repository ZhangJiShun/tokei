import SwiftUI
import AppKit
import TokeiUpdateSecurity

struct PanelView: View {
    let store: Store
    /// 面板视图树观察闸门而不是直接观察 Store：面板收起时 Store 的变化不会重算整棵树（见 StoreGate）。
    @ObservedObject var gate: StoreGate
    @ObservedObject var layout: PanelLayoutContext
    var scrollable: Bool
    /// 背景色、设置页「有数据」名单的缓存：没有变化的输入就不重新构造三十多张工具卡。
    @State var derivedCache = DerivedCache()

    init(store: Store, layout: PanelLayoutContext = PanelLayoutContext(), scrollable: Bool = true) {
        self.store = store
        self._gate = ObservedObject(wrappedValue: store.gate)
        self._layout = ObservedObject(wrappedValue: layout)
        self.scrollable = scrollable
    }

    final class DerivedCache {
        var cardsKey: String?
        var cards: [ToolCardItem] = []
        var tintKey: String?
        var tint: Color = Theme.accent
        var tintAt = Date.distantPast
        var activeKey: String?
        var activeIDs: Set<String>?
    }
    @State var sel: RangeKey = .today
    @State var codexResetCardsOpen = false
    /// 各工具卡片的「按模型列表」展开状态（按工具 ID 存放，取代原先 27 个分散布尔状态）。
    @State var openModelSections: Set<String> = []
    @State var expandedModels: Set<String> = []

    func modelListOpen(_ toolID: String) -> Binding<Bool> {
        Binding(
            get: { openModelSections.contains(toolID) },
            set: { open in
                if open { openModelSections.insert(toolID) } else { openModelSections.remove(toolID) }
            }
        )
    }
    /// 离屏截图检查用（Tokei --shot out.png --expand claude,codex --tab menuBar）；平时为空 / 默认。
    static var initialExpandedTools: Set<String> = []
    /// 离屏截图用：`--settings-page appearance|menubar|aiTools|privacy|sync|data` 直接渲染某个设置子页；nil = 目录。
    static var initialSettingsPage: SettingsPage?
    /// 离屏截图用：`--settings-open a,b` 让这几个折叠行一开始就展开。
    static var initialSettingsOpen: Set<String> = []
    /// 设置页当前打开的子页（nil = 目录）。
    @State var settingsPage: SettingsPage? = PanelView.initialSettingsPage
    /// 总览列表里展开了详情的工具。
    @State var expandedTools: Set<String> = PanelView.initialExpandedTools
    @State var notificationTool: String?
    /// 总览表盘当前看哪个工具（记住上次的选择；失效时退回第一个有额度的工具）。
    @AppStorage("overviewDialTool") var dialToolID = ""
    /// 这次打开面板时正在用的工具：表盘先停在它们身上，不写回 `dialToolID`；手动切换后作废，下次打开重新算。
    @State var dialAuto: [String] = []
    /// 多账号时，总览的表盘切换里不显示当前没登录的账号。
    @AppStorage("claudeHideSignedOut") var claudeHideSignedOut = false
    /// 面板背景的缓动光斑；关掉后静止。系统开了「减少动态效果」时也不动。
    @AppStorage("panelBackdropMotion") var backdropMotion = true
    /// 鼠标移出面板后自动收起（默认开）。固定住的面板不收。
    @AppStorage("panelAutoCollapse") var panelAutoCollapse = true
    /// 标签栏样式：悬浮（胶囊 + 「更多」圆钮，液态玻璃皮肤默认）/ 经典（原来贴底的 7 格）。2026-12-02 效果图定稿。
    @AppStorage(TabBarStyle.defaultsKey) var tabBarStyle = TabBarStyle.floating.rawValue
    /// 悬浮标签栏滚动时自动隐藏：页面在顶部藏起，往下滚出现、往上滚藏起。
    @AppStorage(TabBarStyle.autoFoldKey) var tabBarAutoFold = true
    /// 悬浮标签栏的动画：整条滑出（默认，12-03 用户选定）/ 圆钮（12-03 方案 A，可选）。
    @AppStorage(TabBarStyle.motionKey) var tabBarMotion = TabBarReveal.Mode.slide.rawValue
    /// 悬浮标签栏的隐藏规则（滚动、悬停、换页、打开面板）。用 @State 只持有、不订阅：它的状态只有
    /// `FloatingTabBar` 在看（那边 @ObservedObject）；这里订阅的话，每次滑出 / 滑下整个面板都要重算，
    /// 动画第一帧会顿一下。
    @State var tabFold = TabBarFoldModel()
    @State var brightnessOpen = false
    /// 标题栏「额外重置」胶囊点开的四家一览。
    @State var resetOverviewOpen = false
    @State var reminderOpen = false
    /// 四家一览点了某一行：展开那家卡片后滚到它的重置区。
    @State var resetScrollTarget: String?
    /// 总览工具行展开 / 收起时的跟随滚动（见 `followToolDisclosure`）。
    @State var toolScrollMetrics = ToolScrollMetrics()
    /// 滚动内容底部临时垫出的空白：滚动和高度同时动时，不让滚动区按当下的内容高度把滚动位置卡住或弹回。
    @State var toolScrollSlack: CGFloat = 0
    /// 面板皮肤：每日轮换（七曜，默认）或固定某一套（含玻璃原版），见 Skin.swift。
    @AppStorage(SkinChoice.defaultsKey) var skinChoice = SkinChoice.rotate
    /// 菜单栏动态显示：用哪个 AI 工具，菜单栏就换成它的图标环 + 剩余用量。
    @AppStorage(DynamicMenuBarSettings.enabledKey) var menuBarDynamic = true
    @AppStorage(DynamicMenuBarSettings.holdKey) var menuBarDynamicHold = 180.0
    @AppStorage(DynamicMenuBarSettings.windowKey) var menuBarDynamicWindow = DynamicWindowChoice.tightest.rawValue
    /// 「参与的工具」开关：登记表里每个工具一个，存在各自的 defaultsKey 里；
    /// 改动时加一，让设置页和菜单栏跟着刷新。
    @State var dynamicToolTick = 0
    /// 新建的面板从哪一页开始。离屏截图检查各页面用它（Tokei --shot out.png --mode settings）；
    /// 平时恒为卡片页。
    static var initialMode: PanelMode = .cards
    /// 离屏截图（--expand-models）时把按模型列表全部展开，方便检查明细行。
    static var expandModelsForShot = false
    /// 离屏截图（--reset-feed）注入了公告数据的产品：强制显示它们的「额外重置」胶囊、角标和卡片块。
    static var resetPreviewSources: Set<ResetSource> = []
    @State var mode: PanelMode = PanelView.initialMode
    /// 正在后面悄悄搭的下一页（见 `go(to:)`）：搭好、提交完，下一轮才正式换成 `mode`。
    @State var incoming: PanelMode?
    /// 留着不拆的主页面（2026-12-04 方案 4「页面常驻」，见 `keepablePageKeys`）：切走只是藏到后面，切回来不用重搭，
    /// 换页只换显示，底栏镜片按下当帧就能起步。
    @State var keptPages = KeptPages()
    /// 空闲预搭排了一次就加一；面板关上、又排了新的一次时，旧的那次作废（见 `schedulePrewarm`）。
    @State var prewarmSerial = 0
    /// 统计页「额度 | 用量」、资讯页「热点 | 日报」里已经搭好的那几半（`KeepAliveSwitch` 报上来）：
    /// 顶部切换据此决定镜片按下当帧就走，还是等那一半搭好再滑。
    @State var statsBuilt: Set<PanelMode> = []
    @State var newsBuilt: Set<NewsSection> = []
    /// 「统计」标签里上次看的是额度页还是用量（数据页）：点底部「统计」回到这一半。
    @State var lastStatsMode: PanelMode = .quotaHistory
    /// 「资讯」页顶部「热点 | 日报」停在哪一边（面板开着期间记住，切走再回来不变）。
    @State var newsSection: NewsSection = PanelView.initialNewsSection
    /// 日报翻天时自增，通知外部滚动区回到顶部。
    @State var newsScrollTopTick = 0
    /// 离屏截图（--news-section daily）从日报那一边开始。
    static var initialNewsSection: NewsSection = .hot
    @State var trailProjects: [TrailProject]?
    enum PanelMode: String {
        case cards, quotaHistory, dashboard, news, accounts, projects, tools, settings
        /// 额度页、数据页同属底部「统计」标签。
        var isStats: Bool { self == .quotaHistory || self == .dashboard }
        /// 页面的身份：统计的额度、用量是同一页里的两半（页内切换），算一页。
        var pageKey: String { isStats ? PanelView.statsTabID : rawValue }
    }
    /// 常驻页名单。记着搭它们时的皮肤：换皮肤整棵内容树重建（`contentIdentity`），旧名单跟着作废，不会一口气把几页全重搭。
    struct KeptPages: Equatable {
        var identity = ""
        var keys: Set<String> = []
        /// 处理过的最后一次清理信号（`PanelTrimModel.token`）。
        var trimToken = 0
    }
    enum ToolCardPresentation: Equatable {
        case standard
        case compactStatus
    }
    struct ToolCardItem: Identifiable {
        let id: String
        let name: String
        let visible: Bool
        let active: Bool
        let tint: Color
        var presentation: ToolCardPresentation = .standard
        private var makeContent: (() -> AnyView)?
        /// 详情内容惰性构建：列表里折叠着的工具不会去算它那一整块视图。
        var content: AnyView { makeContent?() ?? AnyView(EmptyView()) }

        func metadataOnly() -> ToolCardItem {
            var copy = self
            copy.makeContent = nil
            return copy
        }

        init(id: String, name: String, visible: Bool, active: Bool, tint: Color,
             presentation: ToolCardPresentation = .standard,
             content: @autoclosure @escaping () -> AnyView) {
            self.id = id
            self.name = name
            self.visible = visible
            self.active = active
            self.tint = tint
            self.presentation = presentation
            self.makeContent = content
        }
    }
    @AppStorage("showClaude") var showClaude = true
    @AppStorage("showCodex") var showCodex = true
    @AppStorage("showGemini") var showGemini = true
    @AppStorage("showCursor") var showCursor = false
    @AppStorage("showZed") var showZed = false
    @AppStorage("showSub2API") var showSub2API = false
    @AppStorage("showZai") var showZai = false
    @AppStorage("showGrok") var showGrok = true
    @AppStorage("showGrokBot") var showGrokBot = true
    @AppStorage("showDoubaoWork") var showDoubaoWork = true
    @AppStorage("showQoderIde") var showQoder = true
    @AppStorage("showQoderWork") var showQoderWork = true
    @AppStorage("showQoderCli") var showQoderCli = true
    @AppStorage("showQoderCliCN") var showQoderCliCN = true
    @AppStorage("showHermes") var showHermes = true
    @AppStorage("showZcode") var showZcode = true
    @AppStorage("showMimoCode") var showMimoCode = true
    @AppStorage("showOpenClaw") var showOpenClaw = true
    @AppStorage("showPi") var showPi = true
    @AppStorage("showPrimeAgent") var showPrimeAgent = true
    @AppStorage("showWorkBuddy") var showWorkBuddy = true
    @AppStorage("showWorkBuddyAI") var showWorkBuddyAI = true
    @AppStorage("showCodeBuddy") var showCodeBuddy = true
    @AppStorage("showDeepSeekHarness") var showDeepSeekHarness = true
    @AppStorage("showOpenCode") var showOpenCode = true
    @AppStorage("showQwenCode") var showQwenCode = true
    @AppStorage("showQwenWork") var showQwenWork = true
    @AppStorage("showKimiCode") var showKimiCode = true
    @AppStorage("showMuseCode") var showMuseCode = true
    @AppStorage("showCmdCode") var showCmdCode = true
    @AppStorage("showCopilot") var showCopilot = true
    @AppStorage("showDevin") var showDevin = true
    @AppStorage("showMiniMax") var showMiniMax = true
    /// 默认关闭：Grok 额度只读本地日志；开启后才用登录凭据请求实时账单接口。
    @AppStorage("grokLiveQuotaEnabled") var grokLiveQuotaEnabled = false
    /// 默认关闭：显式授权后复用 Grok Bot 或 Cursor 登录态查询官方额度。
    @AppStorage("grokBotQuotaEnabled") var grokBotQuotaEnabled = false
    /// 默认关闭：开启后仅查询千问办公桌面端暴露在本机回环地址上的额度接口。
    @AppStorage("qwenWorkQuotaEnabled") var qwenWorkQuotaEnabled = false
    @AppStorage("doubaoWorkQuotaEnabled") var doubaoWorkQuotaEnabled = false
    /// 默认关闭：开启后复用 OpenCode 的登录态或它已配置的 Go 密钥查询 Go / Go Plus 额度。
    @AppStorage("openCodeGoQuotaEnabled") var openCodeGoQuotaEnabled = false
    /// 默认关闭：仅在 Desktop 缓存不可用时复用 Claude Code CLI 登录态查询官方额度。
    @AppStorage(ResetSource.codex.enabledKey) var codexResetAnnouncementsEnabled = true
    @AppStorage(ResetSource.antigravity.enabledKey) var antigravityResetAnnouncementsEnabled = true
    @AppStorage(ResetSource.claude.enabledKey) var claudeResetAnnouncementsEnabled = true
    @AppStorage(ResetSource.grokBot.enabledKey) var grokBotResetAnnouncementsEnabled = true
    @AppStorage(AppPreferences.aihotNewsEnabled.name) var aihotNewsEnabled = true
    @AppStorage("codexSubscriptionLookupEnabled") var codexSubscriptionLookupEnabled = true
    @AppStorage("codexLiveQuotaEnabled") var codexLiveQuotaEnabled = true
    @AppStorage("autoPricingEnabled") var autoPricingEnabled = true
    @AppStorage(ActivityReporter.enabledKey) var activityStatisticsEnabled = true
    /// 菜单栏额度来源（与显示卡片独立），每项是一个具体窗口。
    /// 只有历史上就默认开的 Claude 5h 与 Codex 周保持默认开，其余窗口默认关，避免抢占状态栏。
    @AppStorage(MenuBarQuotaSource.claude5h.defaultsKey) var menuBarQuotaClaude5h = true
    @AppStorage(MenuBarQuotaSource.claudeWeek.defaultsKey) var menuBarQuotaClaudeWeek = false
    @AppStorage(MenuBarQuotaSource.claudeFable.defaultsKey) var menuBarQuotaClaudeFable = false
    @AppStorage(MenuBarQuotaSource.codex5h.defaultsKey) var menuBarQuotaCodex5h = false
    @AppStorage(MenuBarQuotaSource.codexWeek.defaultsKey) var menuBarQuotaCodexWeek = true
    @AppStorage(MenuBarQuotaSource.kimi5h.defaultsKey) var menuBarQuotaKimi5h = false
    @AppStorage(MenuBarQuotaSource.kimiSubscription.defaultsKey) var menuBarQuotaKimiSubscription = false
    @AppStorage(MenuBarQuotaSource.grok.defaultsKey) var menuBarQuotaGrok = false
    @AppStorage(MenuBarQuotaSource.antigravityGemini5h.defaultsKey) var menuBarQuotaAntigravityGemini5h = false
    @AppStorage(MenuBarQuotaSource.antigravityGeminiWeek.defaultsKey) var menuBarQuotaAntigravityGeminiWeek = false
    @AppStorage(MenuBarQuotaSource.antigravityClaudeGPT5h.defaultsKey) var menuBarQuotaAntigravityClaudeGPT5h = false
    @AppStorage(MenuBarQuotaSource.antigravityClaudeGPTWeek.defaultsKey) var menuBarQuotaAntigravityClaudeGPTWeek = false
    @AppStorage(MenuBarQuotaSource.antigravityArgonWeek.defaultsKey) var menuBarQuotaAntigravityArgonWeek = false
    @State var refreshSpin = false
    @State var refreshClickedAt = Date.distantPast
    @State var copyFeedback = false
    @State var copiedToolID: String?

    var toolVisibility: UsageToolVisibility {
        UsageToolVisibility(
            claude: showClaude, codex: showCodex, gemini: showGemini,
            cursor: showCursor, zed: showZed, sub2api: showSub2API, zai: showZai,
            grok: showGrok,
            grokBot: showGrokBot,
            doubaoWork: showDoubaoWork,
            qoder: showQoder, qoderwork: showQoderWork, qodercli: showQoderCli,
            qodercliCN: showQoderCliCN,
            hermes: showHermes, zcode: showZcode, mimocode: showMimoCode,
            openclaw: showOpenClaw, pi: showPi, primeAgent: showPrimeAgent,
            workbuddy: showWorkBuddy, workbuddyAI: showWorkBuddyAI,
            codebuddy: showCodeBuddy,
            deepseekHarness: showDeepSeekHarness,
            opencode: showOpenCode, qwencode: showQwenCode, kimicode: showKimiCode,
            musecode: showMuseCode, cmdcode: showCmdCode, copilot: showCopilot,
            devin: showDevin, minimax: showMiniMax
        )
    }

    var hasMultipleDevices: Bool { store.syncEnabled && !store.peers.isEmpty }

    var maxPanelHeight: CGFloat {
        layout.contentSize.height
    }

    var debugSummary: String {
        guard !debugOutput.isEmpty else { return "" }
        let lines = debugOutput.components(separatedBy: .newlines)
        let exit = lines.first(where: { $0.hasPrefix("exit:") }) ?? ""
        let json = lines.first(where: { $0.hasPrefix("json:") }) ?? ""
        let errors = lines.first(where: { $0.hasPrefix("errors:") }) ?? ""
        return [exit, json, errors].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// 每一页要多宽：所有页面同宽。换页不再改变宽度，也就不会触发弹窗重新摆放（issue #105）。
    func pageWidth(for mode: PanelMode) -> CGFloat { Theme.panelWidth }

    var body: some View {
        let w = pageWidth(for: mode)
        Group {
            if scrollable {
                // 标题栏与底部标签栏固定，只有中间的内容区滚动。
                VStack(spacing: 0) {
                    headerBar
                    // 每一页是自己的滚动视图（按 `pageKey` 区分，相当于 `.id(mode)`）：切页时新页淡入、旧页淡出，
                    // 滚动位置回到顶部。统计页的额度 | 用量是页内切换（KeepAliveSwitch），同一个 pageKey，不算换页。
                    // 换页分两步（见 `go(to:)`）：新页先放在当前页后面悄悄搭好（看不见、不能点、卡片先不浮现），
                    // 下一轮才淡入并轻轻上浮、旧页很快淡出。动的只是内容；窗口是固定画布，大小和位置不会跟着动（见 Motion.swift）。
                    ZStack(alignment: .top) {
                        // 2026-12-04 方案 4：总览、统计、资讯、账号看过（或空闲时预搭过）就留着，切走只是藏到后面（`keptPages`）。
                        ForEach(pageSlots, id: \.pageKey) { m in
                            let shown = m.pageKey == mode.pageKey
                            pageScroll(for: m)
                                .opacity(shown ? 1 : 0)
                                .offset(y: shown || Motion.reduced ? 0 : 6)
                                // 常驻页切走时只是藏起来（不走被拆掉时的淡出过渡）：仍和原来一样 0.1 秒很快淡出让位，新页按 pageReveal 淡入上浮。
                                .animation(shown ? Motion.pageReveal : Motion.pageOut, value: shown)
                                .allowsHitTesting(shown)
                                .accessibilityHidden(!shown)
                                .zIndex(shown ? 1 : 0)
                                .environment(\.tokeiPageActive, shown)
                                // 藏在后面的页不跑骨架微光、呼吸灯这类连续动画。
                                .environment(\.tokeiPanelVisible, shown && (RenderMode.offscreen || gate.isOpen))
                                .transition(Motion.pageTransition)
                        }
                    }
                    // 悬浮标签栏浮在页面上（内容从它下面滚过去），经典样式仍贴在底部占一行。
                    .overlay(alignment: .bottom) {
                        if usesFloatingTabBar {
                            GeometryReader { geo in
                                floatingTabBar.frame(width: geo.size.width, height: geo.size.height, alignment: .bottom)
                                    // 藏起来时整条滑到页面底边下面：裁掉，不画到面板外。
                                    .clipped()
                            }
                        }
                    }
                    if !usesFloatingTabBar { tabBar }
                }
                // 换语言、换皮肤时整棵内容树重建：各页面是独立视图，输入不变时不会自己重算文案和配色。
                .id(contentIdentity)
                .frame(width: w)
                .frame(maxHeight: maxPanelHeight)
            } else {
                // 离屏截图用的自然高度分支：不套滚动视图，也不钉到 layout 的尺寸上。
                // 真实面板的高度只取屏幕上限（PanelPlacement.panelSize），不看这里。
                VStack(spacing: 0) {
                    headerBar
                    pageContent(for: mode)
                        .padding(.horizontal, Theme.outerPad)
                        .padding(.vertical, 4)
                    tabBar
                }
                .id(contentIdentity)
                // 数据 / 项目 / 额度页的内容是异步加载的，截图那一刻往往还是空的或很短；
                // 给个下限，截出来的图不至于只剩一条。
                .frame(minHeight: mode == .cards || mode == .settings ? nil : 720, alignment: .top)
                .frame(width: w, alignment: .top)
            }
        }
        .frame(
            width: scrollable ? layout.contentSize.width : nil,
            height: scrollable ? layout.contentSize.height : nil,
            alignment: .top
        )
        .modifier(BrightnessLayer(open: $brightnessOpen, panelVisible: store.popoverVisible,
                                  store: store, awakeMinutes: toolsAwakeMinutes))
        .modifier(ResetOverviewLayer(open: $resetOverviewOpen, sources: resetSources,
                                     panelVisible: store.popoverVisible, onSelect: openResetDetail))
        .modifier(ReminderLayer(open: $reminderOpen, usage: store.usage, panelVisible: store.popoverVisible,
                                onJump: openAccountCard, onDataChanged: { store.refresh() }))
        .background { PanelBackdrop(tint: backdropTint, skin: store.skin) }
        .environment(\.maskPersonalInfo, store.captureMode)
        .environment(\.cardShareCapture, store.cardCaptureMode)
        .environment(\.tokeiPanelVisible, RenderMode.offscreen ? true : gate.isOpen)
        .tint(Theme.accent)
        // 换到宽度不同的页面时，由 App 按新页面重新摆放弹窗（issue #105）。
        .onChange(of: mode) { next in
            if next.isStats { lastStatsMode = next }
            if usesFloatingTabBar { tabFold.interacted() }
            layout.pageDidChange(next.rawValue, width: pageWidth(for: next))
            // 进到「统计」页且切页动画跑完后，悄悄预热「用量」缓存，切过去时直接有数不再先出骨架再换页。
            if next == .quotaHistory, store.popoverVisible, !RenderMode.offscreen {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    guard mode.isStats, store.popoverVisible else { return }
                    DashboardRepository.shared.load(.all, force: false)
                }
            }
        }
        .onChange(of: store.quotaNavigationTool) { tool in
            guard let tool else { return }
            notificationTool = tool
            dialToolID = tool
            dialAuto = []
            expandedTools.insert(tool)
            go(to: .cards)
            store.quotaNavigationTool = nil
        }
        .onChange(of: store.subscriptionNavigationTool) { tool in
            guard let tool else { return }
            openAccountCard(tool)
            store.subscriptionNavigationTool = nil
        }
        .onAppear {
            syncTabFoldSettings()
            schedulePrewarm()
        }
        // 换皮肤整棵内容树重建，常驻页名单作废（见 `keptPageKeys`）：打开着的话再慢慢预搭回来。
        .onChange(of: contentIdentity) { _ in schedulePrewarm() }
        // 面板关了很久（`AppStore.trimIdleMemoryCaches`）：放掉藏在后面的常驻页。
        .onReceive(store.panelTrimModel.$token) { trimKeptPages(token: $0) }
        // 关掉资讯：它从常驻名单里删掉（不只是不显示），再打开时重新走预搭（日报那一边不预搭）。
        .onChange(of: aihotNewsEnabled) { enabled in if !enabled { forgetKept(PanelMode.news.rawValue) } }
        .onChange(of: tabBarStyle) { _ in syncTabFoldSettings() }
        .onChange(of: tabBarAutoFold) { _ in syncTabFoldSettings() }
        .onChange(of: tabBarMotion) { _ in syncTabFoldSettings() }
        .onChange(of: store.popoverVisible) { visible in
            if usesFloatingTabBar {
                if visible {
                    syncTabFoldSettings()
                    // 等新页面的滚动区就位（量得出能不能滚）再决定开面板时是否直接藏起。
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { tabFold.panelOpened() }
                } else {
                    tabFold.panelClosed()
                }
            }
            if visible {
                // 从额度提醒跳进来的，停在提醒的那个工具上，不自动换。
                dialAuto = (notificationTool == nil && store.quotaNavigationTool == nil) ? store.dialAutoCandidates : []
                schedulePrewarm()
            } else {
                // dialAuto 不在这里清：收起动画里表盘不该跳回别的工具，下次打开会重新算。
                notificationTool = nil
                prewarmSerial &+= 1
            }
        }
        .onChange(of: skinChoice) { _ in store.refreshSkin() }
    }

    /// 背景渐变的颜色：跟着表盘当前的工具走；它的第一个额度告急时变橙 / 红。
    var backdropTint: Color {
        guard let u = store.usage else { return Theme.accent }
        // 算一次要构造三十多张工具卡再算全部额度区间；输入没变（用量内容、所选时间范围、表盘工具、
        // 显示开关、皮肤）就直接用上次的结果。额度的「已重置 / 过期」跟时间有关，所以最长信 30 秒。
        let key = derivedInputsKey()
        let cache = derivedCache
        if cache.tintKey == key, Date().timeIntervalSince(cache.tintAt) < 30 { return cache.tint }
        let tint: Color
        if let tool = dialSelection(in: dialTools(for: u, cards: cachedToolCards(for: u))) {
            if let first = tool.windows.first, !first.stale, !first.resetPassed(now: Date()) {
                tint = Theme.quotaTint(remaining: first.remaining, base: tool.tint)
            } else {
                tint = tool.tint
            }
        } else {
            tint = Theme.accent
        }
        cache.tintKey = key
        cache.tint = tint
        cache.tintAt = Date()
        return tint
    }

    /// 展开的详情才需要带闭包的完整卡片；同一次刷新里第一行展开时算一次，其余行共用。
    final class LazyToolCards {
        private let make: () -> [ToolCardItem]
        private(set) lazy var value: [ToolCardItem] = make()
        init(_ make: @escaping () -> [ToolCardItem]) { self.make = make }
    }

    func cachedToolCards(for usage: Usage) -> [ToolCardItem] {
        let key = derivedInputsKey()
        if derivedCache.cardsKey != key {
            derivedCache.cards = toolCards(for: usage).map { $0.metadataOnly() }
            derivedCache.cardsKey = key
        }
        return derivedCache.cards
    }

    /// `toolCards` / `dialTools` 的全部输入合成一个键。
    func derivedInputsKey() -> String {
        "\(store.usageRevision)|\(sel)|\(dialToolID)|\(dialAuto.joined(separator: ","))|\(notificationTool ?? "")|\(claudeHideSignedOut)|\(store.skin.rawValue)|\(qwenWorkQuotaEnabled)|\(openCodeGoQuotaEnabled)|\(codexResetAnnouncementsEnabled)\(antigravityResetAnnouncementsEnabled)\(claudeResetAnnouncementsEnabled)\(grokBotResetAnnouncementsEnabled)|\(toolVisibility)"
    }

    /// 内容树的身份：皮肤变了就整棵重建（配色 token 是全局的，不重建的话没变化的视图不会重新取色）。
    var contentIdentity: String { store.skin.rawValue }

    /// 标题栏 + 首页多一条时间范围切换，固定在面板顶部。
    var headerBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            // 总览的时间范围切换已挪进「用量一体卡」（2026-11-25 效果图 v9），标题栏下不再有这一条。
            // 「统计」的「额度 | 用量」切换固定在标题栏下面（不跟着页面重建），液态玻璃镜片才能滑过去。
            if mode.isStats {
                statsSwitcher
                    .padding(.horizontal, PanelTabBar.edgeInset - Theme.outerPad)
            } else if mode == .news {
                newsSwitcher
                    .padding(.horizontal, PanelTabBar.edgeInset - Theme.outerPad)
            }
        }
        .padding(.horizontal, Theme.outerPad)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    /// 底部 7 个标签：总览 · 统计 · 资讯 · 账号 · 项目 · 小工具 · 设置（资讯可在设置里关掉）。
    var panelTabs: [PanelTab] {
        [
            .init(id: PanelMode.cards.rawValue, icon: "square.grid.2x2", label: L("总览")),
            // 额度页和数据页合成一个「统计」标签，页面顶部「额度 | 用量」切换（两页内容原样不动）。
            .init(id: Self.statsTabID, icon: "chart.bar", label: L("统计")),
        ] + (aihotNewsEnabled ? [
            // AIHOT 热点榜 + 日报（2026-12-01 效果图 v4）；设置 › 隐私与网络 里关掉后整格不显示。
            PanelTab(id: PanelMode.news.rawValue, icon: "newspaper", label: L("资讯")),
        ] : []) + [
            .init(id: PanelMode.accounts.rawValue, icon: "person.2", label: L("账号")),
            .init(id: PanelMode.projects.rawValue, icon: "folder", label: L("项目")),
            .init(id: PanelMode.tools.rawValue, icon: "wrench.and.screwdriver", label: L("小工具")),
            .init(id: PanelMode.settings.rawValue, icon: "gearshape", label: L("设置")),
        ]
    }

    var selectedTabID: String { mode.pageKey }
    /// 有待装的新版本时「设置」挂橙点（悬浮样式下挂在「更多」圆钮和折叠圆钮上）。
    var badgedTabs: Set<String> { updater.pendingUpdateTag == nil ? [] : [PanelMode.settings.rawValue] }

    /// 悬浮标签栏只在液态玻璃皮肤下用（其他皮肤的底栏各有自己的造型）；设置里选了经典就贴底。
    var usesFloatingTabBar: Bool { Theme.liquid && tabBarStyle != TabBarStyle.classic.rawValue }

    func selectTab(_ id: String) {
        if id == Self.statsTabID {
            guard !(incoming ?? mode).isStats else { return }
            go(to: mode.isStats ? mode : lastStatsMode)
            return
        }
        // 已在设置的子页里，再点「设置」回到目录（系统设置、iOS 都是这样）。
        if id == PanelMode.settings.rawValue, mode == .settings, incoming == nil, settingsPage != nil {
            withAnimation(Motion.page) { settingsPage = nil }
            return
        }
        // 和「将要显示的页」比（后面正搭着别的页时，再点当前页 = 取消那一页，交给 go(to:)）。
        guard let next = PanelMode(rawValue: id), next != (incoming ?? mode) else { return }
        go(to: next)
    }

    /// 此刻要摆出来的页：当前页、正在后面搭的下一页（如果有）、藏在后面的常驻页。
    /// 按固定顺序排（不按谁是当前页挪位置）：ForEach 里的页挪位置会让 SwiftUI 搬动底下的滚动视图。
    var pageSlots: [PanelMode] {
        let kept = keptPageKeys
        let next = incoming?.pageKey
        return Self.pageOrder.compactMap { (key: String) -> PanelMode? in
            if key == mode.pageKey { return mode }
            if key == next { return incoming }
            guard kept.contains(key) else { return nil }
            if key == Self.statsTabID { return lastStatsMode }
            return PanelMode(rawValue: key)
        }
    }

    /// 所有页面的固定顺序（同底栏）。
    static let pageOrder: [String] = [PanelMode.cards.rawValue, statsTabID, PanelMode.news.rawValue, PanelMode.accounts.rawValue,
                                      PanelMode.projects.rawValue, PanelMode.tools.rawValue, PanelMode.settings.rawValue]

    /// 常驻的主页面：悬浮底栏胶囊里那 4 格（总览、统计、资讯、账号）。项目、小工具、设置不常驻：
    /// 进得少，项目页还会扫本机目录，留着占内存不划算，仍按两步换页（见 `go(to:)`）。
    static let keepablePageKeys: [String] = [PanelMode.cards.rawValue, statsTabID, PanelMode.news.rawValue, PanelMode.accounts.rawValue]

    func isKeepable(_ key: String) -> Bool {
        Self.keepablePageKeys.contains(key) && (key != PanelMode.news.rawValue || aihotNewsEnabled)
    }

    /// 现在真正留着的常驻页（换了皮肤的旧名单不算，资讯关掉后它也不算）。
    var keptPageKeys: Set<String> {
        guard keptPages.identity == contentIdentity else { return [] }
        return keptPages.keys.filter(isKeepable)
    }

    /// 这一页点过去能不能马上显示（就是当前页，或已经搭好留在后面）：能的话底栏镜片按下当帧就起步，
    /// 不能的话镜片等新页搭好再滑（`LiquidTrack` / `ChoiceSegmented` 的 `ready`）。
    func pageIsReady(_ key: String) -> Bool {
        guard scrollable else { return false }
        return key == mode.pageKey || keptPageKeys.contains(key)
    }

    /// 把这一页记进常驻名单（不动画；它已经搭好在那里，或者下一轮会在后面悄悄搭好）。
    func keep(_ key: String) {
        guard scrollable, isKeepable(key) else { return }
        var next = keptPages
        if next.identity != contentIdentity { next = KeptPages(identity: contentIdentity, keys: [], trimToken: next.trimToken) }
        guard !next.keys.contains(key) else { return }
        next.keys.insert(key)
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) { keptPages = next }
    }

    /// 面板打开、安静下来以后，把还没搭的常驻页一页一页在后面悄悄搭好（看不见、卡片先不浮现、不联网），
    /// 之后第一次点过去也是镜片按下就走。搭一页会占住界面线程 0.1 秒上下，所以等打开的动画跑完再来，
    /// 一页一页隔开搭；正在换页就等换完，面板关上就停。资讯停在「日报」时不预搭（日报一出现就会联网拉当天那期）。
    func schedulePrewarm(after delay: Double = 1.0) {
        guard scrollable, !RenderMode.offscreen else { return }
        prewarmSerial &+= 1
        let serial = prewarmSerial
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard serial == prewarmSerial, store.popoverVisible else { return }
            guard incoming == nil else { schedulePrewarm(after: 0.6); return }
            let waiting = Self.keepablePageKeys.first { key in
                isKeepable(key) && !pageIsReady(key) && (key != PanelMode.news.rawValue || newsSection == .hot)
            }
            guard let key = waiting else { return }
            keep(key)
            schedulePrewarm(after: 0.5)
        }
    }

    /// 从常驻名单里删掉这一页（不在显示的话下一轮就拆掉）。
    func forgetKept(_ key: String) {
        guard keptPages.keys.contains(key) else { return }
        var next = keptPages
        next.keys.remove(key)
        keptPages = next
    }

    /// 面板关了很久（见 `AppStore.trimIdleMemoryCaches`）：放掉藏在后面的常驻页，只留眼前这一页；下次打开再慢慢预搭。
    func trimKeptPages(token: Int) {
        guard token != keptPages.trimToken else { return }
        let key = mode.pageKey
        keptPages = KeptPages(identity: contentIdentity, keys: isKeepable(key) ? [key] : [], trimToken: token)
    }

    /// 换页统一走这里（底栏、「更多」菜单、标题栏点 Tokei 回主页、四家一览跳总览、设置里的跳转、额度提醒跳总览）。
    /// 2026-12-03 实测：搭一页是重活（统计页一次占住界面线程 0.11–0.17 秒），这期间所有动画都停住。
    /// 原来新页一出来就开始淡入，搭页把淡入和底栏镜片冻在半路、搭完一下子跳过去——就是「卡一下」。现在分两步：
    /// 1. 这一轮把新页放在当前页后面悄悄搭好（看不见、不动画），`prepare` 也在这时做（比如设置该停在哪个子页）；
    /// 2. 搭好、提交完，下一轮才正式换过去：新页淡入上浮、旧页淡出，底栏镜片也在这一刻滑（见 `LiquidTrack`「顺序」），
    ///    动画开始前重活已经做完，中途不会再停。
    /// 同一页里的切换（统计的额度 | 用量、已在设置页里换子页）不分两步，直接带动画换。
    /// 2026-12-04 方案 4：已经搭好留在后面的常驻页（`keptPages`）不用再搭，直接换显示，和底栏镜片同一帧起步。
    func go(to next: PanelMode, prepare: () -> Void = {}) {
        guard scrollable, next.pageKey != mode.pageKey else {
            // 后面正搭着别的页时又回到当前页：那一页作废。
            incoming = nil
            withAnimation(Motion.page) {
                prepare()
                mode = next
            }
            return
        }
        // 要离开的这一页是常驻页的话先记下：换过去以后它藏到后面，不拆掉。
        keep(mode.pageKey)
        // 还有没预搭的页：往后推，别和这次的镜片滑动、新页淡入撞在一起（预搭一页占住界面线程 0.1 秒上下）。
        schedulePrewarm()
        var quiet = Transaction()
        quiet.disablesAnimations = true
        if keptPageKeys.contains(next.pageKey) {
            // 已经搭好在后面：这一轮就换过去——新页淡入上浮、旧页很快淡出藏到后面，中途没有搭页的重活。
            withTransaction(quiet) {
                prepare()
                incoming = nil
            }
            withAnimation(Motion.pageReveal) { mode = next }
            return
        }
        withTransaction(quiet) {
            prepare()
            incoming = next
        }
        Motion.afterCommit {
            // 这期间又点了别的页：以最后一次为准，这一步作废。
            guard incoming == next else { return }
            withAnimation(Motion.pageReveal) {
                mode = next
                incoming = nil
            }
        }
    }

    /// 经典样式：贴底的 7 格，固定在面板底部。
    var tabBar: some View {
        PanelTabBar(tabs: panelTabs, selected: selectedTabID,
                    badged: updater.pendingUpdateTag == nil ? [] : [PanelMode.settings.rawValue],
                    ready: { pageIsReady($0) }) { selectTab($0) }
    }

    /// 悬浮样式：前 4 个放胶囊里，其余进「更多」（资讯关掉时项目补位到外面）。
    var floatingTabBar: some View {
        let tabs = panelTabs
        return FloatingTabBar(mainTabs: Array(tabs.prefix(4)), moreTabs: Array(tabs.dropFirst(4)),
                              selected: selectedTabID, badged: badgedTabs, ready: { pageIsReady($0) },
                              model: tabFold) { selectTab($0) }
    }

    func syncTabFoldSettings() {
        tabFold.mode = tabBarMode
        tabFold.autoFold = usesFloatingTabBar && tabBarAutoFold
    }

    /// 设置里存的「标签栏动画」；认不出的值按默认的整条滑出。
    var tabBarMode: TabBarReveal.Mode { TabBarReveal.Mode(rawValue: tabBarMotion) ?? .slide }

    static let statsTabID = "stats"
    static let pageTopID = "page-top"

    /// 「统计」页顶部的「额度 | 用量」切换；多设备时右边带「本机 / 全部」（原来在数据页右上角）。
    var statsSwitcher: some View {
        HStack(spacing: 8) {
            ChoiceSegmented(options: [(id: PanelMode.quotaHistory, label: L("额度")),
                                      (id: PanelMode.dashboard, label: L("用量"))],
                            selection: Binding(get: { mode }, set: { next in
                                guard next != mode else { return }
                                // 两页常驻，切换只是显示其中一页（KeepAliveSwitch）。
                                mode = next
                            }),
                            prominent: true,
                            // 那一半已经搭好：镜片按下当帧就走；还没搭（第一次、预搭还没轮到）：等搭好再滑。
                            ready: { statsBuilt.contains($0) })
            if mode == .dashboard && hasMultipleDevices { deviceScopePicker }
        }
    }

    /// 「资讯」页顶部的「热点 | 日报」切换，样子和统计页的「额度 | 用量」一样。
    var newsSwitcher: some View {
        ChoiceSegmented(options: [(id: NewsSection.hot, label: L("热点")),
                                  (id: NewsSection.daily, label: L("日报"))],
                        selection: $newsSection,
                        prominent: true,
                        ready: { newsBuilt.contains($0) })
    }

    /// 悬浮底栏要在页面底部垫的空白：放得下滚到底时露着的样子（圆钮那种是圆钮，整条滑出那种是整条胶囊）。
    var floatingTabBarInset: CGFloat {
        usesFloatingTabBar ? FloatingTabBar.contentInset(tabBarMode) : 0
    }

    /// 某一页的滚动区。换页时会同时有两页（当前页和后面正在搭的下一页），所以按传进来的 `m` 画，不读 `mode`。
    @ViewBuilder
    func pageScroll(for m: PanelMode) -> some View {
        if m == .projects {
            ScrollView(.vertical, showsIndicators: true) {
                ProjectTrailView(cached: $trailProjects)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.horizontal, Theme.outerPad)
                    .padding(.vertical, 4)
                    .padding(.bottom, floatingTabBarInset)
                    .background { if usesFloatingTabBar { TabBarScrollProbe(model: tabFold) } }
                    // 「复制页面图」认这一页的滚动区（常驻页藏在后面时也在窗口里，不能按视图树找第一个）。
                    .background(PageScrollMarker())
                    // 滚动条跟随皮肤：无槽细滑块（接了鼠标也不出现白色的传统滚动条）。
                    .skinScroller()
                    .skinSceneAnchor(.scroll)
            }
        } else if m.isStats {
            // 统计页「额度 | 用量」两半各自一个滚动区，藏着的那一半放在后面另一个滚动区里（看过或预搭过就留着，切换当帧就走）。
            // 原来两半叠在同一个滚动区里：SwiftUI 每滚一下都要把滚动区里的整张视图依赖图过一遍，藏着的额度曲线
            // （每个点都有量位置和悬停区域）也跟着过，图大了一倍——2026-12-04 实测一半的帧超过 120Hz 的 8.3ms，
            // 分开后超的帧从约 650/1300 降到个位数。
            KeepAliveSwitch(selection: m, ids: [PanelMode.quotaHistory, PanelMode.dashboard],
                            trimModel: store.panelTrimModel, prewarm: true, fillsSpace: true,
                            onBuilt: { built in if statsBuilt != built { statsBuilt = built } }) { page in
                pageScrollArea(for: page)
            }
        } else {
            pageScrollArea(for: m)
        }
    }

    /// 一页的滚动区（项目页除外）。统计页的两半各用一个（见 `pageScroll(for:)`）。
    func pageScrollArea(for m: PanelMode) -> some View {
        // 正在显示、而且没有下一页在后面搭：只有这时才做「滚到四家一览那一行」这类跟着页面走的事。
        let live = m == mode && incoming == nil
        // 传给下面 task 的目标：只有正在显示的页拿得到。task 里只认这个值，不回头读 `resetScrollTarget`——
        // 不然后面搭的页一出现就读到目标开始等，正式换上来时被取消，取消分支会把目标清掉，换上来的页就不滚了（审查发现）。
        let scrollTarget = live ? resetScrollTarget : nil
        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                Color.clear.frame(height: 0).id(Self.pageTopID)
                pageContent(for: m)
                    .padding(.horizontal, Theme.outerPad)
                    .padding(.vertical, 4)
                    // 皮肤背景跟着这个滚动区协调（远景视差、地面贴内容底部）。
                    .skinSceneAnchor(.scroll)
                    .environment(\.toolScrollMetrics, toolScrollMetrics)
                    .padding(.bottom, toolScrollSlack)
                    // 悬浮标签栏盖在内容上：底部垫出它的高度，最后一行能滚到它上面。
                    .padding(.bottom, floatingTabBarInset)
                    .background { if usesFloatingTabBar { TabBarScrollProbe(model: tabFold) } }
                    // 「复制页面图」认这一页的滚动区（常驻页藏在后面时也在窗口里，不能按视图树找第一个）。
                    .background(PageScrollMarker())
                    .allowsHitTesting(!PerfVariant.noHit)
            }
            // 统计页「额度 | 用量」切到这一半：从顶部开始，不停在上次滚到的位置（两半各有滚动区，见 `pageScroll(for:)`）。
            // 资讯页「热点 | 日报」仍是同一个滚动区里的页内切换，见下面 newsSection。
            .onChange(of: mode) { next in
                if m.isStats, next == m { proxy.scrollTo(Self.pageTopID, anchor: .top) }
            }
            .onChange(of: newsSection) { _ in
                if m == .news { proxy.scrollTo(Self.pageTopID, anchor: .top) }
            }
            // 面板关上后滚回顶部：视图树关上后一直留着，不滚回去下次打开会停在上次滚到的地方
            // （看着像一打开就在底部），悬浮底栏「在顶部先藏起」也就不起作用。等关上一会儿再滚，看不到页面跳；
            // 这期间又打开了就不动。
            .onChange(of: store.popoverVisible) { visible in
                guard !visible, usesFloatingTabBar else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + TabBarFoldModel.scrollResetDelay) {
                    if !store.popoverVisible { proxy.scrollTo(Self.pageTopID, anchor: .top) }
                }
            }
            .onChange(of: newsScrollTopTick) { _ in
                if m == .news { proxy.scrollTo(Self.pageTopID, anchor: .top) }
            }
            // 常驻页被切走（藏到后面）：等淡出跑完滚回顶部，下次切回来和原来重新搭页一样从顶部开始。
            .onChange(of: m.pageKey == mode.pageKey) { shown in
                guard !shown else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + Motion.pageSettle) {
                    if m.pageKey != mode.pageKey { proxy.scrollTo(Self.pageTopID, anchor: .top) }
                }
            }
            // 四家一览点了一行：等卡片展开长好再滚到它的重置区。用 task(id:)：从别的页切回总览时
            // 这个滚动区是新建的，onChange 收不到初始值；用完清回 nil，下次点同一家也能再触发。
            // 新页还在后面搭时不开始：等它正式换上来（旧页同时离开，不会把目标提前清掉）。
            .task(id: scrollTarget) {
                guard let target = scrollTarget else { return }
                try? await Task.sleep(nanoseconds: 450_000_000)
                // 等待中被取消（比如切到没挂这个 task 的「项目」页）：仍是这次的目标就清掉，免得回总览时自己滚过去。
                guard !Task.isCancelled else {
                    if resetScrollTarget == target { resetScrollTarget = nil }
                    return
                }
                withAnimation(Motion.page) { proxy.scrollTo(target, anchor: .center) }
                resetScrollTarget = nil
            }
            // 工具行展开 / 收起：滚动和卡片高度用同一条弹簧同时走（见 followToolDisclosure）。
            // 只认总览页：换页时另一页（没有工具行）报上来的空表不能把总览量到的高度冲掉。
            .onPreferenceChange(RevealHeightsKey.self) { if m == .cards { toolScrollMetrics.contents = $0 } }
            .onChange(of: expandedTools) { [old = expandedTools] next in
                guard m == .cards else { return }
                followToolDisclosure(old: old, next: next, proxy: proxy)
            }
            // 深链跳到设置某一行：滚到那一行（它闪的同时）。
            .onChange(of: settingsFlashKey) { key in
                guard let key else { return }
                withAnimation(Motion.page) { proxy.scrollTo(key, anchor: .center) }
            }
        }
    }

    /// 总览工具行展开 / 收起时的跟随滚动（2026-12-01 录屏：原先卡片长完停半秒才滚，收起时整页瞬间弹回顶部）。
    /// · 展开：点下去就和高度同一条弹簧一起滚，目标直接是详情底部的锚点（它在长开过程中已经在最终位置），
    ///   卡片底边一路贴着可见区下沿（悬浮底栏时贴着底栏上沿）；卡片比可见区还高时改为行头贴上沿。本来就看得全的不动。
    /// · 收起：收完后滚动位置会超出范围的，和高度同一条弹簧一起往回滚，不再等内容变短后一下子弹回。
    /// 位置只在点击时向 AppKit 现量一次（ToolScrollMetrics），动画每帧不做测量；底部临时垫空白，防止滚动中途被卡住或弹回。
    func followToolDisclosure(old: Set<String>, next: Set<String>, proxy: ScrollViewProxy) {
        // 四家一览跳过来的展开有自己的滚动目标。
        guard resetScrollTarget == nil else { return }
        let opened = next.subtracting(old), closed = old.subtracting(next)
        guard opened.count + closed.count == 1, let id = opened.first ?? closed.first else { return }
        let opening = !opened.isEmpty
        let metrics = toolScrollMetrics
        guard let first = metrics.snapshot(id, slack: toolScrollSlack) else { return }
        // 序号放在引用盒子里：@State 在同一次更新里刚写完再读可能还是旧值（46232f9 因此整段不滚）。
        metrics.token += 1
        let token = metrics.token
        let bottomMargin: CGFloat = 6
        let barInset = floatingTabBarInset
        let noAnimation: Transaction = { var t = Transaction(); t.disablesAnimations = true; return t }()

        func releaseSlack(after seconds: Double) async {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if metrics.token == token { withTransaction(noAnimation) { toolScrollSlack = 0 } }
        }

        if opening {
            Task { @MainActor in
                // 第一次展开时内容刚搭出来，等几帧量到完整高度。
                var height = metrics.contents[id] ?? 0
                var tries = 0
                while height <= 0 && tries < 8 {
                    try? await Task.sleep(nanoseconds: 16_000_000)
                    tries += 1
                    height = metrics.contents[id] ?? 0
                }
                guard metrics.token == token, expandedTools.contains(id), height > 0 else { return }
                let snap = metrics.snapshot(id, slack: toolScrollSlack) ?? first
                let rowHeight = snap.header.height + height + bottomMargin
                // 悬浮底栏叠在内容上，可视区最下面这一截被它盖着：卡片要露在它上面才算看全
                // （2026-12-06：换成悬浮底栏后仍对齐可视区最下沿，卡片最后一行滚到了底栏下面）。
                let visible = snap.viewport - barInset
                guard snap.header.minY + rowHeight > visible + 1 else { return }
                let tall = rowHeight > visible
                guard !tall || snap.header.minY > 1 else { return }
                withTransaction(noAnimation) { toolScrollSlack = max(toolScrollSlack, height) }
                try? await Task.sleep(nanoseconds: 16_000_000)
                guard metrics.token == token else { return }
                // 底部锚点（详情底下 6pt 高）的下沿对到「可视区底 − 底栏高」：锚点 k 满足 锚点顶 = k ×（可视高 − 6）。
                let span = snap.viewport - bottomMargin
                let k = span > 0 ? min(1, max(0, (visible - bottomMargin) / span)) : 1
                withAnimation(Motion.disclose(opening: true)) {
                    if tall {
                        proxy.scrollTo(ToolListSection.scrollID(id), anchor: .top)
                    } else {
                        proxy.scrollTo(ToolListSection.bottomID(id), anchor: UnitPoint(x: 0.5, y: k))
                    }
                }
                await releaseSlack(after: 0.6)
            }
        } else {
            let height = metrics.contents[id] ?? 0
            let delta = min(height - first.below, first.offset)
            guard height > 0, delta > 0 else { return }
            // 同一次更新里先垫住，收起的第一帧内容总高就不会变短、滚动位置不会被一下子卡回去。
            withTransaction(noAnimation) { toolScrollSlack = max(toolScrollSlack, height) }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 8_000_000)
                guard metrics.token == token else { return }
                // 行头在收起时不动：把它从 y 挪到 y + delta（锚点 k 满足 行头顶 = k ×（可见高 − 行头高））。
                let header = first.header
                let span = first.viewport - header.height
                guard span > 0 else { return }
                let k = min(1, max(0, (header.minY + delta) / span))
                withAnimation(Motion.disclose(opening: false)) {
                    proxy.scrollTo(ToolListSection.scrollID(id), anchor: UnitPoint(x: 0.5, y: k))
                }
                await releaseSlack(after: 0.45)
            }
        }
    }

    /// 开着「额外重置提醒」且工具卡没被隐藏的来源（离屏截图注入的预览一律算开着）。
    var resetSources: [ResetSource] {
        ResetSource.allCases.filter(showsResetAnnouncements)
    }

    func showsResetAnnouncements(_ source: ResetSource) -> Bool {
        if Self.resetPreviewSources.contains(source) { return true }
        switch source {
        case .codex: return codexResetAnnouncementsEnabled && showCodex
        case .antigravity: return antigravityResetAnnouncementsEnabled && showGemini
        case .claude: return claudeResetAnnouncementsEnabled && showClaude
        case .grokBot: return grokBotResetAnnouncementsEnabled && showGrokBot
        }
    }

    /// 四家一览点了一行：回到总览、展开那家卡片（今天没用过、平时隐藏的也临时显示出来），再滚到它的重置区。
    func openResetDetail(_ source: ResetSource) {
        let tool = source.toolID
        notificationTool = tool
        expandedTools.insert(tool)
        if (incoming ?? mode) != .cards { go(to: .cards) }
        resetScrollTarget = source.scrollID
    }

    /// 提醒里点「看账号」：切到账号页，再滚到那张账号卡。
    func openAccountCard(_ tool: String) {
        if (incoming ?? mode) != .accounts { go(to: .accounts) }
        resetScrollTarget = SubscriptionCatalog.cardScrollID(tool: tool)
    }

    /// 顶部箭头的去处：设置目录底部「系统」卡的版本那一行。本地版不在 App 里安装，决定都在那里做。
    func openUpdateSection() {
        go(to: .settings) { settingsPage = nil }
    }

    func pageContent(for m: PanelMode) -> some View {
        VStack(alignment: .leading, spacing: Theme.cardSpacing + 2) {
            // 统计页的两半各在自己的滚动区里（另一半在后面预搭、常驻，见 `pageScroll(for:)`），这里只画传进来的这一半。
            if m == .quotaHistory {
                QuotaHistoryView(history: store.quotaHistory,
                                 accounts: store.usage?.claude.accounts ?? [],
                                 onLoad: store.loadQuotaDetail)
                    .equatable()
            } else if m == .dashboard {
                DashboardView(store: store)
                    .equatable()
            } else if m == .accounts {
                AccountsPageView(store: store) { row in
                    openSettings(.aiTools, row: row)
                }
            } else if m == .projects {
                ProjectTrailView(cached: $trailProjects)
            } else if m == .news {
                // 资讯页切走只是藏到后面（常驻）：只在它正显示着时才算面板可见——联网刷新、「看过」记录都跟着停。
                NewsPageView(store: NewsStore.shared, section: newsSection,
                             panelVisible: store.popoverVisible && m == mode,
                             onScrollTop: { newsScrollTopTick += 1 },
                             onBuilt: { built in if newsBuilt != built { newsBuilt = built } })
            } else if m == .tools {
                toolsContent
            } else if m == .settings {
                settingsContent
            } else if let u = store.usage {
                overviewContent(u)
            } else {
                HStack(spacing: 8) {
                    Spacer()
                    if let error = store.loadError {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.orange)
                        Text(error)
                            .font(.system(size: Theme.fontSize(12), weight: .medium))
                            .foregroundStyle(Theme.tSecondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                }
                .frame(height: 90)
            }
        }
    }

    // MARK: - 品牌头部

    var header: some View {
        HStack(spacing: 8) {
            Button {
                if (incoming ?? mode) != .cards { go(to: .cards) }
            } label: {
                PanelBrandLabel()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .iconTip(L("主页"))
            updatePill
            if store.syncFailStreak >= 3 {
                // 点了直接进「多设备同步」子页看详情。
                Button { openSettings(.sync) } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: Theme.fontSize(11)))
                        .foregroundStyle(.orange)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("多设备同步已连续失败 %@ 次：%@\n%@", store.syncFailStreak, store.syncStatus, store.syncDetail))
            }
            // 额外重置胶囊放在标题和按钮之间那块空位的正中（2026-12-01 效果图 v4）；两边的 Spacer 和它合成一组，
            // 组内不再各算 8pt 间距，胶囊多 16pt 放得下工具名。平时（没事）胶囊不出现，这一组就是普通的空白。
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                ResetTitleCapsule(sources: resetSources, open: $resetOverviewOpen, live: store.popoverVisible)
                    .anchorPreference(key: ResetAnchorKey.self, value: .bounds) { $0 }
                Spacer(minLength: 0)
            }
            HStack(spacing: 2) {
                // 提醒中心：订阅快到期等要处理的事都在这里（2026-12-06 效果图 v2）。
                ReminderBellButton(usage: store.usage, open: $reminderOpen)
                // 「快捷」：原来的亮度、清洁键盘、擦屏幕、换主显示器 4 个按钮收进这一个弹层（见 BrightnessPopover.swift）。
                ToolbarIconButton(icon: "slider.horizontal.3", active: brightnessOpen) {
                    withAnimation(brightnessOpen ? Motion.popoverClose : Motion.popoverOpen) {
                        brightnessOpen.toggle()
                    }
                }
                .anchorPreference(key: BrightnessAnchorKey.self, value: .bounds) { $0 }
                .iconTip(L("快捷"))
                // 设置页没有可分享的内容；工具页（外接显示器、防休眠）可以截图分享（2026-11-09 用户要求加上）。
                if mode != .settings {
                    ToolbarIconButton(icon: copyFeedback ? "checkmark" : "camera",
                                      active: copyFeedback) {
                        copyPageImage()
                    }
                    .iconTip(copyFeedback ? L("已复制") : L("复制本页图"))
                }
                ToolbarIconButton(icon: store.panelPinned ? "pin.fill" : "pin", active: store.panelPinned) {
                    store.panelPinned.toggle()
                }
                .iconTip(store.panelPinned ? L("取消固定") : L("固定面板：不自动收起"))
                refreshButton
            }
        }
    }

    /// 刷新按钮。**只在你点它的时候转**，自动刷新（面板开着时每 10 秒一次）不转——
    /// 数据是不是新的看按钮的提示（「刷新 · 更新 12:26:16」）。点击后至少转满 0.8 秒，
    /// 刷新还没结束就继续转，结束了就停。
    var refreshButton: some View {
        RefreshToolbarButton(store: store, timestamp: store.refreshTimestamp,
                             refreshSpin: $refreshSpin, refreshClickedAt: $refreshClickedAt,
                             onExtraRefresh: mode == .news ? { NewsStore.shared.refreshManual() } : nil)
    }

    var deviceScopePicker: some View {
        ChoiceSegmented(options: [(id: false, label: L("本机")), (id: true, label: L("全部"))],
                        selection: Binding(get: { store.showAllDevices }, set: { store.showAllDevices = $0 }))
            .frame(width: 104)
            .onChange(of: store.showAllDevices) { _ in store.applyDisplayMode() }
            .iconTip(L("数据范围"))
    }

    func toolCards(for u: Usage) -> [ToolCardItem] {
        let cr = u.claude.ranges.get(sel), xr = u.codex.ranges.get(sel)
        let geminiRange = u.gemini.ranges.get(sel)
        let kr = u.grok.ranges.get(sel)
        let grokBotDisplay: (key: RangeKey, range: QoderRange, usage: TokenUsageRange) = {
            let selected = u.grokBot.ranges.get(sel)
            let selectedUsage = u.grokBot.quota.usage?.ranges.get(sel) ?? TokenUsageRange()
            if selected.sessions > 0 || selected.calls > 0 || selected.turns > 0 ||
                selectedUsage.totalTokens > 0 || selectedUsage.requests > 0 {
                return (sel, selected, selectedUsage)
            }
            for key in [RangeKey.today, .yesterday, .week, .lastWeek, .month, .year, .all]
                where key != sel {
                let candidate = u.grokBot.ranges.get(key)
                let candidateUsage = u.grokBot.quota.usage?.ranges.get(key) ?? TokenUsageRange()
                if candidate.sessions > 0 || candidate.calls > 0 || candidate.turns > 0 ||
                    candidateUsage.totalTokens > 0 || candidateUsage.requests > 0 {
                    return (key, candidate, candidateUsage)
                }
            }
            return (sel, selected, selectedUsage)
        }()
        let hasGrokBotRecentUsage = grokBotDisplay.key == .today
            && grokBotDisplay.usage.totalTokens == 0 && grokBotDisplay.usage.requests == 0
            && u.grokBot.quota.usage_fetch?.status != "complete"
            && u.grokBot.quota.usage_fetch?.latest_day != nil
            && (u.grokBot.quota.usage_fetch?.latest_usage?.totalTokens ?? 0) > 0
        let qr = u.qoder.ranges.get(sel), qwr = u.qoderwork.ranges.get(sel)
        let qclir = u.qodercli.ranges.get(sel), qclicnr = u.qodercliCN.ranges.get(sel)
        let hr = u.hermes.ranges.get(sel)
        let zr = u.zcode.ranges.get(sel), mr = u.mimocode.ranges.get(sel)
        let lr = u.openclaw.ranges.get(sel), pr = u.pi.ranges.get(sel)
        let par = u.prime_agent.ranges.get(sel)
        let wr = u.workbuddy.ranges.get(sel), wair = u.workbuddyAI.ranges.get(sel)
        let cbr = u.codebuddy.ranges.get(sel)
        let openCodeRange = u.opencode.ranges.get(sel)
        let openCodeGoQuota = (openCodeGoQuotaEnabled || RenderMode.isOfflineShot) ? u.opencode.quota : nil
        let dshr = u.deepseekHarness.ranges.get(sel)
        let cursorUsage = u.cursor.usage?.ranges.get(sel) ?? TokenUsageRange()
        let zaiUsage = u.zai.usage?.ranges.get(sel) ?? TokenUsageRange()
        let qcr = u.qwencode.ranges.get(sel), kcr = u.kimicode.ranges.get(sel)
        let mcr = u.musecode.ranges.get(sel), ccr = u.cmdcode.ranges.get(sel)
        let cpr = u.copilot.ranges.get(sel)
        let dvr = u.devin.ranges.get(sel), mmr = u.minimax.ranges.get(sel)
        return [
            ToolCardItem(id: "claude", name: "Claude", visible: showClaude,
                         active: cr.sessions > 0 || u.claude.q5 != nil ||
                             u.claude.q7 != nil || u.claude.qf != nil,
                         tint: Theme.claude,
                         content: AnyView(claudeBlock(u.claude, cr))),
            ToolCardItem(id: "codex", name: "Codex", visible: showCodex,
                         active: xr.hasUsage || u.codex.reserveRanges?.get(sel).hasUsage == true ||
                             u.codex.hasQuotaData,
                         tint: Theme.codex, content: AnyView(codexBlock(u.codex, xr))),
            ToolCardItem(id: "gemini", name: "Gemini", visible: showGemini,
                         active: geminiRange.hasUsage,
                         tint: Theme.gemini,
                         content: AnyView(geminiBlock(geminiRange, quota: u.antigravity))),
            ToolCardItem(id: "cursor", name: "Cursor", visible: showCursor,
                         active: cursorUsage.totalTokens > 0 || cursorUsage.requests > 0,
                         tint: Theme.cursor,
                         presentation: cursorUsage.totalTokens > 0 ? .standard : .compactStatus,
                         content: AnyView(providerQuotaBlock(
                            "Cursor", quota: u.cursor, usage: cursorUsage,
                            modelsOpen: modelListOpen("cursor"), tint: Theme.cursor,
                            toolID: "cursor",
                            setupHint: L("请确认 Cursor.app 已登录；Tokei 会复用其本地登录态读取额度。")))),
            ToolCardItem(id: "zed", name: "Zed", visible: showZed, active: showZed,
                         tint: Theme.zed, presentation: .compactStatus,
                         content: AnyView(providerQuotaBlock(
                            "Zed", quota: u.zed, tint: Theme.zed,
                            setupHint: L("先在 Zed 里登录 GitHub，再授权 Tokei 读取它的登录信息。"),
                            settingsRow: "ai-zed"))),
            ToolCardItem(id: "sub2api", name: "Sub2API", visible: showSub2API, active: showSub2API,
                         tint: Theme.sub2api, presentation: .compactStatus,
                         content: AnyView(providerQuotaBlock(
                            "Sub2API", quota: u.sub2api, tint: Theme.sub2api,
                            setupHint: L("保存 Base URL 与 Group API Key 后显示额度。"),
                            settingsRow: "ai-sub2api"))),
            ToolCardItem(id: "zai", name: "z.ai / GLM", visible: showZai,
                         active: u.zai.available || zaiUsage.totalTokens > 0,
                         tint: Theme.zai,
                         presentation: zaiUsage.totalTokens > 0 ? .standard : .compactStatus,
                         content: AnyView(providerQuotaBlock(
                            "z.ai / GLM", quota: u.zai, usage: zaiUsage,
                            modelsOpen: modelListOpen("zai"), tint: Theme.zai,
                            toolID: "zai",
                            setupHint: L("选择区域并保存 API Key 后显示额度。"),
                            settingsRow: "ai-zai"))),
            ToolCardItem(id: "grok", name: "Grok", visible: showGrok,
                         active: kr.sessions > 0 || kr.usage_calls > 0 || u.grok.pct != nil,
                         tint: Theme.grok,
                         content: AnyView(grokBlock(u.grok, kr))),
            ToolCardItem(id: "grok-bot", name: "Grok Bot", visible: showGrokBot,
                         active: grokBotDisplay.range.sessions > 0 ||
                             grokBotDisplay.range.calls > 0 ||
                             grokBotDisplay.usage.totalTokens > 0 ||
                             grokBotDisplay.usage.requests > 0 ||
                             hasGrokBotRecentUsage ||
                             u.grokBot.quota.available,
                         tint: Theme.grokBot,
                         presentation: grokBotDisplay.range.sessions == 0 &&
                             grokBotDisplay.range.calls == 0 &&
                             grokBotDisplay.range.turns == 0 &&
                             grokBotDisplay.usage.totalTokens == 0 &&
                             grokBotDisplay.usage.requests == 0 &&
                             !hasGrokBotRecentUsage &&
                             u.grokBot.quota.available
                             ? .compactStatus : .standard,
                         content: AnyView(grokBotBlock(
                            u.grokBot, grokBotDisplay.range, grokBotDisplay.usage,
                            displayedRange: grokBotDisplay.key))),
            ToolCardItem(id: "doubaowork", name: "Doubao Work", visible: showDoubaoWork,
                         active: u.doubaoWork.hasActivity, tint: Theme.doubaoWork,
                         content: AnyView(doubaoWorkBlock(u.doubaoWork.ranges.get(sel)))),
            ToolCardItem(id: "qoder", name: "Qoder Desktop", visible: showQoder,
                         active: qr.calls > 0 || qr.in + qr.cached + qr.out > 0,
                         tint: Theme.qoder, content: AnyView(qoderIdeBlock(u.qoder, qr))),
            ToolCardItem(id: "qoderwork", name: "QoderWork", visible: showQoderWork,
                         active: qwr.calls > 0 || qwr.totalTokens > 0,
                         tint: Theme.qoderwork, content: AnyView(qoderworkBlock(u.qoderwork, qwr))),
            ToolCardItem(id: "qodercli", name: "Qoder CLI", visible: showQoderCli,
                         active: qclir.calls > 0 || qclir.totalTokens > 0,
                         tint: Theme.qodercli, content: AnyView(qodercliBlock(
                            u.qodercli, qclir, name: "Qoder CLI", toolID: "qodercli",
                            tint: Theme.qodercli, modelsOpen: modelListOpen("qodercli")))),
            ToolCardItem(id: "qodercli_cn", name: "Qoder CN", visible: showQoderCliCN,
                         active: qclicnr.calls > 0 || qclicnr.totalTokens > 0,
                         tint: Theme.qodercliCN, content: AnyView(qodercliBlock(
                            u.qodercliCN, qclicnr, name: "Qoder CN", toolID: "qodercli_cn",
                            tint: Theme.qodercliCN, modelsOpen: modelListOpen("qodercli_cn")))),
            ToolCardItem(id: "hermes", name: "Hermes", visible: showHermes, active: hr.sessions > 0,
                         tint: Theme.hermes, content: AnyView(hermesBlock(hr, modelsOpen: modelListOpen("hermes")))),
            ToolCardItem(id: "zcode", name: "ZCode", visible: showZcode, active: zr.sessions > 0,
                         tint: Theme.zcode, content: AnyView(tokenUsageBlock(title: "ZCode", zr, tint: Theme.zcode, modelsOpen: modelListOpen("zcode"), toolID: "zcode"))),
            ToolCardItem(id: "mimocode", name: "MiMoCode", visible: showMimoCode, active: mr.sessions > 0,
                         tint: Theme.mimocode, content: AnyView(tokenUsageBlock(title: "MiMoCode", mr, tint: Theme.mimocode, modelsOpen: modelListOpen("mimocode"), toolID: "mimocode"))),
            ToolCardItem(id: "openclaw", name: "OpenClaw", visible: showOpenClaw,
                         active: lr.tasks > 0 || lr.in + lr.out + lr.cr + lr.cw + lr.reason > 0,
                         tint: Theme.openclaw, content: AnyView(openclawBlock(lr, modelsOpen: modelListOpen("openclaw")))),
            ToolCardItem(id: "pi", name: "Pi", visible: showPi, active: pr.sessions > 0,
                         tint: Theme.pi, content: AnyView(tokenUsageBlock(title: "Pi Coding Agent", pr, tint: Theme.pi, modelsOpen: modelListOpen("pi"), toolID: "pi"))),
            ToolCardItem(id: "prime_agent", name: "Prime Agent", visible: showPrimeAgent, active: par.sessions > 0,
                         tint: Theme.primeAgent, content: AnyView(tokenUsageBlock(title: "Prime Agent", par, tint: Theme.primeAgent, modelsOpen: modelListOpen("prime_agent"), toolID: "prime_agent"))),
            ToolCardItem(id: "workbuddy", name: "WorkBuddy", visible: showWorkBuddy, active: wr.sessions > 0,
                         tint: Theme.workbuddy, content: AnyView(tokenUsageBlock(title: "WorkBuddy", wr, tint: Theme.workbuddy, modelsOpen: modelListOpen("workbuddy"), showsCredits: true, toolID: "workbuddy"))),
            ToolCardItem(id: "workbuddy-ai", name: "WorkBuddy Intl.",
                         visible: showWorkBuddyAI, active: wair.sessions > 0,
                         tint: Theme.workbuddyAI,
                         content: AnyView(tokenUsageBlock(
                            title: "WorkBuddy Intl.", wair, tint: Theme.workbuddyAI,
                            modelsOpen: modelListOpen("workbuddy-ai"), showsCredits: true,
                            toolID: "workbuddy-ai"))),
            ToolCardItem(id: "codebuddy", name: "CodeBuddy", visible: showCodeBuddy,
                         active: cbr.sessions > 0 || cbr.totalTokens > 0 || cbr.credits > 0,
                         tint: Theme.codebuddy,
                         content: AnyView(tokenUsageBlock(
                            title: "CodeBuddy", cbr, tint: Theme.codebuddy,
                            modelsOpen: modelListOpen("codebuddy"), showsCost: false,
                            showsCredits: true, toolID: "codebuddy"))),
            ToolCardItem(id: "deepseek_harness", name: "DeepSeek Harness", visible: showDeepSeekHarness,
                         active: dshr.sessions > 0, tint: Theme.deepseekHarness,
                         content: AnyView(tokenUsageBlock(title: "DeepSeek Harness", dshr,
                                                          tint: Theme.deepseekHarness,
                                                          modelsOpen: modelListOpen("deepseek_harness"),
                                                          inclusiveIO: true,
                                                          toolID: "deepseek_harness"))),
            ToolCardItem(id: "opencode", name: "OpenCode", visible: showOpenCode,
                         active: openCodeRange.sessions > 0 || openCodeGoQuota != nil,
                         tint: Theme.opencode, content: AnyView(openCodeBlock(openCodeRange, quota: openCodeGoQuota))),
            ToolCardItem(id: "qwencode", name: "Qwen Code", visible: showQwenCode, active: qcr.sessions > 0,
                         tint: Theme.qwencode, content: AnyView(tokenUsageBlock(title: "Qwen Code", qcr, tint: Theme.qwencode, modelsOpen: modelListOpen("qwencode"), toolID: "qwencode"))),
            ToolCardItem(id: "qwenwork", name: L("千问办公"), visible: showQwenWork,
                         active: qwenWorkQuotaEnabled || u.qwenwork.available ||
                             u.qwenwork.remaining != nil || !u.qwenwork.segments.isEmpty ||
                             u.qwenwork.shared != nil,
                         tint: Theme.qwenwork, content: AnyView(qwenWorkBlock(u.qwenwork))),
            ToolCardItem(id: "devin", name: "Devin", visible: showDevin,
                         active: dvr.sessions > 0 || u.devin.quota.available,
                         tint: Theme.devin,
                         content: AnyView(devinBlock(dvr, quota: u.devin.quota))),
            ToolCardItem(id: "minimax", name: "MiniMax Code", visible: showMiniMax,
                         active: mmr.sessions > 0 || u.minimax.quota.available,
                         tint: Theme.minimax,
                         content: AnyView(miniMaxBlock(mmr, quota: u.minimax.quota))),
            ToolCardItem(id: "kimicode", name: "Kimi Code", visible: showKimiCode,
                         active: kcr.sessions > 0 || u.kimicode.hasQuota || u.kimicode.hasStaleQuota,
                         tint: Theme.kimicode, content: AnyView(kimiCodeBlock(u.kimicode, kcr))),
            ToolCardItem(id: "musecode", name: "Muse Code", visible: showMuseCode, active: mcr.sessions > 0,
                         tint: Theme.musecode, content: AnyView(tokenUsageBlock(title: "Muse Code", mcr, tint: Theme.musecode, modelsOpen: modelListOpen("musecode"), reasonIncludedInOutput: true, toolID: "musecode"))),
            ToolCardItem(id: "cmdcode", name: "Command Code", visible: showCmdCode, active: ccr.sessions > 0,
                         tint: Theme.cmdcode, content: AnyView(tokenUsageBlock(title: "Command Code", ccr, tint: Theme.cmdcode, modelsOpen: modelListOpen("cmdcode"), toolID: "cmdcode"))),
            ToolCardItem(id: "copilot", name: "GitHub Copilot", visible: showCopilot,
                         active: cpr.sessions > 0 || cpr.credits > 0,
                         tint: Theme.copilot,
                         content: AnyView(copilotOutputBlock(cpr))),
        ]
    }

    // MARK: - 总览（表盘 + 头卡 + 工具列表）

    /// 表盘这次停在谁：打开面板时正在用的工具优先，没有在用的（或不在表盘上）就是手动选的那个。
    private func dialSelection(in tools: [QuotaDialTool]) -> QuotaDialTool? {
        let slots = tools.map { ActivityDialChoice.Slot(id: $0.id, accountNumber: $0.accountNumber, accountLive: $0.accountLive) }
        let id = ActivityDialChoice.pick(candidates: dialAuto, in: slots) ?? dialToolID
        return QuotaDialBuilder.resolve(selection: id, in: tools)
    }

    /// 表盘可切换的工具：显示着、且有可读的额度窗口。
    private func dialTools(for u: Usage, cards: [ToolCardItem]) -> [QuotaDialTool] {
        cards.flatMap { card -> [QuotaDialTool] in
            guard card.visible || card.id == notificationTool else { return [] }
            if card.id == "doubaowork" { return [] }   // 豆包额度有窗口读数，但不进表盘（悬停卡片和菜单栏用）
            // 桌面版登录了两个以上 Claude 账号：每个账号一块表盘，角标数字区分。
            if card.id == "claude", let accounts = u.claude.accounts, accounts.count >= 2 {
                return accounts.liveFirst.compactMap { a -> QuotaDialTool? in
                    if claudeHideSignedOut && !a.live { return nil }
                    guard let q = QuotaDialBuilder.windows(forToolID: "claude#\(a.number)", usage: u) else { return nil }
                    return QuotaDialTool(id: "claude#\(a.number)", name: "Claude Code",
                                         shortName: card.name, tint: card.tint,
                                         windows: q.windows, plan: nil, updated: q.updated,
                                         accountNumber: a.number, accountLive: a.live)
                }
            }
            guard let q = QuotaDialBuilder.windows(forToolID: card.id, usage: u) else { return [] }
            return [QuotaDialTool(id: card.id, name: card.id == "claude" ? "Claude Code" : card.name,
                                  shortName: card.name, tint: card.tint,
                                  windows: q.windows, plan: q.plan, updated: q.updated)]
        }
    }

    /// 总览页不再是一摞卡片：表盘（额度）→ 头卡（合计）→ 工具列表（点开看原来的详情）。
    @ViewBuilder
    func overviewContent(_ u: Usage) -> some View {
        let cards = cachedToolCards(for: u)
        let fullCards = LazyToolCards { self.toolCards(for: u) }
        let tools = dialTools(for: u, cards: cards)
        let lines = UsageSummaryBuilder.toolLines(usage: u, range: sel, visibility: toolVisibility)
            .filter { $0.id != "codex_reserve" }   // Reserve 的用量并在 Codex 详情里，不单算一行
        let lineByID = Dictionary(lines.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let shown = cards.filter { ($0.visible && $0.active) || $0.id == notificationTool }
        // 多账号时表盘 id 是「claude#N」，工具列表里的 Claude 行仍按「claude」算有额度。
        let windowsByID = Set(tools.map { $0.id.hasPrefix("claude#") ? "claude" : $0.id })
        let accountLevel: Set<String> = ["cursor", "zai", "qwenwork"]

        let rows: [ToolListItem] = shown.map { card in
            let line = lineByID[card.id]
            var note: String?
            if line == nil {
                if accountLevel.contains(card.id) { note = L("账号级") }
                else if let w = tools.first(where: { $0.id == card.id })?.windows.first {
                    if w.resetPassed() {
                        note = "\(w.title) · \(L("已重置"))"
                    } else {
                        note = L("%@ 剩余 %@%%", w.title, "\(Int(w.remaining.rounded()))")
                    }
                }
            }
            let cost = line.flatMap { l -> String? in
                ((l.cost ?? 0) > 0 || (l.cost_cny ?? 0) > 0) ? nativeMoney(l.cost ?? 0, l.cost_cny) : nil
            }
            return ToolListItem(
                id: card.id, name: card.name, tint: card.tint, sessions: line?.sessions ?? 0,
                tokens: line.flatMap { ($0.tokens ?? 0) > 0 ? $0.tokens : nil },
                cost: cost, note: note,
                resetSource: ResetSource.forTool(card.id).flatMap { resetSources.contains($0) ? $0 : nil },
                live: store.popoverVisible,
                detail: {
                    guard let full = fullCards.value.first(where: { $0.id == card.id }) else { return AnyView(EmptyView()) }
                    return AnyView(full.content.id(self.cardContentIdentity(for: card)))
                })
        }
        let standard = rows.enumerated().filter { shown[$0.offset].presentation == .standard }.map(\.element)
            .sorted { ($0.tokens ?? -1) > ($1.tokens ?? -1) }
        let compact = rows.enumerated().filter { shown[$0.offset].presentation == .compactStatus }.map { pair -> ToolListItem in
            var item = pair.element
            item.note = windowsByID.contains(item.id) ? L("仅额度") : L("暂无活动")
            return item
        }

        VStack(alignment: .leading, spacing: Theme.cardSpacing + 2) {
            if !tools.isEmpty {
                QuotaDialSection(tools: tools,
                                 selectedID: Binding(get: { dialSelection(in: tools)?.id ?? "" },
                                                     set: { dialToolID = $0; dialAuto = [] }))
                    .staggerIn(0)
            }
            // 用量一体卡：时间分段 + 总用量 + 工具列表合成一张卡（2026-11-25 效果图 v9）。
            // 分段控件、数字滚动、占比条伸缩都是原来那一套，只是挪到了这里。
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    SegmentedTabs(sel: $sel)
                    if hasMultipleDevices { deviceScopePicker }
                }
                .padding(Self.hubInset)
                overviewHero(lines: lines, cards: cards, embedded: true)
                if !standard.isEmpty {
                    hubSection(L("工具"), trailing: L("按用量排序"))
                    ToolListSection(items: standard, expanded: $expandedTools, embedded: true)
                }
                if !compact.isEmpty {
                    hubSection(L("仅额度 / 暂无活动"))
                    ToolListSection(items: compact, expanded: $expandedTools, embedded: true)
                }
            }
            .glassCard(radius: Self.hubRadius)
            .clipShape(RoundedRectangle(cornerRadius: Self.hubRadius, style: .continuous))
            .staggerIn(1)
        }
    }

    /// 用量一体卡的圆角与里面时间分段的边距：分段胶囊半径 14 + 边距 6 = 20，四角和胶囊同心。
    static let hubInset: CGFloat = 6
    static let hubRadius: CGFloat = 20

    /// 一体卡里的分组小标题（上面一条细分隔线）。
    func hubSection(_ title: String, trailing: String? = nil) -> some View {
        VStack(spacing: 0) {
            Rectangle().fill(Theme.separator).frame(height: 0.5)
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.system(size: Theme.fontSize(11), weight: .semibold))
                    .foregroundStyle(Theme.tSecondary)
                Spacer(minLength: 8)
                if let trailing {
                    Text(trailing)
                        .font(.system(size: Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.tTertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 9).padding(.bottom, 3)
        }
    }

    /// 全部工具合计：总量、成本、按工具的占比条（前 4 名 + 其他）。账号级用量不并入。
    func overviewHero(lines: [UsageSummaryBuilder.Line], cards: [ToolCardItem], embedded: Bool = false) -> some View {
        let t = UsageSummaryBuilder.totals(for: lines)
        let tint = Dictionary(cards.map { ($0.id, $0.tint) }, uniquingKeysWith: { a, _ in a })
        let name = Dictionary(cards.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let ranked = lines.filter { ($0.tokens ?? 0) > 0 }.sorted { ($0.tokens ?? 0) > ($1.tokens ?? 0) }
        var segments = ranked.prefix(4).map {
            OverviewHero.Segment(id: $0.id, name: name[$0.id] ?? $0.name,
                                 tint: tint[$0.id] ?? Theme.tTertiary, value: Double($0.tokens ?? 0))
        }
        let rest = ranked.dropFirst(4).reduce(0.0) { $0 + Double($1.tokens ?? 0) }
        if rest > 0 {
            segments.append(.init(id: "other", name: L("其他"), tint: Theme.tTertiary, value: rest))
        }
        var title = L("%@ · 总用量", sel.label)
        if store.showAllDevices && hasMultipleDevices {
            title += L(" · %@ 台设备已合并", store.peers.count + 1)
        }
        return OverviewHero(
            title: title,
            summary: L("%@ 个工具 · %@ 个会话", t.tools, t.sessions),
            total: Fmt.human(t.tokens),
            cost: (t.cost > 0 || t.cost_cny > 0) ? nativeMoney(t.cost, t.cost_cny) : nil,
            segments: segments,
            embedded: embedded)
    }

    func cardContentIdentity(for item: ToolCardItem) -> String {
        let presentation = item.presentation == .compactStatus ? "compact" : "standard"
        return "\(item.id):\(presentation):\(sel.rawValue):\(store.syncEnabled):\(store.showAllDevices)"
    }


    @ObservedObject var updater = Updater.shared
    @ObservedObject var loginItem = RenderMode.isOfflineShot ? LoginItemManager.offlineStub : LoginItemManager.shared
    @State var priceUpdating = false
    @State var priceResult = ""
    @State var debugRunning = false
    @State var debugOutput = ""
    @State var debugExpanded = false
    @State var cachedRemoteUrl = ""
    @State var sub2APIBaseURL = ""
    @State var sub2APIKey = ""
    @State var sub2APIKeyStored = false
    @State var zaiRegion = "global"
    @State var zaiKey = ""
    @State var zaiKeyStored = false
    @State var miniMaxKey = ""
    @State var miniMaxKeyStored = false
    @State var providerSettingsResult = ""
    /// 保存 / 清除结果显示在哪个工具的那一行（三家共用一个保存逻辑）。
    @State var providerSettingsResultTool = ""
    @State var dataProtectionBusy = false
    @State var dataProtectionResult = ""
    @AppStorage("ledgerBackupFolder") var ledgerBackupFolder = ""
    @AppStorage("ledgerBackupAt") var ledgerBackupAt = 0.0
    @AppStorage(QuotaAlertCoordinator.enabledKey) var quotaAlertsEnabled = false
    @AppStorage("quotaAlertThreshold") var quotaAlertThreshold = 15
    @AppStorage("quotaAlertPredict") var quotaAlertPredict = true
    @AppStorage("quotaAlertQuiet") var quotaAlertQuiet = true
    @AppStorage("quotaAlertQuietStart") var quotaAlertQuietStart = 22 * 60
    @AppStorage("quotaAlertQuietEnd") var quotaAlertQuietEnd = 8 * 60
    @State var grokBotAuthorizing = false
    @State var grokBotAuthorizationResult = ""
    @State var zedAuthorizing = false
    @State var zedAuthorizationResult = ""
    /// 设置页里当前展开的折叠行（键是各行自己起的名字）。
    @State var settingsOpen: Set<String> = PanelView.initialSettingsOpen
    /// 深链跳到设置某一行时闪一下的那一行（settingsDisclosureRow 的 key）；闪完清空。
    @State var settingsFlashKey: String?
    @AppStorage("syncDir") var syncDir = ""
    @AppStorage("deviceName") var deviceName = ""
    @State var configuredDeviceID: String?
    @AppStorage("autoSync") var autoSync = false
    @AppStorage("syncInterval") var syncInterval = SyncManager.defaultSyncInterval
    @AppStorage("sitReminderOn") var sitReminderOn = false
    @AppStorage("sitReminderInterval") var sitReminderInterval = 90
    @AppStorage(KeyboardLock.minutesKey) var keyboardLockMinutes = KeyboardLock.defaultMinutes
    @AppStorage(WipeScreenGuard.minutesKey) var wipeScreenMinutes = WipeScreenGuard.defaultMinutes
    @AppStorage(KeyboardLock.blockMouseKey) var keyboardLockBlockMouse = true
    @AppStorage(KeyboardLock.holdKey) var keyboardLockHold = true
    @AppStorage(MenuBarDensity.defaultsKey) var menuBarDensity = MenuBarDensity.full.rawValue
    @AppStorage(PanelFontSize.defaultsKey) var panelFontSize = PanelFontSize.small.rawValue

    /// 防休眠时长（小工具页和「快捷」弹层共用）；记住上次的选择，重开 App 不回到「无限期」。
    @AppStorage("keepAwakeMinutes") var toolsAwakeMinutes = 0


    var updateRing: some View {
        Circle()
            .strokeBorder(
                AngularGradient(colors: [.cyan, .blue, .purple, .cyan],
                               center: .center),
                lineWidth: 2
            )
            .frame(width: 26, height: 26)
    }

    @ViewBuilder
    var updatePill: some View {
        switch updater.state {
        case .available(let tag, _, _) where tag == updater.skippedTag:
            EmptyView()
        case .available(let tag, _, _):
            Button {
                if Updater.installsInApp { updater.performUpdate() } else { openUpdateSection() }
            } label: {
                ZStack {
                    // 静态圆环，不转：无限旋转会让整块面板每一帧都重算一遍，面板开着时多耗约 9% CPU
                    // （2026-11-04 实测；用户要求改成不转）。渐变色的圆环本身已经够醒目。
                    updateRing
                    Image(systemName: "arrow.up")
                        .font(.system(size: Theme.fontSize(10), weight: .bold))
                        .foregroundStyle(Theme.tPrimary)
                }
            }
            .buttonStyle(.plain)
            .iconTip(Updater.installsInApp ? L("升级 %@", tag) : L("上游有新版本 %@", tag))
        case .downloading(let p):
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.1), lineWidth: 2)
                    .frame(width: 26, height: 26)
                Circle()
                    .trim(from: 0, to: p)
                    .stroke(Color.cyan, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .frame(width: 26, height: 26)
                    .rotationEffect(.degrees(-90))
                Text("\(Int(p * 100))")
                    .font(.num(Theme.fontSize(7), .bold))
                    .foregroundStyle(Theme.tSecondary)
            }
        case .installing:
            ZStack {
                Circle()
                    .strokeBorder(
                        AngularGradient(colors: [.clear, Theme.claude], center: .center),
                        lineWidth: 2
                    )
                    .frame(width: 26, height: 26)
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: Theme.fontSize(9), weight: .bold))
                    .foregroundStyle(Theme.claude)
            }
        case .failed:
            Button { updater.checkForUpdate() } label: {
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: Theme.fontSize(11), weight: .medium))
                    .foregroundStyle(.red)
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .iconTip(L("重试"))
        default:
            EmptyView()
        }
    }

}

private struct RefreshToolbarButton: View {
    let store: Store
    @ObservedObject var timestamp: RefreshTimestampModel
    @Binding var refreshSpin: Bool
    @Binding var refreshClickedAt: Date
    var onExtraRefresh: (() -> Void)? = nil

    var body: some View {
        ToolbarIconButton(icon: "arrow.clockwise", active: false, spinning: refreshSpin) {
            refreshClickedAt = Date()
            refreshSpin = true
            store.refresh(forceQuotaRefresh: true)
            onExtraRefresh?()
            let clicked = refreshClickedAt
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
                if refreshClickedAt == clicked { refreshSpin = false }
            }
        }
        .onChange(of: store.isRefreshing) { refreshing in
            guard !refreshing, refreshSpin else { return }
            let remaining = max(0, 0.8 - Date().timeIntervalSince(refreshClickedAt))
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { refreshSpin = false }
        }
        .iconTip(L("刷新") + " · " + timestamp.lastUpdated + "\n" + store.refreshDetails)
    }
}

struct CycleSpendRow: View {
    let tool: String
    let account: String?
    let reset: Int?
    @ObservedObject private var cycleDetail = QuotaDetailRepository.shared

    var body: some View {
        if let cycle = cycleDetail.payload?.currentCycle(for: tool, account: account, endingAt: reset),
           let cost = cycle.costLabel {
            HStack(spacing: 5) {
                Text(L("本周期已花"))
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(1)
                    .fixedSize()
                Text(L("自 %@", Fmt.day(cycle.start)))
                    .font(.num(Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("≈ \(cost)")
                    .font(.num(Theme.fontSize(12), .semibold))
                    .foregroundStyle(Theme.tPrimary)
                    .fixedSize()
                if cycle.tokensKnown {
                    Text("· \(cycle.approx ? "≈" : "")\(Fmt.human(cycle.tokens))")
                        .font(.num(Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                        .fixedSize()
                }
            }
            .help(Fmt.reset(cycle.start) + " → " + L("上次额度重置到现在，所有设备合计，按 API 价折算"))
        }
    }
}
