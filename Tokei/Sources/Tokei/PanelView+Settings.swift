import SwiftUI
import AppKit
import TokeiUpdateSecurity

extension PanelView {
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
        // 联网查询开关分散在「AI 工具」各行和「隐私与网络」里，副作用统一挂在设置页根上（和改版前一样，开关一动就生效）。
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
        .onChange(of: codexSubscriptionLookupEnabled) { _ in store.refresh() }
        .onChange(of: codexLiveQuotaEnabled) { _ in store.refresh() }
        .onChange(of: autoPricingEnabled) { _ in store.refresh() }
        .onChange(of: aihotNewsEnabled) { enabled in
            // 关掉资讯：底栏那一格消失，进行中的请求取消；正停在资讯页就回总览。
            guard !enabled else { return }
            NewsStore.shared.stopAll()
            if mode == .news || incoming == .news { go(to: .cards) }
        }
        .onChange(of: codexResetAnnouncementsEnabled) { enabled in
            ResetMonitor.codex.refresh(enabled: enabled && showCodex)
        }
        .onChange(of: antigravityResetAnnouncementsEnabled) { enabled in
            ResetMonitor.antigravity.refresh(enabled: enabled && showGemini)
        }
        .onChange(of: claudeResetAnnouncementsEnabled) { enabled in
            ResetMonitor.claude.refresh(enabled: enabled && showClaude)
        }
        .onChange(of: grokBotResetAnnouncementsEnabled) { enabled in
            ResetMonitor.grokBot.refresh(enabled: enabled && showGrokBot)
        }
        .onChange(of: openCodeGoQuotaEnabled) { enabled in
            // 采集器只认配置文件里的同意；写不进去就把开关退回去，免得界面显示开着却一直不查。
            if SyncManager.setProviderQuotaEnabled("opencode_go", enabled: enabled) {
                store.refresh()
            } else if enabled {
                openCodeGoQuotaEnabled = false
            }
        }
        .onChange(of: doubaoWorkQuotaEnabled) { enabled in
            if SyncManager.setDoubaoWorkQuotaEnabled(enabled) {
                DoubaoWorkQuotaBridge.shared.configure(enabled: enabled)
                store.refresh()
            }
        }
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
    func menuBarQuotaBinding(_ source: MenuBarQuotaSource) -> Binding<Bool> {
        switch source {
        case .claude5h: return $menuBarQuotaClaude5h
        case .claudeWeek: return $menuBarQuotaClaudeWeek
        case .claudeFable: return $menuBarQuotaClaudeFable
        case .codex5h: return $menuBarQuotaCodex5h
        case .codexWeek: return $menuBarQuotaCodexWeek
        case .kimi5h: return $menuBarQuotaKimi5h
        case .kimiSubscription: return $menuBarQuotaKimiSubscription
        case .grok: return $menuBarQuotaGrok
        case .antigravityGemini5h: return $menuBarQuotaAntigravityGemini5h
        case .antigravityGeminiWeek: return $menuBarQuotaAntigravityGeminiWeek
        case .antigravityClaudeGPT5h: return $menuBarQuotaAntigravityClaudeGPT5h
        case .antigravityClaudeGPTWeek: return $menuBarQuotaAntigravityClaudeGPTWeek
        case .antigravityArgonWeek: return $menuBarQuotaAntigravityArgonWeek
        }
    }

    /// 状态栏真会画出来的那几项。和 `metrics(in:)` 共用一个谓词，
    /// 提示语和预览才不会宣布一个状态栏根本没画的组合。
    var menuBarQuotaSelectedSources: [MenuBarQuotaSource] {
        MenuBarQuotaSource.allCases.filter {
            guard menuBarQuotaBinding($0).wrappedValue else { return false }
            guard let usage = store.usage else { return true }
            return $0.isRenderable(in: usage)
        }
    }

    /// 动态显示的各项拼成一个值，只挂一个 onChange。
    func dynamicToolBinding(_ tool: ActivityTool) -> Binding<Bool> {
        Binding(
            get: { (UserDefaults.standard.object(forKey: tool.defaultsKey) as? Bool) ?? true },
            set: { UserDefaults.standard.set($0, forKey: tool.defaultsKey); dynamicToolTick += 1 })
    }

    var dynamicSettingsDigest: String {
        "\(menuBarDynamic)|\(menuBarDynamicHold)|\(menuBarDynamicWindow)|\(dynamicToolTick)"
    }

    /// 6 个开关拼成一个值，菜单栏刷新只挂一个 onChange。
    var menuBarQuotaDigest: String {
        MenuBarQuotaSource.allCases
            .map { menuBarQuotaBinding($0).wrappedValue ? "1" : "0" }
            .joined()
    }

    var menuBarQuotaHint: String {
        let selected = menuBarQuotaSelectedSources
        if selected.isEmpty { return L("全部关闭，状态栏只留图标。") }
        let shown = selected.prefix(2).map(\.label).joined(separator: " · ")
        if selected.count > 2 {
            let hidden = selected.dropFirst(2).map(\.label).joined(separator: "、")
            return L("双额度只显示前两项：%@；已省略：%@。", shown, hidden)
        }
        return L("双额度显示：%@。", shown)
    }

    /// 外观与皮肤子页的「界面」卡：字体大小、背景动效、自动收起、标签栏样式（皮肤在它上面的 SkinPicker 里）。
    var settingsAppearanceSection: some View {
        settingsSection("textformat.size", L("界面")) {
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
            // 2026-12-02 悬浮标签栏：做成设置项，随时能换回原来贴底的 7 格。
            settingsControlRow(L("标签栏样式")) {
                ChoiceSegmented(
                    options: TabBarStyle.allCases.map { (id: $0.rawValue, label: $0.label) },
                    selection: $tabBarStyle)
                    .frame(width: 104)
            }
            settingsRowCaption(tabBarStyle == TabBarStyle.classic.rawValue
                ? L("经典：原来贴底的 7 格，一直显示")
                : L("悬浮：常用 4 页 + 「更多」，浮在页面底部（液态玻璃皮肤）"))
            if tabBarStyle != TabBarStyle.classic.rawValue {
                // 2026-12-03 用户选定「整条滑出」为默认，方案 A「圆钮」留着可选。
                settingsControlRow(L("标签栏动画")) {
                    ChoiceSegmented(
                        options: TabBarReveal.Mode.allCases.map { (id: $0.rawValue, label: $0.label) },
                        selection: $tabBarMotion)
                        .frame(width: 130)
                }
                settingsRowCaption(tabBarMode == .slide
                    ? L("整条滑出：往下滚整条滑上来，往上滚滑下去")
                    : L("圆钮：往下滚只浮出一颗圆钮，鼠标移上去展开；往上滚藏起"))
                settingsToggleRow(L("滚动时自动隐藏"), isOn: $tabBarAutoFold)
                settingsRowCaption(L("页面在顶部和往上滚时藏起，鼠标停到底部正中也能唤出"))
            }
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
            store.notifyDynamicSettingsChanged()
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

            Text(L("只影响菜单栏，和「AI 工具」里的「显示在总览」无关。双额度取前两项，单额度只显示剩得最少的一项。")).tip(L("只影响菜单栏剩余额度，和「AI 工具」里的「显示在总览」无关。每项都是一个具体窗口：5h 是滚动的 5 小时窗口，周是本周额度。双额度按上面的顺序取前两项，单额度只显示剩得最少的那项；同一个工具显示两个窗口时，环旁边会标出 5h / 周，鼠标放到菜单栏上能看到窗口全名。勾了但你的账号没有这个窗口，菜单栏会跳过它；读数过期时照常显示上次的数字（变淡），窗口已重置、还没读到新数时显示「—」。"))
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
            store.notifyStatusNeedsRefresh()
        }
        .onChange(of: menuBarQuotaDigest) { _ in
            store.notifyStatusNeedsRefresh()
        }
    }

