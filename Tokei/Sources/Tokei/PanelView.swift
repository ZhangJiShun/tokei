import SwiftUI
import AppKit
import TokeiUpdateSecurity

struct PanelView: View {
    let store: Store
    /// 面板视图树观察闸门而不是直接观察 Store：面板收起时 Store 的变化不会重算整棵树（见 StoreGate）。
    @ObservedObject private var gate: StoreGate
    @ObservedObject var layout: PanelLayoutContext
    @ObservedObject private var cycleDetail = QuotaDetailRepository.shared
    var scrollable: Bool
    /// 背景色、设置页「有数据」名单的缓存：没有变化的输入就不重新构造三十多张工具卡。
    @State private var derivedCache = DerivedCache()

    init(store: Store, layout: PanelLayoutContext = PanelLayoutContext(), scrollable: Bool = true) {
        self.store = store
        self._gate = ObservedObject(wrappedValue: store.gate)
        self._layout = ObservedObject(wrappedValue: layout)
        self.scrollable = scrollable
    }

    private final class DerivedCache {
        var tintKey: String?
        var tint: Color = Theme.accent
        var tintAt = Date.distantPast
        var activeKey: String?
        var activeIDs: Set<String>?
    }
    @State private var sel: RangeKey = .today
    @State private var claudeModelsOpen = false
    @State private var codexModelsOpen = false
    @State private var codexReserveModelsOpen = false
    @State private var codexResetCardsOpen = false
    @State private var geminiModelsOpen = false
    @State private var cursorModelsOpen = false
    @State private var zaiModelsOpen = false
    @State private var grokModelsOpen = false
    @State private var grokBotModelsOpen = false
    @State private var qoderCliModelsOpen = false
    @State private var qoderCliCNModelsOpen = false
    @State private var hermesModelsOpen = false
    @State private var zcodeModelsOpen = false
    @State private var mimocodeModelsOpen = false
    @State private var piModelsOpen = false
    @State private var primeAgentModelsOpen = false
    @State private var workBuddyModelsOpen = false
    @State private var workBuddyAIModelsOpen = false
    @State private var codeBuddyModelsOpen = false
    @State private var deepSeekHarnessModelsOpen = false
    @State private var openCodeModelsOpen = false
    @State private var qwenCodeModelsOpen = false
    @State private var kimiCodeModelsOpen = false
    @State private var museCodeModelsOpen = false
    @State private var cmdCodeModelsOpen = false
    @State private var devinModelsOpen = false
    @State private var miniMaxModelsOpen = false
    @State private var openClawModelsOpen = false
    @State private var expandedModels: Set<String> = []
    /// 离屏截图检查用（Tokei --shot out.png --expand claude,codex --tab menuBar）；平时为空 / 默认。
    static var initialExpandedTools: Set<String> = []
    /// 离屏截图用：`--settings-page appearance|menubar|tools|sync|backup|update|maintenance` 直接渲染某个设置子页；nil = 目录。
    static var initialSettingsPage: SettingsPage?
    /// 离屏截图用：`--settings-open a,b` 让这几个折叠行一开始就展开。
    static var initialSettingsOpen: Set<String> = []
    /// 设置页当前打开的子页（nil = 目录）。
    @State private var settingsPage: SettingsPage? = PanelView.initialSettingsPage
    /// 总览列表里展开了详情的工具。
    @State private var expandedTools: Set<String> = PanelView.initialExpandedTools
    @State private var notificationTool: String?
    /// 总览表盘当前看哪个工具（记住上次的选择；失效时退回第一个有额度的工具）。
    @AppStorage("overviewDialTool") private var dialToolID = ""
    /// 多账号时，总览的表盘切换里不显示当前没登录的账号。
    @AppStorage("claudeHideSignedOut") private var claudeHideSignedOut = false
    /// 面板背景的缓动光斑；关掉后静止。系统开了「减少动态效果」时也不动。
    @AppStorage("panelBackdropMotion") private var backdropMotion = true
    /// 鼠标移出面板后自动收起（默认开）。固定住的面板不收。
    @AppStorage("panelAutoCollapse") private var panelAutoCollapse = true
    /// 外接显示器亮度：标题栏的太阳按钮（有外接显示器且支持 DDC 时才出现）和它的弹层，见 BrightnessPopover.swift。
    @AppStorage(BrightnessModel.enabledKey) private var brightnessEnabled = true
    @ObservedObject private var brightness = BrightnessModel.shared
    @ObservedObject private var keyControl = MonitorKeyControl.shared
    @ObservedObject private var mainDisplay = MainDisplay.shared
    @AppStorage(MonitorKeyControl.enabledKey) private var monitorKeyEnabled = false
    @State private var brightnessOpen = false
    /// 面板皮肤：每日轮换（七曜，默认）或固定某一套（含玻璃原版），见 Skin.swift。
    @AppStorage(SkinChoice.defaultsKey) private var skinChoice = SkinChoice.rotate
    /// 菜单栏动态显示：用哪个 AI 工具，菜单栏就换成它的图标环 + 剩余用量。
    @AppStorage(DynamicMenuBarSettings.enabledKey) private var menuBarDynamic = true
    @AppStorage(DynamicMenuBarSettings.holdKey) private var menuBarDynamicHold = 180.0
    @AppStorage(DynamicMenuBarSettings.windowKey) private var menuBarDynamicWindow = DynamicWindowChoice.tightest.rawValue
    /// 「参与的工具」开关：登记表里每个工具一个，存在各自的 defaultsKey 里；
    /// 改动时加一，让设置页和菜单栏跟着刷新。
    @State private var dynamicToolTick = 0
    /// 新建的面板从哪一页开始。打开前量尺寸时按面板当前停留的页面临时设置（issue #105），
    /// 离屏截图检查各页面也用它（Tokei --shot out.png --mode settings）；平时恒为卡片页。
    static var initialMode: PanelMode = .cards
    /// 离屏截图（--expand-models）时把按模型列表全部展开，方便检查明细行。
    static var expandModelsForShot = false
    static var showCodexResetForShot = false
    @State private var mode: PanelMode = PanelView.initialMode
    /// 「统计」标签里上次看的是用量（数据页）还是额度页：点底部「统计」回到这一半。
    @State private var lastStatsMode: PanelMode = .dashboard
    @State private var trailProjects: [TrailProject]?
    enum PanelMode: String {
        case cards, quotaHistory, dashboard, accounts, projects, tools, settings
        /// 额度页、数据页同属底部「统计」标签。
        var isStats: Bool { self == .quotaHistory || self == .dashboard }
    }
    private enum ToolCardPresentation: Equatable {
        case standard
        case compactStatus
    }
    private struct ToolCardItem: Identifiable {
        let id: String
        let name: String
        let visible: Bool
        let active: Bool
        let tint: Color
        var presentation: ToolCardPresentation = .standard
        private let makeContent: () -> AnyView
        /// 详情内容惰性构建：列表里折叠着的工具不会去算它那一整块视图。
        var content: AnyView { makeContent() }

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
    @AppStorage("showClaude") private var showClaude = true
    @AppStorage("showCodex") private var showCodex = true
    @AppStorage("showGemini") private var showGemini = true
    @AppStorage("showCursor") private var showCursor = false
    @AppStorage("showZed") private var showZed = false
    @AppStorage("showSub2API") private var showSub2API = false
    @AppStorage("showZai") private var showZai = false
    @AppStorage("showGrok") private var showGrok = true
    @AppStorage("showGrokBot") private var showGrokBot = true
    @AppStorage("showDoubaoWork") private var showDoubaoWork = true
    @AppStorage("showQoderIde") private var showQoder = true
    @AppStorage("showQoderWork") private var showQoderWork = true
    @AppStorage("showQoderCli") private var showQoderCli = true
    @AppStorage("showQoderCliCN") private var showQoderCliCN = true
    @AppStorage("showHermes") private var showHermes = true
    @AppStorage("showZcode") private var showZcode = true
    @AppStorage("showMimoCode") private var showMimoCode = true
    @AppStorage("showOpenClaw") private var showOpenClaw = true
    @AppStorage("showPi") private var showPi = true
    @AppStorage("showPrimeAgent") private var showPrimeAgent = true
    @AppStorage("showWorkBuddy") private var showWorkBuddy = true
    @AppStorage("showWorkBuddyAI") private var showWorkBuddyAI = true
    @AppStorage("showCodeBuddy") private var showCodeBuddy = true
    @AppStorage("showDeepSeekHarness") private var showDeepSeekHarness = true
    @AppStorage("showOpenCode") private var showOpenCode = true
    @AppStorage("showQwenCode") private var showQwenCode = true
    @AppStorage("showQwenWork") private var showQwenWork = true
    @AppStorage("showKimiCode") private var showKimiCode = true
    @AppStorage("showMuseCode") private var showMuseCode = true
    @AppStorage("showCmdCode") private var showCmdCode = true
    @AppStorage("showCopilot") private var showCopilot = true
    @AppStorage("showDevin") private var showDevin = true
    @AppStorage("showMiniMax") private var showMiniMax = true
    /// 默认关闭：Grok 额度只读本地日志；开启后才用登录凭据请求实时账单接口。
    @AppStorage("grokLiveQuotaEnabled") private var grokLiveQuotaEnabled = false
    /// 默认关闭：显式授权后复用 Grok Bot 或 Cursor 登录态查询官方额度。
    @AppStorage("grokBotQuotaEnabled") private var grokBotQuotaEnabled = false
    /// 默认关闭：开启后仅查询千问办公桌面端暴露在本机回环地址上的额度接口。
    @AppStorage("qwenWorkQuotaEnabled") private var qwenWorkQuotaEnabled = false
    @AppStorage("doubaoWorkQuotaEnabled") private var doubaoWorkQuotaEnabled = false
    /// 默认关闭：仅在 Desktop 缓存不可用时复用 Claude Code CLI 登录态查询官方额度。
    @AppStorage(CodexResetMonitor.enabledKey) private var codexResetAnnouncementsEnabled = true
    @AppStorage("codexSubscriptionLookupEnabled") private var codexSubscriptionLookupEnabled = true
    @AppStorage("codexLiveQuotaEnabled") private var codexLiveQuotaEnabled = true
    @AppStorage("autoPricingEnabled") private var autoPricingEnabled = true
    @AppStorage(ActivityReporter.enabledKey) private var activityStatisticsEnabled = true
    /// 菜单栏额度来源（与显示卡片独立），每项是一个具体窗口。
    /// 只有历史上就默认开的 Claude 5h 与 Codex 周保持默认开，其余窗口默认关，避免抢占状态栏。
    @AppStorage(MenuBarQuotaSource.claude5h.defaultsKey) private var menuBarQuotaClaude5h = true
    @AppStorage(MenuBarQuotaSource.claudeWeek.defaultsKey) private var menuBarQuotaClaudeWeek = false
    @AppStorage(MenuBarQuotaSource.claudeFable.defaultsKey) private var menuBarQuotaClaudeFable = false
    @AppStorage(MenuBarQuotaSource.codex5h.defaultsKey) private var menuBarQuotaCodex5h = false
    @AppStorage(MenuBarQuotaSource.codexWeek.defaultsKey) private var menuBarQuotaCodexWeek = true
    @AppStorage(MenuBarQuotaSource.kimi5h.defaultsKey) private var menuBarQuotaKimi5h = false
    @AppStorage(MenuBarQuotaSource.kimiSubscription.defaultsKey) private var menuBarQuotaKimiSubscription = false
    @AppStorage(MenuBarQuotaSource.grok.defaultsKey) private var menuBarQuotaGrok = false
    @State private var refreshSpin = false
    @State private var refreshClickedAt = Date.distantPast
    @State private var copyFeedback = false
    @State private var copiedToolID: String?

    private var toolVisibility: UsageToolVisibility {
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

    private var hasMultipleDevices: Bool { store.syncEnabled && !store.peers.isEmpty }

    private var maxPanelHeight: CGFloat {
        layout.contentSize.height
    }

    private var debugSummary: String {
        guard !debugOutput.isEmpty else { return "" }
        let lines = debugOutput.components(separatedBy: .newlines)
        let exit = lines.first(where: { $0.hasPrefix("exit:") }) ?? ""
        let json = lines.first(where: { $0.hasPrefix("json:") }) ?? ""
        let errors = lines.first(where: { $0.hasPrefix("errors:") }) ?? ""
        return [exit, json, errors].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// 每一页要多宽：所有页面同宽。换页不再改变宽度，也就不会触发弹窗重新摆放（issue #105）。
    private func pageWidth(for mode: PanelMode) -> CGFloat { Theme.panelWidth }

    var body: some View {
        let w = pageWidth(for: mode)
        Group {
            if scrollable {
                // 标题栏与底部标签栏固定，只有中间的内容区滚动。
                VStack(spacing: 0) {
                    headerBar
                    // 每一页是自己的滚动视图（`.id(mode)`）：切页时新页淡入、旧页淡出，滚动位置回到顶部。
                    // 动的只是内容；窗口是固定画布，大小和位置不会跟着动（见 Motion.swift）。
                    ZStack(alignment: .top) {
                        pageScroll
                            // 统计页的用量 | 额度是页内切换（KeepAliveSwitch），不算换页。
                            .id(mode.isStats ? Self.statsTabID : mode.rawValue)
                            .transition(Motion.pageTransition)
                    }
                    tabBar
                }
                // 换语言、换皮肤时整棵内容树重建：各页面是独立视图，输入不变时不会自己重算文案和配色。
                .id(contentIdentity)
                .frame(width: w)
                .frame(maxHeight: maxPanelHeight)
            } else {
                // 量尺寸用的自然高度分支：不套滚动视图，也不钉到 layout 的尺寸上。
                VStack(spacing: 0) {
                    headerBar
                    pageContent
                        .padding(.horizontal, Theme.outerPad)
                        .padding(.vertical, 4)
                    tabBar
                }
                .id(contentIdentity)
                // 数据 / 项目 / 额度页的内容是异步加载的，量尺寸那一刻往往还是空的或很短；
                // 不给下限的话，面板会按那个短高度打开，之后一直卡在很矮的画布上。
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
        .background { PanelBackdrop(tint: backdropTint, skin: store.skin) }
        .environment(\.maskPersonalInfo, store.captureMode)
        .tint(Theme.accent)
        // 换到宽度不同的页面时，由 App 按新页面重新摆放弹窗（issue #105）。
        .onChange(of: mode) { next in
            if next.isStats { lastStatsMode = next }
            layout.pageDidChange(next.rawValue, width: pageWidth(for: next))
        }
        .onChange(of: store.quotaNavigationTool) { tool in
            guard let tool else { return }
            notificationTool = tool
            dialToolID = tool
            expandedTools.insert(tool)
            withAnimation(Motion.page) { mode = .cards }
            store.quotaNavigationTool = nil
        }
        .onChange(of: store.popoverVisible) { visible in
            if !visible { notificationTool = nil }
        }
        .onChange(of: skinChoice) { _ in store.refreshSkin() }
    }

    /// 背景渐变的颜色：跟着表盘当前的工具走；它的第一个额度告急时变橙 / 红。
    private var backdropTint: Color {
        guard let u = store.usage else { return Theme.accent }
        // 算一次要构造三十多张工具卡再算全部额度区间；输入没变（用量内容、所选时间范围、表盘工具、
        // 显示开关、皮肤）就直接用上次的结果。额度的「已重置 / 过期」跟时间有关，所以最长信 30 秒。
        let key = derivedInputsKey()
        let cache = derivedCache
        if cache.tintKey == key, Date().timeIntervalSince(cache.tintAt) < 30 { return cache.tint }
        let tint: Color
        if let tool = QuotaDialBuilder.resolve(selection: dialToolID, in: dialTools(for: u, cards: toolCards(for: u))) {
            tint = Theme.quotaTint(remaining: tool.windows.first?.remaining ?? 100, base: tool.tint)
        } else {
            tint = Theme.accent
        }
        cache.tintKey = key
        cache.tint = tint
        cache.tintAt = Date()
        return tint
    }

    /// `toolCards` / `dialTools` 的全部输入合成一个键。
    private func derivedInputsKey() -> String {
        "\(store.usageRevision)|\(sel)|\(dialToolID)|\(notificationTool ?? "")|\(claudeHideSignedOut)|\(store.skin.rawValue)|\(appLanguage)|\(qwenWorkQuotaEnabled)|\(codexResetAnnouncementsEnabled)|\(toolVisibility)"
    }

    /// 内容树的身份：语言或皮肤变了就整棵重建（配色 token 是全局的，不重建的话没变化的视图不会重新取色）。
    private var contentIdentity: String { "\(appLanguage)|\(store.skin.rawValue)" }

    /// 标题栏 + 首页多一条时间范围切换，固定在面板顶部。
    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if mode == .cards, store.usage != nil {
                HStack(spacing: 8) {
                    SegmentedTabs(sel: $sel)
                    if hasMultipleDevices { deviceScopePicker }
                }
                .padding(.horizontal, PanelTabBar.edgeInset - Theme.outerPad)
            }
            // 「统计」的「用量 | 额度」切换固定在标题栏下面（不跟着页面重建），液态玻璃镜片才能滑过去。
            if mode.isStats {
                statsSwitcher
                    .padding(.horizontal, PanelTabBar.edgeInset - Theme.outerPad)
            }
        }
        .padding(.horizontal, Theme.outerPad)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    /// 底部标签栏：总览 · 额度 · 数据 · 账号 · 项目 · 工具 · 设置，固定在面板底部。
    private var tabBar: some View {
        PanelTabBar(
            tabs: [
                .init(id: PanelMode.cards.rawValue, icon: "square.grid.2x2", label: L("总览")),
                // 额度页和数据页合成一个「统计」标签，页面顶部「用量 | 额度」切换（两页内容原样不动）。
                .init(id: Self.statsTabID, icon: "chart.bar", label: L("统计")),
                .init(id: PanelMode.accounts.rawValue, icon: "person.2", label: L("账号")),
                .init(id: PanelMode.projects.rawValue, icon: "folder", label: L("项目")),
                .init(id: PanelMode.tools.rawValue, icon: "wrench.and.screwdriver", label: L("工具")),
                .init(id: PanelMode.settings.rawValue, icon: "gearshape", label: L("设置")),
            ],
            selected: mode.isStats ? Self.statsTabID : mode.rawValue,
            badged: updater.pendingUpdateTag == nil ? [] : [PanelMode.settings.rawValue]
        ) { id in
            if id == Self.statsTabID {
                guard !mode.isStats else { return }
                withAnimation(Motion.page) { mode = lastStatsMode }
                return
            }
            guard let next = PanelMode(rawValue: id), next != mode else { return }
            withAnimation(Motion.page) { mode = next }
        }
    }

    static let statsTabID = "stats"
    static let pageTopID = "page-top"

    /// 「统计」页顶部的「用量 | 额度」切换；多设备时右边带「本机 / 全部」（原来在数据页右上角）。
    private var statsSwitcher: some View {
        HStack(spacing: 8) {
            ChoiceSegmented(options: [(id: PanelMode.dashboard, label: L("用量")),
                                      (id: PanelMode.quotaHistory, label: L("额度"))],
                            selection: Binding(get: { mode }, set: { next in
                                guard next != mode else { return }
                                // 镜片已经先动（LiquidTrack 下一轮才通知）；两页常驻，切换只是显示其中一页。
                                mode = next
                            }),
                            prominent: true)
            if mode == .dashboard && hasMultipleDevices { deviceScopePicker }
        }
    }

    @ViewBuilder
    private var pageScroll: some View {
        if mode == .projects {
            ScrollView(.vertical, showsIndicators: true) {
                ProjectTrailView(cached: $trailProjects)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.horizontal, Theme.outerPad)
                    .padding(.vertical, 4)
                    // 滚动条跟随皮肤：无槽细滑块（接了鼠标也不出现白色的传统滚动条）。
                    .skinScroller()
                    .skinSceneAnchor(.scroll)
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    Color.clear.frame(height: 0).id(Self.pageTopID)
                    pageContent
                        .padding(.horizontal, Theme.outerPad)
                        .padding(.vertical, 4)
                        // 皮肤背景跟着这个滚动区协调（远景视差、地面贴内容底部）。
                        .skinSceneAnchor(.scroll)
                }
                // 统计页「用量 | 额度」是页内切换（同一个滚动区）：切过去回到顶部，不停在上一页滚到的位置。
                .onChange(of: mode) { next in
                    if next.isStats { proxy.scrollTo(Self.pageTopID, anchor: .top) }
                }
            }
        }
    }

    /// 顶部箭头的去处：设置页「版本与更新」子页。本地版不在 App 里安装，决定都在那里做。
    private func openUpdateSection() {
        settingsPage = .update
        withAnimation(Motion.page) { mode = .settings }
    }

    private var pageContent: some View {
        VStack(alignment: .leading, spacing: Theme.cardSpacing + 2) {
            if mode.isStats {
                KeepAliveSwitch(selection: mode, ids: [PanelMode.dashboard, PanelMode.quotaHistory]) { page in
                    if page == .quotaHistory {
                        QuotaHistoryView(history: store.quotaHistory,
                                         accounts: store.usage?.claude.accounts ?? [],
                                         onLoad: store.loadQuotaDetail)
                    } else {
                        DashboardView(store: store)
                    }
                }
            } else if mode == .accounts {
                AccountsPageView(store: store) {
                    withAnimation(Motion.page) { mode = .settings }
                }
            } else if mode == .projects {
                ProjectTrailView(cached: $trailProjects)
            } else if mode == .tools {
                toolsContent
            } else if mode == .settings {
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
                if mode != .cards { withAnimation(Motion.page) { mode = .cards } }
            } label: {
                PanelBrandLabel()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .iconTip(L("主页"))
            updatePill
            if store.syncFailStreak >= 3 {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(.orange)
                    .help(L("多设备同步已连续失败 %@ 次：%@\n%@", store.syncFailStreak, store.syncStatus, store.syncDetail))
            }
            Spacer(minLength: 0)
            HStack(spacing: 2) {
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
    private var refreshButton: some View {
        ToolbarIconButton(icon: "arrow.clockwise", active: false, spinning: refreshSpin) {
            refreshClickedAt = Date()
            refreshSpin = true
            store.refresh()
            // 兜底：刷新异常卡住时，最多转 15 秒（期间又点了一次就以新的一次为准）。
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
        // 380 宽的标题栏放不下时间戳，收进刷新按钮的提示里。
        .iconTip(L("刷新") + " · " + store.lastUpdated + "\n" + store.refreshDetails)
    }

    var deviceScopePicker: some View {
        ChoiceSegmented(options: [(id: false, label: L("本机")), (id: true, label: L("全部"))],
                        selection: Binding(get: { store.showAllDevices }, set: { store.showAllDevices = $0 }))
            .frame(width: 104)
            .onChange(of: store.showAllDevices) { _ in store.applyDisplayMode() }
            .iconTip(L("数据范围"))
    }

    private func toolCards(for u: Usage) -> [ToolCardItem] {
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
        let qr = u.qoder.ranges.get(sel), qwr = u.qoderwork.ranges.get(sel)
        let qclir = u.qodercli.ranges.get(sel), qclicnr = u.qodercliCN.ranges.get(sel)
        let hr = u.hermes.ranges.get(sel)
        let zr = u.zcode.ranges.get(sel), mr = u.mimocode.ranges.get(sel)
        let lr = u.openclaw.ranges.get(sel), pr = u.pi.ranges.get(sel)
        let par = u.prime_agent.ranges.get(sel)
        let wr = u.workbuddy.ranges.get(sel), wair = u.workbuddyAI.ranges.get(sel)
        let cbr = u.codebuddy.ranges.get(sel)
        let or = u.opencode.ranges.get(sel)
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
                         active: xr.sessions > 0 || u.codex.p5 != nil || u.codex.pw != nil ||
                             (u.codex.reset_cards?.count ?? 0) > 0 ||
                             codexResetAnnouncementsEnabled || Self.showCodexResetForShot,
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
                            modelsOpen: $cursorModelsOpen, tint: Theme.cursor,
                            toolID: "cursor",
                            setupHint: L("请确认 Cursor.app 已登录；Tokei 会复用其本地登录态读取额度。")))),
            ToolCardItem(id: "zed", name: "Zed", visible: showZed, active: showZed,
                         tint: Theme.zed, presentation: .compactStatus,
                         content: AnyView(providerQuotaBlock(
                            "Zed", quota: u.zed, tint: Theme.zed,
                            setupHint: L("请先在 Zed 中登录 GitHub，再到设置的「Provider 额度」中授权读取登录态。")))),
            ToolCardItem(id: "sub2api", name: "Sub2API", visible: showSub2API, active: showSub2API,
                         tint: Theme.sub2api, presentation: .compactStatus,
                         content: AnyView(providerQuotaBlock(
                            "Sub2API", quota: u.sub2api, tint: Theme.sub2api,
                            setupHint: L("请在设置的「Provider 额度」中保存 Base URL 与 Group API Key。")))),
            ToolCardItem(id: "zai", name: "z.ai / GLM", visible: showZai,
                         active: u.zai.available || zaiUsage.totalTokens > 0,
                         tint: Theme.zai,
                         presentation: zaiUsage.totalTokens > 0 ? .standard : .compactStatus,
                         content: AnyView(providerQuotaBlock(
                            "z.ai / GLM", quota: u.zai, usage: zaiUsage,
                            modelsOpen: $zaiModelsOpen, tint: Theme.zai,
                            toolID: "zai",
                            setupHint: L("请在设置的「Provider 额度」中选择区域并保存 API Key。")))),
            ToolCardItem(id: "grok", name: "Grok", visible: showGrok,
                         active: kr.sessions > 0 || kr.usage_calls > 0 || u.grok.pct != nil,
                         tint: Theme.grok,
                         content: AnyView(grokBlock(u.grok, kr))),
            ToolCardItem(id: "grok-bot", name: "Grok Bot", visible: showGrokBot,
                         active: grokBotDisplay.range.sessions > 0 ||
                             grokBotDisplay.range.calls > 0 ||
                             grokBotDisplay.usage.totalTokens > 0 ||
                             grokBotDisplay.usage.requests > 0 ||
                             u.grokBot.quota.available,
                         tint: Theme.grokBot,
                         presentation: grokBotDisplay.range.sessions == 0 &&
                             grokBotDisplay.range.calls == 0 &&
                             grokBotDisplay.range.turns == 0 &&
                             grokBotDisplay.usage.totalTokens == 0 &&
                             grokBotDisplay.usage.requests == 0 &&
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
                            tint: Theme.qodercli, modelsOpen: $qoderCliModelsOpen))),
            ToolCardItem(id: "qodercli_cn", name: "Qoder CN", visible: showQoderCliCN,
                         active: qclicnr.calls > 0 || qclicnr.totalTokens > 0,
                         tint: Theme.qodercliCN, content: AnyView(qodercliBlock(
                            u.qodercliCN, qclicnr, name: "Qoder CN", toolID: "qodercli_cn",
                            tint: Theme.qodercliCN, modelsOpen: $qoderCliCNModelsOpen))),
            ToolCardItem(id: "hermes", name: "Hermes", visible: showHermes, active: hr.sessions > 0,
                         tint: Theme.hermes, content: AnyView(hermesBlock(hr, modelsOpen: $hermesModelsOpen))),
            ToolCardItem(id: "zcode", name: "ZCode", visible: showZcode, active: zr.sessions > 0,
                         tint: Theme.zcode, content: AnyView(tokenUsageBlock(title: "ZCode", zr, tint: Theme.zcode, modelsOpen: $zcodeModelsOpen, toolID: "zcode"))),
            ToolCardItem(id: "mimocode", name: "MiMoCode", visible: showMimoCode, active: mr.sessions > 0,
                         tint: Theme.mimocode, content: AnyView(tokenUsageBlock(title: "MiMoCode", mr, tint: Theme.mimocode, modelsOpen: $mimocodeModelsOpen, toolID: "mimocode"))),
            ToolCardItem(id: "openclaw", name: "OpenClaw", visible: showOpenClaw,
                         active: lr.tasks > 0 || lr.in + lr.out + lr.cr + lr.cw + lr.reason > 0,
                         tint: Theme.openclaw, content: AnyView(openclawBlock(lr, modelsOpen: $openClawModelsOpen))),
            ToolCardItem(id: "pi", name: "Pi", visible: showPi, active: pr.sessions > 0,
                         tint: Theme.pi, content: AnyView(tokenUsageBlock(title: "Pi Coding Agent", pr, tint: Theme.pi, modelsOpen: $piModelsOpen, toolID: "pi"))),
            ToolCardItem(id: "prime_agent", name: "Prime Agent", visible: showPrimeAgent, active: par.sessions > 0,
                         tint: Theme.primeAgent, content: AnyView(tokenUsageBlock(title: "Prime Agent", par, tint: Theme.primeAgent, modelsOpen: $primeAgentModelsOpen, toolID: "prime_agent"))),
            ToolCardItem(id: "workbuddy", name: "WorkBuddy", visible: showWorkBuddy, active: wr.sessions > 0,
                         tint: Theme.workbuddy, content: AnyView(tokenUsageBlock(title: "WorkBuddy", wr, tint: Theme.workbuddy, modelsOpen: $workBuddyModelsOpen, showsCredits: true, toolID: "workbuddy"))),
            ToolCardItem(id: "workbuddy-ai", name: "WorkBuddy Intl.",
                         visible: showWorkBuddyAI, active: wair.sessions > 0,
                         tint: Theme.workbuddyAI,
                         content: AnyView(tokenUsageBlock(
                            title: "WorkBuddy Intl.", wair, tint: Theme.workbuddyAI,
                            modelsOpen: $workBuddyAIModelsOpen, showsCredits: true,
                            toolID: "workbuddy-ai"))),
            ToolCardItem(id: "codebuddy", name: "CodeBuddy", visible: showCodeBuddy,
                         active: cbr.sessions > 0 || cbr.totalTokens > 0 || cbr.credits > 0,
                         tint: Theme.codebuddy,
                         content: AnyView(tokenUsageBlock(
                            title: "CodeBuddy", cbr, tint: Theme.codebuddy,
                            modelsOpen: $codeBuddyModelsOpen, showsCost: false,
                            showsCredits: true, toolID: "codebuddy"))),
            ToolCardItem(id: "deepseek_harness", name: "DeepSeek Harness", visible: showDeepSeekHarness,
                         active: dshr.sessions > 0, tint: Theme.deepseekHarness,
                         content: AnyView(tokenUsageBlock(title: "DeepSeek Harness", dshr,
                                                          tint: Theme.deepseekHarness,
                                                          modelsOpen: $deepSeekHarnessModelsOpen,
                                                          inclusiveIO: true,
                                                          toolID: "deepseek_harness"))),
            ToolCardItem(id: "opencode", name: "OpenCode", visible: showOpenCode, active: or.sessions > 0,
                         tint: Theme.opencode, content: AnyView(tokenUsageBlock(title: "OpenCode", or, tint: Theme.opencode, modelsOpen: $openCodeModelsOpen, toolID: "opencode"))),
            ToolCardItem(id: "qwencode", name: "Qwen Code", visible: showQwenCode, active: qcr.sessions > 0,
                         tint: Theme.qwencode, content: AnyView(tokenUsageBlock(title: "Qwen Code", qcr, tint: Theme.qwencode, modelsOpen: $qwenCodeModelsOpen, toolID: "qwencode"))),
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
                         tint: Theme.musecode, content: AnyView(tokenUsageBlock(title: "Muse Code", mcr, tint: Theme.musecode, modelsOpen: $museCodeModelsOpen, reasonIncludedInOutput: true, toolID: "musecode"))),
            ToolCardItem(id: "cmdcode", name: "Command Code", visible: showCmdCode, active: ccr.sessions > 0,
                         tint: Theme.cmdcode, content: AnyView(tokenUsageBlock(title: "Command Code", ccr, tint: Theme.cmdcode, modelsOpen: $cmdCodeModelsOpen, toolID: "cmdcode"))),
            ToolCardItem(id: "copilot", name: "GitHub Copilot", visible: showCopilot,
                         active: cpr.sessions > 0 || cpr.credits > 0,
                         tint: Theme.copilot,
                         content: AnyView(copilotOutputBlock(cpr))),
        ]
    }

