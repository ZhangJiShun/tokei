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

    var updateSubtitle: String {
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
    var settingsCardSwitches: [(id: String, label: String, tint: Color, binding: Binding<Bool>)] {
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

    func settingsQuotaSwitch(_ isOn: Binding<Bool>) -> some View {
        Toggle("", isOn: isOn)
            .toggleStyle(PanelSwitchStyle(compact: true))
            .labelsHidden()
            .fixedSize()
    }

    func settingsQuotaNote(_ text: String) -> some View {
        Text(text)
            .font(.system(size: Theme.fontSize(9.5)))
            .foregroundStyle(Theme.tSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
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


    var settingsAutoWakeSection: some View {
        SettingsAutoWakeSectionView()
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
            if doubaoWorkQuotaEnabled, let status = doubaoQuotaStatusLine {
                Text(status.text)
                    .font(.num(Theme.fontSize(9.5)))
                    .foregroundStyle(status.warning ? Theme.staleAmber : Theme.tSecondary)
            }
            Text(L("额度连接为试验功能，登录兼容性仍在验证。"))
                .font(.system(size: Theme.fontSize(8.5)))
                .foregroundStyle(Theme.tTertiary)
            settingsActionButton(icon: "person.crop.circle", title: doubaoConnectTitle) {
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
    static func settingsTileColor(_ icon: String) -> Color {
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
            .clipped()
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

    /// 标签在左、控件在右的一行（语言、字体大小、信息、间隔…）。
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
        .overlay(alignment: .top) { Self.settingsRowRule }
    }

    func settingsToggleOpen(_ key: String) {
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

    var skinSummaryName: String {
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
    func quotaAlertWindowBinding(_ key: String) -> Binding<Bool> {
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
        }
    }

    /// 每个窗口所属的工具；表里「用它时换图标」按工具勾，只在这个工具的第一行出现。
    func activityTool(forFirstRow source: MenuBarQuotaSource) -> ActivityTool? {
        switch source {
        case .claude5h: return .claude
        case .codex5h: return .codex
        case .kimi5h: return .kimicode
        case .grok: return .grok
        case .antigravityGemini5h: return .antigravity
        default: return nil
        }
    }

    func windowTableHead(_ text: String) -> some View {
        Text(text)
            .font(.system(size: Theme.fontSize(9), weight: .medium))
            .foregroundStyle(Theme.tSecondary)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 58)
    }

    func windowTableCheck(_ binding: Binding<Bool>?, tint: Color, enabled: Bool) -> some View {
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
    func toolManagementStatus(_ id: String, active: Bool) -> (text: String, warn: Bool) {
        let u = store.usage
        switch id {
        case "claude":
            if let n = u?.claude.accounts?.count, n >= 2 { return (L("%@ 个账号", n), false) }
        case "zed":
            if showZed, u?.zed.available != true { return (L("没授权"), true) }
        case "cursor":
            if showCursor, u?.cursor.available != true { return (L("没读到额度"), true) }
        case "grok-bot":
            if showGrokBot, grokBotQuotaEnabled, !(u?.grokBot.quota.available ?? false) { return (L("没授权"), true) }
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

    func toolManagementRow(_ item: (id: String, label: String, tint: Color, binding: Binding<Bool>),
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

struct SettingsAutoWakeSectionView: View {
    @ObservedObject private var manager = AutoWakeManager.shared

    var body: some View {
        PanelView.settingsSection("clock.arrow.circlepath", L("自动唤醒")) {
            Text(L("开关、各账号状态和登录入口在「账号」页的 Claude 卡片里。"))
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let claude = manager.claudePath {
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
        .onAppear {
            manager.refreshClaudePath()
        }
    }
}