    /// 系统卡第一行：当前版本、检查更新的各个状态、新版本提示。
    var settingsUpdateSection: some View {
        Group {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("当前版本 %@", Updater.currentVersion))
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
                if let tag = updater.availableUpdateTag {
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
                        HStack(alignment: .top, spacing: 8) {
                            Circle().fill(Color.orange).frame(width: 7, height: 7).padding(.top, 4)
                            VStack(alignment: .leading, spacing: 6) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L("有新版本 %@", tag))
                                        .font(.system(size: Theme.fontSize(10), weight: .semibold))
                                        .foregroundStyle(Theme.tPrimary)
                                    Text(L("点升级会下载并安装新版，装完 Tokei 会自动重启一次。"))
                                        .font(.system(size: Theme.fontSize(9.5)))
                                        .foregroundStyle(Theme.tSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                settingsActionButton(icon: "arrow.up.circle", title: L("升级 %@", tag)) {
                                    updater.performUpdate()
                                }
                                settingsActionButton(icon: "arrow.up.forward.square", title: L("打开发布页")) {
                                    NSWorkspace.shared.open(Updater.releasePageURL)
                                }
                                settingsActionButton(icon: "bell.slash", title: L("跳过此版本")) {
                                    updater.skipUpdate()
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

    var updateSubtitle: String {
        guard let at = updater.lastCheckedAt else { return L("启动时自动检查，也可在这里手动检查") }
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return L("上次检查：%@", f.string(from: at))
    }

    /// 目录底部的「系统」卡：版本与更新、登录时启动、退出。
    var settingsSystemCard: some View {
        settingsCardContainer {
            settingsUpdateSection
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

            settingsControlRow(L("退出 Tokei")) {
                settingsActionButton(icon: "power", title: L("退出")) { NSApp.terminate(nil) }
            }
        }
    }

    typealias SettingsCardSwitch = (id: String, label: String, tint: Color, binding: Binding<Bool>)

    /// AI 工具页「显示在总览」的全部开关。id 与 `toolCards` 里卡片的 id 一一对应，用来判断有没有本地数据。
    var settingsCardSwitches: [SettingsCardSwitch] {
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

    /// 「显示在总览」开关改动时要做的事（写配置、刷新），挂在 AI 工具页上。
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

    func settingsQuotaSwitch(_ isOn: Binding<Bool>) -> some View {
        Toggle("", isOn: isOn)
            .toggleStyle(PanelSwitchStyle(compact: true))
            .labelsHidden()
            .fixedSize()
    }

    @ViewBuilder
    func providerSettingsField(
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


    /// 设置里豆包额度那一行的状态：登录过期（橙）/ 已连接 / 暂时读不到。没连过返回 nil。
    var doubaoQuotaStatusLine: (text: String, warning: Bool)? {
        guard let quota = store.usage?.doubaoWork.quota else { return nil }
        switch quota.status {
        case "login_required":
            let last = quota.updated.map { L("登录已过期 · 上次读到额度 %@", Fmt.reset($0)) } ?? L("登录已过期")
            return ("● " + last, true)
        case "connected" where quota.isFresh():
            return ("● " + L("已连接 · 更新于 %@", Fmt.localTime(quota.updated ?? 0)), false)
        default:
            return ("● " + L("额度暂时读不到，会自动重试"), false)
        }
    }

    var doubaoConnectTitle: String {
        guard let quota = store.usage?.doubaoWork.quota else { return L("连接豆包账号查看额度") }
        if quota.status == "login_required" { return L("重新登录豆包") }
        return quota.isFresh() ? L("重新连接") : L("连接豆包账号查看额度")
    }

    static func setQoderIdeEnabled(_ enabled: Bool) {
        SyncManager.setQoderIdeEnabled(enabled)
    }

    static func setGrokLiveQuotaEnabled(_ enabled: Bool) {
        SyncManager.setGrokLiveQuotaEnabled(enabled)
    }

    static func setQwenWorkQuotaEnabled(_ enabled: Bool) {
        SyncManager.setQwenWorkQuotaEnabled(enabled)
    }

    static func setProviderQuotaEnabled(_ provider: String, _ enabled: Bool) {
        SyncManager.setProviderQuotaEnabled(provider, enabled: enabled)
    }


    /// 数据与维护子页的「价格表」卡：手动全量更新 / 查漏补缺（自动核对的开关会联网，在「隐私与网络」）。
    var settingsPricingSection: some View {
        settingsSection("dollarsign.circle", L("价格表")) {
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
            .frame(maxWidth: .infinity, alignment: .leading)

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
            settingsRowCaption(L("「模型价格自动核对」会联网，开关在「隐私与网络」。"))
        }
    }

    /// 数据与维护子页的「诊断」卡。
    var settingsDiagnosticsSection: some View {
        settingsSection("stethoscope", L("诊断")) {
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

    var settingsDataProtectionSection: some View {
        settingsSection("externaldrive", L("账本备份与恢复")) {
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
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(dataProtectionBusy)
            if !ledgerBackupFolder.isEmpty {
                settingsActionButton(icon: "folder", title: L("查看备份版本")) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: ledgerBackupFolder))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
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


    var settingsQuotaAlertsSection: some View {
        settingsSection("bell.badge", L("额度提醒")) {
            settingsToggleRow(L("启用系统通知"), isOn: Binding(get: { quotaAlertsEnabled }, set: { enabled in
                store.quotaAlerts.setEnabled(enabled)
                store.notifyDynamicSettingsChanged()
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
            Button {
                NSWorkspace.shared.open(URL(string: "https://github.com/\(Updater.updateRepo)")!)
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
    static func settingsTileColor(_ icon: String) -> Color {
        switch icon {
        case "square.grid.2x2", "arrow.triangle.2.circlepath", "lock.shield": return .blue
        case "key.horizontal.fill", "figure.walk.circle": return .orange
        case "stethoscope": return .red
        case "dollarsign.circle": return .green
        case "menubar.rectangle": return .indigo
        case "paintpalette", "tablecells": return .pink
        case "antenna.radiowaves.left.and.right", "clock.arrow.circlepath": return .teal
        case "arrow.triangle.branch": return .purple
        default: return Color(nsColor: .systemGray)
        }
    }

    /// 一个设置区块：标题（彩色图标 + 名称）在卡片外面，卡片铺满宽度。
    static func settingsSection<C: View>(_ icon: String, _ title: String, @ViewBuilder content: () -> C) -> some View {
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

    func settingsSection<C: View>(_ icon: String, _ title: String, @ViewBuilder content: () -> C) -> some View {
        Self.settingsSection(icon, title, content: content)
    }

    /// 设置卡片本体：行之间的发丝线画在每行上方（偏移半个间距）；第一行的那条落在内容框外面，被裁掉。
    static func settingsCardContainer<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 6) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            // 只在上下裁：第一行上方那条发丝线要裁掉；左右放开 8pt，悬停 / 闪烁的圆角底色（左右各伸出 6pt）
            // 才不会被切成直角长方形。卡片左右内边距是 12，伸出的部分仍在卡片里。
            .clipShape(VerticalOnlyClip(bleed: 8))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard()
    }

    func settingsCardContainer<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        Self.settingsCardContainer(content)
    }

    /// 行与行之间的发丝线。
    static var settingsRowRule: some View {
        Rectangle().fill(Theme.separator).frame(height: 0.5).offset(y: -3.25)
    }

    var settingsRowRule: some View {
        Self.settingsRowRule
    }

    static func settingsActionButton(
        icon: String,
        title: String,
        width: CGFloat? = nil,
        action: @escaping () -> Void
    ) -> some View {
        SettingsActionButton(icon: icon, title: title, width: width, action: action)
    }

    func settingsActionButton(
        icon: String,
        title: String,
        width: CGFloat? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Self.settingsActionButton(icon: icon, title: title, width: width, action: action)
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

    static func settingsToggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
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

    func settingsToggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        Self.settingsToggleRow(title, isOn: isOn)
    }

    /// 标签在左、控件在右的一行（字体大小、信息、间隔…）。
    static func settingsControlRow<C: View>(_ title: String, @ViewBuilder control: () -> C) -> some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: Theme.fontSize(12))).foregroundStyle(Theme.tPrimary)
            Spacer(minLength: 8)
            control()
        }
        .padding(.vertical, 6)
        .overlay(alignment: .top) { settingsRowRule }
    }

    func settingsControlRow<C: View>(_ title: String, @ViewBuilder control: () -> C) -> some View {
        Self.settingsControlRow(title, control: control)
    }

    static func settingsValueRow<C: View>(_ title: String, @ViewBuilder value: () -> C) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tSecondary)
            Spacer()
            value()
        }
        .padding(.vertical, 5)
        .overlay(alignment: .top) { settingsRowRule }
    }

    func settingsValueRow<C: View>(_ title: String, @ViewBuilder value: () -> C) -> some View {
        Self.settingsValueRow(title, value: value)
    }

    func settingsToggleOpen(_ key: String) {
        Disclosure.toggle(key, in: $settingsOpen)
    }

    /// 折叠行：标题（可带色点、一句摘要、状态徽标、右侧开关），点一下在下面展开 detail。
    /// `expandable: false` 时只是一行状态，没有箭头。
    /// `child: true`（AI 工具页的工具行）：展开的内容是这个工具的二级设置，左边一条工具色细线挂在工具名下面，
    /// 右边让出箭头的宽度，二级开关和工具行的开关右缘对齐（效果图 v2 方案 B「工具色引线」）。
    /// 深链跳过来（`settingsFlashKey == key`）时整行闪一下底色。
    func settingsDisclosureRow<T: View, D: View>(
        _ key: String,
        title: String,
        summary: String? = nil,
        summaryWarn: Bool = false,
        tint: Color? = nil,
        badge: (String, Color)? = nil,
        expandable: Bool = true,
        child: Bool = false,
        @ViewBuilder trailing: () -> T,
        @ViewBuilder detail: () -> D
    ) -> some View {
        let open = expandable && settingsOpen.contains(key)
        let content = VStack(alignment: .leading, spacing: child ? 4 : 8) { detail() }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if let tint { toolDot(tint) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: Theme.fontSize(12)))
                        .foregroundStyle(Theme.tPrimary)
                    if let summary {
                        Text(summary)
                            .font(.system(size: Theme.fontSize(9.5), weight: summaryWarn ? .medium : .regular))
                            .foregroundStyle(summaryWarn ? Theme.warnOrange : Theme.tTertiary)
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
                    // 工具行里箭头放进固定宽度的格子，有箭头和没箭头的行开关右缘才对得齐。
                    DisclosureChevron(open: open, size: 9)
                        .frame(width: child ? Self.childChevronWidth : nil)
                } else if child {
                    // 没有二级设置的工具也让出箭头的位置，开关才和别的行对齐。
                    Color.clear.frame(width: Self.childChevronWidth, height: 1)
                }
            }
            .contentShape(Rectangle())
            .disclosureRowHover(enabled: expandable)
            .onTapGesture { if expandable { settingsToggleOpen(key) } }
            if expandable {
                DisclosureReveal(open: open) {
                    Group {
                        if child, let tint {
                            content
                                .padding(.leading, 13)
                                .padding(.trailing, Self.childChevronWidth + 8)
                                .overlay(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 1).fill(tint.opacity(0.55)).frame(width: 2)
                                }
                                .padding(.leading, 3)
                                .padding(.top, 6)
                                .padding(.bottom, 2)
                        } else {
                            content
                                .padding(.top, 8)
                                .padding(.leading, tint == nil ? 0 : 21)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Theme.accent.opacity(settingsFlashKey == key ? 0.16 : 0))
                .padding(.horizontal, -6)
                .animation(Motion.flash, value: settingsFlashKey)
        }
        .overlay(alignment: .top) { settingsRowRule }
        .id(key)
    }

    func settingsDisclosureRow<D: View>(
        _ key: String,
        title: String,
        summary: String? = nil,
        summaryWarn: Bool = false,
        tint: Color? = nil,
        badge: (String, Color)? = nil,
        expandable: Bool = true,
        child: Bool = false,
        @ViewBuilder detail: () -> D
    ) -> some View {
        settingsDisclosureRow(key, title: title, summary: summary, summaryWarn: summaryWarn, tint: tint, badge: badge,
                              expandable: expandable, child: child, trailing: { EmptyView() }, detail: detail)
    }

    /// DisclosureChevron(size: 9) 占的宽度；二级设置右边让出这么宽再加行内间距。
    static let childChevronWidth: CGFloat = 11

    // MARK: 二级设置（AI 工具行展开后的内容）：一律小一号

    /// 二级开关行：标题 12 → 11、mini 开关、下面一行说明。
    func settingsChildToggle(_ title: String, isOn: Binding<Bool>, note: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tPrimary)
                Spacer(minLength: 8)
                Toggle("", isOn: isOn)
                    .toggleStyle(PanelSwitchStyle(size: .mini))
                    .labelsHidden()
                    .fixedSize()
            }
            if let note { settingsChildNote(note) }
        }
        .padding(.vertical, 3)
    }

    func settingsChildNote(_ text: String, warn: Bool = false) -> some View {
        Text(text)
            .font(.system(size: Theme.fontSize(9)))
            .foregroundStyle(warn ? Theme.warnOrange : Theme.tTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 目录

    var settingsDirectory: some View {
        VStack(alignment: .leading, spacing: 6) {
            settingsHeader.staggerIn(0)
            ForEach(Array(SettingsPage.groups.enumerated()), id: \.offset) { index, group in
                VStack(alignment: .leading, spacing: 6) {
                    settingsGroupLabel(group.title)
                    VStack(spacing: 0) {
                        ForEach(group.pages) { page in
                            SettingsDirectoryRow(page: page, summary: settingsSummary(page),
                                                 warning: settingsWarning(page)) {
                                withAnimation(Motion.page) { settingsPage = page }
                            }
                            // 分隔线从文字起点画：2（行内边距）+ 22（图标）+ 12（间距）。
                            if page != group.pages.last { thinDivider.padding(.leading, 36) }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .glassCard()
                }
                .staggerIn(index + 1)
            }
            VStack(alignment: .leading, spacing: 6) {
                settingsGroupLabel(L("系统"))
                settingsSystemCard
            }
            .staggerIn(SettingsPage.groups.count + 1)
        }
    }

    /// 目录里每组上面的小组名（系统设置的写法）。
    func settingsGroupLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: Theme.fontSize(10), weight: .semibold))
            .foregroundStyle(Theme.tTertiary)
            .padding(.horizontal, 6)
            .padding(.top, 6)
    }

    var skinSummaryName: String {
        let choice = SkinChoice.overrideForShot ?? skinChoice
        if choice == SkinChoice.rotate { return L("每日轮换（七曜）") }
        return PanelSkin(rawValue: choice).map { $0.name } ?? L("每日轮换（七曜）")
    }

    func settingsSummary(_ page: SettingsPage) -> String {
        switch page {
        case .appearance:
            return L("皮肤：%@", skinSummaryName) + " · " + L("字体、动效、自动收起")
        case .menubar:
            return L("动态显示、空闲样式、额度提醒、参与的窗口")
        case .aiTools:
            return L("%@ 个在用", aiToolGroups.inUse.count)
        case .privacy:
            let on = privacyNetworkItems.filter(\.on).count
            return on == 0 ? L("工具的联网查询都关着") : L("%@ 项联网查询开着", on)
        case .sync:
            return (store.syncEnabled ? L("已启用") : L("未启用")) + " · " + L("含添加设备与远程采集")
        case .data:
            return L("账本备份与恢复、价格表、诊断")
        }
    }

    /// 目录行摘要后面的橙色提醒：AI 工具里有几个打开了但还没授权 / 没配置。
    func settingsWarning(_ page: SettingsPage) -> String? {
        guard page == .aiTools else { return nil }
        let groups = aiToolGroups
        let n = (groups.inUse + groups.needsSetup).filter { toolManagementStatus($0.id, active: true).warn }.count
        return n == 0 ? nil : L("%@ 个待处理", n)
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

    func settingsSubpageBody(_ page: SettingsPage) -> AnyView {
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
        case .aiTools:
            return AnyView(settingsAIToolsPage)
        case .privacy:
            return AnyView(settingsPrivacyPage)
        case .sync:
            return AnyView(VStack(alignment: .leading, spacing: 14) {
                settingsSyncSection.staggerIn(1)
                if !store.syncEnabled { settingsRemoteHintSection.staggerIn(2) }
            })
        case .data:
            return AnyView(VStack(alignment: .leading, spacing: 14) {
                settingsDataProtectionSection.staggerIn(1)
                settingsPricingSection.staggerIn(2)
                settingsDiagnosticsSection.staggerIn(3)
                if let report = UpstreamWatchReport.load() { settingsUpstreamSection(report).staggerIn(4) }
            })
        }
    }

    /// 深链：从别的页直接跳到某个设置子页的某一行（展开它、滚过去、闪一下）。`row` 为 nil 只进子页。
    func openSettings(_ page: SettingsPage?, row: String? = nil) {
        go(to: .settings) { settingsPage = page }
        guard let row else { return }
        settingsOpen.insert(row)
        if row.hasPrefix("ai-"), aiToolGroups.rest.contains(where: { "ai-\($0.id)" == row }) {
            settingsOpen.insert("inactiveTools")
        }
        // 等子页搭好再滚动和闪：切页动画 0.3 秒左右。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { settingsFlashKey = row }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if settingsFlashKey == row { settingsFlashKey = nil }
        }
    }

    // MARK: 菜单栏与提醒：「哪些窗口参与」一张表

    /// 提醒窗口的开关：和原来「提醒哪些窗口」那组胶囊是同一份存储（QuotaAlertCoordinator.windowsKey），副作用一样。
    func quotaAlertWindowBinding(_ key: String) -> Binding<Bool> {
        Binding(
            get: { store.quotaAlerts.settings.windows.contains(key) },
            set: { enabled in
                var windows = store.quotaAlerts.settings.windows
                if enabled { windows.insert(key) } else { windows.remove(key) }
                UserDefaults.standard.set(Array(windows).sorted(), forKey: QuotaAlertCoordinator.windowsKey)
                store.quotaAlerts.resetBaselines()
                store.notifyDynamicSettingsChanged()
            })
    }

    /// 窗口 → 提醒用的键（和 QuotaAlertCoordinator 里一致）。
    func alertKey(_ source: MenuBarQuotaSource) -> String {
        switch source {
        case .claude5h: return "claude:5h"
        case .claudeWeek: return "claude:week"
        case .claudeFable: return "claude:fable"
        case .codex5h: return "codex:5h"
        case .codexWeek: return "codex:week"
        case .kimi5h: return "kimicode:5h"
        case .kimiSubscription: return "kimicode:subscription"
        case .grok: return "grok:quota"
        case .antigravityGemini5h: return "antigravity:gemini-5h"
        case .antigravityGeminiWeek: return "antigravity:gemini-week"
        case .antigravityClaudeGPT5h: return "antigravity:claude-gpt-5h"
        case .antigravityClaudeGPTWeek: return "antigravity:claude-gpt-week"
        case .antigravityArgonWeek: return "antigravity:argon-week"
        }
    }

    /// 窗口表按工具分组：工具一行（勾「换图标」，按工具算），它的额度窗口各一行（勾「空闲显示」「快用完」）。
    var menuBarWindowGroups: [(tool: ActivityTool, sources: [MenuBarQuotaSource])] {
        let available = Set(MenuBarQuotaSource.settingsSources(in: store.usage))
        return ActivityTool.all.map { tool in
            (tool, MenuBarQuotaSource.allCases.filter { $0.tool == tool && available.contains($0) })
        }
    }

    func windowTableHead(_ text: String) -> some View {
        Text(text)
            .font(.system(size: Theme.fontSize(9), weight: .medium))
            .foregroundStyle(Theme.tSecondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(width: 58)
    }

    func windowTableCheck(_ binding: Binding<Bool>?, tint: Color, enabled: Bool, why: String? = nil) -> some View {
        Group {
            if let binding {
                TableCheck(isOn: binding, tint: tint, enabled: enabled)
                    .help(enabled ? "" : (why ?? ""))
            } else { Color.clear.frame(width: 34, height: 26) }
        }
        .frame(width: 58)
    }

    /// 三份清单（菜单栏「参与的工具」、空闲「额度来源」、提醒「提醒哪些窗口」）合成的一张表。
    /// 每一格绑定原来那份清单里的同一个设置；颜色按工具色的深浅（WindowTier），同一工具的窗口从短到长依次变浅。
    var settingsMenuBarWindowsSection: some View {
        settingsSection("tablecells", L("哪些窗口参与")) {
            HStack(spacing: 0) {
                Text(L("工具 / 窗口"))
                    .font(.system(size: Theme.fontSize(9), weight: .medium))
                    .foregroundStyle(Theme.tSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                windowTableHead(L("换图标"))
                windowTableHead(L("空闲显示"))
                windowTableHead(L("提醒"))
            }
            ForEach(menuBarWindowGroups, id: \.tool) { group in
                let tint = Color(nsColor: group.tool.nsColor)
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        HStack(spacing: 6) {
                            Circle().fill(tint).frame(width: 7, height: 7)
                            Text(group.tool.shortName)
                                .font(.system(size: Theme.fontSize(11.5), weight: .medium))
                                .foregroundStyle(Theme.tPrimary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        windowTableCheck(dynamicToolBinding(group.tool), tint: tint, enabled: menuBarDynamic,
                                         why: L("先打开上面的「动态显示」"))
                        windowTableCheck(nil, tint: .clear, enabled: false)
                        windowTableCheck(nil, tint: .clear, enabled: false)
                    }
                    ForEach(Array(group.sources.enumerated()), id: \.element) { index, source in
                        let shade = tint.opacity(WindowTier.opacity(index))
                        HStack(spacing: 0) {
                            HStack(spacing: 6) {
                                Circle().fill(shade).frame(width: 5, height: 5)
                                Text(source.windowLabel)
                                    .font(.system(size: Theme.fontSize(10.5)))
                                    .foregroundStyle(Theme.tSecondary)
                                    .lineLimit(1)
                            }
                            .padding(.leading, 14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            windowTableCheck(nil, tint: .clear, enabled: false)
                            windowTableCheck(menuBarQuotaBinding(source), tint: shade, enabled: true)
                            windowTableCheck(quotaAlertWindowBinding(alertKey(source)), tint: shade, enabled: quotaAlertsEnabled,
                                             why: L("先打开上面的「启用系统通知」"))
                        }
                        .frame(height: 24)
                    }
                }
                .overlay(alignment: .top) { settingsRowRule }
            }
        }
    }

    // MARK: AI 工具

    /// 「在用」（有本地数据）/「要登录或填密钥才有数据」/ 其余（没检测到本地数据，折叠）。
    var aiToolGroups: (inUse: [SettingsCardSwitch], needsSetup: [SettingsCardSwitch], rest: [SettingsCardSwitch]) {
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
        let has = { (id: String) in activeIDs?.contains(id) ?? true }
        return (switches.filter { has($0.id) },
                switches.filter { !has($0.id) && Self.setupToolIDs.contains($0.id) },
                switches.filter { !has($0.id) && !Self.setupToolIDs.contains($0.id) })
    }

    /// 要授权、填密钥或开查询才有数据的工具：没有本地数据也直接列出来，不收进「其余」。
    static let setupToolIDs: Set<String> = ["cursor", "zed", "sub2api", "zai", "qwenwork", "minimax", "grok",
                                             "grok-bot", "doubaowork"]

    /// 一个工具现在的状态：文字 + 是不是要用户处理（橙色）。
    func toolManagementStatus(_ id: String, active: Bool) -> (text: String, warn: Bool) {
        let u = store.usage
        switch id {
        case "claude":
            if let n = u?.claude.accounts?.count, n >= 2 { return (L("%@ 个账号", n), false) }
        case "zed":
            if showZed, u?.zed.available != true { return (L("没授权"), true) }
        case "cursor":
            if showCursor, u?.cursor.available != true { return (L("没读到额度"), true) }
            if !showCursor { return (L("复用 Cursor.app 的登录信息，无需设置"), false) }
        case "grok-bot":
            if showGrokBot, grokBotQuotaEnabled, !(u?.grokBot.quota.available ?? false) { return (L("没授权"), true) }
        case "sub2api":
            if showSub2API, !sub2APIKeyStored { return (L("没配置"), true) }
        case "zai":
            if showZai, !zaiKeyStored { return (L("没配置"), true) }
        case "minimax":
            if showMiniMax, !miniMaxKeyStored { return (active ? L("有数据 · 额度没配置") : L("没配置"), true) }
        case "opencode":
            if openCodeGoQuotaEnabled, let quota = u?.opencode.quota, !quota.available {
                return (quota.status == "missing_key" ? L("Go 额度 · 没读到登录") : L("Go 额度 · 查询失败"), true)
            }
        case "doubaowork":
            if doubaoWorkQuotaEnabled, u?.doubaoWork.quota?.status == "login_required" { return (L("登录已过期"), true) }
        default: break
        }
        return (active ? L("有数据") : L("没检测到本地数据"), false)
    }

    /// 这个工具有没有正开着的联网查询（行尾的「联网」标签；和「隐私与网络」的一览同一套判断）。
    func toolNetworkOn(_ id: String) -> Bool {
        privacyNetworkItems.contains { $0.tool == id && $0.on }
    }

    /// AI 工具的一行：色点 + 名称 + 状态 +（联网）+「显示在总览」开关 + 有二级设置时的箭头。
    func aiToolRow(_ item: SettingsCardSwitch, active: Bool) -> some View {
        let st = toolManagementStatus(item.id, active: active)
        let detail = aiToolDetail(item.id)
        return settingsDisclosureRow(
            "ai-\(item.id)", title: item.label, summary: st.text, summaryWarn: st.warn, tint: item.tint,
            badge: toolNetworkOn(item.id) ? (L("联网"), Theme.accent) : nil,
            expandable: detail != nil, child: true,
            trailing: { settingsQuotaSwitch(item.binding) },
            detail: { detail ?? AnyView(EmptyView()) })
    }

    var settingsAIToolsPage: some View {
        let groups = aiToolGroups
        let shownCount = settingsCardSwitches.filter { $0.binding.wrappedValue }.count
        return withCardToggleEffects(VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("在用")); Spacer(); Text(L("显示在总览"))
            }
            .font(.system(size: Theme.fontSize(9.5)))
            .foregroundStyle(Theme.tTertiary)
            .padding(.horizontal, 6)
            .staggerIn(1)
            settingsCardContainer {
                ForEach(groups.inUse, id: \.id) { aiToolRow($0, active: true) }
            }
            .staggerIn(1)
            if !groups.needsSetup.isEmpty {
                Text(L("要授权或配置才有数据"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .padding(.horizontal, 6)
                    .padding(.top, 6)
                    .staggerIn(2)
                settingsCardContainer {
                    ForEach(groups.needsSetup, id: \.id) { aiToolRow($0, active: false) }
                }
                .staggerIn(2)
            }
            if !groups.rest.isEmpty {
                settingsCardContainer {
                    settingsDisclosureRow("inactiveTools", title: L("其余 %@ 个", groups.rest.count),
                                          summary: L("没检测到本地数据")) {
                        VStack(spacing: 0) {
                            ForEach(groups.rest, id: \.id) { aiToolRow($0, active: false) }
                        }
                    }
                }
                .padding(.top, 6)
                .staggerIn(3)
            }
            Text("\(shownCount) / \(settingsCardSwitches.count)")
                .font(.num(Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tTertiary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, 6)
        })
    }

    /// 四家共用的「额外重置提醒」开关（AIHOT 公开公告，2026-12-01 起从 Codex 扩到四家）。
    func resetAnnouncementToggle(_ source: ResetSource, isOn: Binding<Bool>) -> some View {
        settingsChildToggle(L("额外重置提醒"), isOn: isOn,
                            note: L("默认开启，可随时关闭。每 10 分钟从 AIHOT 获取 %@ 的公开重置公告，不发送登录凭据或用量。有消息时显示在标题栏和工具卡里；预计时间仅供参考，个人额度以 %@ 为准。",
                                    source.productName, source.productName))
    }

    /// 每个工具的二级设置（原「额度查询与授权」「隐私与网络」里属于这个工具的那些）；没有二级设置的返回 nil。
    func aiToolDetail(_ id: String) -> AnyView? {
        switch id {
        case "claude":
            return AnyView(VStack(alignment: .leading, spacing: 6) {
                resetAnnouncementToggle(.claude, isOn: $claudeResetAnnouncementsEnabled)
                settingsChildNote(L("多账号、自动唤醒、会话同步和账号编号都在「账号」页的 Claude 卡里。"))
                settingsChildButton(icon: "person.2", title: L("去账号页")) {
                    go(to: .accounts)
                }
            })
        case "codex":
            return AnyView(VStack(alignment: .leading, spacing: 2) {
                settingsChildToggle(L("实时额度查询"), isOn: $codexLiveQuotaEnabled,
                                    note: L("默认开启，可随时关闭。用 Codex 登录凭据向 chatgpt.com 只读查询最新额度和重置卡；关闭后额度只从 Codex 本地会话日志里读，可能落后于实际。"))
                settingsChildToggle(L("订阅到期日查询"), isOn: $codexSubscriptionLookupEnabled,
                                    note: L("默认开启，可随时关闭。登录令牌里的到期日续费后不会更新，开启后在日期过期时向 chatgpt.com 核实一次真实到期日（用 Codex 登录凭据，只读，结果缓存，失败 30 分钟内不重试）。"))
                resetAnnouncementToggle(.codex, isOn: $codexResetAnnouncementsEnabled)
                settingsChildButton(icon: "person.2", title: L("账号与订阅在「账号」页")) {
                    go(to: .accounts)
                }
                .padding(.top, 4)
            })
        case "gemini":
            return AnyView(resetAnnouncementToggle(.antigravity, isOn: $antigravityResetAnnouncementsEnabled))
        case "grok":
            return AnyView(settingsChildToggle(L("实时额度查询"), isOn: $grokLiveQuotaEnabled,
                                               note: L("默认只读本机日志，不联网。开启后用本地登录凭据请求账单接口，拿到最新剩余额度。")))
        case "grok-bot":
            return AnyView(VStack(alignment: .leading, spacing: 4) {
                resetAnnouncementToggle(.grokBot, isOn: $grokBotResetAnnouncementsEnabled)
                settingsChildToggle(L("额度查询"), isOn: $grokBotQuotaEnabled,
                                    note: L("开启后使用 Grok Bot 自身登录态查询官方额度和 Token，并按 5 分钟缓存。已有授权会保留；未授权或授权失效时后台静默停止。系统授权窗口仅在主动点击授权时显示，登录 Token 仅在助手进程内存中使用。"))
                if grokBotQuotaEnabled {
                    HStack(spacing: 8) {
                        settingsChildButton(icon: "key.fill",
                                            title: grokBotAuthorizing ? L("等待授权…") : L("授权 Grok Bot")) {
                            authorizeGrokBotQuota()
                        }
                        .disabled(grokBotAuthorizing)
                        if grokBotAuthorizing { ProgressView().controlSize(.mini) }
                        if !grokBotAuthorizationResult.isEmpty {
                            settingsChildNote(grokBotAuthorizationResult).lineLimit(2)
                        }
                    }
                }
            })
        case "doubaowork":
            return AnyView(VStack(alignment: .leading, spacing: 4) {
                settingsChildToggle(L("额度查询"), isOn: $doubaoWorkQuotaEnabled,
                                    note: L("首次连接时登录豆包官网，登录状态在 Tokei 中保留。之后每 5 分钟静默刷新额度；登录失效时不会自动弹窗。关闭后停止查询，保留登录状态。"))
                if doubaoWorkQuotaEnabled, let status = doubaoQuotaStatusLine {
                    settingsChildNote(status.text, warn: status.warning)
                }
                settingsChildNote(L("额度连接为试验功能，登录兼容性仍在验证。"))
                settingsChildButton(icon: "person.crop.circle", title: doubaoConnectTitle) {
                    DoubaoWorkQuotaBridge.shared.connect()
                }
            })
        case "opencode":
            return AnyView(settingsChildToggle(L("Go / Go Plus 额度查询"), isOn: $openCodeGoQuotaEnabled,
                                               note: L("默认关闭。开启后自动使用 OpenCode 的登录态或它已配置的 Go 密钥，向 OpenCode 官方额度接口查询 5 小时、周和月额度；Tokei 不保存密钥，额度只留在本机。")))
        case "qwenwork":
            return AnyView(settingsChildToggle(L("额度查询"), isOn: $qwenWorkQuotaEnabled,
                                               note: L("默认关闭。开启后只连接千问办公桌面端在本机 127.0.0.1 提供的受保护接口，不读取或保存登录凭据；需保持其已登录并运行。"))
                .tip(L("千问办公可能随之向官方服务刷新额度。")))
        case "zed":
            return AnyView(VStack(alignment: .leading, spacing: 6) {
                settingsChildNote(L("首次使用要允许 Tokei 读取 Zed 存在钥匙串里的登录信息；Tokei 不保存它。"))
                if showZed {
                    HStack(spacing: 8) {
                        settingsChildButton(icon: "key.fill", title: zedAuthorizing ? L("等待授权…") : L("授权 Zed")) {
                            authorizeZedQuota()
                        }
                        .disabled(zedAuthorizing)
                        if zedAuthorizing { ProgressView().controlSize(.mini) }
                        if !zedAuthorizationResult.isEmpty {
                            settingsChildNote(zedAuthorizationResult).lineLimit(2)
                        }
                    }
                } else {
                    settingsChildNote(L("先打开上面的「显示在总览」开关。"))
                }
            })
        case "sub2api":
            return AnyView(VStack(alignment: .leading, spacing: 6) {
                providerSettingsField(label: "Base URL", placeholder: "https://api.example.com", text: $sub2APIBaseURL)
                providerSettingsField(label: "API Key",
                                      placeholder: sub2APIKeyStored ? L("已保存，留空不修改") : "Group API Key",
                                      text: $sub2APIKey, secure: true)
                providerSaveRow("sub2api", clear: sub2APIKeyStored ? (L("清除 Sub2API 密钥"), .sub2api) : nil)
            })
        case "zai":
            return AnyView(VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(L("区域"))
                        .font(.system(size: Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                        .frame(width: 52, alignment: .leading)
                    ChoiceSegmented(
                        options: [(id: "global", label: "Global"), (id: "bigmodel-cn", label: "BigModel CN")],
                        selection: $zaiRegion)
                }
                providerSettingsField(label: "API Key",
                                      placeholder: zaiKeyStored ? L("已保存，留空不修改") : "Z_AI_API_KEY",
                                      text: $zaiKey, secure: true)
                providerSaveRow("zai", clear: zaiKeyStored ? (L("清除 z.ai 密钥"), .zai) : nil)
            })
        case "minimax":
            return AnyView(VStack(alignment: .leading, spacing: 6) {
                settingsChildNote(L("Token 统计读本机数据，无需配置。填入 Token Plan 的 Key（sk-cp-…）后才会联网查询 5 小时与周额度；中国区与国际区自动识别。"))
                providerSettingsField(label: "API Key",
                                      placeholder: miniMaxKeyStored ? L("已保存，留空不修改") : "Token Plan Key",
                                      text: $miniMaxKey, secure: true)
                providerSaveRow("minimax", clear: miniMaxKeyStored ? (L("清除 MiniMax 密钥"), .minimax) : nil)
            })
        default:
            return nil
        }
    }

    /// 二级设置里的按钮：比一级的小一号。
    func settingsChildButton(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: Theme.fontSize(8.5)))
                Text(title).font(.system(size: Theme.fontSize(9.5), weight: .medium))
            }
            .foregroundStyle(Theme.tPrimary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.controlFill))
        }
        .buttonStyle(.plain)
    }