    // MARK: - 总览（表盘 + 头卡 + 工具列表）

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
    private func overviewContent(_ u: Usage) -> some View {
        let cards = toolCards(for: u)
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
                    note = L("%@ 剩余 %@%%", w.title, "\(Int(w.remaining.rounded()))")
                }
            }
            let cost = line.flatMap { l -> String? in
                ((l.cost ?? 0) > 0 || (l.cost_cny ?? 0) > 0) ? nativeMoney(l.cost ?? 0, l.cost_cny) : nil
            }
            return ToolListItem(
                id: card.id, name: card.name, tint: card.tint, sessions: line?.sessions ?? 0,
                tokens: line.flatMap { ($0.tokens ?? 0) > 0 ? $0.tokens : nil },
                cost: cost, note: note,
                detail: AnyView(card.content.id(cardContentIdentity(for: card))))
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
                                 selectedID: Binding(get: { QuotaDialBuilder.resolve(selection: dialToolID, in: tools)?.id ?? "" },
                                                     set: { dialToolID = $0 }))
                    .staggerIn(0)
            }
            OverviewSectionTitle(title: L("%@用量", sel.label), trailing: L("点击工具展开详情"))
                .staggerIn(1)
            overviewHero(lines: lines, cards: cards)
                .staggerIn(1)
            if !standard.isEmpty {
                OverviewSectionTitle(title: L("工具"), trailing: L("按用量排序"))
                    .staggerIn(2)
                ToolListSection(items: standard, expanded: $expandedTools)
                    .staggerIn(2)
            }
            if !compact.isEmpty {
                OverviewSectionTitle(title: L("仅额度 / 暂无活动"))
                    .staggerIn(3)
                ToolListSection(items: compact, expanded: $expandedTools)
                    .staggerIn(3)
            }
        }
    }

    /// 全部工具合计：总量、成本、按工具的占比条（前 4 名 + 其他）。账号级用量不并入。
    private func overviewHero(lines: [UsageSummaryBuilder.Line], cards: [ToolCardItem]) -> some View {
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
            segments: segments)
    }

    private func cardContentIdentity(for item: ToolCardItem) -> String {
        let presentation = item.presentation == .compactStatus ? "compact" : "standard"
        return "\(item.id):\(presentation):\(sel.rawValue):\(store.syncEnabled):\(store.showAllDevices)"
    }

    // MARK: - Claude 卡片
    @ViewBuilder
    func claudeBlock(_ c: ClaudeStat, _ r: ClaudeRange) -> some View {
        let quotaState = SubscriptionQuotaState.resolve([
            (value: c.q5, stale: c.q5_stale),
            (value: c.q7, stale: c.q7_stale),
            (value: c.qf, stale: c.qf_stale),
        ])
        VStack(alignment: .leading, spacing: 11) {
            cardHead("Claude Code", tint: Theme.claude, sessions: r.sessions, toolID: "claude")
            if r.sessions > 0 {
                CostHeadline(value: Fmt.human(r.in + r.out + r.cr + r.cw), caption: L("%@ 总量", sel.label), tint: Theme.claude,
                             cost: nativeMoney(r.cost))
                metricGrid([], hit: r.hit, extra: [
                    .init("arrow.down", L("输入"), Fmt.human(r.in)),
                    .init("arrow.up", L("输出"), Fmt.human(r.out)),
                    .init("bolt.fill", L("缓存读"), Fmt.human(r.cr)),
                    .init("square.stack.3d.up.fill", L("缓存写"), Fmt.human(r.cw)),
                ] + perfMetrics(r.perf), tint: Theme.claude)
                let claudeRows = r.models.filter { $0.name != "合成" }.map { m in // l10n-ignore
                    let denom = m.cr + m.cw + m.in
                    let hit = denom > 0 ? Double(m.cr) / Double(denom) * 100 : 0
                    return ModelRow(name: m.name, pin: m.pin, pout: m.pout, pcr: m.pcr ?? 0,
                                   cost: m.cost, total: m.total, hit: hit,
                                   tokIn: m.in, tokOut: m.out, tokCR: m.cr, tokCW: m.cw,
                                   perf: r.perf?.model(named: m.name),
                                   webSearches: m.web_searches ?? 0, webFetches: m.web_fetches ?? 0)
                }
                if !claudeRows.isEmpty {
                    modelDisclosure(claudeRows, open: $claudeModelsOpen, tint: Theme.claude)
                }
            } else if quotaState != .unavailable {
                usageEmptyHint(recent: recentUsageHint { key in
                    let range = c.ranges.get(key)
                    return range.in + range.out + range.cr + range.cw
                })
            }

            if quotaState != .unavailable, let accounts = c.accounts, accounts.count >= 2 {
                // 桌面版登录了多个账号：额度按账号拆成几小块，数字角标对应表盘上的账号。
                thinDivider
                claudeAccountQuotas(accounts)
            } else if quotaState != .unavailable {
                thinDivider
                if let q5 = c.q5 {
                    quotaRow(title: L("5h 剩余"), pct: 100 - q5, reset: c.q5_reset,
                             tint: Theme.claude, stale: c.q5_stale == true)
                }
                if let q7 = c.q7 {
                    quotaRow(title: L("周 · 全部 剩余"), pct: 100 - q7, reset: c.q7_reset,
                             tint: Theme.claude, stale: c.q7_stale == true)
                    cycleSpendRow("claude", reset: c.q7_reset)
                }
                if let qf = c.qf {
                    quotaRow(title: L("周 · Fable 剩余"), pct: 100 - qf, reset: c.qf_reset,
                             tint: .orange, stale: c.qf_stale == true)
                }
                claudeQuotaStatus(c)
            } else if r.sessions > 0 {
                thinDivider
                quotaStateNotice(
                    title: L("暂未读取到额度数据"),
                    detail: L("用量统计不受影响。在「账号」页完成命令行登录后，客户端没开时也能读到额度。"),
                    source: L("Claude Code 额度缓存"),
                    updated: c.q_updated,
                    tint: Theme.claude
                )
            }
        }
    }

    // MARK: - Codex 卡片
    @ViewBuilder
    func codexBlock(_ x: CodexStat, _ r: CodexRange) -> some View {
        let hasQuotaData = x.p5 != nil || x.pw != nil || x.reserveQuota != nil ||
            (x.reset_cards?.count ?? 0) > 0
        VStack(alignment: .leading, spacing: 11) {
            cardHead("Codex", tint: Theme.codex, sessions: r.sessions, toolID: "codex")
            if r.sessions > 0 {
                CostHeadline(value: Fmt.human(r.in + r.cached + r.out), caption: L("%@ 总量", sel.label), tint: Theme.codex, cost: nativeMoney(r.cost))
                metricGrid([],
                    hit: r.hit, extra: {
                    var items: [Metric] = [
                        .init("arrow.down", L("输入"), Fmt.human(r.in)),
                        .init("bolt.fill", L("缓存读"), Fmt.human(r.cached)),
                        .init("arrow.up", L("输出"), Fmt.human(r.out)),
                    ]
                    if r.reason > 0 { items.append(.init("brain", L("推理"), Fmt.human(r.reason))) }
                    return items + perfMetrics(r.perf)
                }(), tint: Theme.codex)
                if !r.models.isEmpty {
                    tokenModelDisclosure(r.models, open: $codexModelsOpen, tint: Theme.codex,
                                         reasonIncludedInOutput: true, perf: r.perf)
                }
            } else if hasQuotaData {
                usageEmptyHint(recent: recentUsageHint { key in
                    let range = x.ranges.get(key)
                    return range.in + range.out + range.reason
                })
            }
            if hasQuotaData {
                thinDivider
            }
            if let p5 = x.p5 {
                quotaRow(title: L("5h 剩余"), pct: 100 - p5, reset: x.r5,
                         tint: Theme.codex, stale: x.p5_stale == true)
            }
            if let pw = x.pw {
                quotaRow(title: L("周 剩余"), pct: 100 - pw, reset: x.rw,
                         tint: Theme.codex, stale: x.pw_stale == true)
                cycleSpendRow("codex", reset: x.rw)
            }
            // Reserve 常驻:额度行跟 5h/周排在一起;按模型紧跟额度行,不跟重置卡/plan隔开。
            if let q = x.reserveQuota, let pct = q.usedPercent {
                quotaRow(title: L("Reserve 剩余"), pct: 100 - pct, detail: L("常规额度外"),
                         reset: q.resetsAt, tint: Theme.codex, stale: q.stale == true)
            }
            // Reserve 用量明细:只有按模型一行,紧跟额度行。
            if let reserve = x.reserveRanges?.get(sel), reserve.sessions > 0 {
                codexReserveBlock(reserve)
            }
            if x.p5_stale == true || x.pw_stale == true || x.reserveQuota?.stale == true {
                staleQuotaFootnote(
                    updated: x.q_updated,
                    help: L("窗口重置后本机又用过 Codex，旧读数不再准确；等下一条额度记录更新。"))
            }
            if let cards = x.reset_cards, cards.count > 0 {
                codexResetCardsRow(cards)
            }
            if let plan = x.plan {
                HStack {
                    Text("plan").font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tTertiary)
                    Spacer()
                    Text(plan)
                        .font(.num(Theme.fontSize(10), .semibold))
                        .foregroundStyle(Theme.tSecondary)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(Theme.codex.opacity(0.16)))
                }
            }
            if r.sessions > 0 && !hasQuotaData {
                thinDivider
                quotaStateNotice(
                    title: L("暂未读取到额度数据"),
                    detail: L("用量统计不受影响；检测到订阅周期后会自动展示。"),
                    source: L("Codex 本地状态"),
                    updated: nil,
                    tint: Theme.codex
                )
            }
            if codexResetAnnouncementsEnabled || Self.showCodexResetForShot {
                thinDivider
                CodexResetAnnouncementView(monitor: .shared, live: scrollable && store.popoverVisible)
            }
        }
    }

    // MARK: - Kimi Code 卡片
    // 额度来自官方 usages 接口,登录态由 Kimi Code CLI 自己刷新(有效期很短),
    // 因此这里必须能表达"读数已过期",而不是把上一次的百分比一直显示下去。
    @ViewBuilder
    func kimiCodeBlock(_ x: KimiCodeStat, _ r: TokenUsageRange) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            cardHead("Kimi Code", tint: Theme.kimicode, sessions: r.sessions, toolID: "kimicode")
            if r.sessions > 0 {
                CostHeadline(value: Fmt.human(r.in + r.out + r.cr + r.cw + r.reason),
                             caption: L("%@ 总量", sel.label), tint: Theme.kimicode)
                metricGrid([], hit: r.hit, extra: tokenUsageMetrics(r), tint: Theme.kimicode)
                if !r.models.isEmpty {
                    tokenModelDisclosure(r.models, open: $kimiCodeModelsOpen, tint: Theme.kimicode)
                }
            } else if x.hasQuota {
                usageEmptyHint(recent: recentUsageHint { key in
                    let range = x.ranges.get(key)
                    return range.in + range.out + range.cr + range.cw + range.reason
                })
            } else {
                emptyHint
            }
            if x.hasQuota || x.hasStaleQuota {
                thinDivider
            }
            if let p5 = x.p5 {
                quotaRow(title: L("5h 剩余"), pct: 100 - p5, reset: x.r5,
                         tint: Theme.kimicode, stale: x.p5_stale == true)
            }
            if let pw = x.pw {
                // 接口只给了这一档的重置时刻,没有说周期是周还是月,所以标题不写周期名。
                quotaRow(title: L("订阅额度 剩余"), pct: 100 - pw, reset: x.rw,
                         tint: Theme.kimicode, stale: x.pw_stale == true)
            }
            if x.hasStaleQuota {
                staleQuotaFootnote(
                    updated: x.q_updated,
                    help: L("Kimi Code 的登录态很快到期，过期后 Tokei 不再查询官方额度，也不会代它刷新。在 Kimi Code 里发一条消息即可让它自行刷新，额度随后恢复更新。"))
            }
            if let plan = x.plan, !plan.isEmpty {
                HStack {
                    Text("plan").font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tTertiary)
                    Spacer()
                    Text(plan.replacingOccurrences(of: "LEVEL_", with: ""))
                        .font(.num(Theme.fontSize(10), .semibold))
                        .foregroundStyle(Theme.tSecondary)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(Theme.kimicode.opacity(0.16)))
                }
            }
            if r.sessions > 0 && !x.hasQuota && !x.hasStaleQuota {
                thinDivider
                quotaStateNotice(
                    title: L("暂未读取到额度数据"),
                    detail: L("用量统计不受影响；登录 Kimi Code 后会自动展示官方额度。"),
                    source: L("Kimi Code 本地登录态"),
                    updated: nil,
                    tint: Theme.kimicode
                )
            }
        }
    }

    @ViewBuilder
    func codexResetCardsRow(_ cards: CodexResetCards) -> some View {
        let expirations = cards.expires.sorted()
        VStack(alignment: .leading, spacing: 0) {
        Button {
            Disclosure.toggle($codexResetCardsOpen)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.clockwise.circle.fill")
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.codex)
                Text(L("重置卡"))
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.tSecondary)
                Text(L("%@ 张", cards.count))
                    .font(.num(Theme.fontSize(10), .semibold))
                    .foregroundStyle(Theme.tPrimary)
                Spacer(minLength: 6)
                if let nearest = expirations.first {
                    // 按系统时区显示，再带上还剩多久（PR #112）
                    Text(L("%@ · %@后", Fmt.localTime(nearest), Fmt.remaining(nearest)))
                        .font(.num(Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                }
                DisclosureChevron(open: codexResetCardsOpen, size: 8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L("查看重置卡到期时间"))

        DisclosureReveal(open: codexResetCardsOpen) {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(L("到期时间"))
                        .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                        .foregroundStyle(Theme.tTertiary)
                    Spacer()
                    Text(Fmt.localTimeZoneCaption())
                        .font(.num(Theme.fontSize(9)))
                        .foregroundStyle(Theme.tTertiary)
                }
                ForEach(Array(expirations.enumerated()), id: \.offset) { index, expiry in
                    HStack(spacing: 7) {
                        Text("\(index + 1)")
                            .font(.num(Theme.fontSize(9), .semibold))
                            .foregroundStyle(Theme.codex)
                            .frame(width: 16, height: 16)
                            .background(Circle().fill(Theme.codex.opacity(0.14)))
                        Text(L("完整重置"))
                            .font(.system(size: Theme.fontSize(10.5), weight: .medium))
                            .foregroundStyle(Theme.tSecondary)
                        Spacer()
                        Text(L("%@ · %@后", Fmt.localTime(expiry), Fmt.remaining(expiry)))
                            .font(.num(Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tPrimary)
                    }
                }
            }
            .padding(9)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
            .padding(.top, 11)
        }
        }
    }

    // MARK: - Codex Luna Reserve 用量明细(额度行在上方跟 5h/周排在一起)
    // 明细只有按模型展开,没有顶层总量/成本大字:Reserve 只有 gpt-reserve 一个模型,
    // 顶层再摆一遍和按模型里完全重复。无用量时整个分区不显示(额度行常驻在上方)。
    @ViewBuilder
    func codexReserveBlock(_ r: CodexRange) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            tokenModelDisclosure(r.models, open: $codexReserveModelsOpen, tint: Theme.codex,
                                 reasonIncludedInOutput: true)
        }
    }

    // MARK: - Gemini / Antigravity 卡片
    @ViewBuilder
    func geminiBlock(
        _ r: GeminiRange,
        quota: ProviderQuotaStat
    ) -> some View {
        let usageLabel = sel.label
        VStack(alignment: .leading, spacing: 11) {
            if r.hasUsage {
                cardHead("Gemini / Antigravity", tint: Theme.gemini, sessions: r.sessions,
                         toolID: "gemini")
                CostHeadline(value: Fmt.human(r.totalTokens), caption: L("%@ 总量", usageLabel), tint: Theme.gemini, cost: nativeMoney(r.cost))
                metricGrid([],
                    hit: r.hit, extra: {
                    var items: [Metric] = [
                        .init("arrow.down", L("输入"), Fmt.human(r.in)),
                        .init("arrow.up", L("输出"), Fmt.human(r.out)),
                        .init("bolt.fill", L("缓存"), Fmt.human(r.cached)),
                    ]
                    if r.thoughts > 0 { items.append(.init("brain", L("推理"), Fmt.human(r.thoughts))) }
                    return items + perfMetrics(r.perf)
                }(), tint: Theme.gemini)
                if !r.models.isEmpty {
                    let geminiRows = r.models.map { m in
                        let total = m.in + m.out + m.cached + m.thoughts
                        let denom = m.cached + m.in
                        let hit = denom > 0 ? Double(m.cached) / Double(denom) * 100 : 0
                        return ModelRow(name: m.name, pin: m.pin, pout: m.pout, pcr: m.pcr ?? 0,
                                        cost: m.cost, total: total, hit: hit,
                                        tokIn: m.in, tokOut: m.out, tokCR: m.cached, tokReason: m.thoughts,
                                        perf: r.perf?.model(named: m.name))
                    }
                    modelDisclosure(geminiRows, open: $geminiModelsOpen, tint: Theme.gemini,
                                    periodLabel: usageLabel)
                }
                if quota.available {
                    thinDivider
                    providerQuotaContent(quota, tint: Theme.gemini)
                }
            }
        }
    }

    /// Devin 的两个来源互不相干，卡片上也分开呈现：上半是 CLI 会话库里的
    /// 本地 token，下半是桌面端启动时写下的套餐额度。任何一半有数据就画那一半。
    func devinBlock(_ r: TokenUsageRange, quota: ProviderQuotaStat) -> some View {
        tokenAndQuotaBlock(
            title: "Devin", toolID: "devin", tint: Theme.devin, r, quota: quota,
            modelsOpen: $devinModelsOpen,
            emptyHint: L("请打开一次 Devin 桌面端并登录，它会把套餐额度写入本地；")
                + L("Token 统计来自 Devin CLI 的会话库。"))
    }

    /// MiniMax Code：token 来自桌面端的本地库，额度要用户在设置里填 Token Plan Key
    /// 才会联网查询；没填就只画 token，不催。
    func miniMaxBlock(_ r: TokenUsageRange, quota: ProviderQuotaStat) -> some View {
        tokenAndQuotaBlock(
            title: "MiniMax Code", toolID: "minimax", tint: Theme.minimax, r, quota: quota,
            modelsOpen: $miniMaxModelsOpen,
            emptyHint: L("Token 统计来自 MiniMax Code 桌面端的本地数据库；")
                + L("在设置的「Provider 额度」中填入 Token Plan Key，可显示 5 小时与周额度。"))
    }

    private func tokenAndQuotaBlock(
        title: String, toolID: String, tint: Color, _ r: TokenUsageRange,
        quota: ProviderQuotaStat, modelsOpen: Binding<Bool>, emptyHint: String
    ) -> some View {
        let hasUsage = r.sessions > 0
        return VStack(alignment: .leading, spacing: 11) {
            cardHead(title, tint: tint, sessions: r.sessions, toolID: toolID)
            if hasUsage {
                CostHeadline(value: Fmt.human(r.totalTokens),
                             caption: L("%@ 总量", sel.label), tint: tint,
                             cost: estimatedCostLabel(r))
                metricGrid([],
                           hit: r.hit, extra: tokenUsageMetrics(r) + perfMetrics(r.perf), tint: tint)
                unpricedModelsNote(r.models)
                if !r.models.isEmpty {
                    tokenModelDisclosure(r.models, open: modelsOpen, tint: tint, perf: r.perf)
                }
            }
            if quota.available {
                if hasUsage { thinDivider }
                providerQuotaContent(quota, tint: tint)
            } else if !hasUsage {
                Text(emptyHint)
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - CodexBar-compatible quota providers
    @ViewBuilder
    func providerQuotaBlock(
        _ title: String,
        quota: ProviderQuotaStat,
        usage: TokenUsageRange? = nil,
        modelsOpen: Binding<Bool>? = nil,
        tint: Color,
        toolID: String? = nil,
        range: RangeKey? = nil,
        setupHint: String
    ) -> some View {
        let rangeData = usage ?? TokenUsageRange()
        let hasUsage = rangeData.totalTokens > 0 || rangeData.requests > 0
        VStack(alignment: .leading, spacing: 11) {
            cardHeadPlain(title, tint: tint, toolID: hasUsage ? toolID : nil, range: range)
            if hasUsage {
                providerTokenUsageContent(rangeData, modelsOpen: modelsOpen, tint: tint)
            }
            if quota.available {
                if hasUsage { thinDivider }
                providerQuotaContent(quota, tint: tint)
            } else if !hasUsage {
                Text(setupHint)
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    func providerTokenUsageContent(
        _ r: TokenUsageRange,
        modelsOpen: Binding<Bool>?,
        tint: Color,
        periodLabel: String? = nil
    ) -> some View {
        var top: [Metric] = []
        if r.cost > 0 {
            top.append(.init("dollarsign.circle", L("API 价"), nativeMoney(r.cost, r.cost_cny)))
        }
        if r.requests > 0 {
            top.append(.init("arrow.triangle.2.circlepath", L("请求"), Fmt.human(r.requests)))
        }
        var details: [Metric] = []
        if r.hasComponents {
            details = [
                .init("arrow.down", L("输入"), Fmt.human(r.in)),
                .init("arrow.up", L("输出"), Fmt.human(r.out)),
            ]
            if r.cr > 0 { details.append(.init("bolt.fill", L("缓存读"), Fmt.human(r.cr))) }
            if r.cw > 0 {
                details.append(.init("square.stack.3d.up.fill", L("缓存写"), Fmt.human(r.cw)))
            }
            if r.reason > 0 { details.append(.init("brain", L("推理"), Fmt.human(r.reason))) }
        }
        return VStack(alignment: .leading, spacing: 9) {
            CostHeadline(
                value: Fmt.human(r.totalTokens),
                caption: L("%@ 账号总量", r.coverage.map { L10n.data($0) } ?? periodLabel ?? sel.label),
                tint: tint
            )
            Text(L("账号级用量 · 单列统计，避免与本地工具日志重复计算"))
                .font(.system(size: Theme.fontSize(8.5)))
                .foregroundStyle(Theme.tTertiary)
            if !top.isEmpty || !details.isEmpty {
                metricGrid(top, hit: r.hit, extra: details, tint: tint)
            }
            if !r.models.isEmpty, let modelsOpen {
                tokenModelDisclosure(
                    r.models,
                    open: modelsOpen,
                    tint: tint,
                    periodLabel: periodLabel
                )
            }
        }
    }

    @ViewBuilder
    func providerQuotaContent(_ quota: ProviderQuotaStat, tint: Color) -> some View {
        if quota.plan != nil || quota.account != nil {
            HStack(spacing: 6) {
                if let plan = quota.plan, !plan.isEmpty {
                    providerQuotaPill(plan, tint: tint)
                }
                if let account = quota.account, !account.isEmpty {
                    Text(account)
                        .font(.num(Theme.fontSize(9)))
                        .foregroundStyle(Theme.tTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
        }

        ForEach(quota.windows) { window in
            if window.usage_known, let used = window.used_pct {
                // 采集器给的窗口名、说明是中文原文，显示时才翻译。
                quotaRow(
                    title: L10n.data(window.title),
                    pct: max(0, min(100, 100 - used)),
                    detail: window.detail.map { L10n.data($0) },
                    reset: window.reset,
                    tint: tint
                )
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(L10n.data(window.title))
                        .font(.system(size: Theme.fontSize(11)))
                        .foregroundStyle(Theme.tSecondary)
                    Spacer(minLength: 6)
                    Text(window.detail.map { L10n.data($0) } ?? L("额度比例未知"))
                        .font(.num(Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                        .multilineTextAlignment(.trailing)
                }
            }
        }

        if !quota.details.isEmpty {
            thinDivider
            VStack(spacing: 6) {
                ForEach(Array(quota.details.prefix(12).enumerated()), id: \.offset) { item in
                    let detail = item.element
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(L10n.data(detail.label))
                            .font(.system(size: Theme.fontSize(10)))
                            .foregroundStyle(Theme.tTertiary)
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(providerQuotaDetailValue(detail))
                                .font(.num(Theme.fontSize(10), .semibold))
                                .foregroundStyle(Theme.tPrimary)
                            if let secondary = detail.secondary, !secondary.isEmpty {
                                Text(L10n.data(secondary))
                                    .font(.num(Theme.fontSize(8.5)))
                                    .foregroundStyle(Theme.tTertiary)
                                    .multilineTextAlignment(.trailing)
                            }
                        }
                    }
                }
            }
        }

        if quota.stale {
            staleQuotaFootnote(
                updated: quota.updated,
                help: L("当前展示最近一次成功结果；登录态或网络恢复后会自动刷新。"))
        } else if let updated = quota.updated {
            HStack(spacing: 5) {
                Image(systemName: "clock")
                    .font(.system(size: Theme.fontSize(8.5)))
                Text(L("额度更新于 %@", Fmt.reset(updated)))
                    .font(.num(Theme.fontSize(9)))
                Spacer(minLength: 4)
            }
            .foregroundStyle(Theme.tTertiary)
        }
    }

    func providerQuotaPill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.num(Theme.fontSize(9.5), .semibold))
            .foregroundStyle(Theme.tSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(0.16)))
    }

    func providerQuotaDetailValue(_ detail: ProviderQuotaDetail) -> String {
        // 采集器给的标签是中文原文（显示时才翻译），按原文认。
        if detail.label.contains("到期"), let epoch = Int(detail.value) { // l10n-ignore
            return Fmt.reset(epoch)
        }
        return L10n.data(detail.value)
    }

    @ViewBuilder
    func doubaoWorkBlock(_ r: DoubaoWorkRange) -> some View {
        let stat = store.usage?.doubaoWork
        let quota = stat?.quota.flatMap { $0.windows.isEmpty ? nil : $0 }
        VStack(alignment: .leading, spacing: 11) {
            cardHead("Doubao Work", tint: Theme.doubaoWork, toolID: "doubaowork")
            if let quota {
                let fresh = quota.isFresh()
                let rows = quota.windows.sorted { $0.window_type < $1.window_type }
                ForEach(Array(rows.enumerated()), id: \.element.window_type) { tier, window in
                    // 多窗口按工具色深浅区分（WindowTier），和表盘、额度条同一规则。
                    let tint = Theme.doubaoWork.opacity(WindowTier.opacity(tier))
                    if window.less_than_one_percent && !window.hasReset() {
                        HStack {
                            Text(window.window_type == 1 ? L("5h 剩余") : L("周 剩余")).foregroundStyle(Theme.tPrimary)
                            Spacer()
                            Text(L("已用 <1%")).foregroundStyle(Theme.tSecondary)
                            if let reset = window.reset {
                                Text("· \(Fmt.reset(reset))").foregroundStyle(Theme.tTertiary)
                            }
                        }
                        .font(.system(size: Theme.fontSize(11.5)))
                        .opacity(fresh ? 1 : 0.65)
                    } else {
                        quotaRow(title: window.window_type == 1 ? L("5h 剩余") : L("周 剩余"), pct: window.remaining,
                                 reset: window.reset, tint: tint,
                                 stale: !fresh || window.hasReset())
                    }
                }
                HStack {
                    Text(DoubaoWorkStat.activityLabel(for: sel))
                    Spacer()
                    Text(Fmt.human(r.sessions)).font(.num(Theme.fontSize(10.5)))
                }
                .font(.system(size: Theme.fontSize(10)))
                .foregroundStyle(Theme.tSecondary)
                if !fresh {
                    HStack {
                        Text(L("上次读取的额度，等待刷新"))
                            .font(.system(size: Theme.fontSize(8.5)))
                            .foregroundStyle(Theme.tTertiary)
                        Spacer()
                        doubaoConnectButton(L("重新连接"))
                    }
                }
            } else {
                CostHeadline(value: Fmt.human(r.sessions),
                             caption: DoubaoWorkStat.activityLabel(for: sel), tint: Theme.doubaoWork)
                Text(stat?.displaySourceCaption ?? DoubaoWorkStat.sourceCaption)
                    .font(.system(size: Theme.fontSize(8.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if let status = stat?.quota?.status, status != "connected" {
                    Text(MenuBarDynamic.doubaoQuotaNote(stat?.quota))
                        .font(.system(size: Theme.fontSize(8.5)))
                        .foregroundStyle(Theme.staleAmber)
                        .fixedSize(horizontal: false, vertical: true)
                }
                doubaoConnectButton(stat?.quota == nil ? L("连接豆包账号查看额度") : L("重新连接"), icon: true)
            }
        }
    }

    /// 豆包额度的连接入口：小胶囊，只在没连接或读数过期时出现。
    private func doubaoConnectButton(_ title: String, icon: Bool = false) -> some View {
        Button { DoubaoWorkQuotaBridge.shared.connect() } label: {
            HStack(spacing: 4) {
                if icon { Image(systemName: "person.crop.circle") }
                Text(title)
            }
            .font(.system(size: Theme.fontSize(10), weight: .medium))
            .foregroundStyle(Theme.doubaoWork)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Capsule().fill(Theme.doubaoWork.opacity(0.14)))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Grok Bot 卡片
    @ViewBuilder
    func grokBotBlock(
        _ stat: GrokBotStat,
        _ r: QoderRange,
        _ usage: TokenUsageRange,
        displayedRange: RangeKey
    ) -> some View {
        let hasActivity = r.sessions > 0 || r.calls > 0 || r.turns > 0
        let hasUsage = usage.totalTokens > 0 || usage.requests > 0
        let usageStatus = stat.quota.usage_fetch?.status
        let quotaUpdated = stat.quota.available && !stat.quota.stale && stat.quota.source == "grok-bot-api"
        VStack(alignment: .leading, spacing: 11) {
            cardHead("Grok Bot", tint: Theme.grokBot,
                     sessions: r.sessions > 0 ? r.sessions : usage.sessions,
                     toolID: (hasActivity || hasUsage) ? "grok-bot" : nil,
                     range: displayedRange)
            if hasUsage {
                if displayedRange != sel {
                    Text(L("%@暂无活动，显示%@最近记录", sel.label, displayedRange.label))
                        .font(.system(size: Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                }
                providerTokenUsageContent(
                    usage,
                    modelsOpen: $grokBotModelsOpen,
                    tint: Theme.grokBot,
                    periodLabel: displayedRange.label
                )
                if usageStatus == "unavailable" {
                    Text(L("官方用量暂未更新 · 显示已保存的记录"))
                        .font(.system(size: Theme.fontSize(8.5)))
                        .foregroundStyle(Theme.tTertiary)
                } else if !stat.quota.stale && usageStatus == "partial" {
                    Text(L("本次官方用量明细可能不全"))
                        .font(.system(size: Theme.fontSize(8.5)))
                        .foregroundStyle(Theme.tTertiary)
                }
                if hasActivity {
                    Text(L("本地记录 · %@ 条消息 · %@ 次响应", r.turns, r.calls))
                        .font(.system(size: Theme.fontSize(8.5)))
                        .foregroundStyle(Theme.tTertiary)
                }
            } else if hasActivity {
                if displayedRange != sel {
                    Text(L("%@暂无活动，显示%@最近记录", sel.label, displayedRange.label))
                        .font(.system(size: Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                }
                CostHeadline(
                    value: Fmt.human(r.calls > 0 ? r.calls : r.turns),
                    caption: L("%@ 响应", displayedRange.label),
                    tint: Theme.grokBot
                )
                metricGrid({
                    var items: [Metric] = [
                        .init("bubble.left", L("你的消息"), Fmt.human(r.turns)),
                        .init("sparkles", L("响应"), Fmt.human(r.calls)),
                    ]
                    if r.tools > 0 {
                        items.append(.init("wrench.and.screwdriver", L("工具调用"), Fmt.human(r.tools)))
                    }
                    if r.duration > 0 {
                        items.append(.init("clock", L("活跃"), Fmt.duration(r.duration * 1000)))
                    }
                    return items
                }(), tint: Theme.grokBot)
            } else if !stat.quota.available {
                emptyHint
            }
            if !hasUsage && (hasActivity || quotaUpdated) {
                Text(grokBotActivityCaption(stat.quota))
                    .font(.system(size: Theme.fontSize(8.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
            if stat.quota.available {
                if hasActivity || hasUsage { thinDivider }
                providerQuotaContent(stat.quota, tint: Theme.grokBot)
            } else if grokBotQuotaEnabled {
                Text(GrokBotHelperManager.isBackgroundAccessBlocked
                     ? L("为避免系统授权弹窗，已暂停后台查询；历史统计保留")
                     : L("官方数据暂时不可用，Tokei 将自动重试"))
                    .font(.system(size: Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
            }
        }
    }

    private func grokBotActivityCaption(_ quota: ProviderQuotaStat) -> String {
        if !quota.available && !grokBotQuotaEnabled {
            return L("本地活动 · 授权后显示官方 Token、模型和成本")
        }
        if quota.available && !quota.stale && quota.source == "grok-bot-api" {
            return quota.usage_fetch?.status == "complete"
                ? L("额度已更新 · 该时段暂无官方用量记录")
                : L("额度已更新 · 该时段用量明细暂不可用")
        }
        return L("本地活动 · 该时段用量明细暂不可用")
    }

    // MARK: - Grok 卡片
    @ViewBuilder
    func grokBlock(_ g: GrokStat, _ r: GrokRange) -> some View {
        let hasUsage = r.sessions > 0 || r.usage_calls > 0
        let quotaState = SubscriptionQuotaState.resolve([
            (value: g.pct, stale: g.stale),
        ])
        let periodEnded = SubscriptionQuotaPresentation.hasResetSinceReading(
            stale: g.stale == true, reset: g.reset)
        VStack(alignment: .leading, spacing: 11) {
            cardHead("Grok", tint: Theme.grok, sessions: r.sessions, toolID: "grok")
            if hasUsage {
                CostHeadline(value: Fmt.human(r.tokens),
                             caption: r.usage_available ? L("%@ 真实用量", sel.label) : L("%@ 上下文快照", sel.label),
                             tint: Theme.grok)
                let grokMetrics: [Metric] = {
                    var items: [Metric] = []
                    if r.usage_available {
                        if r.cost > 0 {
                            items.append(.init("dollarsign.circle", L("≈成本"), nativeMoney(r.cost)))
                        }
                        items.append(.init("arrow.down", L("输入"), Fmt.human(r.in)))
                        items.append(.init("bolt.fill", L("缓存读"), Fmt.human(r.cr)))
                        items.append(.init("arrow.up", L("输出"), Fmt.human(r.out)))
                        if r.reason > 0 { items.append(.init("brain", L("推理"), Fmt.human(r.reason))) }
                        items.append(.init("waveform", L("调用"), "\(r.usage_calls)"))
                    }
                    items.append(contentsOf: [
                        .init("arrow.triangle.2.circlepath", L("轮次"), "\(r.turns ?? 0)"),
                        .init("wrench.and.screwdriver", L("工具"), "\(r.tools ?? 0)"),
                    ])
                    if let duration = r.duration, duration > 0 {
                        items.append(.init("clock", L("耗时"), Fmt.duration(duration * 1000)))
                    }
                    if let ctx = r.ctx, ctx > 0 {
                        items.append(.init("chart.bar.fill", L("窗口"), String(format: "%.0f%%", ctx)))
                    }
                    if let ttft = r.ttft, ttft > 0 {
                        items.append(.init("timer", L("首字"), String(format: "%.1fs", Double(ttft) / 1000)))
                    }
                    if let response = r.response, response > 0 {
                        items.append(.init("speedometer", L("响应"), String(format: "%.1fs", Double(response) / 1000)))
                    }
                    // 首字时间 Grok 自己已有统计，这里只补输出速度
                    items += perfMetrics(r.perf, includeTTFT: false)
                    if (r.errors ?? 0) > 0 {
                        items.append(.init("exclamationmark.triangle", L("错误"), "\(r.errors ?? 0)"))
                    }
                    if (r.cancellations ?? 0) > 0 {
                        items.append(.init("xmark.circle", L("取消"), "\(r.cancellations ?? 0)"))
                    }
                    return items
                }()
                metricGrid([], hit: r.usage_available ? r.hit : 0,
                           extra: grokMetrics, tint: Theme.grok)
                if r.usage_available && !r.models.isEmpty {
                    tokenModelDisclosure(r.models, open: $grokModelsOpen, tint: Theme.grok, perf: r.perf)
                } else if let model = g.model, !model.isEmpty {
                    modelBadge(model, tint: Theme.grok)
                }
                Text(r.usage_available
                     ? (r.cost > 0
                        ? L("来自 Grok Build 本地推理日志；成本按 API 价估算，订阅实付不按此。")
                        : L("来自 Grok Build 本地推理日志；当前模型未匹配到公开价格。"))
                     : L("旧版日志未保存真实用量，当前仅展示上下文与执行指标。"))
                    .font(.system(size: Theme.fontSize(8.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if quotaState != .unavailable {
                usageEmptyHint(recent: recentUsageHint { key in
                    let range = g.ranges.get(key)
                    return range.in + range.out + range.cr + range.reason
                })
            }

            if let pct = g.pct {
                thinDivider
                let title = (g.window == "month") ? L("月 剩余") : L("周 剩余")
                // 总剩余：同一周额度池。分产品 usagePercent 是该产品在池内的占用占比，不是独立额度剩余。
                quotaRow(title: title, pct: 100 - pct, reset: g.reset,
                         tint: Theme.grok, stale: g.stale == true)
                cycleSpendRow("grok", reset: g.reset)
                // 周期结束后，分产品占比说的是上一个周期，不再列出
                ForEach(periodEnded ? [] : g.products.filter { $0.pct != nil }) { product in
                    if let used = product.pct {
                        grokProductShareRow(
                            name: Self.grokProductLabel(product.name),
                            usedPct: used,
                            tint: Theme.grok,
                            help: Self.grokProductHelp(product.name)
                        )
                    }
                }
                if let plan = g.plan, !plan.isEmpty {
                    HStack {
                        Text("plan").font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tTertiary)
                        Spacer()
                        Text(plan)
                            .font(.num(Theme.fontSize(10), .semibold))
                            .foregroundStyle(Theme.tSecondary)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Capsule().fill(Theme.grok.opacity(0.16)))
                    }
                }
                grokQuotaStatus(g)
                if g.auth_expired == true { grokAuthExpiredNotice(g) }
            } else if g.auth_expired == true {
                if hasUsage { thinDivider }
                grokAuthExpiredNotice(g)
            } else if hasUsage {
                thinDivider
                quotaStateNotice(
                    title: L("暂未读取到额度数据"),
                    detail: L("用量统计不受影响；检测到订阅周期后会自动展示。"),
                    source: grokQuotaSourceLabel(g.source),
                    updated: g.q_updated,
                    tint: Theme.grok
                )
            }
        }
    }

    /// 实时开关开着但登录过期时，明说现在看的是本地值，以及怎么恢复。
    private func grokAuthExpiredNotice(_ g: GrokStat) -> some View {
        quotaStateNotice(
            title: L("Grok 登录已过期"),
            detail: L("实时额度暂停查询，先显示本地日志里的额度。运行一次 grok 续期后自动恢复。"),
            source: grokQuotaSourceLabel(g.source),
            updated: g.q_updated,
            tint: Theme.grok,
            warning: true
        )
    }

    func grokQuotaStatus(_ stat: GrokStat) -> some View {
        let sourceLabel = grokQuotaSourceLabel(stat.source)
        let updated = stat.q_updated.map { Fmt.reset($0) } ?? L("更新时间未知")
        return HStack(spacing: 5) {
            Image(systemName: "clock")
                .font(.system(size: Theme.fontSize(9)))
            Text(L("额度来源 %@ · %@", sourceLabel, updated))
                .font(.num(Theme.fontSize(9.5)))
            Spacer()
        }
        .foregroundStyle(Theme.tTertiary)
        .help(stat.source == "live"
              ? L("已开启 Grok 实时额度查询。Grok Build / API 等为同一周额度池内的占用拆分，共享上方重置时间。")
              : L("默认只读 ~/.grok 本地日志，不访问网络"))
    }

    private func grokQuotaSourceLabel(_ source: String?) -> String {
        switch source {
        case "live": return L("Grok 实时接口")
        case "cache": return L("Grok 本地缓存")
        default: return L("Grok 本地日志")
        }
    }

    /// 账单 product 字段 → 更可读的名称。
    static func grokProductLabel(_ raw: String) -> String {
        switch raw.lowercased() {
        case "grokbuild": return L("Grok Build（本机 CLI）")
        case "api": return L("开放 API（api.x.ai）")
        case "grokchat": return L("Grok 网页聊天")
        default: return raw
        }
    }

    /// 分产品占用说明（悬停 / 辅助读屏）。
    static func grokProductHelp(_ raw: String) -> String {
        switch raw.lowercased() {
        case "grokbuild":
            return L("Grok Build / 本机 CLI 编程消耗，占用本周统一额度池的比例。")
        case "api":
            return L("通过 xAI 开放 API（api.x.ai / Console 密钥）调用模型的消耗，与 CLI 共用同一周额度池。")
        case "grokchat":
            return L("grok.com 网页聊天消耗，与 CLI / 开放 API 共用同一周额度池。")
        default:
            return L("该产品在本周统一额度池中的占用比例（与周剩余共用同一重置时间）。")
        }
    }

    /// 分产品占用：显示该产品在统一周额度里占了多少，不展示独立重置时间。
    func grokProductShareRow(name: String, usedPct: Double, tint: Color, help: String) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(name)
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                Spacer(minLength: 6)
                Text(L("占用 %@%%", String(format: "%.0f", usedPct)))
                    .font(.num(Theme.fontSize(12), .semibold))
                    .foregroundStyle(Theme.tPrimary)
            }
            MiniBar(value: max(0, min(100, 100 - usedPct)), tint: tint.opacity(0.75))
        }
        .help(help)
    }

    // MARK: - 千问办公额度卡片
    @ViewBuilder
    func qwenWorkBlock(_ quota: QwenWorkQuota) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            cardHeadPlain(L("千问办公"), tint: Theme.qwenwork)

            if quota.available || quota.remaining != nil || !quota.segments.isEmpty || quota.shared != nil {
                if quota.exceeded {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text(L("官方额度状态：已用尽"))
                    }
                    .font(.system(size: Theme.fontSize(10), weight: .semibold))
                    .foregroundStyle(Color.red.opacity(0.92))
                }

                if let remaining = quota.remaining {
                    CostHeadline(
                        value: Fmt.credits(remaining),
                        caption: quota.is_team ? L("团队账号个人可用积分") : L("个人可用积分"),
                        tint: Theme.qwenwork
                    )
                }

                // 有明确比例时才画进度条。部分千问办公套餐只返回绝对积分余额。
                if let remainingPct = quota.remaining_pct {
                    quotaRow(
                        title: L("综合剩余比例"),
                        pct: max(0, min(100, remainingPct)),
                        reset: nil,
                        tint: Theme.qwenwork
                    )
                }

                if let expiresAt = quota.expires_at {
                    qwenWorkDateRow(L("额度有效期"), epoch: expiresAt)
                }
                if let planExpiration = quota.plan_expiration,
                   planExpiration != quota.expires_at {
                    qwenWorkDateRow(L("套餐有效期"), epoch: planExpiration)
                }

                if !quota.segments.isEmpty {
                    thinDivider
                    Text(L("个人积分明细"))
                        .font(.system(size: Theme.fontSize(10), weight: .semibold))
                        .foregroundStyle(Theme.tSecondary)
                    ForEach(Array(quota.segments.enumerated()), id: \.offset) { item in
                        qwenWorkSegmentRow(item.element)
                    }
                }

                if let shared = quota.shared {
                    thinDivider
                    qwenWorkSharedBlock(shared)
                }

                qwenWorkQuotaStatus(quota)
            } else if qwenWorkQuotaEnabled {
                Text(L("未读取到额度。请确认千问办公已登录并保持运行。"))
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(L("在设置的「隐私与额度」中开启查询后显示。"))
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    func qwenWorkSegmentRow(_ segment: QwenWorkQuotaSegment) -> some View {
        let remainingPct = ((segment.total ?? 0) > 0)
            ? segment.percentage_used.map { max(0, min(100, 100 - $0)) }
            : nil
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(Self.qwenWorkSegmentLabel(segment))
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let remaining = segment.remaining {
                    Text(L("剩余 %@ %@", Fmt.credits(remaining), Self.qwenWorkUnitLabel(segment.unit)))
                        .font(.num(Theme.fontSize(11), .semibold))
                        .foregroundStyle(Theme.tPrimary)
                }
            }

            if let total = segment.total, total > 0 {
                let used = segment.used.map(Fmt.credits) ?? "?"
                Text(L("已用 %@ / 总量 %@", used, Fmt.credits(total)))
                    .font(.num(Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
            }

            if let remainingPct {
                HStack(spacing: 6) {
                    MiniBar(value: remainingPct, tint: remainingPct <= 15 ? .red : Theme.qwenwork)
                    Text(String(format: "%.0f%%", remainingPct))
                        .font(.num(Theme.fontSize(9.5), .semibold))
                        .foregroundStyle(remainingPct <= 15 ? Color.red : Theme.tSecondary)
                }
            }

            if let renewsAt = segment.renews_at {
                qwenWorkDateRow(L("续期"), epoch: renewsAt)
            } else if let expiresAt = segment.expires_at {
                qwenWorkDateRow(L("到期"), epoch: expiresAt)
            }
        }
        .padding(.vertical, 1)
    }

    func qwenWorkSharedBlock(_ shared: QwenWorkSharedQuota) -> some View {
        let remainingPct = ((shared.total ?? 0) > 0)
            ? shared.percentage_used.map { max(0, min(100, 100 - $0)) }
            : nil
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L("团队共享资源包"))
                    .font(.system(size: Theme.fontSize(10), weight: .semibold))
                    .foregroundStyle(Theme.tSecondary)
                Spacer(minLength: 6)
                if let remaining = shared.remaining {
                    Text(L("剩余 %@ %@", Fmt.credits(remaining), Self.qwenWorkUnitLabel(shared.unit)))
                        .font(.num(Theme.fontSize(11), .semibold))
                        .foregroundStyle(Theme.tPrimary)
                }
            }
            Text(L("共享包独立展示，不计入上方个人积分"))
                .font(.system(size: Theme.fontSize(8.5)))
                .foregroundStyle(Theme.tTertiary)
            if let total = shared.total, total > 0 {
                let used = shared.used.map(Fmt.credits) ?? "?"
                Text(L("已用 %@ / 总量 %@", used, Fmt.credits(total)))
                    .font(.num(Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
            }
            if let remainingPct {
                HStack(spacing: 6) {
                    MiniBar(value: remainingPct, tint: remainingPct <= 15 ? .red : Theme.qwenwork)
                    Text(String(format: "%.0f%%", remainingPct))
                        .font(.num(Theme.fontSize(9.5), .semibold))
                        .foregroundStyle(remainingPct <= 15 ? Color.red : Theme.tSecondary)
                }
            }
            if let expiresAt = shared.expires_at {
                qwenWorkDateRow(L("共享包到期"), epoch: expiresAt)
            }
        }
    }

    func qwenWorkDateRow(_ label: String, epoch: Int) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "calendar")
                .font(.system(size: Theme.fontSize(8.5)))
            Text("\(label) · \(Fmt.reset(epoch))")
                .font(.num(Theme.fontSize(9.5)))
            Spacer()
        }
        .foregroundStyle(Theme.tTertiary)
    }

    func qwenWorkQuotaStatus(_ quota: QwenWorkQuota) -> some View {
        let sourceLabel: String
        switch quota.source {
        case "mcp", "local_mcp": sourceLabel = L("本机 QwenWork 接口")
        case "cache": sourceLabel = L("本地缓存")
        default: sourceLabel = L("额度数据")
        }
        let updated = quota.updated.map { Fmt.reset($0) } ?? L("更新时间未知")
        return HStack(spacing: 5) {
            Image(systemName: quota.stale ? "exclamationmark.triangle.fill" : "clock")
                .font(.system(size: Theme.fontSize(9)))
            Text("\(quota.stale ? L("缓存可能已过期") : sourceLabel) · \(updated)")
                .font(.num(Theme.fontSize(9.5)))
            Spacer()
        }
        .foregroundStyle(quota.stale ? Color.orange.opacity(0.88) : Theme.tTertiary)
        .help(L("Tokei 仅通过千问办公桌面端的本机 QwenWork 接口读取额度，不读取或保存登录凭据。"))
    }

    static func qwenWorkSegmentLabel(_ segment: QwenWorkQuotaSegment) -> String {
        let key = segment.id.isEmpty ? segment.kind : segment.id
        switch key.lowercased().replacingOccurrences(of: "-", with: "_") {
        case "plan", "plan_credits": return L("套餐积分")
        case "addon", "add_on", "add_on_credits": return L("加购积分")
        case "shared_addon", "shared_add_on", "shared_add_on_credits": return L("共享加购积分")
        default: return key.isEmpty ? L("积分") : key
        }
    }

    static func qwenWorkUnitLabel(_ unit: String?) -> String {
        guard let unit, !unit.isEmpty else { return L("积分") }
        return ["credit", "credits"].contains(unit.lowercased()) ? L("积分") : unit
    }

    // MARK: - Qoder IDE 卡片
    @ViewBuilder
    func qoderIdeBlock(_ q: QoderIdeStat, _ r: QoderIdeRange) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            cardHeadPlain("Qoder Desktop", tint: Theme.qoder, toolID: "qoder")
            let total = r.in + r.cached + r.out
            if r.calls > 0 || total > 0 {
                if total > 0 {
                    CostHeadline(value: Fmt.human(total), caption: L("%@ 总量", sel.label), tint: Theme.qoder)
                }
                metricGrid({
                    var items: [Metric] = [
                        .init("terminal", L("模型调用"), "\(r.calls)"),
                        .init("person.2", L("会话"), "\(r.sessions)"),
                    ]
                    if r.sub_agents > 0 {
                        items.append(.init("point.3.connected.trianglepath.dotted", L("子 Agent"), "\(r.sub_agents)"))
                    }
                    if r.messages > 0 {
                        items.append(.init("bubble.left.and.bubble.right", L("消息数"), Fmt.human(r.messages)))
                    }
                    if r.ctx > 0 {
                        items.append(.init("chart.bar.fill", L("缓存命中"), String(format: "%.0f%%", r.ctx)))
                    }
                    if r.duration > 0 {
                        items.append(.init("clock", L("耗时"), Fmt.duration(r.duration * 1000)))
                    }
                    if r.in > 0 {
                        items.append(.init("arrow.down", L("输入"), Fmt.human(r.in)))
                    }
                    if r.out > 0 {
                        items.append(.init("arrow.up", L("输出"), Fmt.human(r.out)))
                    }
                    if r.cached > 0 {
                        items.append(.init("bolt.fill", L("缓存读"), Fmt.human(r.cached)))
                    }
                    return items
                }(), tint: Theme.qoder)
                if let model = q.model, !model.isEmpty {
                    modelBadge(model, tint: Theme.qoder)
                }
            } else {
                emptyHint
            }
        }
    }

    // MARK: - QoderWork 卡片
    @ViewBuilder
    func qoderworkBlock(_ q: QoderStat, _ r: QoderRange) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            cardHeadPlain("QoderWork", tint: Theme.qoderwork, toolID: "qoderwork")
            if r.calls > 0 || r.totalTokens > 0 {
                if r.totalTokens > 0 {
                    CostHeadline(value: Fmt.human(r.totalTokens), caption: L("%@ 总量", sel.label), tint: Theme.qoderwork)
                }
                metricGrid({
                    var items: [Metric] = [
                        .init("terminal", L("任务"), "\(r.calls)"),
                        .init("person.2", L("会话"), "\(r.sessions)"),
                        .init("clock", L("耗时"), Fmt.duration(r.duration)),
                    ]
                    if r.in > 0 { items.append(.init("arrow.down", L("输入"), Fmt.human(r.in))) }
                    if r.out > 0 { items.append(.init("arrow.up", L("输出"), Fmt.human(r.out))) }
                    if r.sub_agents > 0 {
                        items.append(.init("point.3.connected.trianglepath.dotted", L("子 Agent"), "\(r.sub_agents)"))
                    }
                    if r.turns > 0 {
                        items.append(.init("bubble.left.and.bubble.right", L("模型调用"), Fmt.human(r.turns)))
                    }
                    if r.ctx > 0 {
                        items.append(.init("chart.bar.fill", L("平均深度"), String(format: "%.0f%%", r.ctx)))
                    }
                    return items
                }(), tint: Theme.qoderwork)
                if let model = q.model, !model.isEmpty {
                    modelBadge(model, tint: Theme.qoderwork)
                }
            } else {
                emptyHint
            }
        }
    }

    // MARK: - Qoder CLI / Qoder CN 卡片
    /// 国际版与国内版（~/.qoder-cn）transcript 同格式，共用一张卡片的排法。
    @ViewBuilder
    func qodercliBlock(_ q: QoderStat, _ r: QoderRange, name: String, toolID: String,
                       tint: Color, modelsOpen: Binding<Bool>) -> some View {
        let exactTokens = r.usage_available && r.totalTokens > 0
        VStack(alignment: .leading, spacing: 11) {
            cardHeadPlain(name, tint: tint, toolID: toolID)
            if r.calls > 0 || r.totalTokens > 0 {
                if exactTokens {
                    CostHeadline(value: Fmt.human(r.totalTokens), caption: L("%@ 总量", sel.label), tint: tint)
                } else if r.credits > 0 {
                    // 内置路由不把 token 落盘（usage 全是 0），这时 Credits 是唯一的计量
                    CostHeadline(value: Fmt.credits(r.credits), caption: L("%@ Credits", sel.label), tint: tint)
                }
                metricGrid(exactTokens && r.credits > 0 ? [
                    .init("circle.hexagongrid.fill", "Credits", Fmt.credits(r.credits)),
                ] : [], hit: r.hit, extra: {
                    var items: [Metric] = [
                        .init("terminal", L("模型调用"), "\(r.calls)"),
                        .init("person.2", L("会话"), "\(r.sessions)"),
                        .init("bubble.left.and.bubble.right", L("消息数"), Fmt.human(r.turns)),
                        .init("clock", L("活跃"), Fmt.duration(r.duration)),
                    ]
                    if r.usage_available {
                        items.append(.init("arrow.down", L("输入"), Fmt.human(r.in)))
                        items.append(.init("arrow.up", L("输出"), Fmt.human(r.out)))
                        if r.cr > 0 { items.append(.init("bolt.fill", L("缓存读"), Fmt.human(r.cr))) }
                        if r.cw > 0 { items.append(.init("square.stack.3d.up.fill", L("缓存写"), Fmt.human(r.cw))) }
                    }
                    if r.tools > 0 {
                        items.append(.init("wrench.and.screwdriver", L("工具调用"), Fmt.human(r.tools)))
                    }
                    if r.sub_agents > 0 {
                        items.append(.init("point.3.connected.trianglepath.dotted", L("子 Agent"), "\(r.sub_agents)"))
                    }
                    return items + perfMetrics(r.perf)
                }(), tint: tint)
                if !r.models.isEmpty {
                    tokenModelDisclosure(r.models, open: modelsOpen, tint: tint, perf: r.perf)
                } else if let model = q.model, !model.isEmpty {
                    modelBadge(model, tint: tint)
                }
            } else {
                emptyHint
            }
        }
    }

    // MARK: - Hermes 卡片
    @ViewBuilder
    func hermesBlock(_ r: HermesRange, modelsOpen: Binding<Bool>) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            cardHead("Hermes", tint: Theme.hermes, sessions: r.sessions, toolID: "hermes")
            if r.sessions > 0 {
                CostHeadline(value: Fmt.human(r.in + r.out + r.cr + r.cw + r.reason), caption: L("%@ 总量", sel.label), tint: Theme.hermes, cost: nativeMoney(r.cost))
                metricGrid([],
                    hit: r.hit, extra: {
                    var items: [Metric] = [
                        .init("arrow.down", L("输入"), Fmt.human(r.in)),
                        .init("arrow.up", L("输出"), Fmt.human(r.out)),
                        .init("bolt.fill", L("缓存读"), Fmt.human(r.cr)),
                    ]
                    if r.reason > 0 { items.append(.init("brain", L("推理"), Fmt.human(r.reason))) }
                    return items + perfMetrics(r.perf)
                }(), tint: Theme.hermes)
                if !r.models.isEmpty {
                    tokenModelDisclosure(r.models, open: modelsOpen, tint: Theme.hermes, perf: r.perf)
                }
            } else {
                emptyHint
            }
        }
    }

    // MARK: - OpenClaw 卡片
    @ViewBuilder
    func openclawBlock(_ r: OpenClawRange, modelsOpen: Binding<Bool>) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            cardHead("OpenClaw", tint: Theme.openclaw, sessions: r.sessions, toolID: "openclaw")
            if r.in + r.out + r.cr + r.cw + r.reason > 0 {
                CostHeadline(value: Fmt.human(r.in + r.out + r.cr + r.cw), caption: L("%@ 总量", sel.label), tint: Theme.openclaw, cost: nativeMoney(r.cost))
                metricGrid([],
                    hit: r.hit, extra: {
                    var items: [Metric] = [
                        .init("arrow.down", L("输入"), Fmt.human(r.in)),
                        .init("arrow.up", L("输出"), Fmt.human(r.out)),
                        .init("bolt.fill", L("缓存读"), Fmt.human(r.cr)),
                    ]
                    if r.reason > 0 { items.append(.init("brain", L("推理"), Fmt.human(r.reason))) }
                    if r.tasks > 0 { items.append(.init("checklist", L("任务"), "\(r.tasks)")) }
                    return items + perfMetrics(r.perf)
                }(), tint: Theme.openclaw)
                if !r.models.isEmpty {
                    tokenModelDisclosure(r.models, open: modelsOpen, tint: Theme.openclaw,
                                         reasonIncludedInOutput: true, perf: r.perf)
                }
            } else if r.tasks > 0 {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("任务")).font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
                        Text("\(r.tasks)")
                            .font(.system(size: Theme.fontSize(16), weight: .bold, design: .rounded))
                            .foregroundStyle(Theme.tPrimary)
                    }
                    if r.completed > 0 {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("完成")).font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
                            Text("\(r.completed)")
                                .font(.system(size: Theme.fontSize(16), weight: .bold, design: .rounded))
                                .foregroundStyle(.green)
                        }
                    }
                    if r.failed > 0 {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("失败")).font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
                            Text("\(r.failed)")
                                .font(.system(size: Theme.fontSize(16), weight: .bold, design: .rounded))
                                .foregroundStyle(.red.opacity(0.8))
                        }
                    }
                    Spacer()
                }
            } else {
                emptyHint
            }
        }
    }

    // MARK: - Token usage cards
    @ViewBuilder
    func copilotOutputBlock(_ r: TokenUsageRange) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            cardHead("GitHub Copilot", tint: Theme.copilot, sessions: r.sessions, toolID: "copilot")
            if r.sessions > 0 || r.out + r.reason > 0 || r.credits > 0 {
                CostHeadline(value: Fmt.human(r.out + r.reason), caption: "\(sel.label) · \(L("仅输出"))", tint: Theme.copilot)
                let premium: [Metric] = r.credits > 0
                    ? [.init("circle.hexagongrid.fill", "Premium Requests", Fmt.credits(r.credits))] : []
                metricGrid([], hit: 0, extra: premium + [
                    .init("arrow.up", L("输出"), Fmt.human(r.out)),
                    .init("brain", L("推理"), Fmt.human(r.reason))
                ], tint: Theme.copilot)
                ForEach(r.models) { model in
                    Text("\(L10n.data(model.name)) · \(L("仅输出")): \(Fmt.human(model.out + model.reason)) (\(L("输出")) \(Fmt.human(model.out)) · \(L("推理")) \(Fmt.human(model.reason)))")
                        .font(.system(size: Theme.fontSize(10)))
                        .foregroundStyle(Theme.tSecondary)
                }
            } else { emptyHint }
        }
    }

    func tokenUsageBlock(title: String, _ r: TokenUsageRange, tint: Color,
                         modelsOpen: Binding<Bool>, inclusiveIO: Bool = false,
                         showsCost: Bool = true, showsCredits: Bool = false,
                         reasonIncludedInOutput: Bool = false,
                         toolID: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            cardHead(title, tint: tint, sessions: r.sessions, toolID: toolID)
            if r.sessions > 0 {
                let total = r.in + r.out + r.cr + r.cw + (reasonIncludedInOutput ? 0 : r.reason)
                CostHeadline(value: Fmt.human(total), caption: L("%@ 总量", sel.label), tint: tint,
                             cost: showsCost ? estimatedCostLabel(r) : nil)
                let creditMetrics: [Metric] = showsCredits && r.credits > 0
                    ? [.init("circle.hexagongrid.fill", "Credits", Fmt.credits(r.credits))]
                    : []
                metricGrid([],
                    hit: r.hit, extra: creditMetrics + tokenUsageMetrics(r, inclusiveIO: inclusiveIO)
                        + perfMetrics(r.perf), tint: tint)
                if showsCost { unpricedModelsNote(r.models) }
                if !r.models.isEmpty {
                    tokenModelDisclosure(r.models, open: modelsOpen, tint: tint,
                                         reasonIncludedInOutput: reasonIncludedInOutput,
                                         inclusiveIO: inclusiveIO, perf: r.perf)
                }
            } else {
                emptyHint
            }
        }
    }

    /// 有 token、却既没有公开价也没有 Credits 的模型。这些不估美元（不按别的模型猜价）。
    func unpricedModels(_ models: [TokenModelStat]) -> [TokenModelStat] {
        models.filter {
            $0.in + $0.out + $0.cr + $0.cw + $0.reason > 0 && $0.cost == 0
                && ($0.cost_cny ?? 0) == 0 && $0.credits == 0
        }
    }

    /// 「≈成本」的值。用到的模型全都没有公开价时写「—」：$0.00 看着像算出来的结果。
    func estimatedCostLabel(_ r: TokenUsageRange) -> String {
        let used = r.models.filter { $0.in + $0.out + $0.cr + $0.cw + $0.reason > 0 }
        if r.cost == 0 && (r.cost_cny ?? 0) == 0 && !used.isEmpty
            && unpricedModels(used).count == used.count {
            return "—"
        }
        return nativeMoney(r.cost, r.cost_cny)
    }

    /// 写明哪些模型没算进「≈成本」，免得把部分成本当成全部花费。
    @ViewBuilder
    func unpricedModelsNote(_ models: [TokenModelStat]) -> some View {
        let unpriced = unpricedModels(models)
        if !unpriced.isEmpty {
            Text(L("≈成本未计入没有公开价的模型：%@",
                   unpriced.map { L10n.data($0.name) }.joined(separator: " · ")))
                .font(.system(size: Theme.fontSize(9)))
                .foregroundStyle(Theme.tTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    func tokenUsageMetrics(_ r: TokenUsageRange, inclusiveIO: Bool = false) -> [Metric] {
        if inclusiveIO {
            var items: [Metric] = [
                .init("arrow.down", L("输入"), Fmt.human(r.in + r.cr + r.cw)),
                .init("arrow.up", L("输出"), Fmt.human(r.out + r.reason)),
            ]
            if r.cr > 0 { items.append(.init("bolt.fill", L("其中缓存读"), Fmt.human(r.cr))) }
            if r.reason > 0 { items.append(.init("brain", L("其中推理"), Fmt.human(r.reason))) }
            if r.cw > 0 { items.append(.init("square.stack.3d.up.fill", L("其中缓存写"), Fmt.human(r.cw))) }
            return items
        }
        var items: [Metric] = [
            .init("arrow.down", L("输入"), Fmt.human(r.in)),
            .init("arrow.up", L("输出"), Fmt.human(r.out)),
            .init("bolt.fill", L("缓存读"), Fmt.human(r.cr)),
            .init("square.stack.3d.up.fill", L("缓存写"), Fmt.human(r.cw)),
        ]
        if r.reason > 0 { items.append(.init("brain", L("推理"), Fmt.human(r.reason))) }
        return items
    }

    /// Claude 桌面版登录了多个账号时：认出了哪几个、各自的编号和状态，可对调编号、可隐藏没登录的账号。
    @ViewBuilder
    var settingsClaudeAccountsSection: some View {
        if let accounts = store.usage?.claude.accounts, accounts.count >= 2 {
            let sorted = accounts.sorted { $0.number < $1.number }
            settingsSection("person.2", L("Claude 账号")) {
                ForEach(sorted) { a in
                    HStack(spacing: 8) {
                        AccountBadge(number: a.number, tint: Theme.claude, size: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(a.live ? L("当前登录") : L("未登录"))
                                .font(.system(size: Theme.fontSize(12)))
                                .foregroundStyle(a.live ? Theme.okGreen : Theme.warnOrange)
                            Text(profileLine(a))
                                .font(.num(Theme.fontSize(9.5)))
                                .foregroundStyle(Theme.tTertiary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        settingsActionButton(icon: "pencil", title: L("邮箱 / 套餐")) {
                            ClaudeAccountProfileEditor.present(for: a) { store.refresh() }
                        }
                    }
                    .padding(.vertical, 6)
                    .overlay(alignment: .top) { settingsRowRule }
                }
                if sorted.count == 2 {
                    HStack {
                        Text(L("编号按第一次读到的先后排"))
                            .font(.system(size: Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tTertiary)
                        Spacer(minLength: 8)
                        settingsActionButton(icon: "arrow.left.arrow.right", title: L("对调编号")) {
                            let swapped = ClaudeAccounts.mutate { registry in
                                ClaudeAccounts.swapNumbers(sorted[0].org, sorted[1].org, in: &registry)
                            }
                            if swapped { store.refresh() }
                        }
                    }
                    .padding(.vertical, 6)
                    .overlay(alignment: .top) { settingsRowRule }
                }
                settingsToggleRow(L("总览里隐藏未登录的账号"), isOn: $claudeHideSignedOut)
            }
        }
    }

    /// 设置里账号行的第二行：填了邮箱 / 套餐就显示它们，没填显示组织 ID 前 8 位。
    func profileLine(_ a: ClaudeAccountStat) -> String {
        let parts = [a.email, a.plan?.uppercased()].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? L("组织 %@", String(a.org.prefix(8)) + "…") : parts.joined(separator: " · ")
    }

    var emptyHint: some View {
        Text(L("暂无数据"))
            .font(.system(size: Theme.fontSize(10)))
            .foregroundStyle(Theme.tTertiary)
    }

    /// 空态措辞见 `UsageEmptyState`：刷新中 / 真的没有，两者必须能分辨。
    func usageEmptyHint(recent: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if store.isRefreshing {
                Text(L("正在刷新%@用量…", sel.label))
            } else {
                Text(L("%@暂无用量，额度状态如下", sel.label))
                if let recent = recent {
                    Text(L("最近一次 · %@", recent))
                }
            }
        }
        .font(.system(size: Theme.fontSize(10)))
        .foregroundStyle(Theme.tTertiary)
    }

    func recentUsageHint(_ tokens: (RangeKey) -> Int) -> String? {
        guard case .empty(let recent) = UsageEmptyState.resolve(
            selected: sel, refreshing: false, tokens: tokens
        ) else { return nil }
        return recent
    }

    func quotaStateNotice(
        title: String,
        detail: String,
        source: String,
        updated: Int?,
        tint: Color,
        warning: Bool = false
    ) -> some View {
        let statusTint = warning ? Color.orange : tint
        let updatedLabel = updated.map { L("上次更新 %@", Fmt.reset($0)) } ?? L("尚无更新时间")
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: warning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                    .font(.system(size: Theme.fontSize(10), weight: .semibold))
                Text(title)
                    .font(.system(size: Theme.fontSize(11), weight: .semibold))
                Spacer(minLength: 4)
            }
            .foregroundStyle(statusTint)

            Text(detail)
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 5) {
                Image(systemName: "clock")
                    .font(.system(size: Theme.fontSize(8.5)))
                Text("\(source) · \(updatedLabel)")
                    .font(.num(Theme.fontSize(10)))
                Spacer(minLength: 4)
            }
            .foregroundStyle(Theme.tTertiary)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(statusTint.opacity(0.13))
        )
    }

    func modelBadge(_ model: String, tint: Color) -> some View {
        HStack {
            Text("model").font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tTertiary)
            Spacer()
            Text(model)
                .font(.num(Theme.fontSize(10), .semibold))
                .foregroundStyle(Theme.tSecondary)
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.controlFill))
        }
    }

    // MARK: - 复用片段

    /// 输出速度、首字时间两格，只在有样本时出现。速度 = 输出 token 总数 ÷ 生成总时长，
    /// 拿不到首字时间的请求速度含等待（端到端）；首字时间有长尾，取中位数。
    func perfMetrics(_ perf: PerfStat?, includeTTFT: Bool = true) -> [Metric] {
        guard let perf, perf.n > 0 else { return [] }
        let includesWait = (perf.en ?? 0) > 0
        var items: [Metric] = [.init("gauge.medium", includesWait ? L("输出速度（含等待）") : L("输出速度"), Fmt.tps(perf.tps),
                                     help: includesWait
                                       ? L("输出 token 总数 ÷ 记录耗时；%@ 个请求中，%@ 个包含首字等待，无法还原纯生成速度", perf.n, perf.en ?? 0)
                                       : L("输出 token 总数 ÷ 生成总时长，来自 %@ 个请求；拿不到首字时间的请求按整个请求的耗时算", perf.n))]
        if includeTTFT, let ttft = perf.ttft {
            items.append(.init("timer", L("首字时间"), Fmt.seconds(ttft),
                               help: L("从发出请求到收到第一个 token 的时间，%@ 个请求的中位数", perf.tn ?? perf.n)))
        }
        return items
    }
    struct Metric { var icon, label, value: String
        var help: String?
        init(_ i: String, _ l: String, _ v: String, help: String? = nil) { icon = i; label = l; value = v; self.help = help } }

    private enum MetricGridCell: Identifiable {
        case metric(Metric)
        case cacheHit(Double)

        var id: String {
            switch self {
            case .metric(let metric): return "metric:\(metric.icon):\(metric.label)"
            case .cacheHit: return "cache-hit"
            }
        }
    }

    // 模型明细行(Claude / Gemini 共用)。
    struct ModelRow: Identifiable {
        var name: String
        var pin: Double
        var pout: Double
        var pcr: Double = 0
        var cost: Double
        var total: Int = 0
        var hit: Double = 0
        var tokIn: Int = 0
        var tokOut: Int = 0
        var tokCR: Int = 0
        var tokCW: Int = 0
        var tokReason: Int = 0
        var perf: PerfModelStat? = nil
        var webSearches: Int = 0
        var webFetches: Int = 0
        var id: String { name }
        /// 成本走统一的金额写法（<$0.01）。
        var costLabel: String { nativeMoney(cost) }
    }

    func tokenModelTotal(_ m: TokenModelStat, reasonIncludedInOutput: Bool = false) -> Int {
        if let tokens = m.tokens, tokens > 0 { return tokens }
        return m.in + m.out + m.cr + m.cw + (reasonIncludedInOutput ? 0 : m.reason)
    }

    func tokenModelHit(_ m: TokenModelStat) -> Double {
        let denom = m.cr + m.cw + m.in
        return denom > 0 ? Double(m.cr) / Double(denom) * 100 : 0
    }

    func cardHead(_ title: String, tint: Color, sessions: Int = 0, toolID: String? = nil, range: RangeKey? = nil) -> some View {
        CardHeadRow(title: title, tint: tint, sessions: sessions,
                    copyButton: toolID.map { AnyView(cardCopyButton(toolID: $0, tint: tint, range: range)) })
    }

    /// 工具名前的圆点：工具色只出现在这里、进度条和命中环上。
    func toolDot(_ tint: Color) -> some View {
        Circle().fill(tint).frame(width: 8, height: 8)
            .background(Circle().fill(tint.opacity(0.22)).frame(width: 13, height: 13))
            .frame(width: 13, height: 13)
    }

    // 无命中环的卡头(Grok 无缓存命中数据)。
    func cardHeadPlain(_ title: String, tint: Color, toolID: String? = nil, range: RangeKey? = nil) -> some View {
        CardHeadRow(title: title, tint: tint, sessions: 0,
                    copyButton: toolID.map { AnyView(cardCopyButton(toolID: $0, tint: tint, range: range)) })
    }

    @ViewBuilder
    private func cardCopyButton(toolID: String, tint: Color, range: RangeKey? = nil) -> some View {
        let done = copiedToolID == toolID
        ToolbarIconButton(icon: done ? "checkmark" : "camera", active: false,
                          size: 22, iconSize: 11, color: done ? tint : nil) {
            copySingleToolImage(id: toolID, range: range)
        }
        .iconTip(done ? L("已复制图片") : L("复制此工具用量图"))
    }

    @ViewBuilder
    func metricGrid(_ top: [Metric], hit: Double = 0, extra: [Metric] = [], tint: Color) -> some View {
        // LazyVGrid 的所有单元格共用一个列表，标识不随插入、删除或数值更新变化。
        let cells = top.map(MetricGridCell.metric)
            + (hit > 0 ? [.cacheHit(hit)] : [])
            + extra.map(MetricGridCell.metric)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .leading), count: 3),
                  alignment: .leading, spacing: 10) {
            ForEach(cells) { cell in
                switch cell {
                case .metric(let metric):
                    MetricCell(icon: metric.icon, label: metric.label,
                               value: metric.value, tint: tint, help: metric.help)
                case .cacheHit(let value):
                    RingMetricCell(value: value, label: L("缓存命中"), tint: tint)
                }
            }
        }
    }

    var thinDivider: some View {
        Rectangle().fill(Theme.separator).frame(height: 0.5)
    }

    @ViewBuilder
    func tokenModelDisclosure(_ models: [TokenModelStat], open: Binding<Bool>, tint: Color,
                              reasonIncludedInOutput: Bool = false,
                              inclusiveIO: Bool = false,
                              periodLabel: String? = nil,
                              perf: PerfStat? = nil) -> some View {
        // 统一折叠组件（Disclosure.swift）：标题行与内容包在一起，内容区高度从 0 长开并裁切。
        // 和上一行之间的 11pt 间距放进内容区里，收起时不留空。
        VStack(alignment: .leading, spacing: 0) {
        Button {
            Disclosure.toggle(open)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "chart.pie.fill")
                    .font(.system(size: Theme.fontSize(9))).foregroundStyle(tint)
                Text(L("按模型 (%@)", models.count))
                    .font(.system(size: Theme.fontSize(11), weight: .medium))
                    .foregroundStyle(Theme.tSecondary)
                DisclosureChevron(open: open.wrappedValue || Self.expandModelsForShot, size: 8)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        DisclosureReveal(open: open.wrappedValue || Self.expandModelsForShot) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("按模型 · %@", periodLabel ?? sel.label))
                    .font(.system(size: Theme.fontSize(11), weight: .semibold))
                    .foregroundStyle(Theme.tSecondary)
                ForEach(models) { m in
                    let total = tokenModelTotal(m, reasonIncludedInOutput: reasonIncludedInOutput)
                    let hit = tokenModelHit(m)
                    let hasBreakdown = m.in + m.out + m.cr + m.cw + m.reason > 0
                        || m.cost > 0 || m.credits > 0 || m.pin > 0 || m.pout > 0
                    let isExpanded = expandedModels.contains(m.id) || Self.expandModelsForShot
                    VStack(alignment: .leading, spacing: 0) {
                        Button {
                            guard hasBreakdown else { return }
                            Disclosure.toggle(m.id, in: $expandedModels)
                        } label: {
                            HStack(alignment: .top, spacing: 7) {
                                if hasBreakdown {
                                    DisclosureChevron(open: isExpanded, size: 7)
                                        .frame(width: 8, height: 16)
                                } else {
                                    Color.clear.frame(width: 8, height: 16)
                                }
                                Circle().fill(tint.opacity(0.7)).frame(width: 5, height: 5)
                                    .padding(.top, 5)
                                Text(L10n.data(m.name)).font(.system(size: Theme.fontSize(11.5))).foregroundStyle(Theme.tPrimary)
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .layoutPriority(1)
                                Spacer(minLength: 6)
                                HStack(spacing: 6) {
                                    if total > 0 {
                                        Text(Fmt.human(total))
                                            .font(.num(Theme.fontSize(9.5)))
                                            .foregroundStyle(Theme.tTertiary)
                                    }
                                    if hit > 0 {
                                        Text(String(format: "%.0f%%", hit))
                                            .font(.num(Theme.fontSize(9.5)))
                                            .foregroundStyle(Theme.tTertiary)
                                            .padding(.horizontal, 4).padding(.vertical, 1)
                                            .background(Capsule().fill(Color.primary.opacity(0.06)))
                                    }
                                    if m.cost > 0 || (m.cost_cny ?? 0) > 0 {
                                        moneyText(m.cost, m.cost_cny)
                                            .font(.num(Theme.fontSize(11.5), .semibold))
                                            .foregroundStyle(Theme.tPrimary)
                                    }
                                    if m.credits > 0 {
                                        Text("\(Fmt.credits(m.credits)) C")
                                            .font(.num(Theme.fontSize(11.5), .semibold))
                                            .foregroundStyle(Theme.tPrimary)
                                    }
                                }
                                .fixedSize(horizontal: true, vertical: false)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        DisclosureReveal(open: isExpanded && hasBreakdown) {
                            modelDetailRow(tokIn: inclusiveIO ? m.in + m.cr + m.cw : m.in,
                                           tokOut: inclusiveIO ? m.out + m.reason : m.out,
                                           tokCR: m.cr, tokCW: m.cw,
                                           tokReason: m.reason,
                                           pin: m.pin, pout: m.pout, pcr: m.pcr, hit: hit, tint: tint,
                                           componentsAreSubtotals: inclusiveIO, priceRef: m.pref,
                                           perf: perf?.model(named: m.name))
                        }
                    }
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.05)))
            .padding(.top, 11)
        }
        }
    }

    @ViewBuilder
    func modelDisclosure(
        _ models: [ModelRow],
        open: Binding<Bool>,
        tint: Color,
        periodLabel: String? = nil
    ) -> some View {
        // 统一折叠组件（Disclosure.swift）：标题行与内容包在一起，内容区高度从 0 长开并裁切。
        // 和上一行之间的 11pt 间距放进内容区里，收起时不留空。
        VStack(alignment: .leading, spacing: 0) {
        Button {
            Disclosure.toggle(open)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "chart.pie.fill")
                    .font(.system(size: Theme.fontSize(9))).foregroundStyle(tint)
                Text(L("按模型 (%@)", models.count))
                    .font(.system(size: Theme.fontSize(11), weight: .medium))
                    .foregroundStyle(Theme.tSecondary)
                DisclosureChevron(open: open.wrappedValue || Self.expandModelsForShot, size: 8)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        DisclosureReveal(open: open.wrappedValue || Self.expandModelsForShot) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("按模型 · %@", periodLabel ?? sel.label))
                    .font(.system(size: Theme.fontSize(11), weight: .semibold))
                    .foregroundStyle(Theme.tSecondary)
                ForEach(models) { m in
                    let isExpanded = expandedModels.contains(m.id) || Self.expandModelsForShot
                    let hasWebTools = m.webSearches > 0 || m.webFetches > 0
                    let name = L10n.data(m.name)
                    let compactWebTools = name.count > 18 || (m.webSearches > 0 && m.webFetches > 0)
                    VStack(alignment: .leading, spacing: 0) {
                        Button {
                            Disclosure.toggle(m.id, in: $expandedModels)
                        } label: {
                            HStack(alignment: hasWebTools ? .center : .top, spacing: 7) {
                                DisclosureChevron(open: isExpanded, size: 7)
                                    .frame(width: 8, height: 16)
                                Circle().fill(tint.opacity(0.7)).frame(width: 5, height: 5)
                                    .padding(.top, hasWebTools ? 0 : 5)
                                HStack(spacing: 4) {
                                    Text(name)
                                        .font(.system(size: Theme.fontSize(11.5)))
                                        .foregroundStyle(Theme.tPrimary)
                                        .lineLimit(hasWebTools ? 1 : 2)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .help(hasWebTools ? name : "")
                                    if m.webSearches > 0 {
                                        webToolBadge(L("搜索 ×%@", m.webSearches), count: m.webSearches,
                                                     icon: compactWebTools ? "magnifyingglass" : nil, tint: tint)
                                    }
                                    if m.webFetches > 0 {
                                        webToolBadge(L("网页读取 ×%@", m.webFetches), count: m.webFetches,
                                                     icon: compactWebTools ? "doc.text" : nil, tint: tint)
                                    }
                                }
                                .frame(maxWidth: hasWebTools ? .infinity : nil, alignment: .leading)
                                .layoutPriority(1)
                                if !hasWebTools {
                                    Spacer(minLength: 6)
                                }
                                modelTrailing(m)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        DisclosureReveal(open: isExpanded) {
                            modelDetailRow(tokIn: m.tokIn, tokOut: m.tokOut, tokCR: m.tokCR, tokCW: m.tokCW,
                                           tokReason: m.tokReason,
                                           pin: m.pin, pout: m.pout, pcr: m.pcr, hit: m.hit, tint: tint,
                                           perf: m.perf)
                        }
                    }
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.05)))
            .padding(.top, 11)
        }
        }
    }

    private func webToolBadge(_ label: String, count: Int, icon: String?, tint: Color) -> some View {
        HStack(spacing: 2) {
            if let icon {
                Image(systemName: icon)
                Text("×\(count)")
            } else {
                Text(label)
            }
        }
        .font(.num(Theme.fontSize(9), .medium))
        .foregroundStyle(Theme.tSecondary)
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.14)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .help(label)
    }

    @ViewBuilder
    func modelDetailRow(tokIn: Int, tokOut: Int, tokCR: Int, tokCW: Int, tokReason: Int = 0,
                         pin: Double, pout: Double, pcr: Double = 0, hit: Double = 0, tint: Color,
                         componentsAreSubtotals: Bool = false, priceRef: String? = nil,
                         perf: PerfModelStat? = nil) -> some View {
        let tagFont = Font.num(Theme.fontSize(9), .medium)
        let labelFont = Font.system(size: Theme.fontSize(8.5))
        let bg = tint.opacity(0.08)
        let border = tint.opacity(0.18)
        HStack(spacing: 0) {
            Spacer().frame(width: 20)
            FlowLayout(spacing: 4) {
                detailTag("↓ \(Fmt.human(tokIn))", label: L("输入"), tagFont: tagFont, labelFont: labelFont, bg: bg, border: border)
                detailTag("↑ \(Fmt.human(tokOut))", label: L("输出"), tagFont: tagFont, labelFont: labelFont, bg: bg, border: border)
                if tokCR > 0 {
                    detailTag("⚡ \(Fmt.human(tokCR))", label: componentsAreSubtotals ? L("其中缓存读") : L("缓存读"),
                              tagFont: tagFont, labelFont: labelFont, bg: bg, border: border)
                }
                if tokCW > 0 {
                    detailTag("✎ \(Fmt.human(tokCW))", label: componentsAreSubtotals ? L("其中缓存写") : L("缓存写"),
                              tagFont: tagFont, labelFont: labelFont, bg: bg, border: border)
                }
                if tokReason > 0 {
                    detailTag("◉ \(Fmt.human(tokReason))", label: componentsAreSubtotals ? L("其中推理") : L("推理"),
                              tagFont: tagFont, labelFont: labelFont, bg: bg, border: border)
                }
                if let perf {
                    HStack(spacing: 2) {
                        Text((perf.en ?? 0) > 0 ? L("速度（含等待）") : L("速度")).font(labelFont).foregroundStyle(Theme.tSecondary)
                        Text(Fmt.tps(perf.tps)).font(tagFont).foregroundStyle(tint)
                        if let ttft = perf.ttft {
                            Text("·").font(tagFont).foregroundStyle(tint.opacity(0.6))
                            Text(L("首字")).font(labelFont).foregroundStyle(Theme.tSecondary)
                            Text(Fmt.seconds(ttft)).font(tagFont).foregroundStyle(tint)
                        }
                    }
                    .padding(.horizontal, 6).padding(.vertical, 2.5)
                    .background(Capsule().fill(bg))
                    .overlay(Capsule().strokeBorder(border, lineWidth: 0.5))
                    .help((perf.en ?? 0) > 0
                          ? L("输出 token 总数 ÷ 记录耗时；%@ 个请求中，%@ 个包含首字等待，无法还原纯生成速度", perf.n, perf.en ?? 0)
                          : perf.ttft == nil
                            ? L("输出速度来自 %@ 个请求", perf.n)
                            : L("输出速度来自 %@ 个请求，首字时间中位数来自其中 %@ 个", perf.n, perf.tn ?? perf.n))
                }
                if hit > 0 {
                    HStack(spacing: 2) {
                        Text(L("命中")).font(labelFont).foregroundStyle(Theme.tTertiary)
                        Text(String(format: "%.0f%%", hit)).font(tagFont).foregroundStyle(tint)
                    }
                    .padding(.horizontal, 6).padding(.vertical, 2.5)
                    .background(Capsule().fill(bg))
                    .overlay(Capsule().strokeBorder(border, lineWidth: 0.5))
                }
                if pin > 0 || pout > 0 {
                    HStack(spacing: 2) {
                        // 没有公开价、借别的模型估算的，加「≈」，悬停说明参照了谁
                        Text(priceRef == nil ? "$" : "≈$").font(tagFont).foregroundStyle(tint)
                        Text("\(String(format: "%.2g", pin))/\(String(format: "%.2g", pout))")
                            .font(tagFont).foregroundStyle(tint)
                        // 缓存读常占 Token 的绝大部分：不写出它的单价，按输入 / 输出价
                        // 比较两个模型会得出反直觉的结论（例如 Opus 5.5 与 Sonnet 5.5 同为 0.2）。
                        if pcr > 0 {
                            Text("·").font(tagFont).foregroundStyle(tint.opacity(0.6))
                            Text(L("读")).font(labelFont).foregroundStyle(Theme.tTertiary)
                            Text(String(format: "%.2g", pcr)).font(tagFont).foregroundStyle(tint)
                        }
                    }
                    .padding(.horizontal, 6).padding(.vertical, 2.5)
                    .background(Capsule().fill(tint.opacity(0.12)))
                    .overlay(Capsule().strokeBorder(tint.opacity(0.25), lineWidth: 0.5))
                    .help(priceRef.map { L("没有公开价格，按 %@ 的单价估算", L10n.data($0)) }
                          ?? L("每百万 token 的输入 / 输出单价，读 = 缓存读"))
                }
            }
        }
        .padding(.top, 5).padding(.bottom, 2)
        .transition(Motion.dropIn)
    }

    func detailTag(_ value: String, label: String, tagFont: Font, labelFont: Font,
                    bg: Color, border: Color) -> some View {
        HStack(spacing: 3) {
            Text(label).font(labelFont).foregroundStyle(Theme.tTertiary)
            Text(value).font(tagFont).foregroundStyle(Theme.tSecondary)
        }
        .padding(.horizontal, 6).padding(.vertical, 2.5)
        .background(Capsule().fill(bg))
        .overlay(Capsule().strokeBorder(border, lineWidth: 0.5))
    }

    struct FlowLayout: Layout {
        var spacing: CGFloat = 4
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let rows = computeRows(proposal: proposal, subviews: subviews)
            let height = rows.enumerated().reduce(CGFloat(0)) { acc, pair in
                let rowHeight = pair.element.map { $0.size.height }.max() ?? 0
                return acc + rowHeight + (pair.offset > 0 ? spacing : 0)
            }
            return CGSize(width: proposal.width ?? 0, height: height)
        }
        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            let rows = computeRows(proposal: proposal, subviews: subviews)
            var y = bounds.minY
            for row in rows {
                let rowHeight = row.map { $0.size.height }.max() ?? 0
                var x = bounds.minX
                for item in row {
                    item.subview.place(at: CGPoint(x: x, y: y + (rowHeight - item.size.height) / 2),
                                       proposal: ProposedViewSize(item.size))
                    x += item.size.width + spacing
                }
                y += rowHeight + spacing
            }
        }
        private struct RowItem {
            let subview: LayoutSubview
            let size: CGSize
        }
        private func computeRows(proposal: ProposedViewSize, subviews: Subviews) -> [[RowItem]] {
            let maxW = proposal.width ?? .infinity
            var rows: [[RowItem]] = [[]]
            var x: CGFloat = 0
            for sv in subviews {
                let size = sv.sizeThatFits(.unspecified)
                if !rows[rows.count - 1].isEmpty && x + size.width > maxW {
                    rows.append([])
                    x = 0
                }
                rows[rows.count - 1].append(RowItem(subview: sv, size: size))
                x += size.width + spacing
            }
            return rows
        }
    }

    /// 一行额度。
    ///
    /// `stale` 为真时仍然把数字画出来，只是压暗——额度过期就整行消失的话，卡片
    /// 会在有和没有之间反复横跳，用户既看不出上次是多少，也说不清是坏了还是
    /// 真没有。压暗加上下方的过期提示，足以说明「这是最后一次读到的值」。
    func quotaRow(title: String, pct: Double, detail: String? = nil, reset: Int?,
                  tint: Color, stale: Bool = false) -> some View {
        // ≤15% 红（原有规则）；15–30% 橙（新增预警）。颜色和数字同时变化，不只靠颜色。
        let low = pct <= 15 && !stale
        let warn = pct <= 30 && !low && !stale
        let barTint = stale ? tint.opacity(0.4) : Theme.quotaTint(remaining: pct, base: tint)
        let valueStyle: AnyShapeStyle = low ? AnyShapeStyle(Color.red)
            : warn ? AnyShapeStyle(Color.orange)
            : AnyShapeStyle(stale ? Theme.tTertiary : Theme.tPrimary)
        let resetSinceReading = SubscriptionQuotaPresentation.hasResetSinceReading(
            stale: stale, reset: reset)
        return VStack(spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title).font(.system(size: Theme.fontSize(11.5))).foregroundStyle(Theme.tPrimary)
                if let d = detail {
                    Text(d)
                        .font(.num(Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.tTertiary)
                }
                Spacer()
                if resetSinceReading {
                    Text(L("已重置"))
                        .font(.system(size: Theme.fontSize(11), weight: .semibold))
                        .foregroundStyle(Theme.tTertiary)
                } else {
                    Text(SubscriptionQuotaPresentation.remainingLabel(pct))
                        .font(.num(Theme.fontSize(12), .semibold))
                        .foregroundStyle(valueStyle)
                    // 无重置时间时不显示「· ?」，避免分产品行误导。
                    if reset != nil {
                        Text("· \(Fmt.reset(reset))")
                            .font(.num(Theme.fontSize(10.5)))
                            .foregroundStyle(Theme.tTertiary)
                    }
                }
            }
            // 已经翻篇的窗口不画旧进度条：空条像「剩 0%」，满条像「回满了」，都不对
            if !resetSinceReading {
                MiniBar(value: pct, tint: barTint)
            }
        }
        .opacity(stale ? 0.65 : 1)
        .help(resetSinceReading
              ? L("窗口已在 %@ 重置，还没读到新窗口的额度", Fmt.reset(reset))
              : stale ? L("上次读到的额度，尚未刷新")
                      : (reset != nil ? L("%@ 后重置", Fmt.countdown(reset)) : ""))
    }

    /// 多账号的 Claude 额度：每个账号一块（角标 + 当前登录/未登录 + 各窗口）。
    @ViewBuilder
    func claudeAccountQuotas(_ accounts: [ClaudeAccountStat]) -> some View {
        let shown = accounts.liveFirst.filter { !claudeHideSignedOut || $0.live }
        VStack(alignment: .leading, spacing: 12) {
            Text(L("额度 · 按账号"))
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.tTertiary)
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, a in
                if index > 0 { thinDivider }
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 6) {
                        AccountBadge(number: a.number, tint: Theme.claude)
                        if a.live { Circle().fill(Theme.okGreen).frame(width: 6, height: 6) }
                        Text(a.live ? L("当前登录") : L("未登录"))
                            .font(.system(size: Theme.fontSize(11), weight: .medium))
                            .foregroundStyle(a.live ? Theme.okGreen : Theme.warnOrange)
                        Spacer()
                        if let updated = a.q_updated {
                            Text((a.live ? L("额度更新") : L("读于")) + " · " + Fmt.reset(updated))
                                .font(.num(Theme.fontSize(9.5)))
                                .foregroundStyle(Theme.tTertiary)
                        }
                    }
                    if let q5 = a.q5 {
                        quotaRow(title: L("5h 剩余"), pct: 100 - q5, reset: a.q5_reset,
                                 tint: Theme.claude, stale: a.q5_stale == true)
                    }
                    if let q7 = a.q7 {
                        quotaRow(title: L("周 · 全部 剩余"), pct: 100 - q7, reset: a.q7_reset,
                                 tint: Theme.claude, stale: a.q7_stale == true)
                        cycleSpendRow("claude", account: a.org, reset: a.q7_reset)
                    }
                    if let qf = a.qf {
                        quotaRow(title: L("周 · Fable 剩余"), pct: 100 - qf, reset: a.qf_reset,
                                 tint: .orange, stale: a.qf_stale == true)
                    }
                }
            }
        }
    }

    /// 额度行下面的「从上次重置到现在花了多少」。数据来自额度曲线页同一份周期统计，
    /// 已合并所有设备；周期已经翻篇（还没刷到新周期）时不显示，免得算上旧周期的钱。
    /// 多账号时按账号（组织 ID）找各自的周期。
    @ViewBuilder
    func cycleSpendRow(_ tool: String, account: String? = nil, reset: Int?) -> some View {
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
                // 金额和 token 数不许折行，窄的时候让「自 xx-xx」去截断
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

    @ViewBuilder
    func claudeQuotaStatus(_ stat: ClaudeStat) -> some View {
        // 读数的来源是一起刷新的：只要还有一个窗口是新的，其余过期的只是窗口翻篇（行上写「已重置」）
        let hasFreshQuota = (stat.q5 != nil && stat.q5_stale != true) ||
            (stat.q7 != nil && stat.q7_stale != true) ||
            (stat.qf != nil && stat.qf_stale != true)
        if hasFreshQuota {
            HStack(spacing: 5) {
                Image(systemName: "clock")
                    .font(.system(size: Theme.fontSize(9)))
                Text(L("额度更新") + " · " + (stat.q_updated.map { Fmt.reset($0) } ?? L("更新时间未知")))
                    .font(.num(Theme.fontSize(9.5)))
                Spacer()
            }
            .foregroundStyle(Theme.tTertiary)
            .help(L("来自 Claude Code CLI 或 Desktop"))
        } else {
            staleQuotaFootnote(
                updated: stat.q_updated,
                help: L("Claude Code 或 Claude 桌面端下次读到额度时自动刷新"))
        }
    }

    /// 模型明细行右侧：总量、缓存命中率、成本。
    @ViewBuilder
    private func modelTrailing(_ m: ModelRow) -> some View {
        HStack(spacing: 6) {
            if m.total > 0 {
                Text(Fmt.human(m.total))
                    .font(.num(Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
            if m.hit > 0 {
                Text(String(format: "%.0f%%", m.hit))
                    .font(.num(Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
            }
            Text(m.costLabel)
                .font(.num(Theme.fontSize(11.5), .semibold))
                .foregroundStyle(Theme.tPrimary)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    /// 读数过期时的落款。照常展示最后一次读数，这里只轻轻标一下是什么时候读到的——
    /// 应用退出一晚、工具久没用都会这样，不是故障，不用警告框。
    func staleQuotaFootnote(updated: Int?, help: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: Theme.fontSize(9)))
            Text(L("上次读到 · %@", updated.map { Fmt.reset($0) } ?? L("更新时间未知")))
                .font(.num(Theme.fontSize(9.5)))
            Spacer()
        }
        .foregroundStyle(Theme.tTertiary)
        .help(help)
    }

    /// 把面板此刻显示的这一页复制成图（页面内容直接取自面板，见 `PageShareImage`）。
    private func copyPageImage() {
        guard let host = store.snapshotHost, !store.captureMode else { return }
        let pageLabel: String = {
            switch mode {
            case .cards: return sel.label
            case .quotaHistory: return L("额度")
            case .dashboard: return L("用量")
            case .accounts: return L("账号")
            case .projects: return L("项目")
            case .tools: return L("工具")
            case .settings: return L("设置")
            }
        }()
        let context = PageShareImage.Context(
            tint: backdropTint,
            label: pageLabel,
            footer: [L("Tokei · 知度"), UsageSummaryBuilder.formatUpdatedLine(store.lastUpdated)]
                .compactMap { $0 }.joined(separator: " · "))
        PageShareImage.copy(host: host, store: store, context: context) { ok in
            guard ok else { return }
            copiedToolID = nil
            copyFeedback = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                copyFeedback = false
            }
        }
    }

    /// Generate a single-tool share card (native-style) for one agent/card.
    private func copySingleToolImage(id: String, range: RangeKey? = nil) {
        let targetRange = range ?? sel
        guard let usage = store.usage,
              let line = UsageSummaryBuilder.line(
                forToolID: id, usage: usage, range: targetRange, visibility: toolVisibility
              ) else { return }
        let ok = UsageShareImage.copyToPasteboard(
            line: line, range: targetRange, updated: store.lastUpdated
        )
        guard ok else { return }
        copyFeedback = false
        copiedToolID = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if copiedToolID == id { copiedToolID = nil }
        }
    }


    private var updateRing: some View {
        Circle()
            .strokeBorder(
                AngularGradient(colors: [.cyan, .blue, .purple, .cyan],
                               center: .center),
                lineWidth: 2
            )
            .frame(width: 26, height: 26)
    }

    @ViewBuilder
    private var updatePill: some View {
        switch updater.state {
        case .available(let tag, _, _) where tag == updater.skippedTag:
            EmptyView()
        case .available(let tag, _, _):
            Button {
                if Updater.isLocalBuild { openUpdateSection() } else { updater.performUpdate() }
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
            .iconTip(Updater.isLocalBuild ? L("上游有新版本 %@", tag) : L("升级 %@", tag))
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

    @ObservedObject private var updater = Updater.shared
    @ObservedObject private var loginItem = Shot.isOffline ? Shot.offlineLoginItem : LoginItemManager.shared
    @State private var priceUpdating = false
    @State private var priceResult = ""
    @State private var debugRunning = false
    @State private var debugOutput = ""
    @State private var debugExpanded = false
    @State private var cachedRemoteUrl = ""
    @State private var sub2APIBaseURL = ""
    @State private var sub2APIKey = ""
    @State private var sub2APIKeyStored = false
    @State private var zaiRegion = "global"
    @State private var zaiKey = ""
    @State private var zaiKeyStored = false
    @State private var miniMaxKey = ""
    @State private var miniMaxKeyStored = false
    @State private var providerSettingsResult = ""
    @State private var dataProtectionBusy = false
    @State private var dataProtectionResult = ""
    @AppStorage("ledgerBackupFolder") private var ledgerBackupFolder = ""
    @AppStorage("ledgerBackupAt") private var ledgerBackupAt = 0.0
    @AppStorage(QuotaAlertCoordinator.enabledKey) private var quotaAlertsEnabled = false
    @AppStorage("quotaAlertThreshold") private var quotaAlertThreshold = 15
    @AppStorage("quotaAlertPredict") private var quotaAlertPredict = true
    @AppStorage("quotaAlertQuiet") private var quotaAlertQuiet = true
    @AppStorage("quotaAlertQuietStart") private var quotaAlertQuietStart = 22 * 60
    @AppStorage("quotaAlertQuietEnd") private var quotaAlertQuietEnd = 8 * 60
    @State private var grokBotAuthorizing = false
    @State private var grokBotAuthorizationResult = ""
    @State private var zedAuthorizing = false
    @State private var zedAuthorizationResult = ""
    /// 设置页里当前展开的折叠行（键是各行自己起的名字）。
    @State private var settingsOpen: Set<String> = PanelView.initialSettingsOpen
    @AppStorage("syncDir") private var syncDir = ""
    @AppStorage("deviceName") private var deviceName = ""
    @State private var configuredDeviceID: String?
    @AppStorage("autoSync") private var autoSync = false
    @AppStorage("syncInterval") private var syncInterval = SyncManager.defaultSyncInterval
    @AppStorage("sitReminderOn") private var sitReminderOn = false
    @AppStorage("sitReminderInterval") private var sitReminderInterval = 90
    @AppStorage(KeyboardLock.minutesKey) private var keyboardLockMinutes = KeyboardLock.defaultMinutes
    @AppStorage(WipeScreenGuard.minutesKey) private var wipeScreenMinutes = WipeScreenGuard.defaultMinutes
    @AppStorage(KeyboardLock.blockMouseKey) private var keyboardLockBlockMouse = true
    @AppStorage(KeyboardLock.holdKey) private var keyboardLockHold = true
    @AppStorage(MenuBarDensity.defaultsKey) private var menuBarDensity = MenuBarDensity.full.rawValue
    @AppStorage(PanelFontSize.defaultsKey) private var panelFontSize = PanelFontSize.small.rawValue
    /// 空字符串表示没选过，见 AppLanguage.selected。
    @AppStorage(AppLanguage.defaultsKey) private var appLanguage = ""

    @State private var toolsAwakeMinutes = 0

    var toolsContent: some View {
        let ka = store.keepAwake
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L("工具"))
                    .font(.system(size: Theme.fontSize(15), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                Text(L("不常用的小功能收在这里"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
            .staggerIn(0)
            // 关掉「快捷里显示亮度」后卡片也要留着（开关在里面），所以不再按亮度开关隐藏。
            toolsMonitorSection.staggerIn(1)
            toolsKeyboardSection.staggerIn(2)
            toolsWipeSection.staggerIn(3)
            settingsSection("cup.and.saucer", L("防休眠")) {
                settingsToggleRow(L("保持唤醒"), isOn: Binding(
                    get: { ka.active },
                    set: { $0 ? ka.start(minutes: toolsAwakeMinutes == 0 ? nil : toolsAwakeMinutes) : ka.stop() }))
                settingsControlRow(L("时长")) {
                    ChoiceSegmented(
                        options: [(id: 0, label: L("无限期")), (id: 15, label: "15m"), (id: 30, label: "30m"),
                                  (id: 60, label: "1h"), (id: 120, label: "2h")],
                        selection: Binding(get: { toolsAwakeMinutes }, set: { v in
                            toolsAwakeMinutes = v
                            if ka.active { ka.start(minutes: v == 0 ? nil : v) }
                        }))
                        .frame(width: 210)
                }
                settingsControlRow(L("模式")) {
                    ChoiceSegmented(
                        options: [(id: false, label: L("保持亮屏")), (id: true, label: L("允许关屏"))],
                        selection: Binding(get: { ka.allowDisplaySleep }, set: { ka.setMode(allowDisplaySleep: $0) }))
                        .frame(width: 150)
                }
                settingsToggleRow(L("低电量保护"), isOn: Binding(
                    get: { ka.lowBatteryGuard }, set: { ka.lowBatteryGuard = $0 }))
            }
            .staggerIn(4)
            settingsReminderSection.staggerIn(5)
            settingsSection("square.dashed", L("更多工具")) {
                Text(L("以后新增的小工具会出现在这里。"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tSecondary)
                    .padding(.vertical, 6)
            }
            .staggerIn(6)
        }
    }

    /// 工具页的「清洁键盘」卡：开始按钮 + 原设置页「小工具 › 清洁键盘」折叠行里的设置（同一批 @AppStorage 键）。
    var toolsKeyboardSection: some View {
        settingsSection("keyboard", L("清洁键盘")) {
            settingsControlRow(L("锁住键盘，用鼠标解锁")) {
                settingsActionButton(icon: "keyboard", title: L("开始")) { store.keyboardLock.lock() }
            }
            settingsControlRow(L("自动解锁时间")) {
                ChoiceSegmented(
                    options: KeyboardLock.minuteChoices.map { (id: $0, label: L("%@ 分钟", $0)) },
                    selection: $keyboardLockMinutes)
                    .frame(width: 180)
            }
            settingsControlRow(L("解锁方式")) {
                ChoiceSegmented(
                    options: [(id: false, label: L("单击")), (id: true, label: L("长按 2 秒"))],
                    selection: $keyboardLockHold)
                    .frame(width: 150)
            }
            settingsToggleRow(L("同时屏蔽触控板点击"), isOn: $keyboardLockBlockMouse)
            Text(L("电源键和 Touch ID 键拦不住，清洁时别压它们。首次使用需要在系统设置里给「辅助功能」权限。"))
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 工具页的「擦屏幕」卡：开始按钮 + 自动恢复时间（原来藏在设置页清洁键盘折叠行里）。
    var toolsWipeSection: some View {
        settingsSection("display", L("擦屏幕")) {
            settingsControlRow(L("黑屏，动一下鼠标恢复")) {
                settingsActionButton(icon: "display", title: L("开始")) { store.wipeScreen.start() }
            }
            settingsControlRow(L("擦屏自动恢复时间")) {
                ChoiceSegmented(
                    options: WipeScreenGuard.minuteChoices.map { (id: $0, label: L("%@ 分钟", $0)) },
                    selection: $wipeScreenMinutes)
                    .frame(width: 180)
            }
        }
    }

    /// 小工具页的「外接显示器」卡（2026-11-08 效果图排法 X）：亮度、音量，加键盘控制开关。
    var toolsMonitorSection: some View {
        settingsSection("display", L("外接显示器")) {
            if mainDisplay.available {
                settingsControlRow(L("主显示器")) {
                    ChoiceSegmented(
                        options: mainDisplay.items.map { (id: $0.id, label: $0.name) },
                        selection: Binding(
                            get: { mainDisplay.items.first(where: \.isMain)?.id ?? 0 },
                            set: { mainDisplay.setMain($0) }))
                        .frame(width: 230)
                }
            }
            if brightness.availability == .available {
                if !brightness.displayName.isEmpty && !mainDisplay.available {
                    settingsValueRow(L("当前显示器")) {
                        Text(brightness.displayName)
                            .font(.system(size: Theme.fontSize(10.5), weight: .medium))
                            .foregroundStyle(Theme.tSecondary)
                    }
                }
                VStack(spacing: 6) {
                    BrightnessCapsule(model: brightness, open: true)
                    BrightnessPresets(model: brightness)
                    if brightness.volume != nil { BrightnessVolumeRow(model: brightness) }
                }
                .padding(.vertical, 6)
                settingsToggleRow(L("键盘控制外接屏"), isOn: $monitorKeyEnabled)
                    .onChange(of: monitorKeyEnabled) { _ in keyControl.apply(prompt: true) }
                Text(L("鼠标在外接屏上时，键盘上的亮度键、音量键调这块屏；在内置屏上照常。"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tSecondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if monitorKeyEnabled {
                    if keyControl.trusted {
                        Label(L("辅助功能权限已开启"), systemImage: "checkmark")
                            .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                            .foregroundStyle(Color.green)
                    } else {
                        HStack(spacing: 8) {
                            Label(L("还没有「辅助功能」权限，按键暂时不生效"), systemImage: "exclamationmark.triangle")
                                .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                                .foregroundStyle(Color.orange)
                            Spacer(minLength: 4)
                            settingsActionButton(icon: "gearshape", title: L("去授权")) { keyControl.apply(prompt: true) }
                        }
                    }
                }
            } else if brightnessEnabled {
                Text(L("没检测到可调节的外接显示器（需要用线连接、并支持 DDC 的显示器）。"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tSecondary)
                    .padding(.vertical, 6)
            }
            settingsToggleRow(L("快捷里显示亮度"), isOn: $brightnessEnabled)
        }
        .onAppear {
            brightness.probe()
            keyControl.apply()
            mainDisplay.refresh()
        }
    }

    var settingsContent: some View {
        // 目录 + 子页：点目录里的一行进子页，左上「‹ 设置」回目录。设置项本身的绑定都没变，只是换了位置。
        VStack(alignment: .leading, spacing: 12) {
            if let page = settingsPage {
                settingsSubpage(page)
                    .id(page)
                    .transition(.opacity)
            } else {
                settingsDirectory
                    .transition(.opacity)
            }
        }
        .animation(Motion.page, value: settingsPage)
        .onAppear {
            guard !RenderMode.offscreen else { return }
            loginItem.refresh()
            loadProviderSettings()
            if let cfg = SyncManager.loadConfig() {
                if let persistedID = Self.validSyncDeviceID(cfg.device_id) {
                    configuredDeviceID = persistedID
                    deviceName = persistedID
                    store.syncManager.config = cfg
                }
                if syncDir.isEmpty && !cfg.sync_dir.isEmpty {
                    let expanded = (cfg.sync_dir as NSString).expandingTildeInPath
                    if FileManager.default.fileExists(atPath: expanded) {
                        syncDir = expanded
                    }
                }
                if UserDefaults.standard.object(forKey: "syncEnabled") == nil,
                   !cfg.sync_dir.isEmpty {
                    let expanded = (cfg.sync_dir as NSString).expandingTildeInPath
                    if FileManager.default.fileExists(atPath: expanded) {
                        store.syncEnabled = true
                    }
                }
                if let auto = cfg.auto_sync { autoSync = auto }
                syncInterval = SyncManager.normalizedSyncInterval(cfg.sync_interval)
                // 启动时已经开好了定时器；这里只补上没开的情况。每次进设置页都重开
                // 会重置定时器并在 5 秒后立刻同步一次（切页会重建视图，onAppear 每次都跑）。
                if store.syncEnabled && autoSync && store.autoSyncTimer == nil {
                    store.startAutoSync(minutes: syncInterval)
                }
            }
            if !syncDir.isEmpty {
                DispatchQueue.global(qos: .userInitiated).async {
                    let url = Self.gitRemoteUrl(syncDir)
                    DispatchQueue.main.async { cachedRemoteUrl = url }
                }
            }
        }
    }

    /// 窗口 → 开关的唯一映射。@AppStorage 只能是独立属性，所有读写都从这里走。
    private func menuBarQuotaBinding(_ source: MenuBarQuotaSource) -> Binding<Bool> {
        switch source {
        case .claude5h: return $menuBarQuotaClaude5h
        case .claudeWeek: return $menuBarQuotaClaudeWeek
        case .claudeFable: return $menuBarQuotaClaudeFable
        case .codex5h: return $menuBarQuotaCodex5h
        case .codexWeek: return $menuBarQuotaCodexWeek
        case .kimi5h: return $menuBarQuotaKimi5h
        case .kimiSubscription: return $menuBarQuotaKimiSubscription
        case .grok: return $menuBarQuotaGrok
        }
    }

    /// 状态栏真会画出来的那几项。和 `metrics(in:)` 共用一个谓词，
    /// 提示语和预览才不会宣布一个状态栏根本没画的组合。
    private var menuBarQuotaSelectedSources: [MenuBarQuotaSource] {
        MenuBarQuotaSource.allCases.filter {
            guard menuBarQuotaBinding($0).wrappedValue else { return false }
            guard let usage = store.usage else { return true }
            return $0.isRenderable(in: usage)
        }
    }

    /// 动态显示的各项拼成一个值，只挂一个 onChange。
    private func dynamicToolBinding(_ tool: ActivityTool) -> Binding<Bool> {
        Binding(
            get: { (UserDefaults.standard.object(forKey: tool.defaultsKey) as? Bool) ?? true },
            set: { UserDefaults.standard.set($0, forKey: tool.defaultsKey); dynamicToolTick += 1 })
    }

    private var dynamicSettingsDigest: String {
        "\(menuBarDynamic)|\(menuBarDynamicHold)|\(menuBarDynamicWindow)|\(dynamicToolTick)"
    }

    /// 6 个开关拼成一个值，菜单栏刷新只挂一个 onChange。
    private var menuBarQuotaDigest: String {
        MenuBarQuotaSource.allCases
            .map { menuBarQuotaBinding($0).wrappedValue ? "1" : "0" }
            .joined()
    }

    private var menuBarQuotaHint: String {
        let selected = menuBarQuotaSelectedSources
        if selected.isEmpty { return L("全部关闭，状态栏只留图标。") }
        let shown = selected.prefix(2).map(\.label).joined(separator: " · ")
        if selected.count > 2 {
            let hidden = selected.dropFirst(2).map(\.label).joined(separator: "、")
            return L("双额度只显示前两项：%@；已省略：%@。", shown, hidden)
        }
        return L("双额度显示：%@。", shown)
    }

    /// 外观与皮肤子页的「界面」卡：语言、字体大小、背景动效、自动收起（皮肤在它上面的 SkinPicker 里）。
    var settingsAppearanceSection: some View {
        settingsSection("textformat.size", L("界面")) {
            settingsControlRow(L("语言")) {
                ChoiceMenu(
                    options: AppLanguage.allCases.map { (id: $0.rawValue, label: $0.optionName) },
                    selection: Binding(
                        get: { AppLanguage.selected.rawValue },
                        set: { value in
                            appLanguage = value
                            NotificationCenter.default.post(name: L10n.languageDidChange, object: nil)
                        }))
            }
            settingsControlRow(L("字体大小")) {
                ChoiceSegmented(
                    options: PanelFontSize.allCases.map { (id: $0.rawValue, label: $0.label) },
                    selection: $panelFontSize)
                    .frame(width: 104)
            }
            settingsToggleRow(L("背景动效"), isOn: $backdropMotion)
            settingsRowCaption(L("皮肤背景里的云、光斑、水纹会慢慢动"))
            settingsToggleRow(L("鼠标移开后自动收起"), isOn: $panelAutoCollapse)
            settingsRowCaption(L("固定面板（标题栏图钉）时不收起"))
        }
    }

    var settingsMenuBarDynamicSection: some View {
        settingsSection("menubar.rectangle", L("用某个工具时")) {
            settingsToggleRow(L("动态显示"), isOn: $menuBarDynamic)
            Text(L("用某个 AI 工具时，菜单栏换成它的图标和剩余用量；停手一会儿后恢复成下面的显示。"))
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if menuBarDynamic {
                settingsControlRow(L("停手多久后恢复")) {
                    ChoiceSegmented(
                        options: DynamicMenuBarSettings.holdChoices.map { (id: $0, label: L("%@ 分钟", Int($0 / 60))) },
                        selection: $menuBarDynamicHold)
                        .frame(width: 210)
                }
                settingsControlRow(L("显示哪个窗口")) {
                    ChoiceSegmented(
                        options: [(id: DynamicWindowChoice.tightest.rawValue, label: L("最紧张的")),
                                  (id: DynamicWindowChoice.fiveHour.rawValue, label: "5h"),
                                  (id: DynamicWindowChoice.week.rawValue, label: L("周"))],
                        selection: $menuBarDynamicWindow)
                        .frame(width: 210)
                }
            }
        }
        .onChange(of: dynamicSettingsDigest) { _ in
            (NSApp.delegate as? AppDelegate)?.dynamicSettingsDidChange()
        }
    }

    var settingsMenuBarIdleSection: some View {
        settingsSection("menubar.rectangle", L("空闲时显示")) {
            settingsControlRow(L("信息")) {
                ChoiceSegmented(
                    options: MenuBarDensity.allCases.map { (id: $0.rawValue, label: $0.label) },
                    selection: $menuBarDensity)
                    .frame(width: 220)
            }

            Text(menuBarQuotaHint)
                .font(.system(size: Theme.fontSize(9), weight: .medium))
                .foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Text(L("只影响状态栏，与「显示卡片」无关。双额度取前两项，单额度只显示剩得最少的一项。")).tip(L("只影响状态栏剩余额度，与「显示卡片」无关。每项都是一个具体窗口：5h 是滚动的 5 小时窗口，周是本周额度。双额度按上面的顺序取前两项，单额度只显示剩得最少的那项；同一个工具显示两个窗口时，环旁边会标出 5h / 周，鼠标放到状态栏上能看到窗口全名。勾了但你的账号没有这个窗口，状态栏会跳过它；读数过期时照常显示上次的数字（变淡），窗口已重置、还没读到新数时显示「—」。"))
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                MenuBarIdlePreview(
                    density: MenuBarDensity(rawValue: menuBarDensity) ?? .full,
                    sources: Array(menuBarQuotaSelectedSources.prefix(2))
                )
                Spacer()
            }
        }
        .onChange(of: menuBarDensity) { _ in
            (NSApp.delegate as? AppDelegate)?.updateStatusTitle()
        }
        .onChange(of: menuBarQuotaDigest) { _ in
            (NSApp.delegate as? AppDelegate)?.updateStatusTitle()
        }
    }

    var settingsUpdateSection: some View {
        settingsSection("arrow.triangle.2.circlepath", L("版本与更新")) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("当前版本 %@", Updater.releaseTag))
                            .font(.system(size: Theme.fontSize(10), weight: .medium))
                            .foregroundStyle(Theme.tPrimary)
                        Text(updateSubtitle)
                            .font(.system(size: Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tSecondary)
                    }
                    Spacer()
                    switch updater.state {
                    case .idle, .available:
                        settingsActionButton(icon: "arrow.clockwise", title: L("重新检查")) {
                            updater.checkForUpdate(userInitiated: true)
                        }
                    case .checking:
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.small)
                            Text(L("正在检查"))
                        }
                        .font(.system(size: Theme.fontSize(9), weight: .medium))
                        .foregroundStyle(Theme.tTertiary)
                    case .upToDate:
                        Label(L("已是最新版本"), systemImage: "checkmark.circle.fill")
                            .font(.system(size: Theme.fontSize(9), weight: .medium))
                            .foregroundStyle(.green)
                    case .downloading(let progress):
                        Text(L("下载中 %@%%", Int(progress * 100)))
                            .font(.num(Theme.fontSize(9), .medium))
                            .foregroundStyle(Theme.tSecondary)
                    case .installing:
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.small)
                            Text(L("正在安装"))
                        }
                        .font(.system(size: Theme.fontSize(9), weight: .medium))
                        .foregroundStyle(Theme.tSecondary)
                    case .failed(let message):
                        VStack(alignment: .trailing, spacing: 3) {
                            settingsActionButton(icon: "arrow.clockwise", title: L("重试")) {
                                updater.checkForUpdate(userInitiated: true)
                            }
                            Text(message)
                                .font(.system(size: Theme.fontSize(8)))
                                .foregroundStyle(.red.opacity(0.85))
                                .lineLimit(2)
                        }
                    }
                }
                if let tag = updater.upstreamUpdateTag {
                    if tag == updater.skippedTag {
                        Button { updater.restoreSkippedUpdate() } label: {
                            Text(L("已跳过 %@", tag))
                                .font(.system(size: Theme.fontSize(9.5)))
                                .foregroundStyle(Theme.tTertiary)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .iconTip(L("恢复提示"))
                    } else {
                        // 只提示，不提供安装：同步要先合并、适配，直接安装会覆盖本地界面。
                        HStack(alignment: .top, spacing: 8) {
                            Circle().fill(Color.orange).frame(width: 7, height: 7).padding(.top, 4)
                            VStack(alignment: .leading, spacing: 6) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L("上游有新版本 %@", tag))
                                        .font(.system(size: Theme.fontSize(10), weight: .semibold))
                                        .foregroundStyle(Theme.tPrimary)
                                    Text(L("同步到本分支后界面不会被覆盖，需要时告诉我「同步上游」。"))
                                        .font(.system(size: Theme.fontSize(9.5)))
                                        .foregroundStyle(Theme.tSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                settingsActionButton(icon: "bell.slash", title: L("跳过此版本")) {
                                    updater.skipUpstreamUpdate()
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.orange.opacity(0.10)))
                    }
                }
            }
            .padding(.vertical, 6)
        }
    }

    private var updateSubtitle: String {
        guard let at = updater.lastCheckedAt else { return L("启动时自动检查，也可在这里手动检查") }
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return L("上次检查：%@", f.string(from: at))
    }

    var settingsSystemSection: some View {
        settingsSection("gearshape.2", L("系统")) {
            settingsToggleRow(
                L("登录时启动"),
                isOn: Binding(
                    get: { loginItem.enabled },
                    set: { loginItem.setEnabled($0) }
                )
            )

            if loginItem.requiresApproval {
                HStack(spacing: 7) {
                    Text(L("需要在系统设置中允许"))
                        .font(.system(size: Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tSecondary)
                    Spacer()
                    settingsActionButton(icon: "gear", title: L("打开设置")) {
                        loginItem.openSystemSettings()
                    }
                }
            } else if let error = loginItem.errorMessage {
                Text(error)
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(.red.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
            }

            // 应用活跃统计：原来在「隐私与网络」里，同一个 activityStatisticsEnabled，同一个 onChange。
            settingsToggleRow(L("应用活跃统计"), isOn: $activityStatisticsEnabled)
            Text(L("默认开启，可随时关闭。仅上报随机安装 ID、版本和系统版本，服务端保留最近一次来源 IP；不含账号、项目、会话、Token、费用或额度。")).tip(L("用于了解应用的活跃安装数量，默认开启，可随时关闭。每次启动仅尝试上报一次随机安装 ID、Tokei 版本及系统名称和主次版本。服务端记录首次和最近活跃时间，并保存最近一次来源 IP。不会上传账号、项目、会话、Token、费用或额度。关闭后停止发送，重新开启于下次启动生效；安装 ID 不参与多设备同步。"))
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)

            settingsControlRow(L("退出 Tokei")) {
                settingsActionButton(icon: "power", title: L("退出")) { NSApp.terminate(nil) }
            }
        }
        .onChange(of: activityStatisticsEnabled) { _ in
            ActivityReporter.shared.preferencesChanged()
        }
    }

    /// 设置里「显示卡片」的全部开关。id 与 `toolCards` 里卡片的 id 一一对应，用来判断有没有本地数据。
    private var settingsCardSwitches: [(id: String, label: String, tint: Color, binding: Binding<Bool>)] {
        [
            ("claude", "Claude", Theme.claude, $showClaude),
            ("codex", "Codex", Theme.codex, $showCodex),
            ("gemini", "Gemini / Antigravity", Theme.gemini, $showGemini),
            ("cursor", "Cursor", Theme.cursor, $showCursor),
            ("zed", "Zed", Theme.zed, $showZed),
            ("sub2api", "Sub2API", Theme.sub2api, $showSub2API),
            ("zai", "z.ai / GLM", Theme.zai, $showZai),
            ("grok", "Grok", Theme.grok, $showGrok),
            ("grok-bot", "Grok Bot", Theme.grokBot, $showGrokBot),
            ("doubaowork", "Doubao Work", Theme.doubaoWork, $showDoubaoWork),
            ("qoder", "Qoder Desktop", Theme.qoder, $showQoder),
            ("qoderwork", "QoderWork", Theme.qoderwork, $showQoderWork),
            ("qodercli", "Qoder CLI", Theme.qodercli, $showQoderCli),
            ("qodercli_cn", "Qoder CN", Theme.qodercliCN, $showQoderCliCN),
            ("hermes", "Hermes", Theme.hermes, $showHermes),
            ("zcode", "ZCode", Theme.zcode, $showZcode),
            ("mimocode", "MiMoCode", Theme.mimocode, $showMimoCode),
            ("openclaw", "OpenClaw", Theme.openclaw, $showOpenClaw),
            ("pi", "Pi", Theme.pi, $showPi),
            ("prime_agent", "Prime Agent", Theme.primeAgent, $showPrimeAgent),
            ("workbuddy", "WorkBuddy", Theme.workbuddy, $showWorkBuddy),
            ("workbuddy-ai", "WorkBuddy Intl.", Theme.workbuddyAI, $showWorkBuddyAI),
            ("codebuddy", "CodeBuddy", Theme.codebuddy, $showCodeBuddy),
            ("deepseek_harness", "DeepSeek Harness", Theme.deepseekHarness, $showDeepSeekHarness),
            ("opencode", "OpenCode", Theme.opencode, $showOpenCode),
            ("qwencode", "Qwen Code", Theme.qwencode, $showQwenCode),
            ("qwenwork", L("千问办公"), Theme.qwenwork, $showQwenWork),
            ("kimicode", "Kimi Code", Theme.kimicode, $showKimiCode),
            ("musecode", "Muse Code", Theme.musecode, $showMuseCode),
            ("cmdcode", "Command Code", Theme.cmdcode, $showCmdCode),
            ("copilot", "GitHub Copilot", Theme.copilot, $showCopilot),
            ("devin", "Devin", Theme.devin, $showDevin),
            ("minimax", "MiniMax Code", Theme.minimax, $showMiniMax),
        ]
    }

    /// 「显示卡片」开关改动时要做的事（写配置、刷新）。设置页和工具页的「显示在总览」共用。
    func withCardToggleEffects<V: View>(_ content: V) -> AnyView {
        AnyView(content
        .onChange(of: showQoder) { enabled in
            Self.setQoderIdeEnabled(enabled)
        }
        .onChange(of: showGemini) { enabled in
            Self.setProviderQuotaEnabled("antigravity", enabled)
            store.refresh()
        }
        .onChange(of: showDevin) { enabled in
            Self.setProviderQuotaEnabled("devin", enabled)
            store.refresh()
        }
        .onChange(of: showMiniMax) { enabled in
            Self.setProviderQuotaEnabled("minimax", enabled && miniMaxKeyStored)
            store.refresh()
        }
        .onChange(of: showCursor) { enabled in
            Self.setProviderQuotaEnabled("cursor", enabled)
            store.refresh()
        }
        .onChange(of: showZed) { enabled in
            Self.setProviderQuotaEnabled("zed", enabled)
            store.refresh()
        }
        .onChange(of: showSub2API) { enabled in
            Self.setProviderQuotaEnabled("sub2api", enabled)
            store.refresh()
        }
        .onChange(of: showZai) { enabled in
            Self.setProviderQuotaEnabled("zai", enabled)
            store.refresh()
        })
    }

    /// 每个工具的额度查询一行：开关或状态在右边，授权按钮、密钥输入框点开才出现。
    var settingsProviderQuotaSection: some View {
        settingsSection("key.horizontal.fill", L("额度查询与授权")) {
            settingsDisclosureRow("q-cursor", title: "Cursor", tint: Theme.cursor,
                                  badge: showCursor ? (L("已开启"), Theme.okGreen) : (L("已关闭"), Theme.tTertiary),
                                  expandable: false) { EmptyView() }

            settingsDisclosureRow("q-zed", title: "Zed", tint: Theme.zed,
                                  badge: showZed ? nil : (L("已关闭"), Theme.tTertiary)) {
                if showZed {
                    HStack(spacing: 8) {
                        settingsActionButton(
                            icon: "key.fill",
                            title: zedAuthorizing ? L("等待授权…") : L("授权 Zed")
                        ) {
                            authorizeZedQuota()
                        }
                        .disabled(zedAuthorizing)
                        if zedAuthorizing { ProgressView().controlSize(.mini) }
                        if !zedAuthorizationResult.isEmpty {
                            Text(zedAuthorizationResult)
                                .font(.system(size: Theme.fontSize(9.5)))
                                .foregroundStyle(Theme.tSecondary)
                                .lineLimit(2)
                        }
                    }
                } else {
                    Text(L("先在「显示卡片」里打开它"))
                        .font(.system(size: Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tSecondary)
                }
            }

            settingsDisclosureRow("q-grok", title: L("Grok 实时额度查询"), tint: Theme.grok,
                                  trailing: { settingsQuotaSwitch($grokLiveQuotaEnabled) }) {
                settingsQuotaNote(L("默认只读本机日志，不联网。开启后用本地登录凭据请求账单接口，拿到最新剩余额度。"))
            }

            settingsDisclosureRow("q-grokbot", title: L("Grok Bot 额度查询"), tint: Theme.grokBot,
                                  trailing: { settingsQuotaSwitch($grokBotQuotaEnabled) }) {
                settingsQuotaNote(L("开启后使用 Grok Bot 自身登录态查询官方额度和 Token，并按 5 分钟缓存。已有授权会保留；未授权或授权失效时后台静默停止。系统授权窗口仅在主动点击授权时显示，登录 Token 仅在助手进程内存中使用。"))
                if grokBotQuotaEnabled {
                    HStack(spacing: 8) {
                        settingsActionButton(
                            icon: "key.fill",
                            title: grokBotAuthorizing ? L("等待授权…") : L("授权 Grok Bot")
                        ) {
                            authorizeGrokBotQuota()
                        }
                        .disabled(grokBotAuthorizing)
                        if grokBotAuthorizing { ProgressView().controlSize(.mini) }
                        if !grokBotAuthorizationResult.isEmpty {
                            Text(grokBotAuthorizationResult)
                                .font(.system(size: Theme.fontSize(9.5)))
                                .foregroundStyle(Theme.tSecondary)
                                .lineLimit(2)
                        }
                    }
                }
            }

            settingsDisclosureRow("q-qwenwork", title: L("千问办公额度查询"), tint: Theme.qwenwork,
                                  trailing: { settingsQuotaSwitch($qwenWorkQuotaEnabled) }) {
                settingsQuotaNote(L("默认关闭。开启后只连接千问办公桌面端在本机 127.0.0.1 提供的受保护接口，不读取或保存登录凭据；需保持其已登录并运行。"))
                    .tip(L("千问办公可能随之向官方服务刷新额度。"))
            }

            settingsDisclosureRow("q-sub2api", title: "Sub2API", tint: Theme.sub2api,
                                  badge: sub2APIKeyStored ? (L("已保存密钥"), Theme.okGreen) : (L("未配置"), Theme.tTertiary)) {
                providerSettingsField(
                    label: "Base URL",
                    placeholder: "https://api.example.com",
                    text: $sub2APIBaseURL
                )
                providerSettingsField(
                    label: "API Key",
                    placeholder: sub2APIKeyStored ? L("已保存，留空不修改") : "Group API Key",
                    text: $sub2APIKey,
                    secure: true
                )
                if sub2APIKeyStored {
                    HStack {
                        Spacer()
                        settingsActionButton(icon: "trash", title: L("清除 Sub2API 密钥")) {
                            clearProviderToken(.sub2api)
                        }
                    }
                }
            }

            settingsDisclosureRow("q-zai", title: "z.ai / GLM", tint: Theme.zai,
                                  badge: zaiKeyStored ? (L("已保存密钥"), Theme.okGreen) : (L("未配置"), Theme.tTertiary)) {
                HStack(spacing: 8) {
                    Text(L("区域"))
                        .font(.system(size: Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                        .frame(width: 52, alignment: .leading)
                    ChoiceSegmented(
                        options: [(id: "global", label: "Global"), (id: "bigmodel-cn", label: "BigModel CN")],
                        selection: $zaiRegion)
                }
                providerSettingsField(
                    label: "API Key",
                    placeholder: zaiKeyStored ? L("已保存，留空不修改") : "Z_AI_API_KEY",
                    text: $zaiKey,
                    secure: true
                )
                if zaiKeyStored {
                    HStack {
                        Spacer()
                        settingsActionButton(icon: "trash", title: L("清除 z.ai 密钥")) {
                            clearProviderToken(.zai)
                        }
                    }
                }
            }

            settingsDisclosureRow("q-minimax", title: "MiniMax Code", tint: Theme.minimax,
                                  badge: miniMaxKeyStored ? (L("已保存密钥"), Theme.okGreen) : (L("未配置"), Theme.tTertiary)) {
                settingsQuotaNote(L("Token 统计读本机数据，无需配置。填入 Token Plan 的 Key（sk-cp-…）后才会联网查询 5 小时与周额度；中国区与国际区自动识别。"))
                providerSettingsField(
                    label: "API Key",
                    placeholder: miniMaxKeyStored ? L("已保存，留空不修改") : "Token Plan Key",
                    text: $miniMaxKey,
                    secure: true
                )
                if miniMaxKeyStored {
                    HStack {
                        Spacer()
                        settingsActionButton(icon: "trash", title: L("清除 MiniMax 密钥")) {
                            clearProviderToken(.minimax)
                        }
                    }
                }
            }

            // 三家的区域、地址、密钥仍由这一个按钮一起保存。
            HStack {
                settingsActionButton(icon: "checkmark.circle", title: L("保存 Provider 设置")) {
                    saveProviderSettings()
                }
                Spacer()
                if !providerSettingsResult.isEmpty {
                    Text(providerSettingsResult)
                        .font(.system(size: Theme.fontSize(9.5)))
                        .foregroundStyle(providerSettingsResult == L("已保存") ? Color.green : Color.orange)
                }
            }
            .padding(.vertical, 8)
            .overlay(alignment: .top) { settingsRowRule }

            Text(L("Cursor 复用 Cursor.app 登录态；Zed 首次使用需允许 Tokei 读取其 Keychain 登录态。Tokei 不保存这些登录密钥。"))
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: grokLiveQuotaEnabled) { enabled in
            Self.setGrokLiveQuotaEnabled(enabled)
            store.refresh()
        }
        .onChange(of: grokBotQuotaEnabled) { enabled in
            Self.setProviderQuotaEnabled("grok_bot", enabled)
            store.refresh()
        }
        .onChange(of: qwenWorkQuotaEnabled) { enabled in
            Self.setQwenWorkQuotaEnabled(enabled)
            store.refresh()
        }
    }

    private func settingsQuotaSwitch(_ isOn: Binding<Bool>) -> some View {
        Toggle("", isOn: isOn)
            .toggleStyle(PanelSwitchStyle(compact: true))
            .labelsHidden()
            .fixedSize()
    }

    private func settingsQuotaNote(_ text: String) -> some View {
        Text(text)
            .font(.system(size: Theme.fontSize(9.5)))
            .foregroundStyle(Theme.tSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func providerSettingsField(
        label: String,
        placeholder: String,
        text: Binding<String>,
        secure: Bool = false
    ) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tTertiary)
                .frame(width: 52, alignment: .leading)
            Group {
                if secure {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                }
            }
            .textFieldStyle(.plain)
            .font(.num(Theme.fontSize(9.5)))
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
        }
    }

    private func loadProviderSettings() {
        guard !RenderMode.offscreen else { return }
        sub2APIBaseURL = SyncManager.providerSetting("sub2api_base_url") ?? ""
        zaiRegion = SyncManager.providerSetting("zai_region") ?? "global"
        sub2APIKeyStored = ProviderCredentialStore.token(for: .sub2api) != nil
        zaiKeyStored = ProviderCredentialStore.token(for: .zai) != nil
        miniMaxKeyStored = ProviderCredentialStore.token(for: .minimax) != nil
    }

    private func saveProviderSettings() {
        let baseURL = sub2APIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard baseURL.isEmpty || Self.validSub2APIBaseURL(baseURL) else {
            providerSettingsResult = L("Sub2API URL 仅支持 HTTPS 或本机 HTTP")
            return
        }
        let savedURL = SyncManager.setProviderSetting(
            baseURL.isEmpty ? nil : baseURL,
            forKey: "sub2api_base_url"
        )
        let savedRegion = SyncManager.setProviderSetting(zaiRegion, forKey: "zai_region")
        let savedSub2APIKey = sub2APIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || ProviderCredentialStore.setToken(sub2APIKey, for: .sub2api)
        let savedZaiKey = zaiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || ProviderCredentialStore.setToken(zaiKey, for: .zai)
        let savedMiniMaxKey = miniMaxKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || ProviderCredentialStore.setToken(miniMaxKey, for: .minimax)
        guard savedURL, savedRegion, savedSub2APIKey, savedZaiKey, savedMiniMaxKey else {
            providerSettingsResult = L("保存失败")
            return
        }
        sub2APIKey = ""
        zaiKey = ""
        miniMaxKey = ""
        loadProviderSettings()
        Self.setProviderQuotaEnabled("minimax", showMiniMax && miniMaxKeyStored)
        providerSettingsResult = L("已保存")
        store.refresh()
    }

    private func clearProviderToken(_ provider: ProviderSecret) {
        guard ProviderCredentialStore.setToken("", for: provider) else {
            providerSettingsResult = L("清除失败")
            return
        }
        loadProviderSettings()
        if provider == .minimax {
            Self.setProviderQuotaEnabled("minimax", false)
        }
        providerSettingsResult = L("已清除")
        store.refresh()
    }

    private func authorizeZedQuota() {
        guard !zedAuthorizing, let executable = Bundle.main.executableURL else { return }
        zedAuthorizing = true
        zedAuthorizationResult = ""
        DispatchQueue.global(qos: .userInitiated).async {
            func run(_ argument: String) -> Bool {
                let process = Process()
                process.executableURL = executable
                process.arguments = [argument]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    process.waitUntilExit()
                    return process.terminationStatus == 0
                } catch {
                    return false
                }
            }
            let interactiveSucceeded = run("--zed-authorize")
            let persistentSucceeded = interactiveSucceeded && run("--zed-verify")
            DispatchQueue.main.async {
                zedAuthorizing = false
                if persistentSucceeded {
                    zedAuthorizationResult = L("授权成功，正在刷新 Zed 额度")
                    store.refresh()
                } else if interactiveSucceeded {
                    zedAuthorizationResult = L("仅允许了本次读取，请重新授权并选择「始终允许」")
                } else {
                    zedAuthorizationResult = L("未授权，或 Zed 尚未登录")
                }
            }
        }
    }

    private static func validSub2APIBaseURL(_ value: String) -> Bool {
        guard let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return false }
        if scheme == "https" { return true }
        guard scheme == "http" else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    var settingsAutoWakeSection: some View {
        settingsSection("clock.arrow.circlepath", L("自动唤醒")) {
            Text(L("开关、各账号状态和登录入口在「账号」页的 Claude 卡片里。"))
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let claude = AutoWakeProcessRunner.locateClaude(
                override: UserDefaults.standard.string(forKey: AutoWakeManager.claudePathKey)) {
                Text(L("Claude 命令行：%@", claude))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .lineLimit(2).truncationMode(.middle)
            } else {
                Text(L("没有找到 claude 命令行程序，请先安装 Claude Code。"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.warnOrange)
            }
        }
    }

    /// 工具管理子页里的联网查询开关：Codex 额外重置动态、Codex 实时额度、Codex 订阅到期日、模型价格自动核对、豆包额度。
    /// 「应用活跃统计」随改版挪到了目录下面的「系统」卡里（同一个键、同一个 onChange）。
    var settingsPrivacySection: some View {
        settingsSection("lock.shield", L("隐私与网络")) {
            settingsToggleRow(L("Codex 额外重置动态"), isOn: $codexResetAnnouncementsEnabled)
            Text(L("默认开启，可随时关闭。每 10 分钟从 AIHOT 获取公开重置公告，不发送登录凭据或用量。预计时间仅供参考，不预测未公布的下一次重置；个人额度以 Codex 为准。"))
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)

            thinDivider

            settingsToggleRow(L("Codex 实时额度查询"), isOn: $codexLiveQuotaEnabled)
            Text(L("默认开启，可随时关闭。用 Codex 登录凭据向 chatgpt.com 只读查询最新额度和重置卡；关闭后额度只从 Codex 本地会话日志里读，可能落后于实际。"))
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)

            thinDivider

            settingsToggleRow(L("Codex 订阅到期日查询"), isOn: $codexSubscriptionLookupEnabled)
            Text(L("默认开启，可随时关闭。登录令牌里的到期日续费后不会更新，开启后在日期过期时向 chatgpt.com 核实一次真实到期日（用 Codex 登录凭据，只读，结果缓存，失败 30 分钟内不重试）。"))
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)

            thinDivider

            settingsToggleRow(L("模型价格自动核对"), isOn: $autoPricingEnabled)
            Text(L("默认开启，可随时关闭。今天用到价格表里没有的模型时，从 OpenRouter 和 OpenAI 官网的公开价目核对价格，不发送用量或凭据；关闭后只用内置价格表。"))
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)

            thinDivider
            settingsToggleRow(L("豆包工作额度查询"), isOn: $doubaoWorkQuotaEnabled)
                .help(L("首次连接时登录豆包官网，登录状态在 Tokei 中保留。之后每 5 分钟静默刷新额度；登录失效时不会自动弹窗。关闭后停止查询，保留登录状态。"))
            Text(L("额度连接为试验功能，登录兼容性仍在验证。"))
                .font(.system(size: Theme.fontSize(8.5)))
                .foregroundStyle(Theme.tTertiary)
            settingsActionButton(icon: "person.crop.circle",
                                 title: store.usage?.doubaoWork.quota?.isFresh() == true
                                     ? L("重新连接") : L("连接豆包账号查看额度")) {
                DoubaoWorkQuotaBridge.shared.connect()
            }
        }
        .onChange(of: codexSubscriptionLookupEnabled) { _ in
            store.refresh()
        }
        .onChange(of: codexLiveQuotaEnabled) { _ in
            store.refresh()
        }
        .onChange(of: autoPricingEnabled) { _ in
            store.refresh()
        }
        .onChange(of: codexResetAnnouncementsEnabled) { enabled in
            CodexResetMonitor.shared.refresh(enabled: enabled && showCodex)
        }
        .onChange(of: doubaoWorkQuotaEnabled) { enabled in
            if SyncManager.setDoubaoWorkQuotaEnabled(enabled) {
                DoubaoWorkQuotaBridge.shared.configure(enabled: enabled)
                store.refresh()
            }
        }
    }

    private static func setQoderIdeEnabled(_ enabled: Bool) {
        SyncManager.setQoderIdeEnabled(enabled)
    }

    private static func setGrokLiveQuotaEnabled(_ enabled: Bool) {
        SyncManager.setGrokLiveQuotaEnabled(enabled)
    }

    private static func setQwenWorkQuotaEnabled(_ enabled: Bool) {
        SyncManager.setQwenWorkQuotaEnabled(enabled)
    }

    private static func setProviderQuotaEnabled(_ provider: String, _ enabled: Bool) {
        SyncManager.setProviderQuotaEnabled(provider, enabled: enabled)
    }

    private func authorizeGrokBotQuota() {
        guard !grokBotAuthorizing else { return }
        guard let executable = GrokBotHelperManager.installIfNeeded() else {
            grokBotAuthorizationResult = L("授权助手不可用，请重新安装 Tokei")
            return
        }
        grokBotAuthorizing = true
        grokBotAuthorizationResult = ""
        DispatchQueue.global(qos: .userInitiated).async {
            func run(_ argument: String) -> Bool {
                let process = Process()
                process.executableURL = executable
                process.arguments = [argument]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    process.waitUntilExit()
                    return process.terminationStatus == 0
                } catch {
                    return false
                }
            }
            let interactiveSucceeded = run("--grok-bot-authorize")
            let persistentSucceeded = interactiveSucceeded && run("--grok-bot-verify")
            DispatchQueue.main.async {
                grokBotAuthorizing = false
                if persistentSucceeded {
                    grokBotAuthorizationResult = L("授权成功，可在 Grok Bot 卡片查看")
                    store.refresh()
                } else if interactiveSucceeded {
                    grokBotAuthorizationResult = L("仅允许了本次读取，请重新授权并选择「始终允许」")
                } else {
                    grokBotAuthorizationResult = L("未授权，或 Grok Bot 尚未登录")
                }
            }
        }
    }

    /// 启动时把 UI 开关(showQoderIde)的当前值落盘到 config.json。
    /// 修复:showQoder 默认开启,但 .onChange 不会在启动时触发,
    /// 导致 qoder_ide_enabled 从未写入、Python 端一直不采集 Qoder IDE 数据。
    static func syncQoderIdeConfigOnLaunch() {
        let enabled = UserDefaults.standard.object(forKey: "showQoderIde") as? Bool ?? true
        setQoderIdeEnabled(enabled)
    }

    /// 启动时同步 Grok 实时额度开关（默认关）。
    static func syncGrokLiveQuotaConfigOnLaunch() {
        let enabled = UserDefaults.standard.object(forKey: "grokLiveQuotaEnabled") as? Bool ?? false
        setGrokLiveQuotaEnabled(enabled)
    }

    /// 启动时同步千问办公额度开关（默认关）。
    static func syncQwenWorkQuotaConfigOnLaunch() {
        let enabled = UserDefaults.standard.object(forKey: "qwenWorkQuotaEnabled") as? Bool ?? false
        setQwenWorkQuotaEnabled(enabled)
    }

    /// 新 Provider 默认关闭；Antigravity 跟随现有 Gemini / Antigravity 卡片开关。
    static func syncProviderQuotaConfigOnLaunch() {
        let defaults = UserDefaults.standard
        let settings: [(String, String, Bool)] = [
            ("antigravity", "showGemini", true),
            ("devin", "showDevin", true),
            ("cursor", "showCursor", false),
            ("grok_bot", "grokBotQuotaEnabled", false),
            ("zed", "showZed", false),
            ("sub2api", "showSub2API", false),
            ("zai", "showZai", false),
        ]
        for (provider, key, fallback) in settings {
            let enabled = defaults.object(forKey: key) as? Bool ?? fallback
            setProviderQuotaEnabled(provider, enabled)
        }
        // MiniMax 额度要联网：卡片开着且用户填过 Key 才查。
        let miniMaxShown = defaults.object(forKey: "showMiniMax") as? Bool ?? true
        setProviderQuotaEnabled(
            "minimax", miniMaxShown && ProviderCredentialStore.token(for: .minimax) != nil)
    }

    /// 价格表和诊断：平时用不上，收进一个「维护」区块里，点开才显示。
    var settingsMaintenanceSection: some View {
        settingsSection("wrench.and.screwdriver", L("维护")) {
            settingsDisclosureRow("pricing", title: L("价格表")) {
            HStack(spacing: 8) {
                settingsActionButton(icon: "arrow.down.circle", title: L("全量更新")) {
                    runPriceUpdate("--update-prices", L("全量更新中…"))
                }
                .disabled(priceUpdating)

                settingsActionButton(icon: "magnifyingglass.circle", title: L("查漏补缺")) {
                    runPriceUpdate("--update-unknown", L("查漏补缺中…"))
                }
                .disabled(priceUpdating)

                if priceUpdating { ProgressView().controlSize(.mini) }
            }

            if !priceResult.isEmpty && !priceUpdating {
                Text(priceResult)
                    .font(.system(size: Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
                    .lineLimit(2)
                    .onTapGesture { priceResult = "" }
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
                            priceResult = ""
                        }
                    }
            }
            }
            settingsDisclosureRow("diagnostics", title: L("诊断")) {
            HStack(spacing: 8) {
                settingsActionButton(
                    icon: debugOutput.isEmpty || debugRunning ? "ladybug" : "chevron.up.circle",
                    title: debugButtonTitle
                ) {
                    toggleDiagnostics()
                }
                .disabled(debugRunning)

                if debugRunning { ProgressView().controlSize(.mini) }

                Spacer()

                if !debugOutput.isEmpty {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(debugOutput, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: Theme.fontSize(10)))
                            .foregroundStyle(Theme.tTertiary)
                            .frame(width: 22, height: 22)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.controlFill))
                    }
                    .buttonStyle(.plain)
                    .iconTip(L("复制诊断"))
                }
            }

            if !debugOutput.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        Disclosure.toggle($debugExpanded)
                    } label: {
                        HStack(spacing: 5) {
                            DisclosureChevron(open: debugExpanded, size: 8, color: Theme.tSecondary)
                            Text(debugSummary)
                                .font(.num(Theme.fontSize(9)))
                                .lineLimit(1)
                            Spacer()
                        }
                        .foregroundStyle(Theme.tSecondary)
                    }
                    .buttonStyle(.plain)

                    DisclosureReveal(open: debugExpanded) {
                        Text(debugOutput)
                            .font(.num(Theme.fontSize(8.5)))
                            .foregroundStyle(Theme.tSecondary)
                            .lineLimit(16)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 6)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.05)))
            }
            }
        }
    }

    var settingsDataProtectionSection: some View {
        settingsSection("externaldrive", L("数据保护")) {
            HStack(spacing: 6) {
                settingsActionButton(icon: "externaldrive.badge.plus", title: L("备份账本")) { chooseLedgerBackup() }
                settingsActionButton(icon: "checkmark.shield", title: L("检查账本")) {
                    runDataProtection { service in
                        let summary = try service.check()
                        return L("校验通过 · %@ 个工具 · %@ 条日记录", summary.tools, summary.days)
                    }
                }
                settingsActionButton(icon: "arrow.uturn.backward", title: L("恢复预览")) { chooseLedgerRestore() }
            }
            .disabled(dataProtectionBusy)
            if !ledgerBackupFolder.isEmpty {
                settingsActionButton(icon: "folder", title: L("查看备份版本")) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: ledgerBackupFolder))
                }
                if ledgerBackupAt > 0 {
                    Text(L("最近备份：%@", Date(timeIntervalSince1970: ledgerBackupAt).formatted(date: .numeric, time: .shortened)))
                        .font(.system(size: Theme.fontSize(9.5))).foregroundStyle(Theme.tSecondary)
                }
            }
            if dataProtectionBusy { ProgressView().controlSize(.small) }
            if !dataProtectionResult.isEmpty {
                Text(dataProtectionResult).font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Text(L("手动本地备份，仅含用量账本和额度轨迹；不含密钥、配置或原始会话，不自动删除旧版本。"))
                .font(.system(size: Theme.fontSize(9.5))).foregroundStyle(Theme.tTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func runDataProtection(_ operation: @escaping (LedgerBackupService) throws -> String) {
        guard !RenderMode.offscreen, !dataProtectionBusy else { return }
        dataProtectionBusy = true
        let home = FileManager.default.homeDirectoryForCurrentUser
        DispatchQueue.global(qos: .utility).async {
            let message: String
            do { message = try operation(LedgerBackupService(home: home)) }
            catch LedgerBackupError.changed { message = L("数据已变化，请重新预览后再恢复") }
            catch LedgerBackupError.busy { message = L("数据正在使用，请稍后重试") }
            catch LedgerBackupError.unfinished { message = L("上次恢复未完成，请重新选择有效备份并确认恢复；原始文件保护副本已保留。") }
            catch { message = L("操作未完成，原始数据或保护副本已保留。请检查文件、版本和保存位置。") }
            DispatchQueue.main.async { dataProtectionBusy = false; dataProtectionResult = message }
        }
    }

    private func chooseLedgerFolder(title: String) -> URL? {
        guard !RenderMode.offscreen else { return nil }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
        panel.message = title
        if !ledgerBackupFolder.isEmpty { panel.directoryURL = URL(fileURLWithPath: ledgerBackupFolder) }
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func chooseLedgerBackup() {
        guard let parent = chooseLedgerFolder(title: L("选择本地备份保存位置")) else { return }
        runDataProtection { service in
            _ = try service.backup(to: parent)
            DispatchQueue.main.async { ledgerBackupFolder = parent.path; ledgerBackupAt = Date().timeIntervalSince1970 }
            return L("备份已保存 · 哈希校验通过")
        }
    }

    private func chooseLedgerRestore() {
        guard let source = chooseLedgerFolder(title: L("选择一个 Tokei 备份版本文件夹")), !dataProtectionBusy else { return }
        dataProtectionBusy = true
        let service = LedgerBackupService(home: FileManager.default.homeDirectoryForCurrentUser)
        DispatchQueue.global(qos: .utility).async {
            do {
                let preview = try service.preview(source)
                DispatchQueue.main.async {
                    dataProtectionBusy = false
                    let alert = NSAlert(); alert.alertStyle = .warning
                    alert.messageText = L("确认恢复这份备份？")
                    let summary = preview.backup
                    let current = preview.current.map { L("当前：%@ 条日记录", $0.days) } ?? L("当前文件缺失或异常")
                    alert.informativeText = current + "\n" + L("备份：%@ 至 %@ · %@ 条日记录 · %@ 个额度点", summary.first ?? "—", summary.last ?? "—", summary.days, summary.historyPoints)
                        + "\n\n" + L("将替换本机用量账本及备份中包含的额度轨迹。恢复前会先保留当前文件；此操作不会修改凭据或同步设置。")
                    alert.addButton(withTitle: L("取消")); alert.addButton(withTitle: L("恢复"))
                    guard alert.runModal() == .alertSecondButtonReturn else { return }
                    runDataProtection { service in
                        _ = try service.restore(preview)
                        DispatchQueue.main.async {
                            store.quotaHistory.reloadFromDisk()
                            store.quotaAlerts.resetBaselines()
                            store.refresh()
                            DashboardRepository.shared.load(.all, force: true)
                            store.loadQuotaDetail()
                        }
                        return L("恢复已完成 · 原始文件保护副本已保留")
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    dataProtectionBusy = false
                    dataProtectionResult = L("备份校验失败，未修改当前数据")
                }
            }
        }
    }

    var settingsQuotaAlertsSection: some View {
        settingsSection("bell.badge", L("额度提醒")) {
            settingsToggleRow(L("启用系统通知"), isOn: Binding(get: { quotaAlertsEnabled }, set: { enabled in
                store.quotaAlerts.setEnabled(enabled)
                (NSApp.delegate as? AppDelegate)?.dynamicSettingsDidChange()
            }))
            if quotaAlertsEnabled {
                settingsControlRow(L("剩余阈值")) {
                    ChoiceSegmented(options: [10, 15, 20].map { (id: $0, label: "\($0)%") }, selection: $quotaAlertThreshold)
                        .frame(width: 150)
                        .onChange(of: quotaAlertThreshold) { _ in store.quotaAlerts.resetBaselines() }
                }
                settingsToggleRow(L("预计提前用尽时提醒"), isOn: $quotaAlertPredict)
                    .onChange(of: quotaAlertPredict) { _ in store.quotaAlerts.resetBaselines() }
                settingsToggleRow(L("安静时段"), isOn: $quotaAlertQuiet)
                if quotaAlertQuiet {
                    settingsControlRow(L("开始")) {
                        ChoiceSegmented(options: [21, 22, 23].map { (id: $0 * 60, label: "\($0):00") }, selection: $quotaAlertQuietStart)
                            .frame(width: 150)
                    }
                    settingsControlRow(L("结束")) {
                        ChoiceSegmented(options: [6, 7, 8].map { (id: $0 * 60, label: "0\($0):00") }, selection: $quotaAlertQuietEnd)
                            .frame(width: 150)
                    }
                }
            }
            if !store.quotaAlerts.permissionStatus.isEmpty {
                Text(store.quotaAlerts.permissionStatus).font(.system(size: Theme.fontSize(9.5))).foregroundStyle(Theme.tSecondary)
            }
            Text(L("默认关闭。仅在正在使用工具且账号、读数和周期均有效时提醒；同一周期不重复发送，旧读数不用于预测。"))
                .font(.system(size: Theme.fontSize(9.5))).foregroundStyle(Theme.tTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    var settingsReminderSection: some View {
        settingsSection("figure.walk.circle", L("久坐提醒")) {
            settingsToggleRow(L("启用"), isOn: $sitReminderOn)
                .onChange(of: sitReminderOn) { _ in store.sitReminder.updateRunning() }

            if sitReminderOn {
                settingsControlRow(L("间隔")) {
                    ChoiceSegmented(
                        options: [45, 60, 90].map { (id: $0, label: "\($0)m") },
                        selection: $sitReminderInterval)
                        .frame(width: 150)
                        .onChange(of: sitReminderInterval) { _ in store.sitReminder.updateRunning() }
                }

                settingsActionButton(icon: "bell.badge", title: L("测试提醒")) {
                    store.sitReminder.testPing()
                }

                Text(L("基于系统空闲判断连续用机时长，看视频或开会不操作会被当作离开。"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var settingsSyncSection: some View {
        settingsSection("arrow.triangle.2.circlepath", L("多设备同步")) {
            settingsToggleRow(L("启用"), isOn: Binding(get: { store.syncEnabled }, set: { store.syncEnabled = $0 }))
                .onChange(of: store.syncEnabled) { on in
                    if on {
                        if setupSync() {
                            store.refresh()
                            if autoSync {
                                store.startAutoSync(minutes: syncInterval)
                            }
                        }
                    } else {
                        autoSync = false
                        if configuredDeviceID != nil { saveSync() }
                        store.stopAutoSync()
                        store.applyDisplayMode()
                    }
                }

            if store.syncEnabled {
                settingsValueRow(L("设备名")) {
                    TextField("hostname", text: $deviceName)
                        .font(.num(Theme.fontSize(10)))
                        .textFieldStyle(.plain)
                        .frame(width: 110)
                        .multilineTextAlignment(.trailing)
                        .disabled(store.syncing || configuredDeviceID != nil)
                        .onChange(of: deviceName) { value in
                            if let configuredDeviceID, value != configuredDeviceID {
                                deviceName = configuredDeviceID
                            }
                        }
                        .onSubmit {
                            if saveSync() {
                                store.refresh()
                                if autoSync {
                                    store.startAutoSync(minutes: syncInterval)
                                }
                            }
                        }
                }

                settingsValueRow(L("目录")) {
                    Text(syncDir.isEmpty ? L("未设置") : (syncDir as NSString).lastPathComponent)
                        .font(.num(Theme.fontSize(10)))
                        .foregroundStyle(syncDir.isEmpty ? Theme.tTertiary : Theme.tSecondary)
                        .lineLimit(1)
                    Button(L("选择")) { pickSyncDir() }
                        .font(.system(size: Theme.fontSize(10)))
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.accent)
                        .disabled(store.syncing)
                }

                HStack(spacing: 6) {
                    settingsActionButton(
                        icon: "arrow.triangle.2.circlepath",
                        title: store.syncing ? L("同步中") : L("同步"),
                        width: 86
                    ) {
                        if saveSync() { store.doSync() }
                    }
                    .disabled(store.syncing || syncDir.isEmpty)

                    Spacer(minLength: 6)
                    Text(L("自动"))
                        .font(.system(size: Theme.fontSize(10)))
                        .foregroundStyle(Theme.tTertiary)
                        .fixedSize(horizontal: true, vertical: false)
                    Toggle("", isOn: $autoSync)
                        .toggleStyle(PanelSwitchStyle(compact: true)).labelsHidden()
                        .disabled(store.syncing)
                        .onChange(of: autoSync) { on in
                            saveSync()
                            if on { store.startAutoSync(minutes: syncInterval) }
                            else { store.stopAutoSync() }
                        }
                    if autoSync {
                        ChoiceSegmented(
                            options: SyncManager.supportedSyncIntervals.map { (id: $0, label: "\($0)m") },
                            selection: $syncInterval)
                        .frame(width: 130)
                        .disabled(store.syncing)
                        .onChange(of: syncInterval) { v in
                            saveSync()
                            if autoSync { store.startAutoSync(minutes: v) }
                        }
                    }
                }

                if !store.syncStatus.isEmpty {
                    HStack(spacing: 4) {
                        Spacer()
                        Image(systemName: store.syncSucceeded == false
                              ? "exclamationmark.circle.fill"
                              : (store.syncSucceeded == true ? "checkmark.circle.fill" : "arrow.triangle.2.circlepath"))
                        Text(store.syncStatus)
                    }
                    .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                    .foregroundStyle(store.syncSucceeded == false ? Theme.claude : Theme.hermes)
                    .help(store.syncDetail)
                }

                if !store.peerLoadIssues.isEmpty {
                    HStack(spacing: 4) {
                        Spacer()
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text(L("有 %@ 个设备快照读取异常", store.peerLoadIssues.count))
                    }
                    .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                    .foregroundStyle(Theme.claude)
                    .help(store.peerLoadIssues.map(\.summary).joined(separator: "\n"))
                }

                deviceStatusBlock

                if store.syncEnabled {
                    let dataRepo = cachedRemoteUrl
                    let hasRemote = !dataRepo.isEmpty && dataRepo != L("<未配置 git remote>")
                        && (dataRepo.hasPrefix("http") || dataRepo.hasPrefix("git@") || dataRepo.hasPrefix("ssh://"))
                    settingsDisclosureRow("addDevice", title: L("添加设备")) {
                        VStack(alignment: .leading, spacing: 8) {
                            if syncDir.isEmpty {
                                Text(L("请先点击「选择」设置同步目录（需为 Git 仓库）"))
                                    .font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                                copyBlock(L("读取 %@ 并帮我创建 Tokei 私有数据仓库，配置多设备同步", Self.skillPath))
                            } else if hasRemote {
                                Text(L("另一台 Mac")).font(.system(size: Theme.fontSize(9), weight: .medium)).foregroundStyle(Theme.tSecondary)
                                Text(L("安装 Tokei.app 后选择同一个数据仓库"))
                                    .font(.system(size: Theme.fontSize(9.5))).foregroundStyle(Theme.tTertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Rectangle().fill(Color.primary.opacity(0.04)).frame(height: 1)
                                Text(L("远程 Linux")).font(.system(size: Theme.fontSize(9), weight: .medium)).foregroundStyle(Theme.tSecondary)
                                copyBlock(linuxSetupCommand(remote: dataRepo))
                            } else {
                                Text(L("数据目录未关联 Git 仓库"))
                                    .font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
                                copyBlock(L("读取 %@ 并帮我创建 Tokei 私有数据仓库，配置多设备同步", Self.skillPath))
                            }
                        }
                    }
                }
            }
        }
    }

    var settingsRemoteHintSection: some View {
        settingsSection("antenna.radiowaves.left.and.right", L("添加设备")) {
            Text(L("多台 Mac 或远程服务器的数据可通过私有 Git 仓库同步，每台设备独立采集、自动加和。"))
                .font(.system(size: Theme.fontSize(9)))
                .foregroundStyle(Theme.tTertiary)
                .fixedSize(horizontal: false, vertical: true)
            copyBlock(L("读取 %@ 帮我配置 Tokei 多设备同步", Self.skillPath))
        }
    }

    var deviceStatusBlock: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: Theme.fontSize(8))).foregroundStyle(.green)
                Text(deviceName.isEmpty ? L("本机") : deviceName)
                    .font(.system(size: Theme.fontSize(10), weight: .medium)).foregroundStyle(Theme.tPrimary)
                Text(L("（本机）")).font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
            }
            if store.peers.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "clock")
                        .font(.system(size: Theme.fontSize(8))).foregroundStyle(Theme.tTertiary)
                    Text(L("等待其他设备…"))
                        .font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
                }
            } else {
                ForEach(store.peers) { p in
                    HStack(spacing: 5) {
                        Image(systemName: "laptopcomputer")
                            .font(.system(size: Theme.fontSize(8))).foregroundStyle(Theme.codex)
                        Text(p.deviceId)
                            .font(.system(size: Theme.fontSize(10), weight: .medium)).foregroundStyle(Theme.tPrimary)
                        Spacer()
                        Text(Fmt.reset(Int(p.lastSync.timeIntervalSince1970)))
                            .font(.num(Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
                    }
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color.primary.opacity(0.04)))
    }

    /// 设置目录顶部：「设置 vX · 本地包」+ GitHub。更新胶囊只在标题栏留一个，检查更新在「版本与更新」子页，关闭靠底栏离开。
    var settingsHeader: some View {
        HStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L("设置"))
                    .font(.system(size: Theme.fontSize(15), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                Text("\(Updater.releaseTag) · \(Self.buildVersion)")
                    .font(.num(Theme.fontSize(8)))
                    .foregroundStyle(Theme.tTertiary.opacity(0.6))
                    .lineLimit(1)
            }
            Spacer()
            if Updater.isLocalBuild {
                Text(L("本地验证版"))
                    .font(.system(size: Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
                    .iconTip(L("此版本包含尚未发布的改动，不检查线上更新"))
            }
            Button {
                NSWorkspace.shared.open(URL(string: "https://github.com/cclank/tokei")!)
            } label: {
                HStack(spacing: 5) {
                    GitHubIcon(size: 12)
                    Text("GitHub")
                        .font(.system(size: Theme.fontSize(10.5), weight: .medium))
                }
                .foregroundStyle(Theme.tSecondary)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(Capsule().fill(Theme.controlFill))
            }
            .buttonStyle(.plain)
        }
        .padding(.bottom, 2)
    }

    /// 设置分组图标底色：和系统设置一样，每组一个彩色圆角方块。
    private func settingsTileColor(_ icon: String) -> Color {
        switch icon {
        case "square.grid.2x2", "arrow.triangle.2.circlepath", "lock.shield": return .blue
        case "key.horizontal.fill", "figure.walk.circle": return .orange
        case "stethoscope": return .red
        case "dollarsign.circle": return .green
        case "menubar.rectangle": return .indigo
        case "paintpalette", "tablecells": return .pink
        case "antenna.radiowaves.left.and.right", "clock.arrow.circlepath": return .teal
        default: return Color(nsColor: .systemGray)
        }
    }

    /// 一个设置区块：标题（彩色图标 + 名称）在卡片外面，卡片铺满宽度。
    func settingsSection<C: View>(_ icon: String, _ title: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: Theme.fontSize(11), weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(settingsTileColor(icon)))
                Text(title)
                    .font(.system(size: Theme.fontSize(13), weight: .semibold))
                    .tracking(0.4)
                    .foregroundStyle(Theme.tPrimary)
            }
            .padding(.horizontal, 4)
            settingsCardContainer(content)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 设置卡片本体：行之间的发丝线画在每行上方（偏移半个间距）；第一行的那条落在内容框外面，被裁掉。
    func settingsCardContainer<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 6) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard()
    }

    /// 行与行之间的发丝线。
    private var settingsRowRule: some View {
        Rectangle().fill(Theme.separator).frame(height: 0.5).offset(y: -3.25)
    }

    func settingsActionButton(
        icon: String,
        title: String,
        width: CGFloat? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: Theme.fontSize(9)))
                Text(title).font(.system(size: Theme.fontSize(10), weight: .medium))
            }
            .foregroundStyle(Theme.tPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(width: width)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Theme.controlFill))
        }
        .buttonStyle(.plain)
    }

    /// 开关行下面的一行灰色说明（只是文字，不带分隔线）。
    func settingsRowCaption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: Theme.fontSize(9.5)))
            .foregroundStyle(Theme.tTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 2)
    }

    func settingsToggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: Theme.fontSize(12))).foregroundStyle(Theme.tPrimary)
            Spacer(minLength: 8)
            Toggle("", isOn: isOn)
                .toggleStyle(PanelSwitchStyle())
                .labelsHidden()
        }
        .padding(.vertical, 7)
        .overlay(alignment: .top) { settingsRowRule }
    }

    /// 标签在左、控件在右的一行（语言、字体大小、信息、间隔…）。
    func settingsControlRow<C: View>(_ title: String, @ViewBuilder control: () -> C) -> some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: Theme.fontSize(12))).foregroundStyle(Theme.tPrimary)
            Spacer(minLength: 8)
            control()
        }
        .padding(.vertical, 6)
        .overlay(alignment: .top) { settingsRowRule }
    }

    func settingsValueRow<C: View>(_ title: String, @ViewBuilder value: () -> C) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tSecondary)
            Spacer()
            value()
        }
        .padding(.vertical, 5)
        .overlay(alignment: .top) { settingsRowRule }
    }

    /// 标签在上、内容在下（控件很宽或很多时用：菜单栏样式、额度来源）。
    func settingsStackedValue<C: View>(_ title: String, @ViewBuilder value: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.system(size: Theme.fontSize(11)))
                .foregroundStyle(Theme.tSecondary)
            value()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
        .overlay(alignment: .top) { settingsRowRule }
    }

    private func settingsToggleOpen(_ key: String) {
        Disclosure.toggle(key, in: $settingsOpen)
    }

    /// 折叠行：标题（可带色点、一句摘要、状态徽标、右侧开关），点一下在下面展开 detail。
    /// `expandable: false` 时只是一行状态，没有箭头。
    func settingsDisclosureRow<T: View, D: View>(
        _ key: String,
        title: String,
        summary: String? = nil,
        tint: Color? = nil,
        badge: (String, Color)? = nil,
        expandable: Bool = true,
        @ViewBuilder trailing: () -> T,
        @ViewBuilder detail: () -> D
    ) -> some View {
        let open = expandable && settingsOpen.contains(key)
        let content = VStack(alignment: .leading, spacing: 8) { detail() }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if let tint { toolDot(tint) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: Theme.fontSize(12)))
                        .foregroundStyle(Theme.tPrimary)
                    if let summary {
                        Text(summary)
                            .font(.system(size: Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 6)
                if let badge {
                    Text(badge.0)
                        .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                        .foregroundStyle(badge.1)
                        .padding(.horizontal, 7).padding(.vertical, 1.5)
                        .background(Capsule().fill(badge.1.opacity(0.15)))
                }
                trailing()
                if expandable {
                    DisclosureChevron(open: open, size: 9)
                }
            }
            .contentShape(Rectangle())
            .disclosureRowHover(enabled: expandable)
            .onTapGesture { if expandable { settingsToggleOpen(key) } }
            if expandable {
                DisclosureReveal(open: open) {
                    content
                        .padding(.top, 8)
                        .padding(.leading, tint == nil ? 0 : 21)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { settingsRowRule }
    }

    func settingsDisclosureRow<D: View>(
        _ key: String,
        title: String,
        summary: String? = nil,
        tint: Color? = nil,
        badge: (String, Color)? = nil,
        expandable: Bool = true,
        @ViewBuilder detail: () -> D
    ) -> some View {
        settingsDisclosureRow(key, title: title, summary: summary, tint: tint, badge: badge,
                              expandable: expandable, trailing: { EmptyView() }, detail: detail)
    }

    static func validSyncDeviceID(_ value: String) -> String? {
        let normalized = SyncManager.normalizedDeviceID(value)
        guard !normalized.isEmpty,
              normalized != ".",
              normalized != "..",
              normalized.count <= 128,
              !normalized.unicodeScalars.contains(where: {
                  $0.value < 32 || $0.value == 47 || $0.value == 92 || $0.value == 0
              }) else {
            return nil
        }
        return normalized
    }

    @discardableResult
    func setupSync() -> Bool {
        if let cfg = SyncManager.loadConfig(),
           let persistedID = Self.validSyncDeviceID(cfg.device_id) {
            configuredDeviceID = persistedID
            deviceName = persistedID
            store.syncManager.config = cfg
            return saveSync()
        }
        if deviceName.isEmpty {
            var buf = [CChar](repeating: 0, count: 256)
            gethostname(&buf, buf.count)
            let raw = String(cString: buf)
            deviceName = raw.components(separatedBy: ".").first ?? "mac"
        }
        return false
    }

    @discardableResult
    func saveSync() -> Bool {
        let priorLockedID = configuredDeviceID
        let persistedID = SyncManager.loadConfig().flatMap {
            Self.validSyncDeviceID($0.device_id)
        }
        if let persistedID {
            configuredDeviceID = persistedID
            deviceName = persistedID
        }
        guard let effectiveDeviceID = persistedID
                ?? priorLockedID
                ?? Self.validSyncDeviceID(deviceName) else {
            if let priorLockedID { deviceName = priorLockedID }
            store.syncSucceeded = false
            store.syncStatus = L("设备名不合法")
            store.syncDetail = L("设备名不能为空，且不能包含斜杠或控制字符")
            return false
        }
        let interval = SyncManager.normalizedSyncInterval(syncInterval)
        syncInterval = interval
        let cfg = SyncConfig(device_id: effectiveDeviceID, sync_dir: syncDir,
                             auto_sync: autoSync, sync_interval: interval)
        if store.syncManager.saveConfig(cfg) {
            configuredDeviceID = effectiveDeviceID
            deviceName = effectiveDeviceID
            return true
        } else {
            let fallbackID = SyncManager.loadConfig().flatMap {
                Self.validSyncDeviceID($0.device_id)
            } ?? persistedID ?? priorLockedID
            if let fallbackID {
                configuredDeviceID = fallbackID
                deviceName = fallbackID
            }
            store.syncSucceeded = false
            store.syncStatus = L("同步配置保存失败")
            store.syncDetail = SyncManager.configPath.path
            return false
        }
    }

    func runPriceUpdate(_ flag: String, _ msg: String) {
        priceUpdating = true
        priceResult = msg
        DispatchQueue.global(qos: .utility).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = ["python3", DataLoader.scriptPath, flag]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = Pipe()
            try? proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let output = String(data: data, encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                priceUpdating = false
                if flag == "--update-prices" {
                    priceResult = output.trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let count = json["count"] as? Int {
                        priceResult = count > 0 ? L("补全 %@ 个模型", count) : L("所有模型已匹配 ✓")
                    } else {
                        priceResult = output.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                store.refresh()
            }
        }
    }

    private var debugButtonTitle: String {
        if debugRunning { return L("检查中…") }
        return debugOutput.isEmpty ? L("运行诊断") : L("收起诊断")
    }

    func toggleDiagnostics() {
        if !debugRunning && !debugOutput.isEmpty {
            withAnimation(Motion.disclose(opening: false)) {
                debugOutput = ""
                debugExpanded = false
            }
            return
        }
        runDiagnostics()
    }

    func runDiagnostics() {
        debugRunning = true
        debugOutput = "running..."
        debugExpanded = false
        DispatchQueue.global(qos: .utility).async {
            let result = DataLoader.runScriptRaw(args: ["--json"], timeout: 8)
            let report = Self.formatDiagnostics(result)
            DispatchQueue.main.async {
                debugRunning = false
                debugOutput = report
            }
        }
    }

    static func formatDiagnostics(_ result: DataLoader.ScriptResult) -> String {
        let fm = FileManager.default
        let script = DataLoader.scriptPath
        let exists = fm.fileExists(atPath: script)
        let size = ((try? fm.attributesOfItem(atPath: script)[.size] as? NSNumber)?.intValue) ?? 0
        var lines = [
            "script: \(script)",
            "exists: \(exists) size: \(size)B",
            String(format: "exit: %d timeout: %@ elapsed: %.2fs",
                   result.exitCode, result.timedOut ? "yes" : "no", result.elapsed),
            "stdout: \(result.stdout.count)B stderr: \(result.stderr.count)B",
        ]

        if let data = result.stdout.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let tools = ["claude", "codex", "gemini", "antigravity", "cursor", "zed",
                         "sub2api", "zai", "grok", "grok_bot", "doubaowork", "qoder", "qoderwork", "qodercli",
                         "qodercli_cn", "hermes",
                         "zcode", "mimocode", "openclaw", "pi", "workbuddy", "workbuddy_ai",
                         "codebuddy",
                         "deepseek_harness",
                         "opencode", "qwencode", "qwenwork", "kimicode", "musecode", "cmdcode", "copilot", "prime_agent",
                         "devin", "minimax"]
                .filter { json[$0] != nil }
                .joined(separator: ",")
            lines.append("json: ok tools: \(tools)")
            if let pricing = json["_pricing"] as? [String: Any] {
                lines.append("pricing: \(pricing["count"] ?? "?") \(pricing["updated_at"] ?? "")")
            }
            if let errors = json["_errors"] as? [String: Any], !errors.isEmpty {
                lines.append("errors:")
                for key in errors.keys.sorted() {
                    lines.append("- \(key): \(errors[key] ?? "")")
                }
            } else {
                lines.append("errors: none")
            }
        } else if !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("json: invalid")
            lines.append(result.stdout.prefix(600).description)
        }

        if !result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("stderr:")
            lines.append(result.stderr.prefix(600).description)
        }
        return lines.joined(separator: "\n")
    }

    static var buildVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "TokeiBuildDate") as? String ?? L("未打包")
    }

    static var skillPath: String {
        return "https://raw.githubusercontent.com/cclank/tokei/main/skills/tokei-setup.md"
    }

    static func gitRemoteUrl(_ dir: String) -> String {
        let expanded = (dir as NSString).expandingTildeInPath
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = ["-C", expanded, "remote", "get-url", "origin"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        try? proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let url = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return url.isEmpty ? L("<未配置 git remote>") : url
    }

    func linuxSetupCommand(remote: String) -> String {
        let quotedRemote = ShellEscaping.singleQuoted(remote)
        return """
        unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE \
          GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE \
          GIT_PREFIX GIT_EXEC_PATH GIT_SHALLOW_FILE GIT_GRAFT_FILE \
          GIT_QUARANTINE_PATH GIT_CEILING_DIRECTORIES \
          GIT_DISCOVERY_ACROSS_FILESYSTEM GIT_CONFIG GIT_CONFIG_COUNT \
          GIT_CONFIG_PARAMETERS GIT_CONFIG_SYSTEM GIT_CONFIG_GLOBAL \
          GIT_CONFIG_NOSYSTEM GIT_ASKPASS SSH_ASKPASS
        export GIT_NO_REPLACE_OBJECTS=1
        mkdir -p ~/.tokei
        if [ ! -d ~/.tokei/sync/.git ]; then
          /usr/bin/git -c core.hooksPath=/dev/null -c commit.gpgSign=false \
            -c core.fsmonitor=false \
            clone \(quotedRemote) ~/.tokei/sync
        fi
        curl -fsSL https://dl.lanshuagent.com/tokei/usage.30s.py -o ~/.tokei/usage.30s.py
        cat > ~/.tokei/config.json <<JSON
        {"sync_dir":"~/.tokei/sync","device_id":"$(hostname -s)","auto_sync":true,"sync_interval":30}
        JSON
        cat > ~/.tokei/tokei-sync.sh <<'SH'
        #!/bin/sh
        set -u

        unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE \
          GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE \
          GIT_PREFIX GIT_EXEC_PATH GIT_SHALLOW_FILE GIT_GRAFT_FILE \
          GIT_QUARANTINE_PATH GIT_CEILING_DIRECTORIES \
          GIT_DISCOVERY_ACROSS_FILESYSTEM GIT_CONFIG GIT_CONFIG_COUNT \
          GIT_CONFIG_PARAMETERS GIT_CONFIG_SYSTEM GIT_CONFIG_GLOBAL \
          GIT_CONFIG_NOSYSTEM GIT_ASKPASS SSH_ASKPASS
        export GIT_NO_REPLACE_OBJECTS=1

        fail() {
          code="$1"
          shift
          printf 'Tokei sync error: %s\n' "$*" >&2
          exit "$code"
        }

        sync_git() {
          /usr/bin/git -c core.hooksPath=/dev/null -c commit.gpgSign=false \
            -c core.fsmonitor=false -c rebase.updateRefs=false \
            -c rebase.autoStash=false -c push.gpgSign=false \
            -c push.followTags=false -c remote.origin.mirror=false "$@"
        }

        # fcntl 锁由父 Python 进程持有，覆盖预检、快照、提交、rebase 和 push。
        if [ "${1:-}" != "__tokei_locked__" ]; then
          exec python3 - "$0" <<'PY'
        import errno
        import fcntl
        import json
        import os
        import signal
        import subprocess
        import sys
        import time

        script = os.path.realpath(sys.argv[1])
        config_path = os.path.expanduser("~/.tokei/config.json")
        try:
            blocked_environment = {
                "GIT_DIR",
                "GIT_WORK_TREE",
                "GIT_COMMON_DIR",
                "GIT_INDEX_FILE",
                "GIT_OBJECT_DIRECTORY",
                "GIT_ALTERNATE_OBJECT_DIRECTORIES",
                "GIT_NAMESPACE",
                "GIT_PREFIX",
                "GIT_EXEC_PATH",
                "GIT_SHALLOW_FILE",
                "GIT_GRAFT_FILE",
                "GIT_QUARANTINE_PATH",
                "GIT_CEILING_DIRECTORIES",
                "GIT_DISCOVERY_ACROSS_FILESYSTEM",
                "GIT_ASKPASS",
                "SSH_ASKPASS",
                "ENV",
                "BASH_ENV",
            }
            child_env = {
                key: value
                for key, value in os.environ.items()
                if key not in blocked_environment and not key.startswith("GIT_CONFIG")
            }
            child_env["GIT_NO_REPLACE_OBJECTS"] = "1"
            child_env["GIT_SSH_VARIANT"] = "ssh"
            child_env["GIT_ASKPASS"] = "/usr/bin/false"
            child_env["SSH_ASKPASS"] = "/usr/bin/false"
            child_env["GCM_INTERACTIVE"] = "Never"
            child_env["GIT_TERMINAL_PROMPT"] = "0"
            child_env["SSH_ASKPASS_REQUIRE"] = "never"
            with open(config_path, encoding="utf-8") as handle:
                config = json.load(handle)
            device_id = config.get("device_id", "")
            if not isinstance(device_id, str):
                raise ValueError("device_id must be a string")
            device_id = device_id.strip()
            if (not device_id or device_id in (".", "..") or len(device_id) > 128
                    or any(ord(ch) < 32 or ord(ch) in (47, 92) for ch in device_id)):
                raise ValueError("invalid device_id")
            sync_dir = config.get("sync_dir", "") or "~/.tokei/sync"
            if not isinstance(sync_dir, str):
                raise ValueError("sync_dir must be a string")
            repo = os.path.realpath(os.path.expanduser(sync_dir))
            git_dir = subprocess.check_output(
                ["/usr/bin/git", "-c", "core.hooksPath=/dev/null",
                 "-c", "commit.gpgSign=false", "-c", "core.fsmonitor=false",
                 "-C", repo, "rev-parse", "--absolute-git-dir"],
                universal_newlines=True,
                stderr=subprocess.DEVNULL,
                env=child_env,
            ).strip()
            lock_path = os.path.join(git_dir, "tokei-sync.lock")
            lock_flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
            lock_fd = os.open(lock_path, lock_flags, 0o600)
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError as error:
                if error.errno in (errno.EACCES, errno.EAGAIN):
                    print("Tokei sync error: 另一同步任务正在运行", file=sys.stderr)
                    sys.exit(75)
                raise
            os.set_inheritable(lock_fd, True)
            process = None

            def process_group_exists():
                if process is None:
                    return False
                try:
                    os.killpg(process.pid, 0)
                except ProcessLookupError:
                    return False
                except PermissionError:
                    return True
                return True

            def stop_process_group():
                if process is None:
                    return
                try:
                    os.killpg(process.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                deadline = time.monotonic() + 3
                while time.monotonic() < deadline:
                    process.poll()
                    if not process_group_exists():
                        break
                    time.sleep(0.05)
                if process_group_exists():
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                deadline = time.monotonic() + 3
                while time.monotonic() < deadline:
                    process.poll()
                    if not process_group_exists():
                        break
                    time.sleep(0.05)
                if process.poll() is None:
                    try:
                        process.wait(timeout=1)
                    except subprocess.TimeoutExpired:
                        pass

            def handle_signal(signum, _frame):
                print("Tokei sync error: supervisor received signal {}".format(signum),
                      file=sys.stderr)
                stop_process_group()
                sys.exit(124)

            signal.signal(signal.SIGTERM, handle_signal)
            signal.signal(signal.SIGINT, handle_signal)
            process = subprocess.Popen(
                ["/bin/sh", script, "__tokei_locked__", str(lock_fd),
                 repo, lock_path, device_id],
                pass_fds=(lock_fd,),
                start_new_session=True,
                env=child_env,
            )
            try:
                return_code = process.wait(timeout=240)
            except subprocess.TimeoutExpired:
                print("Tokei sync error: 同步事务超过 240 秒，已终止进程组",
                      file=sys.stderr)
                stop_process_group()
                sys.exit(124)
            sys.exit(return_code)
        except (OSError, ValueError, json.JSONDecodeError,
                subprocess.CalledProcessError) as error:
            print("Tokei sync error: 同步配置或仓库不可用: {}".format(error),
                  file=sys.stderr)
            sys.exit(20)
        PY
        fi

        [ "$#" -eq 5 ] || fail 75 "同步锁参数不完整"
        lock_fd="$2"
        repo="$3"
        lock_path="$4"
        device_id="$5"

        # 拒绝绕过锁直接进入事务，并确认继承的描述符指向当前仓库锁文件。
        python3 - "$lock_fd" "$lock_path" <<'PY' \
          || fail 75 "无法确认同步锁"
        import fcntl
        import os
        import sys

        try:
            descriptor = int(sys.argv[1])
            expected = os.stat(sys.argv[2])
            actual = os.fstat(descriptor)
            if (expected.st_dev, expected.st_ino) != (actual.st_dev, actual.st_ino):
                raise OSError("lock descriptor mismatch")
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except (OSError, ValueError):
            sys.exit(1)
        PY

        export GIT_TERMINAL_PROMPT=0
        export GIT_EDITOR=true
        export GIT_SEQUENCE_EDITOR=true
        export GIT_SSH_COMMAND='/usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=15 -o ConnectionAttempts=2 -o ServerAliveInterval=15 -o ServerAliveCountMax=2'
        export GIT_SSH_VARIANT=ssh
        export GIT_ASKPASS=/usr/bin/false
        export SSH_ASKPASS=/usr/bin/false
        export GCM_INTERACTIVE=Never
        export SSH_ASKPASS_REQUIRE=never
        cd "$repo" || fail 20 "无法进入同步目录"

        git_dir=$(sync_git rev-parse --absolute-git-dir 2>/dev/null) \
          || fail 20 "同步目录不是有效的 Git 仓库"
        declared_root=$(sync_git rev-parse --show-toplevel 2>/dev/null) \
          || fail 20 "无法读取同步仓库工作树"
        declared_root=$(cd -- "$declared_root" 2>/dev/null && /bin/pwd -P) \
          || fail 20 "无法解析同步仓库工作树"
        current_root=$(/bin/pwd -P)
        [ "$declared_root" = "$current_root" ] \
          || fail 20 "同步仓库 core.worktree 指向其他目录，已停止"
        [ "$git_dir/tokei-sync.lock" = "$lock_path" ] \
          || fail 75 "同步仓库与锁文件不匹配"
        marker="$git_dir/tokei-sync-rebase"
        rebase_merge="$git_dir/rebase-merge"
        rebase_apply="$git_dir/rebase-apply"
        device_pathspec=":(icase,literal)$device_id.json"
        exclude_pathspec=":(exclude,icase,literal)$device_id.json"
        peer_json_pathspec=":(top,glob)*.json"

        validate_marker() {
          [ -f "$marker" ] || return 1
          [ "$(sed -n '1p' "$marker" 2>/dev/null)" = "tokei-sync-rebase-v2" ] \
            || return 1
          [ "$(sed -n '2p' "$marker" 2>/dev/null)" = "refs/heads/main" ] \
            || return 1
          [ "$(sed -n '4p' "$marker" 2>/dev/null)" = "origin/main" ] \
            || return 1
          marker_onto=$(sed -n '5p' "$marker" 2>/dev/null)
          [ -n "$marker_onto" ] || return 1
          resolved_onto=$(sync_git rev-parse --verify "$marker_onto^{commit}" 2>/dev/null) \
            || return 1
          [ "$resolved_onto" = "$marker_onto" ] || return 1
        }

        if [ -d "$rebase_merge" ] || [ -d "$rebase_apply" ]; then
          if [ -d "$rebase_merge" ] && [ ! -d "$rebase_apply" ] \
            && validate_marker; then
            expected_head=$(sed -n '3p' "$marker")
            expected_onto=$(sed -n '5p' "$marker")
            actual_head=$(cat "$rebase_merge/orig-head" 2>/dev/null || true)
            actual_branch=$(cat "$rebase_merge/head-name" 2>/dev/null || true)
            actual_onto=$(cat "$rebase_merge/onto" 2>/dev/null || true)
            if [ "$actual_head" = "$expected_head" ] \
              && [ "$actual_branch" = "refs/heads/main" ] \
              && [ "$actual_onto" = "$expected_onto" ]; then
              fail 21 "检测到 Tokei 上次遗留的 rebase，现场已保留，请人工确认"
            fi
          fi
          fail 21 "检测到未完成或无法确认归属的 rebase，现场已保留"
        elif [ -f "$marker" ]; then
          validate_marker || fail 21 "发现格式异常的 Tokei rebase 标记，现场已保留"
          fail 21 "发现 Tokei 遗留的 rebase 标记，现场已保留，请人工确认"
        fi

        for operation in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_START; do
          operation_path=$(sync_git rev-parse --git-path "$operation")
          [ ! -e "$operation_path" ] \
            || fail 21 "检测到未完成的 $operation，已停止且未改动仓库"
        done
        sequencer_path=$(sync_git rev-parse --git-path sequencer)
        [ ! -d "$sequencer_path" ] \
          || fail 21 "检测到未完成的 Git sequencer 操作，已停止且未改动仓库"
        unmerged_state=$(sync_git ls-files -u) || fail 21 "无法检查索引冲突状态"
        [ -z "$unmerged_state" ] \
          || fail 21 "索引包含未解决冲突，已停止且未改动仓库"

        branch=$(sync_git symbolic-ref --quiet --short HEAD 2>/dev/null) \
          || fail 22 "同步仓库处于 detached HEAD，已停止"
        [ "$branch" = "main" ] \
          || fail 22 "同步仓库必须位于 main 分支，当前为 $branch"

        sync_git remote get-url origin >/dev/null 2>&1 \
          || fail 20 "同步仓库缺少 origin 远端"
        sync_git fetch origin main || fail 25 "拉取 origin/main 失败"
        sync_git show-ref --verify --quiet refs/remotes/origin/main \
          || fail 25 "origin/main 不存在"
        tracked_peer_files=$(sync_git ls-files --cached -- \
          "$peer_json_pathspec" "$exclude_pathspec") \
          || fail 23 "无法枚举其他设备快照"
        if [ -n "$tracked_peer_files" ]; then
          sync_git restore --source=HEAD --staged --worktree -- \
            "$peer_json_pathspec" "$exclude_pathspec" \
            || fail 23 "无法恢复其他设备快照"
        fi
        other_changes=$(sync_git status --porcelain=v1 --untracked-files=all \
          -- . "$exclude_pathspec") \
          || fail 23 "无法检查同步仓库工作区状态"
        [ -z "$other_changes" ] \
          || fail 23 "同步仓库包含本机快照以外的未提交改动"

        ensure_local_commits_only_device() {
          audit_base=$(sync_git rev-parse --verify "$1^{commit}") \
            || fail 23 "无法固定待审计基线"
          audit_target=$(sync_git rev-parse --verify "$2^{commit}") \
            || fail 23 "无法固定待审计提交"
          audit_commits=$(sync_git rev-list --reverse "$audit_base..$audit_target") \
            || fail 23 "无法列出本地待推送提交"
          for audit_commit in $audit_commits; do
            audit_parent_line=$(sync_git rev-list --parents -n 1 "$audit_commit") \
              || fail 23 "无法读取待推送提交的父提交"
            set -- $audit_parent_line
            [ "$#" -eq 2 ] \
              || fail 23 "本地待推送历史包含 merge 或 root 提交"
            audit_parent="$2"

            if sync_git diff-tree --quiet --no-renames "$audit_parent" "$audit_commit" --; then
              fail 23 "本地待推送历史包含空提交"
            else
              audit_status="$?"
              [ "$audit_status" -eq 1 ] \
                || fail 23 "无法审计待推送提交内容"
            fi

            if sync_git diff-tree --quiet --no-renames "$audit_parent" "$audit_commit" \
              -- "$device_pathspec"; then
              fail 23 "待推送提交没有修改本机设备快照"
            else
              audit_status="$?"
              [ "$audit_status" -eq 1 ] \
                || fail 23 "无法审计本机设备快照提交"
            fi

            if sync_git diff-tree --quiet --no-renames "$audit_parent" "$audit_commit" \
              -- . "$exclude_pathspec"; then
              :
            else
              audit_status="$?"
              [ "$audit_status" -ne 1 ] \
                || fail 23 "待推送提交触碰了其他设备或非快照文件"
              fail 23 "无法审计待推送提交的其他路径"
            fi
          done
        }

        pre_snapshot_head=$(sync_git rev-parse --verify "HEAD^{commit}") \
          || fail 23 "无法固定快照前本地提交"
        pre_snapshot_base=$(sync_git rev-parse --verify "origin/main^{commit}") \
          || fail 23 "无法固定快照前远端提交"
        ensure_local_commits_only_device "$pre_snapshot_base" "$pre_snapshot_head"
        verified_pre_snapshot_head=$(sync_git rev-parse --verify "HEAD^{commit}") \
          || fail 23 "无法复核快照前本地提交"
        [ "$verified_pre_snapshot_head" = "$pre_snapshot_head" ] \
          || fail 23 "快照前历史审计期间 HEAD 已被其他进程修改"
        python3 - "$HOME/.tokei/usage.30s.py" "$repo" "$device_id" <<'PY' \
          || fail 24 "生成本机数据快照失败"
        import importlib.util
        import sys

        script_path, sync_dir, device_id = sys.argv[1:]
        spec = importlib.util.spec_from_file_location("tokei_usage_sync", script_path)
        if spec is None or spec.loader is None:
            raise RuntimeError("无法加载 usage 脚本")
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        module._load_tokei_config = lambda: {
            "sync_dir": sync_dir,
            "device_id": device_id,
        }
        writer = getattr(module, "write_sync_snapshot", None)
        if not callable(writer):
            raise RuntimeError("usage 脚本缺少 write_sync_snapshot")
        raise SystemExit(writer())
        PY

        matches=$(sync_git ls-files --cached --others --exclude-standard \
          -- "$device_pathspec") \
          || fail 24 "无法检查本机设备快照"
        match_count=$(printf '%s\n' "$matches" \
          | awk 'NF { count++ } END { print count + 0 }')
        [ "$match_count" -eq 1 ] \
          || fail 24 "本机设备快照缺失或存在大小写重名文件"

        other_changes=$(sync_git status --porcelain=v1 --untracked-files=all \
          -- . "$exclude_pathspec") \
          || fail 23 "无法检查生成快照后的工作区状态"
        [ -z "$other_changes" ] \
          || fail 23 "生成快照时检测到其他文件被修改"

        sync_git add -- "$device_pathspec" || fail 26 "暂存本机快照失败"
        if ! sync_git diff --cached --quiet -- "$device_pathspec"; then
          sync_git commit --only -m "tokei sync $device_id" -- "$device_pathspec" \
            || fail 26 "提交本机快照失败"
        fi
        post_commit_changes=$(sync_git status --porcelain=v1 --untracked-files=all) \
          || fail 26 "无法检查提交后的工作区状态"
        [ -z "$post_commit_changes" ] \
          || fail 26 "提交后同步仓库仍有未提交改动"
        post_commit_head=$(sync_git rev-parse --verify "HEAD^{commit}") \
          || fail 23 "无法固定提交后的本地提交"
        post_commit_base=$(sync_git rev-parse --verify "origin/main^{commit}") \
          || fail 23 "无法固定提交后的审计基线"
        ensure_local_commits_only_device "$post_commit_base" "$post_commit_head"
        verified_post_commit_head=$(sync_git rev-parse --verify "HEAD^{commit}") \
          || fail 23 "无法复核提交后的本地提交"
        [ "$verified_post_commit_head" = "$post_commit_head" ] \
          || fail 23 "提交后历史审计期间 HEAD 已被其他进程修改"

        write_marker() {
          marker_head="$1"
          marker_onto="$2"
          marker_tmp="$marker.tmp.$$"
          umask 077
          {
            printf 'tokei-sync-rebase-v2\n'
            printf 'refs/heads/main\n'
            printf '%s\n' "$marker_head"
            printf 'origin/main\n'
            printf '%s\n' "$marker_onto"
            printf 'pid=%s\n' "$$"
            date -u '+started_at=%Y-%m-%dT%H:%M:%SZ'
          } > "$marker_tmp" || fail 28 "无法写入 rebase 恢复标记"
          mv -f "$marker_tmp" "$marker" || fail 28 "无法保存 rebase 恢复标记"
        }

        rebase_onto_origin() {
          pre_rebase_head=$(sync_git rev-parse --verify "HEAD^{commit}") \
            || fail 27 "无法读取 rebase 前提交"
          pre_rebase_onto=$(sync_git rev-parse --verify "origin/main^{commit}") \
            || fail 27 "无法读取 rebase 上游提交"
          ensure_local_commits_only_device "$pre_rebase_onto" "$pre_rebase_head"
          checked_rebase_head=$(sync_git rev-parse --verify "HEAD^{commit}") \
            || fail 27 "无法复核 rebase 前提交"
          [ "$checked_rebase_head" = "$pre_rebase_head" ] \
            || fail 23 "rebase 前 HEAD 已被其他进程修改"
          if sync_git merge-base --is-ancestor "$pre_rebase_onto" "$pre_rebase_head"; then
            return 0
          fi
          write_marker "$pre_rebase_head" "$pre_rebase_onto"
          if sync_git rebase --merge "$pre_rebase_onto"; then
            rm -f "$marker"
            return 0
          fi
          if [ -d "$rebase_merge" ] || [ -d "$rebase_apply" ]; then
            fail 27 "rebase 未完成，现场与恢复标记已保留，请人工检查同步仓库"
          fi
          rm -f "$marker"
          fail 27 "本机快照无法安全 rebase 到 origin/main"
        }

        attempt=1
        while [ "$attempt" -le 3 ]; do
          rebase_onto_origin
          candidate_head=$(sync_git rev-parse --verify "HEAD^{commit}") \
            || fail 23 "无法固定 push 候选提交"
          audit_base=$(sync_git rev-parse --verify "origin/main^{commit}") \
            || fail 23 "无法固定 push 审计基线"
          ensure_local_commits_only_device "$audit_base" "$candidate_head"
          push_changes=$(sync_git status --porcelain=v1 --untracked-files=all) \
            || fail 23 "无法检查 push 前的工作区状态"
          [ -z "$push_changes" ] \
            || fail 23 "push 前同步仓库出现未提交改动"
          push_head=$(sync_git rev-parse --verify "HEAD^{commit}") \
            || fail 23 "无法复核 push 前 HEAD"
          [ "$push_head" = "$candidate_head" ] \
            || fail 23 "审计后 HEAD 已被其他进程修改"
          if sync_git push origin "$candidate_head:refs/heads/main"; then
            pushed_head=$(sync_git rev-parse --verify "HEAD^{commit}" 2>/dev/null || true)
            [ "$pushed_head" = "$candidate_head" ] \
              || fail 23 "push 期间 HEAD 已被其他进程修改"
            printf '多设备同步完成\n'
            exit 0
          fi

          sync_git fetch origin main || fail 25 "push 失败后重新拉取 origin/main 失败"
          retry_head=$(sync_git rev-parse --verify "HEAD^{commit}" 2>/dev/null || true)
          [ "$retry_head" = "$candidate_head" ] \
            || fail 23 "push 重试前 HEAD 已被其他进程修改"
          if sync_git merge-base --is-ancestor "$candidate_head" origin/main; then
            printf '远端已包含本机同步提交\n'
            exit 0
          fi
          if sync_git merge-base --is-ancestor origin/main "$candidate_head"; then
            fail 29 "远端没有竞争更新，push 仍失败，请检查认证或分支权限"
          fi
          [ "$attempt" -lt 3 ] || fail 29 "远端持续更新，三次同步重试均失败"
          /bin/sleep "$attempt"
          attempt=$((attempt + 1))
          printf '检测到其他设备同时更新，正在重试 %s/3\n' "$attempt"
        done

        fail 29 "push 失败"
        SH
        chmod +x ~/.tokei/tokei-sync.sh
        (crontab -l 2>/dev/null | grep -v 'tokei-sync.sh'; echo '*/30 * * * * ~/.tokei/tokei-sync.sh') | crontab -
        """
    }

    func copyBlock(_ text: String) -> some View {
        HStack(alignment: .top) {
            Text(text)
                .font(.num(Theme.fontSize(8)))
                .foregroundStyle(Theme.tSecondary)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.primary.opacity(0.04)))
    }

    func pickSyncDir() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = L("选择同步目录")
        if panel.runModal() == .OK, let url = panel.url {
            syncDir = url.path
            saveSync()
        }
    }
}

struct GitHubIcon: View {
    var size: CGFloat = 16
    private static let icon: NSImage? = {
        guard let url = Bundle.main.url(forResource: "github-mark", withExtension: "png"),
              let img = NSImage(contentsOf: url) else { return nil }
        img.isTemplate = true
        return img
    }()
    var body: some View {
        if let img = Self.icon {
            Image(nsImage: img)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        } else {
            Image(systemName: "link")
                .font(.system(size: size * 0.7, weight: .bold))
        }
    }
}

/// 工具详情的卡头：名字 + 会话数 + 复制按钮。嵌在总览列表的行里时，行头已经有名字和会话数，
/// 这里只留右侧的复制按钮。
private struct CardHeadRow: View {
    var title: String
    var tint: Color
    var sessions: Int
    var copyButton: AnyView?
    @Environment(\.toolDetailEmbedded) private var embedded

    var body: some View {
        if embedded {
            // 嵌在列表里：复制按钮交给行头（见 ToolListRow），这里不占一行。
            Color.clear.frame(height: 0)
                .preference(key: EmbeddedCopyButtonKey.self, value: copyButton)
                .preference(key: HasEmbeddedCopyButtonKey.self, value: copyButton != nil)
        } else {
            HStack(spacing: 7) {
                if !embedded {
                    Circle().fill(tint).frame(width: 8, height: 8)
                        .background(Circle().fill(tint.opacity(0.22)).frame(width: 13, height: 13))
                        .frame(width: 13, height: 13)
                    Text(title).font(.system(size: Theme.fontSize(13), weight: .semibold))
                        .foregroundStyle(Theme.tPrimary)
                    if sessions > 0 {
                        Text("\(sessions)")
                            .font(.num(Theme.fontSize(10.5), .medium))
                            .foregroundStyle(tint)
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(Capsule().fill(tint.opacity(0.16)))
                    }
                }
                Spacer()
                copyButton
            }
        }
    }
}