    /// 密钥框下面那一行：「保存」（三家共用同一个保存逻辑，存哪一家都会把三家的输入一起存）+ 清除 + 结果。
    func providerSaveRow(_ tool: String, clear: (title: String, token: ProviderSecret)?) -> some View {
        HStack(spacing: 8) {
            settingsChildButton(icon: "checkmark.circle", title: L("保存")) {
                providerSettingsResultTool = tool
                saveProviderSettings()
            }
            if let clear {
                settingsChildButton(icon: "trash", title: clear.title) {
                    providerSettingsResultTool = tool
                    clearProviderToken(clear.token)
                }
            }
            Spacer(minLength: 0)
            if !providerSettingsResult.isEmpty, providerSettingsResultTool == tool {
                Text(providerSettingsResult)
                    .font(.system(size: Theme.fontSize(9)))
                    .foregroundStyle(providerSettingsResult == L("已保存") ? Color.green : Color.orange)
            }
        }
    }

    // MARK: 隐私与网络

    /// 联网一览里的一项：哪个工具的什么查询、连到哪、现在开没开。开关本身在 AI 工具页那个工具的行里。
    struct PrivacyNetworkItem {
        var tool: String
        var title: String
        var host: String
        var on: Bool
    }

    var privacyNetworkItems: [PrivacyNetworkItem] {
        [
            .init(tool: "tokei-news", title: L("Tokei · 资讯"), host: L("aihot.news · 公开资讯，不带登录信息"),
                  on: aihotNewsEnabled),
            .init(tool: "codex", title: L("Codex · 实时额度"), host: L("chatgpt.com · 用 Codex 的登录信息"),
                  on: showCodex && codexLiveQuotaEnabled),
            .init(tool: "codex", title: L("Codex · 订阅到期日"), host: L("chatgpt.com · 用 Codex 的登录信息"),
                  on: showCodex && codexSubscriptionLookupEnabled),
            .init(tool: "codex", title: L("Codex · 额外重置提醒"), host: L("aihot.news · 公开公告，不带登录信息"),
                  on: showsResetAnnouncements(.codex)),
            .init(tool: "gemini", title: L("Gemini · 额外重置提醒"), host: L("aihot.news · Antigravity 公开公告，不带登录信息"),
                  on: showsResetAnnouncements(.antigravity)),
            .init(tool: "claude", title: L("Claude · 额外重置提醒"), host: L("aihot.news · 公开公告，不带登录信息"),
                  on: showsResetAnnouncements(.claude)),
            .init(tool: "grok", title: L("Grok · 实时额度"), host: L("grok.com · 用本机的登录信息"),
                  on: grokLiveQuotaEnabled),
            .init(tool: "grok-bot", title: L("Grok Bot · 额度"), host: L("Grok Bot 官方接口 · 用它自己的登录信息"),
                  on: grokBotQuotaEnabled),
            .init(tool: "grok-bot", title: L("Grok Bot · 额外重置提醒"), host: L("aihot.news · 公开公告，不带登录信息"),
                  on: showsResetAnnouncements(.grokBot)),
            .init(tool: "doubaowork", title: L("Doubao Work · 额度"), host: L("豆包官网 · 登录信息保存在 Tokei"),
                  on: doubaoWorkQuotaEnabled),
            .init(tool: "opencode", title: L("OpenCode · Go 额度"), host: L("opencode.ai · 用 OpenCode 的登录信息"),
                  on: openCodeGoQuotaEnabled),
            .init(tool: "qwenwork", title: L("千问办公 · 额度"), host: L("只连本机 127.0.0.1；千问办公可能随之向官方刷新"),
                  on: qwenWorkQuotaEnabled),
            .init(tool: "cursor", title: L("Cursor · 额度"), host: L("cursor.com · 复用 Cursor.app 的登录信息"),
                  on: showCursor),
            .init(tool: "zed", title: L("Zed · 额度"), host: L("zed.dev · 读 Zed 存在钥匙串里的登录信息"),
                  on: showZed),
            .init(tool: "sub2api", title: L("Sub2API · 额度"), host: L("你填的 Base URL · 用你保存的密钥"),
                  on: showSub2API && sub2APIKeyStored),
            .init(tool: "zai", title: L("z.ai · 额度"), host: L("z.ai / BigModel · 用你保存的密钥"),
                  on: showZai && zaiKeyStored),
            .init(tool: "minimax", title: L("MiniMax · 额度"), host: L("MiniMax · 用你保存的密钥"),
                  on: showMiniMax && miniMaxKeyStored),
        ]
    }