// MARK: - 设置：目录 + 子页（2026-11-16 功能整合）
// 每个设置项的 @AppStorage 键、默认值和 onChange 副作用都和原来一样，只是换了位置。

extension PanelView {
    /// 目录：标题行 + 7 行入口 + 系统卡。
    var settingsDirectory: some View {
        VStack(alignment: .leading, spacing: 12) {
            settingsHeader.staggerIn(0)
            VStack(spacing: 0) {
                ForEach(SettingsPage.allCases) { page in
                    SettingsDirectoryRow(
                        page: page, summary: settingsSummary(page),
                        badge: page == .update && updater.pendingUpdateTag != nil
                    ) {
                        withAnimation(Motion.page) { settingsPage = page }
                    }
                    // 分隔线从文字起点画：2（行内边距）+ 22（图标）+ 12（间距）。
                    if page != SettingsPage.allCases.last { thinDivider.padding(.leading, 36) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .glassCard()
            .staggerIn(1)
            settingsSystemSection.staggerIn(2)
        }
    }

    private var skinSummaryName: String {
        let choice = SkinChoice.overrideForShot ?? skinChoice
        if choice == SkinChoice.rotate { return L("每日轮换（七曜）") }
        return PanelSkin(rawValue: choice).map { $0.name } ?? L("每日轮换（七曜）")
    }

    func settingsSummary(_ page: SettingsPage) -> String {
        switch page {
        case .appearance:
            return L("皮肤：%@", skinSummaryName) + " · " + L("语言、字体、动效、自动收起")
        case .menubar:
            return L("动态显示、空闲样式、额度提醒、一张表管窗口")
        case .tools:
            return L("%@ 个工具：显示开关、额度授权、账号、联网查询", settingsCardSwitches.count)
        case .sync:
            return (store.syncEnabled ? L("已启用") : L("未启用")) + " · " + L("含添加设备与远程采集")
        case .backup:
            return L("备份账本、检查、恢复预览")
        case .update:
            if let tag = updater.pendingUpdateTag { return L("上游有新版本 %@", tag) }
            return L("当前版本 %@", Updater.releaseTag)
        case .maintenance:
            return L("价格表、诊断")
        }
    }

    /// 子页：左上「‹ 设置」返回 + 页名 + 内容。
    @ViewBuilder
    func settingsSubpage(_ page: SettingsPage) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsBackHeader(title: page.title) {
                withAnimation(Motion.page) { settingsPage = nil }
            }
            .staggerIn(0)
            settingsSubpageBody(page)
        }
    }

    private func settingsSubpageBody(_ page: SettingsPage) -> AnyView {
        switch page {
        case .appearance:
            return AnyView(VStack(alignment: .leading, spacing: 14) {
                settingsSection("paintpalette", L("皮肤")) {
                    SkinPicker(selection: $skinChoice, today: store.skin)
                }.staggerIn(1)
                settingsAppearanceSection.staggerIn(2)
            })
        case .menubar:
            return AnyView(VStack(alignment: .leading, spacing: 14) {
                settingsMenuBarDynamicSection.staggerIn(1)
                settingsMenuBarIdleSection.staggerIn(2)
                settingsQuotaAlertsSection.staggerIn(3)
                settingsMenuBarWindowsSection.staggerIn(4)
            })
        case .tools:
            return AnyView(VStack(alignment: .leading, spacing: 14) {
                settingsToolsManagementSection.staggerIn(1)
                settingsProviderQuotaSection.staggerIn(2)
                settingsClaudeAccountsSection.staggerIn(3)
                settingsAutoWakeSection.staggerIn(4)
                settingsPrivacySection.staggerIn(5)
            })
        case .sync:
            return AnyView(VStack(alignment: .leading, spacing: 14) {
                settingsSyncSection.staggerIn(1)
                if !store.syncEnabled { settingsRemoteHintSection.staggerIn(2) }
            })
        case .backup:
            return AnyView(settingsDataProtectionSection.staggerIn(1))
        case .update:
            return AnyView(settingsUpdateSection.staggerIn(1))
        case .maintenance:
            return AnyView(settingsMaintenanceSection.staggerIn(1))
        }
    }

    // MARK: 菜单栏与提醒：「哪些窗口参与」一张表

    /// 提醒窗口的开关：和原来「提醒哪些窗口」那组胶囊是同一份存储（QuotaAlertCoordinator.windowsKey），副作用一样。
    private func quotaAlertWindowBinding(_ key: String) -> Binding<Bool> {
        Binding(
            get: { store.quotaAlerts.settings.windows.contains(key) },
            set: { enabled in
                var windows = store.quotaAlerts.settings.windows
                if enabled { windows.insert(key) } else { windows.remove(key) }
                UserDefaults.standard.set(Array(windows).sorted(), forKey: QuotaAlertCoordinator.windowsKey)
                store.quotaAlerts.resetBaselines()
                (NSApp.delegate as? AppDelegate)?.dynamicSettingsDidChange()
            })
    }

    /// 窗口 → 提醒用的键（和 QuotaAlertCoordinator 里一致）。
    private func alertKey(_ source: MenuBarQuotaSource) -> String {
        switch source {
        case .claude5h: return "claude:5h"
        case .claudeWeek: return "claude:week"
        case .claudeFable: return "claude:fable"
        case .codex5h: return "codex:5h"
        case .codexWeek: return "codex:week"
        case .kimi5h: return "kimicode:5h"
        case .kimiSubscription: return "kimicode:subscription"
        case .grok: return "grok:quota"
        }
    }

    /// 每个窗口所属的工具；表里「用它时换图标」按工具勾，只在这个工具的第一行出现。
    private func activityTool(forFirstRow source: MenuBarQuotaSource) -> ActivityTool? {
        switch source {
        case .claude5h: return .claude
        case .codex5h: return .codex
        case .kimi5h: return .kimicode
        case .grok: return .grok
        default: return nil
        }
    }

    private func windowTableHead(_ text: String) -> some View {
        Text(text)
            .font(.system(size: Theme.fontSize(9), weight: .medium))
            .foregroundStyle(Theme.tSecondary)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 58)
    }

    private func windowTableCheck(_ binding: Binding<Bool>?, tint: Color, enabled: Bool) -> some View {
        Group {
            if let binding { TableCheck(isOn: binding, tint: tint, enabled: enabled) } else { Color.clear.frame(width: 34, height: 26) }
        }
        .frame(width: 58)
    }

    /// 三份清单（菜单栏「参与的工具」、空闲「额度来源」、提醒「提醒哪些窗口」）合成的一张表。
    /// 每一格绑定原来那份清单里的同一个设置；粒度不同的「参与的工具」只在每个工具的第一行有勾选框。
    var settingsMenuBarWindowsSection: some View {
        settingsSection("tablecells", L("哪些窗口参与")) {
            HStack(spacing: 0) {
                Text(L("窗口"))
                    .font(.system(size: Theme.fontSize(9), weight: .medium))
                    .foregroundStyle(Theme.tSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                windowTableHead(L("用它时换图标"))
                windowTableHead(L("空闲时显示"))
                windowTableHead(L("快用完提醒"))
            }
            ForEach(MenuBarQuotaSource.allCases) { source in
                let tool = activityTool(forFirstRow: source)
                HStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Circle().fill(source.themeColor).frame(width: 7, height: 7)
                        Text(source.label)
                            .font(.system(size: Theme.fontSize(11.5)))
                            .foregroundStyle(Theme.tPrimary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    windowTableCheck(tool.map { dynamicToolBinding($0) }, tint: source.themeColor, enabled: menuBarDynamic)
                    windowTableCheck(menuBarQuotaBinding(source), tint: source.themeColor, enabled: true)
                    windowTableCheck(quotaAlertWindowBinding(alertKey(source)), tint: source.themeColor, enabled: quotaAlertsEnabled)
                }
                .overlay(alignment: .top) { settingsRowRule }
            }
            // 没有额度窗口、只参与「用它时换图标」的工具。
            ForEach(ActivityTool.all.filter { tool in
                !MenuBarQuotaSource.allCases.contains { activityTool(forFirstRow: $0) == tool }
            }) { tool in
                HStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Circle().fill(Color(nsColor: tool.nsColor)).frame(width: 7, height: 7)
                        Text(tool.shortName)
                            .font(.system(size: Theme.fontSize(11.5)))
                            .foregroundStyle(Theme.tPrimary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    windowTableCheck(dynamicToolBinding(tool), tint: Color(nsColor: tool.nsColor), enabled: menuBarDynamic)
                    windowTableCheck(nil, tint: .clear, enabled: false)
                    windowTableCheck(nil, tint: .clear, enabled: false)
                }
                .overlay(alignment: .top) { settingsRowRule }
            }
            Text(L("「用它时换图标」按工具勾，只在每个工具的第一行；灰掉的列要先在上面打开对应的开关。"))
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: 工具管理

    /// 一个工具现在的状态：文字 + 是不是要用户处理（橙色，点名字进工具页处理）。
    private func toolManagementStatus(_ id: String, active: Bool) -> (text: String, warn: Bool) {
        let u = store.usage
        switch id {
        case "claude":
            if let n = u?.claude.accounts?.count, n >= 2 { return (L("%@ 个账号", n), false) }
        case "zed":
            if showZed, u?.zed.available != true { return (L("没授权"), true) }
        case "cursor":
            if showCursor, u?.cursor.available != true { return (L("没读到额度"), true) }
        case "grok-bot":
            if showGrokBot, grokBotQuotaEnabled, u?.grokBot.quota == nil { return (L("没授权"), true) }
        case "sub2api":
            if showSub2API, !sub2APIKeyStored { return (L("没配置"), true) }
        case "zai":
            if showZai, !zaiKeyStored { return (L("没配置"), true) }
        case "minimax":
            if showMiniMax, !miniMaxKeyStored { return (L("没配置"), true) }
        default: break
        }
        return (active ? L("有数据") : L("没检测到本地数据"), false)
    }

    private func toolManagementRow(_ item: (id: String, label: String, tint: Color, binding: Binding<Bool>),
                                   active: Bool) -> some View {
        let st = toolManagementStatus(item.id, active: active)
        return HStack(spacing: 8) {
            toolDot(item.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.label)
                    .font(.system(size: Theme.fontSize(12)))
                    .foregroundStyle(Theme.tPrimary)
                Text(st.text)
                    .font(.system(size: Theme.fontSize(9.5), weight: st.warn ? .medium : .regular))
                    .foregroundStyle(st.warn ? Theme.warnOrange : Theme.tTertiary)
            }
            Spacer(minLength: 6)
            settingsQuotaSwitch(item.binding)
        }
        .padding(.vertical, 7)
        .overlay(alignment: .top) { settingsRowRule }
    }

    /// 工具管理：每个工具一行（色点 + 名称 + 状态 + 「显示在总览」开关）。开关就是原来「显示卡片」那批，副作用一样。
    var settingsToolsManagementSection: some View {
        let switches = settingsCardSwitches
        let activeIDs: Set<String>? = {
            guard let u = store.usage else { return nil }
            let key = derivedInputsKey()
            if derivedCache.activeKey == key { return derivedCache.activeIDs }
            let ids = Set(toolCards(for: u).filter(\.active).map(\.id))
            derivedCache.activeKey = key
            derivedCache.activeIDs = ids
            return ids
        }()
        // 要配置/授权的 Provider 即使没有本地数据也直接列在上面，其余本地日志工具折叠。
        let providerIDs: Set<String> = ["cursor", "zed", "sub2api", "zai", "qwenwork", "minimax", "grok"]
        let withData = switches.filter { activeIDs?.contains($0.id) ?? true }
        let providers = switches.filter { !(activeIDs?.contains($0.id) ?? true) && providerIDs.contains($0.id) }
        let withoutData = switches.filter { !(activeIDs?.contains($0.id) ?? true) && !providerIDs.contains($0.id) }
        let shownCount = switches.filter { $0.binding.wrappedValue }.count
        return withCardToggleEffects(settingsSection("square.grid.2x2", L("工具管理")) {
            HStack {
                Text(L("授权和密钥在下面的「额度查询与授权」"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
                Spacer()
                Text(L("显示在总览"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
            ForEach(withData, id: \.id) { item in toolManagementRow(item, active: true) }
            ForEach(providers, id: \.id) { item in toolManagementRow(item, active: false) }
            if !withoutData.isEmpty {
                settingsDisclosureRow("inactiveTools", title: L("其余 %@ 个", withoutData.count),
                                      summary: L("未检测到本地数据")) {
                    VStack(spacing: 0) {
                        ForEach(withoutData, id: \.id) { item in toolManagementRow(item, active: false) }
                    }
                }
            }
            Text("\(shownCount) / \(switches.count)")
                .font(.num(Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tTertiary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        })
    }
}