    var settingsPrivacyPage: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsSection("lock.shield", L("Tokei 自己")) {
                settingsToggleRow(L("模型价格自动核对"), isOn: $autoPricingEnabled)
                settingsRowCaption(L("默认开启，可随时关闭。今天用到价格表里没有的模型时，从 OpenRouter 和 OpenAI 官网的公开价目核对价格，不发送用量或凭据；关闭后只用内置价格表。"))
                settingsToggleRow(L("资讯（AIHOT 热点与日报）"), isOn: $aihotNewsEnabled)
                settingsRowCaption(L("默认开启，可随时关闭。底栏「资讯」页从 aihot.news 读公开的热点榜和日报，只在打开这一页时联网，不带任何登录信息或用量；关闭后底栏不再显示「资讯」。"))
                settingsValueRow(L("检查更新")) {
                    Text(L("每小时"))
                        .font(.system(size: Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.tSecondary)
                }
                settingsRowCaption(L("查 GitHub 发布页有没有新版本；点升级才会下载安装。"))
            }
            .staggerIn(1)
            settingsSection("network", L("联网查询")) {
                settingsRowCaption(L("资讯开关在上方；工具开关在「AI 工具」各自那一行。"))
                ForEach(Array(privacyNetworkItems.enumerated()), id: \.offset) { _, item in
                    privacyLinkRow(title: item.title, detail: item.host, on: item.on, action: item.tool == "tokei-news" ? nil : {
                        openSettings(.aiTools, row: "ai-\(item.tool)")
                    })
                }
                privacyLinkRow(title: L("Kimi · 实时额度"),
                               detail: L("kimi.com · 界面里还不能关（环境变量 TOKEI_KIMI_LIVE_QUOTA=0 可关）"),
                               on: ProcessInfo.processInfo.environment["TOKEI_KIMI_LIVE_QUOTA"] != "0", action: nil)
            }
            .staggerIn(2)
            settingsSection("arrow.triangle.2.circlepath", L("多设备同步")) {
                privacyLinkRow(title: L("私有 Git 仓库"), detail: L("启用后才联网同步；不带账号身份信息"),
                               on: store.syncEnabled, onText: L("已启用"), offText: L("未启用")) {
                    withAnimation(Motion.page) { settingsPage = .sync }
                }
            }
            .staggerIn(3)
        }
    }

    /// 联网一览的一行：标题 + 连到哪 + 开 / 关 + 箭头（能跳时）。
    /// 上游动态：一行，点了用默认程序打开最新的周报。只有本机有周报时才出现（见 UpstreamWatchReport）。
    func settingsUpstreamSection(_ report: UpstreamWatchReport) -> some View {
        let status = report.status
        let tint: Color = status.highlighted ? .orange : Theme.tTertiary
        return settingsSection("arrow.triangle.branch", L("上游动态")) {
            Button { NSWorkspace.shared.open(report.latestURL) } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L("最新报告 · %@", UpstreamWatchReport.shortDate(report.reportDate)))
                            .font(.system(size: Theme.fontSize(11.5))).foregroundStyle(Theme.tPrimary)
                        Text(L("每周一自动查看 · 共 %@ 份 · 只在这台电脑上", report.reportCount))
                            .font(.system(size: Theme.fontSize(9.5))).foregroundStyle(Theme.tTertiary)
                    }
                    Spacer(minLength: 6)
                    Text(status.text)
                        .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 7).padding(.vertical, 1.5)
                        .background(Capsule().fill(tint.opacity(0.15)))
                    Image(systemName: "chevron.right")
                        .font(.system(size: Theme.fontSize(9), weight: .semibold))
                        .foregroundStyle(Theme.tTertiary)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .overlay(alignment: .top) { settingsRowRule }
            }
            .buttonStyle(DisclosureHeaderStyle(bleed: 6, inset: 2))
        }
    }

    func privacyLinkRow(title: String, detail: String, on: Bool, onText: String? = nil, offText: String? = nil,
                        action: (() -> Void)?) -> some View {
        let label = HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: Theme.fontSize(11.5))).foregroundStyle(Theme.tPrimary)
                Text(detail).font(.system(size: Theme.fontSize(9.5))).foregroundStyle(Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Text(on ? (onText ?? L("开")) : (offText ?? L("关")))
                .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                .foregroundStyle(on ? Theme.okGreen : Theme.tTertiary)
                .padding(.horizontal, 7).padding(.vertical, 1.5)
                .background(Capsule().fill((on ? Theme.okGreen : Theme.tTertiary).opacity(0.15)))
            if action != nil {
                Image(systemName: "chevron.right")
                    .font(.system(size: Theme.fontSize(9), weight: .semibold))
                    .foregroundStyle(Theme.tTertiary)
            } else {
                Color.clear.frame(width: Self.childChevronWidth - 4, height: 1)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .overlay(alignment: .top) { settingsRowRule }
        return Group {
            if let action {
                Button(action: action) { label }.buttonStyle(DisclosureHeaderStyle(bleed: 6, inset: 2))
            } else {
                label
            }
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

/// 上下按内容边界裁、左右多放出 `bleed` 的裁切形状（设置卡片用，见 settingsCardContainer）。
struct VerticalOnlyClip: Shape {
    var bleed: CGFloat
    func path(in rect: CGRect) -> Path { Path(rect.insetBy(dx: -bleed, dy: 0)) }
}
