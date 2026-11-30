import AppKit
import SwiftUI
import Combine

/// 菜单栏状态项相关的时间常数。集中放这里，注释里引用名字而不是写死数字。
/// （「停手多久恢复」是用户设置，见 `DynamicMenuBarSettings.hold`；粘滞 `ToolActivityTracker.stickiness`。）
private enum StatusTiming {
    /// 常驻 tick 的间隔：只用来调度刷新和核对目录，不直接重画菜单栏。
    static let tick: TimeInterval = 2
    /// 真正去核对会话目录的最小间隔（比如刚装了 Kimi，会话目录后来才出现）。
    static let rootCheckInterval: TimeInterval = 60
    /// 同一个工具、同一个正在显示的状态下，两次日志事件间隔小于它就不重画。
    static let sameToolRedrawThrottle: TimeInterval = 5
    /// 到期定时器比理论时刻晚一点触发，避免卡在边界上再画一次旧的。
    static let expirySlack: TimeInterval = 0.3
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = Store()
    let panelLayout = PanelLayoutContext()
    var statusItem: NSStatusItem!
    var panelController: PanelController!
    /// 「正在用哪个工具」：文件事件 + token 增量两路信号，见 ToolActivity.swift。
    var activityTracker = ToolActivityTracker()
    let activityWatcher = ActivityWatcher()
    /// Claude 桌面版换号：看到新组织 ID 的请求就立刻刷新（见 ClaudeCacheWatcher.swift）。
    let claudeCacheWatcher = ClaudeCacheWatcher()
    private var activityExpiryTimer: Timer?
    private var lastActivityRootCheck = Date.distantPast
    private let dynamicSettingsLock = NSLock()
    private var dynamicSettingsCache: DynamicMenuBarSettings?
    private var dynamicSettingsLoadedAt = Date.distantPast
    private var defaultsObserver: NSObjectProtocol?
    /// 打开面板量尺寸的缓存：条件都没变就复用上次的结果，见 `measuredPanelSize`。
    private var measuredSizeCache: (key: String, defaults: NSDictionary, size: CGSize, at: Date)?
    /// 菜单栏项的悬停卡片（代替系统提示）。
    let hoverCard = StatusHoverCardController()
    /// 面板背景动画层跟着皮肤、面板可见、「背景动效」开关走。
    private var backdropSubscriptions: Set<AnyCancellable> = []
    /// 上一次写给辅助功能的文字：没变就不重设（重设会让系统白做一遍工作）。
    private var lastAccessibilityLabel = ""
    private var lastPresentationKey = ""
    /// 同一种布局内的最大宽度。内容变短（100%→99%）时宽度不回缩，菜单栏里别的图标就不会跟着左右抖。
    private var statusWidthLayout = ""
    private var statusWidthFloor: CGFloat = 0
    /// 每次右键现建，跟随当前界面语言。
    var statusMenu: NSMenu {
        let menu = NSMenu()
        let quitItem = NSMenuItem(title: L("退出"), action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        return menu
    }
    var timer: Timer?
    /// 面板开着时用户正盯着看，30 秒一刷；关着时最近在用工具也是 30 秒（菜单栏和悬停卡片要及时），
    /// 不知道用没用时 2 分钟。各 AI 工具 15 分钟都没动静，再放慢到 5 分钟。每一轮都要拉起一次 Python、耗 1 秒左右 CPU，能少就少。
    /// 面板开着 30 秒一刷（会话日志没动静时放慢到 60 秒），节奏决策见 RefreshPolicy.swift。
    /// 距上次刷新开始以来收到过会话日志文件事件的时刻，用来判断「有没有变化」。
    var lastActivityEventAt = Date.distantPast
    /// 锁屏、屏幕睡眠、屏保、系统睡眠期间不刷新；原因各记一条，全部解除才恢复。
    private var refreshPauseReasons: Set<String> = []
    /// 锁屏/睡眠、切桌面、屏幕变化这些系统通知的观察者，跟 App 同生命周期。
    private var systemObservers: [(NotificationCenter, NSObjectProtocol)] = []
    var globalMouseMonitor: Any?
    weak var panelAnchorButton: NSStatusBarButton?
    private var anchorWindowObservers: [NSObjectProtocol] = []


    /// 把当前皮肤和「该不该动」交给面板的背景动画层。`@Published` 的 sink 在值写入之前回调，所以新值由参数带进来。
    private func updatePanelBackdrop(skin: PanelSkin? = nil, visible: Bool? = nil) {
        guard let backdrop = (panelController?.window.contentView as? PanelContainerView)?.backdrop else { return }
        // 先标记可见（会同步补上隐藏期间错过的重建），再换皮肤、定动不动。
        backdrop.isPanelVisible = visible ?? store.popoverVisible
        backdrop.skin = skin ?? store.skin
        let motion = (UserDefaults.standard.object(forKey: "panelBackdropMotion") as? Bool) ?? true
        backdrop.animating = (visible ?? store.popoverVisible) && motion
    }

    /// `~/.tokei` 里有账号邮箱、额度缓存、自动唤醒用的 Claude 配置目录等，只该本人能读。
    /// 里面有些文件和子目录是别的程序按 0644/0755 建的，逐个改不完，直接把目录本身收紧到 0700，
    /// 同一台电脑上的其他用户就进不了这个目录。离屏截图不碰真实目录。
    static func restrictTokeiDirectory() {
        guard !RenderMode.offscreen else { return }
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tokei").path
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeDirectory,
              let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue,
              mode & 0o077 != 0 else { return }
        try? FileManager.default.setAttributes([.posixPermissions: mode & 0o700], ofItemAtPath: path)
    }

    private func wireStoreCallbacks() {
        store.onHidePanel = { [weak self] in self?.hidePanelForKeyboardLock() }
        store.onStatusNeedsRefresh = { [weak self] in self?.updateStatusTitle() }
        store.onDynamicSettingsChanged = { [weak self] in self?.dynamicSettingsDidChange() }
        store.onLocalUsageObserved = { [weak self] usage in self?.observeToolTotals(usage) }
        store.onQuotaAlertActiveTools = { [weak self] in self?.quotaAlertActiveTools() ?? [] }
        CodexWakeManager.shared.onUsageRefreshNeeded = { [weak self] in self?.store.refreshForExternalChange() }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        Self.restrictTokeiDirectory()
        wireStoreCallbacks()
        store.quotaAlerts.attach()
        MonitorKeyControl.shared.apply()   // 设置里开了「键盘控制外接屏」且有权限时，启动就接管
        store.quotaAlerts.onOpenTool = { [weak self] tool in self?.showQuotaTool(tool) }
        // macOS 26 上用可变宽度初始化时，状态栏项偶发在按钮拿到标题、图标之前就被压没，
        // 进程在跑、菜单栏却看不到图标（issue #8，用户在 26.5 上复现并验证了这套处理）。
        // 先按正方形占位并显式设为可见；拿到内容后 fitStatusItemWidth 再按内容定宽。
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.isVisible = true
        if let b = statusItem.button {
            b.action = #selector(handleStatusItemClick(_:))
            b.target = self
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        if let b = statusItem.button {
            hoverCard.attach(to: b)
        }
        hoverCard.isSuppressed = { [weak self] in self?.panelController.isShown ?? false }
        // 皮肤：启动时按设置和今天星期几定下来；过 0 点（系统发「日期变了」通知）时换到下一套。
        store.refreshSkin()
        NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged, object: nil, queue: .main
        ) { [weak self] _ in self?.store.refreshSkin() }
        // 第一帧就要有数字：先读磁盘上的缓存，再画菜单栏（不然启动时会先画一个「…」）。
        store.primeCachedUsage()
        updateStatusTitle()
        DispatchQueue.main.async { [weak self] in
            self?.statusItem?.isVisible = true
            self?.updateStatusTitle()
        }
        NotificationCenter.default.addObserver(
            forName: L10n.languageDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            // 菜单栏标题与「更新于」这类状态文字是按旧语言写好的，换语言后重来一遍。
            self?.updateStatusTitle()
            self?.store.refresh()
        }

        let host = NSHostingView(rootView: PanelView(
            store: store,
            layout: panelLayout
        ))
        // 页面切换只改变固定画布内部内容，窗口大小不由 SwiftUI 的内容尺寸驱动。
        host.sizingOptions = []
        store.snapshotHost = host
        // 面板此刻是收起的：先关闸，数据变化攒着，打开时再一次性补上（见 StoreGate）。
        store.gate.setOpen(false)
        panelController = PanelController(content: host)
        // 面板背景交给系统动画引擎（SkinLayerView）：换皮肤、面板开 / 关、改「背景动效」开关时同步过去。
        store.$skin.sink { [weak self] skin in self?.updatePanelBackdrop(skin: skin) }.store(in: &backdropSubscriptions)
        store.$popoverVisible.sink { [weak self] visible in self?.updatePanelBackdrop(visible: visible) }.store(in: &backdropSubscriptions)
        // 同步作废动态显示设置的缓存（queue 为 nil：在发通知的线程上立刻执行）。
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.invalidateDynamicSettings() }
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updatePanelBackdrop() }
            .store(in: &backdropSubscriptions)
        panelController.isPinned = { [weak self] in self?.store.panelPinned ?? false }
        panelController.autoCollapseEnabled = {
            (UserDefaults.standard.object(forKey: "panelAutoCollapse") as? Bool) ?? true
        }
        panelController.onVisibilityChange = { [weak self] visible in
            // 打开面板时顺手核对一下今天的皮肤（睡眠跨天、改了系统日期也能对上）。
            if visible { self?.store.refreshSkin() }
            // 外接显示器亮度：每次打开面板直接探测一次。不能只靠视图里的 onChange——面板收起后闸门关着，
            // 视图可能没看到「已收起」，再打开时判断不出变化，探测就不发生，按钮一旦消失就回不来。
            if visible { BrightnessModel.shared.probe() }
            // 先开闸再标记可见（补上隐藏期间错过的更新，首帧就是最新数据）；收起时反过来，
            // 让「已收起」这次变化先传到视图树，再关闸。
            if visible { self?.store.gate.setOpen(true) }
            self?.store.popoverVisible = visible
            if !visible { self?.store.gate.setOpen(false) }
        }
        panelLayout.onPageWidthChange = { [weak self] in
            // 等这一轮视图更新结束再动窗口。
            DispatchQueue.main.async { self?.refitPanelForPage() }
        }

        // 启动时先把 Qoder IDE / Grok / 千问办公额度开关落盘到 config.json,
        // 确保随后的 refresh() 触发的 Python 扫描能读到正确配置。
        PanelView.syncQoderIdeConfigOnLaunch()
        PanelView.syncGrokLiveQuotaConfigOnLaunch()
        PanelView.syncQwenWorkQuotaConfigOnLaunch()
        let doubaoQuotaEnabled = UserDefaults.standard.bool(forKey: DoubaoWorkQuotaBridge.defaultsKey)
        SyncManager.setDoubaoWorkQuotaEnabled(doubaoQuotaEnabled)
        DoubaoWorkQuotaBridge.shared.configure(enabled: doubaoQuotaEnabled)
        NotificationCenter.default.addObserver(forName: DoubaoWorkQuotaBridge.changed,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.store.refresh()
        }
        PanelView.syncProviderQuotaConfigOnLaunch()
        if var syncConfig = store.syncManager.config {
            let interval = SyncManager.normalizedSyncInterval(syncConfig.sync_interval)
            if syncConfig.sync_interval != interval {
                syncConfig.sync_interval = interval
                store.syncManager.saveConfig(syncConfig)
            }
            if store.syncEnabled && syncConfig.auto_sync == true {
                store.startAutoSync(minutes: interval)
            }
        }
        store.refresh()
        store.sitReminder.updateRunning()
        Updater.shared.checkForUpdate()
        ActivityReporter.shared.reportLaunchIfNeeded(appVersion: Updater.releaseTag)
        autoFetchPricing()
        AutoWakeManager.shared.start()
        CodexWakeManager.shared.start()
        // 用 .common 模式而不是 Timer.scheduledTimer 的默认 .default：
        // 后者在你滚动或拖动面板时 runloop 进入 .eventTracking，定时器直接停摆——
        // 越是盯着面板翻看越不更新。这里每 2 秒空转一次，到点了才真去刷。
        let tick = Timer(timeInterval: StatusTiming.tick, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            // 想要的节奏，再按上次耗时退避：一次刷新至少要留出同样长的空闲，
            // 否则扫描慢的机器上刷新会连成一片。快的机器不受影响。
            if !self.refreshPauseReasons.isEmpty {
                // 万一漏收了「解锁/唤醒」通知：用户都打开面板了，人肯定在，解除暂停。
                guard self.store.popoverVisible else { return }
                self.refreshPauseReasons.removeAll()
            }
            let due = max(self.wantedRefreshInterval(), self.store.lastRefreshDuration * 2)
            self.refreshToolActivityRootsIfDue()
            guard Date().timeIntervalSince(self.store.lastRefreshStartedAt) >= due else { return }
            self.store.refresh()
        }
        RunLoop.main.add(tick, forMode: .common)
        timer = tick
        observeRefreshPauses()
        observePanelEnvironment()
        Timer.scheduledTimer(withTimeInterval: Updater.automaticCheckInterval, repeats: true) { _ in
            Updater.shared.checkForUpdate()
        }

        // 全局监视器只收到「别的 App 里」的点击，点面板自己不会进来。固定住的面板不收。
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self = self, self.panelController.isShown, !self.store.panelPinned else { return }
            self.panelController.hide()
        }

        setUpToolActivity()
        setUpClaudeAccountWatch()

        if CommandLine.arguments.contains("--autoshow") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                self?.togglePanel()
            }
        }
        if CommandLine.arguments.contains("--doubaowork-connect") {
            DispatchQueue.main.async { DoubaoWorkQuotaBridge.shared.connect() }
        }
    }

    /// 这一轮想要的刷新间隔：面板开着最快；关着时看各工具最近一次活动，久没动静就放慢。
    /// 没开动态显示和额度提醒时不监听会话日志、也就不知道有没有活动，按 2 分钟走。
    private func wantedRefreshInterval(now: Date = Date()) -> TimeInterval {
        let watching = dynamicSettings.enabled || !quotaAlertTools.isEmpty
        return RefreshPolicy.interval(
            visible: store.popoverVisible,
            watching: watching,
            hadActivityEvent: lastActivityEventAt > store.lastRefreshStartedAt,
            sinceLastActive: activityTracker.lastActive.values.max().map { now.timeIntervalSince($0) })
    }

    /// 人不在电脑前（锁屏、屏幕睡眠、屏保、系统睡眠）时停掉定时刷新，回来立刻补刷一次。
    private func observeRefreshPauses() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        let pairs: [(NotificationCenter, Notification.Name, Notification.Name, String)] = [
            (workspace, NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification, "sleep"),
            (workspace, NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification, "screens"),
            (distributed, Notification.Name("com.apple.screenIsLocked"), Notification.Name("com.apple.screenIsUnlocked"), "locked"),
            (distributed, Notification.Name("com.apple.screensaver.didstart"), Notification.Name("com.apple.screensaver.didstop"), "screensaver"),
        ]
        for (center, pause, resume, reason) in pairs {
            let a = center.addObserver(forName: pause, object: nil, queue: .main) { [weak self] _ in
                self?.refreshPauseReasons.insert(reason)
            }
            let b = center.addObserver(forName: resume, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.refreshPauseReasons.remove(reason) != nil,
                      self.refreshPauseReasons.isEmpty else { return }
                self.store.refresh()
            }
            systemObservers += [(center, a), (center, b)]
        }
    }

    /// 切桌面（Space）、插拔屏幕、改分辨率时，面板原来的位置和尺寸都可能不对了。
    /// 没固定的面板直接收起（下次点开按新屏幕重新量）；固定住的等菜单栏落定后按新屏幕重新打开。
    private func observePanelEnvironment() {
        let space = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.panelController.isShown, !self.store.panelPinned else { return }
            self.panelController.hide()
        }
        let screens = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.panelController.isShown else { return }
            let pinned = self.store.panelPinned
            self.panelController.hide()
            guard pinned else { return }
            // 状态栏窗口要晚一拍才挪到新屏幕上，太早量会拿到旧屏幕的位置。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, !self.panelController.isShown,
                      let button = self.panelAnchorButton ?? self.statusItem.button else { return }
                self.showPanel(anchorButton: button)
            }
        }
        systemObservers += [(NSWorkspace.shared.notificationCenter, space), (NotificationCenter.default, screens)]
    }

    func updateStatusTitle() {
        guard let b = statusItem?.button else { return }
        // 动态显示：正在用某个 AI 工具时，换成它的图标环 + 剩余用量。
        if let dynamic = dynamicStatusResult() {
            var hover = dynamic.hover
            if store.keepAwake.active {
                hover.footnotes.append(L("保持唤醒已开启"))
                hover.panel?.footnotes.append(.init(text: L("保持唤醒已开启")))
            }
            applyStatusPresentation(dynamic.presentation, hover: hover, to: b)
            scheduleDynamicExpiry()
            return
        }
        scheduleDynamicExpiry()
        let density = MenuBarDensity.current
        var metrics: [MenuBarMetric] = []

        if let u = store.usage {
            let ud = UserDefaults.standard
            // 菜单栏额度来源与「显示卡片」独立：卡片可开，但状态栏只显示用户勾选的窗口。
            metrics = MenuBarQuotaSource.metrics(in: u)
            if metrics.isEmpty {
                // 用户把额度来源全部关掉时：只保留图标，不再回退显示今日 token 总量。
                let anyQuotaSourceOn = MenuBarQuotaSource.allCases.contains { $0.isEnabled }
                if anyQuotaSourceOn {
                    let showC = ud.object(forKey: "showClaude") as? Bool ?? true
                    let showX = ud.object(forKey: "showCodex") as? Bool ?? true
                    let showG = ud.object(forKey: "showGemini") as? Bool ?? true
                    let showGrok = ud.object(forKey: "showGrok") as? Bool ?? true
                    let showGrokBot = ud.object(forKey: "showGrokBot") as? Bool ?? true
                    let showH = ud.object(forKey: "showHermes") as? Bool ?? true
                    let showOC = ud.object(forKey: "showOpenClaw") as? Bool ?? true
                    let showP = ud.object(forKey: "showPi") as? Bool ?? true
                    let showPA = ud.object(forKey: "showPrimeAgent") as? Bool ?? true
                    let showW = ud.object(forKey: "showWorkBuddy") as? Bool ?? true
                    let showWAI = ud.object(forKey: "showWorkBuddyAI") as? Bool ?? true
                    let showCB = ud.object(forKey: "showCodeBuddy") as? Bool ?? true
                    let showD = ud.object(forKey: "showDeepSeekHarness") as? Bool ?? true
                    let showO = ud.object(forKey: "showOpenCode") as? Bool ?? true
                    let showQC = ud.object(forKey: "showQwenCode") as? Bool ?? true
                    let showKC = ud.object(forKey: "showKimiCode") as? Bool ?? true
                    let showMC = ud.object(forKey: "showMuseCode") as? Bool ?? true
                    let showCC = ud.object(forKey: "showCmdCode") as? Bool ?? true
                    let showCopilot = ud.object(forKey: "showCopilot") as? Bool ?? true
                    let showDevin = ud.object(forKey: "showDevin") as? Bool ?? true
                    let showMiniMax = ud.object(forKey: "showMiniMax") as? Bool ?? true
                    let showQ = ud.object(forKey: "showQoderIde") as? Bool ?? true
                    let showQW = ud.object(forKey: "showQoderWork") as? Bool ?? true
                    let showQoderCli = ud.object(forKey: "showQoderCli") as? Bool ?? true
                    let showQoderCliCN = ud.object(forKey: "showQoderCliCN") as? Bool ?? true
                    let showZ = ud.object(forKey: "showZcode") as? Bool ?? true
                    let showM = ud.object(forKey: "showMimoCode") as? Bool ?? true
                    var total = 0
                    if showC { let r = u.claude.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw) }
                    if showX {
                        let r = u.codex.ranges.get(.today)
                        let reserve = u.codex.reserveRanges?.get(.today) ?? CodexRange()
                        total += r.tokens + reserve.tokens
                    }
                    if showG { let r = u.gemini.ranges.get(.today); total += Int(r.in + r.out + r.cached + r.thoughts) }
                    if showGrok { let r = u.grok.ranges.get(.today); total += r.tokens }
                    if showGrokBot { let r = u.grokBot.ranges.get(.today); total += r.totalTokens }
                    if showH { let r = u.hermes.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw + r.reason) }
                    if showOC { let r = u.openclaw.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw) }
                    if showP { let r = u.pi.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw + r.reason) }
                    if showPA { let r = u.prime_agent.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw + r.reason) }
                    if showW { let r = u.workbuddy.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw) }
                    if showWAI { let r = u.workbuddyAI.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw) }
                    if showCB { let r = u.codebuddy.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw + r.reason) }
                    if showD { let r = u.deepseekHarness.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw + r.reason) }
                    if showO { let r = u.opencode.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw + r.reason) }
                    if showQC { let r = u.qwencode.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.reason) }
                    if showKC { let r = u.kimicode.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw + r.reason) }
                    if showMC { let r = u.musecode.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw + r.reason) }
                    if showCC { let r = u.cmdcode.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw + r.reason) }
                    if showCopilot { let r = u.copilot.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw + r.reason) }
                    if showDevin { let r = u.devin.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw + r.reason) }
                    if showMiniMax { let r = u.minimax.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw + r.reason) }
                    if showQ { let r = u.qoder.ranges.get(.today); total += Int(r.in + r.out + r.cached) }
                    if showQW { let r = u.qoderwork.ranges.get(.today); total += r.totalTokens }
                    if showQoderCli { let r = u.qodercli.ranges.get(.today); total += r.totalTokens }
                    if showQoderCliCN { let r = u.qodercliCN.ranges.get(.today); total += r.totalTokens }
                    if showZ { let r = u.zcode.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw + r.reason) }
                    if showM { let r = u.mimocode.ranges.get(.today); total += Int(r.in + r.out + r.cr + r.cw + r.reason) }
                    // 没有任何额度读数时退回今日总量；连总量都是 0 就只留标。
                    if total > 0 {
                        metrics.append(.init(kind: .total, value: Fmt.human(total)))
                    }
                }
            }
        }
        // 空闲时的样子和「正在用」是同一套图标环（静音版）；数据还没读到时只画 Tokei 标。
        let plan = MenuBarIdlePlan.make(
            metrics: metrics, density: density, keepAwake: store.keepAwake.active, hasUsage: store.usage != nil)
        let presentation = MenuBarIdle.presentation(plan: plan)
        let displayedMetrics = MenuBarMetricSelection.forDisplay(metrics, density: density)
        let lines = displayedMetrics.map { metric -> String in
            let name = metric.kind.displayName
            if metric.stale && metric.remaining == nil {
                return L("%@ 已重置，等下一次读数", name)
            }
            if metric.remaining != nil {
                return metric.stale ? L("%@ 上次读到剩余 %@%%", name, metric.value)
                                    : L("%@ 剩余 %@%%", name, metric.value)
            }
            return "\(name) \(metric.value)"
        }
        var footnotes: [String] = []
        if store.keepAwake.active { footnotes.append(L("保持唤醒已开启")) }
        let panel = MenuBarIdle.panel(plan: plan, usage: store.usage, now: Date(), keepAwake: store.keepAwake.active)
        applyStatusPresentation(
            presentation, hover: StatusHoverContent(title: "Tokei", lines: lines, footnotes: footnotes, panel: panel), to: b)
    }

    /// 把一份菜单栏呈现落到按钮上：图标、标题、同步失败警告、定宽、悬停卡片。
    /// 空闲样式和动态显示共用这一段。
    private func applyStatusPresentation(_ presentation: MenuBarPresentation, hover: StatusHoverContent,
                                         to b: NSStatusBarButton) {
        var hover = hover
        let syncWarning = store.syncFailStreak >= 3
        if syncWarning {
            let warning = L("多设备同步已连续失败 %@ 次，请打开设置查看", store.syncFailStreak)
            hover.footnotes.insert(warning, at: 0)
            hover.panel?.footnotes.insert(.init(text: warning, warning: true), at: 0)
        }
        // 画面指纹没变就不重设图标：重设会让状态项重新排版，每次刷新都来一遍没有意义。
        // 菜单栏深浅不用进指纹：图标和数字合成一张图，颜色在真正绘制时才取（见 MenuBarComposite）。
        let key = presentation.signature.isEmpty ? "" : presentation.signature + "|\(syncWarning)"
        if key.isEmpty || key != lastPresentationKey {
            lastPresentationKey = key
            var segments = presentation.segments
            if syncWarning {
                segments.append(.init(image: nil, title: NSAttributedString(
                    string: "⚠",
                    attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                                 .foregroundColor: NSColor.systemOrange])))
            }
            // 同步警告是橙色，带着它就不能当模板图。
            let image = MenuBarComposite.image(segments, template: presentation.monochrome && !syncWarning)
            b.image = image
            b.imageScaling = .scaleNone
            b.imagePosition = image == nil ? .noImage : .imageOnly
            b.title = ""
            b.contentTintColor = nil
            fitStatusItemWidth(b, layout: presentation.layout + "|\(syncWarning)")
        }
        // 悬停提示交给卡片。卡片确认能收到悬停事件之前，保留系统提示作后备；
        // 只在内容变了的时候才设置——每次重设都会让系统提示重新计时，基本弹不出来。
        if hoverCard.hasReceivedHover {
            if b.toolTip != nil { b.toolTip = nil }
        } else if b.toolTip != hover.plainText {
            b.toolTip = hover.plainText
        }
        hoverCard.update(hover)
        let accessibility = hover.isEmpty ? "Tokei" : "Tokei · " + hover.accessibilityText
        if accessibility != lastAccessibilityLabel {
            lastAccessibilityLabel = accessibility
            b.setAccessibilityLabel(accessibility)
        }
    }

    // MARK: - 动态显示（用哪个工具，菜单栏就显示哪个）

    /// 动态显示的设置要解析二十来个 UserDefaults 开关，2 秒 tick 和每个事件都在读：缓存起来，
    /// 任何 UserDefaults 变化（或设置页显式通知）时作废，最长也只信 30 秒。
    private var dynamicSettings: DynamicMenuBarSettings {
        dynamicSettingsLock.lock()
        defer { dynamicSettingsLock.unlock() }
        if let cached = dynamicSettingsCache, Date().timeIntervalSince(dynamicSettingsLoadedAt) < 30 { return cached }
        let fresh = DynamicMenuBarSettings.load()
        dynamicSettingsCache = fresh
        dynamicSettingsLoadedAt = Date()
        return fresh
    }

    private func invalidateDynamicSettings() {
        dynamicSettingsLock.lock()
        dynamicSettingsCache = nil
        dynamicSettingsLock.unlock()
    }

    func setUpToolActivity() {
        activityWatcher.onActivity = { [weak self] event in
            self?.lastActivityEventAt = Date()
            self?.handleToolActivity(event)
        }
        refreshToolActivityWatcher()
        seedToolActivityFromLogs()
    }

    /// 换号后桌面版一秒内就写下带新组织 ID 的请求缓存；看到就作废 60 秒的扫描复用并立刻刷新，
    /// 不用等定时刷新。Claude 在设置里关掉时不理会。缓存目录还不存在时，打开面板会再试一次。
    private func setUpClaudeAccountWatch() {
        guard !RenderMode.offscreen else { return }
        claudeCacheWatcher.onSwitch = { [weak self] _ in
            guard let self, UserDefaults.standard.object(forKey: "showClaude") as? Bool != false else { return }
            DataLoader.invalidateClaudeQuotaScanReuse()
            self.store.refreshForExternalChange()
        }
        claudeCacheWatcher.start()
    }

    /// 启动时恢复「刚刚在用谁」：文件监听要等日志被写一次才知道，所以先读各工具会话日志的最后修改时间，
    /// 落在「停手多久后恢复」以内的就当它正在用。这样启动那一刻就是在用的图标环，不用等几秒。
    /// 恢复全部工具（不只菜单栏参与的）：打开面板时表盘也要知道正在用谁。
    private func seedToolActivityFromLogs() {
        let roots = ActivityLogLocations.roots(home: FileManager.default.homeDirectoryForCurrentUser.path)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let latest = ActivityLogLocations.latestModifications(roots: roots)
            DispatchQueue.main.async {
                guard let self else { return }
                for (tool, date) in latest { self.activityTracker.note(tool, at: date) }
                self.updateStatusTitle()
            }
        }
    }

    /// 设置里改了动态显示的任何一项：重新核对要盯的目录，并立刻刷新菜单栏。
    func dynamicSettingsDidChange() {
        invalidateDynamicSettings()
        refreshToolActivityWatcher()
        updateStatusTitle()
    }

    /// 全部工具都盯：菜单栏只画参与的那些，但打开面板时表盘要停在任何一个正在用的工具上。
    private func refreshToolActivityWatcher() {
        activityWatcher.refresh(tools: Set(ActivityTool.all))
    }

    /// 定时器每 `StatusTiming.tick` 秒来问一次；真正去核对目录的间隔是 `StatusTiming.rootCheckInterval`（比如刚装了 Kimi，会话目录后来才出现）。
    func refreshToolActivityRootsIfDue() {
        guard Date().timeIntervalSince(lastActivityRootCheck) >= StatusTiming.rootCheckInterval else { return }
        lastActivityRootCheck = Date()
        refreshToolActivityWatcher()
    }

    /// 会话日志有写入（主线程）。
    private func handleToolActivity(_ event: ToolActivityEvent) {
        let settings = dynamicSettings
        let previous = activityTracker.lastActive[event.tool]
        // 每个工具的活动都记下：打开面板时表盘要停在正在用的工具上，不受菜单栏「参与的工具」限制。
        activityTracker.note(event.tool, at: event.at)
        guard (settings.enabled && settings.tools.contains(event.tool)) || quotaAlertTools.contains(event.tool) else { return }
        // 刚开始用（或隔了很久又用）：顺手刷新一次，让环里的剩余量是新的。
        if previous == nil || event.at.timeIntervalSince(previous ?? event.at) > settings.hold {
            store.refresh()
        }
        guard settings.enabled && settings.tools.contains(event.tool) else { return }
        // 同一个工具还在持续写入、而且就是当前显示的那个：显示内容不会变，不必每个事件都重画。
        if activityTracker.displayed == event.tool, let previous,
           event.at.timeIntervalSince(previous) < StatusTiming.sameToolRedrawThrottle { return }
        updateStatusTitle()
    }

    /// 兜底信号：完整扫描后，某工具今日 token 数比上次多了，也算「在用」。
    /// 只看本机数据——多设备合并后别的机器的用量不该触发这台机器的菜单栏。
    /// 菜单栏动态显示关着也记：打开面板时表盘要停在正在用的工具上。
    func observeToolTotals(_ usage: Usage) {
        let lines = UsageSummaryBuilder.toolLines(usage: usage, range: .today, visibility: .allVisible)
        let now = Date()
        for tool in ActivityTool.allCases where tool.usesTokenFallback {
            // 一个工具可能有几个统计来源（WorkBuddy 国际版是另一个 id），按和算。
            let total = tool.usageIDs.reduce(0) { sum, id in sum + (lines.first { $0.id == id }?.tokens ?? 0) }
            activityTracker.observeTotal(tool, total: total, at: now)
        }
    }

    private func dynamicStatusResult() -> MenuBarDynamic.Result? {
        let settings = dynamicSettings
        guard settings.enabled else { return nil }
        let now = Date()
        // ordered 里带粘滞：当前显示的工具 `ToolActivityTracker.stickiness` 秒内还有活动，就不让位给别的工具。
        let events = activityTracker.ordered(now: now, hold: settings.hold, enabled: settings.tools)
        return MenuBarDynamic.result(
            usage: store.usage, events: events, settings: settings, now: now,
            keepAwake: store.keepAwake.active)
    }

    func quotaAlertActiveTools() -> Set<String> {
        QuotaAlertPolicy.alertToolKeys(activityTracker.active(now: Date(), hold: dynamicSettings.hold,
                                                              enabled: quotaAlertTools)
            .map { (id: $0.tool.id, usageIDs: $0.tool.usageIDs) })
    }

    private var quotaAlertTools: Set<ActivityTool> {
        let settings = store.quotaAlerts.settings
        guard settings.enabled else { return [] }
        return Set(settings.windows.compactMap { ActivityTool(rawValue: String($0.split(separator: ":").first ?? "")) })
    }

    private func showQuotaTool(_ tool: String) {
        guard let button = statusItem.button else { return }
        store.quotaNavigationTool = tool
        panelAnchorButton = button
        if !panelController.isShown {
            showPanel(anchorButton: button)
        }
    }

    /// 到期定时器：到「显示内容会自己变」的那一刻（有工具被淘汰、或当前工具失去粘滞）重画一次，
    /// 不做任何动画。另有一个常驻的 2 秒 tick（见 applicationDidFinishLaunching）只负责调度刷新，
    /// 不直接重画菜单栏；画面指纹没变时重画是空操作。
    private func scheduleDynamicExpiry() {
        activityExpiryTimer?.invalidate()
        activityExpiryTimer = nil
        let settings = dynamicSettings
        guard settings.enabled,
              let next = activityTracker.nextChange(now: Date(), hold: settings.hold, enabled: settings.tools)
        else { return }
        let timer = Timer(fire: next.addingTimeInterval(StatusTiming.expirySlack), interval: 0, repeats: false) { [weak self] _ in
            self?.updateStatusTitle()
        }
        RunLoop.main.add(timer, forMode: .common)
        activityExpiryTimer = timer
    }

    private func fitStatusItemWidth(_ button: NSStatusBarButton, layout: String) {
        button.invalidateIntrinsicContentSize()
        let compactWidth = ceil(button.intrinsicContentSize.width) + 4
        // 换了一种布局（在用 ↔ 空闲、环的个数变了）才重新量；同一种布局里宽度只增不减。
        if layout != statusWidthLayout { statusWidthLayout = layout; statusWidthFloor = 0 }
        statusWidthFloor = max(statusWidthFloor, compactWidth)
        // 宽度没变就别再赋值，免得状态栏无谓地重新排版。
        let width = max(NSStatusBar.system.thickness, statusWidthFloor)
        if abs(statusItem.length - width) > 0.5 { statusItem.length = width }
        // 菜单栏图标是唯一入口，每次定宽都确认一次可见（issue #8）。
        statusItem.isVisible = true
    }

    /// 已经在运行时，再从访达、启动台或 Spotlight 打开 Tokei 就直接唤出面板。
    /// 菜单栏图标被挤掉或系统没显示出来时（issue #8），这是唯一还能进来的入口。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        statusItem?.isVisible = true
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.panelController.isShown,
                  let button = self.statusItem?.button, button.window != nil else { return }
            self.panelAnchorButton = button
            self.togglePanel(anchorButton: button)
        }
        return false
    }

    func autoFetchPricing() {
        let pricingURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".tokei/pricing.json")
        if let attributes = try? FileManager.default.attributesOfItem(atPath: pricingURL.path),
           let modifiedAt = attributes[.modificationDate] as? Date,
           Date().timeIntervalSince(modifiedAt) < 24 * 3600 {
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = ["python3", DataLoader.scriptPath, "--update-prices"]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
            proc.waitUntilExit()
            DispatchQueue.main.async { self?.store.refresh() }
        }
    }

    @objc func handleStatusItemClick(_ sender: NSStatusBarButton) {
        hoverCard.hide()
        if NSApp.currentEvent?.type == .rightMouseUp,
           let event = NSApp.currentEvent {
            if panelController.isShown { panelController.hide() }
            NSMenu.popUpContextMenu(statusMenu, with: event, for: sender)
            return
        }
        panelAnchorButton = sender
        togglePanel(anchorButton: sender)
    }

    @objc func quitApp() {
        NSApp.terminate(nil)
    }

    /// 锁键盘前先收起面板，免得它盖在遮罩下面还留着。
    func hidePanelForKeyboardLock() {
        if panelController.isShown { panelController.hide() }
    }

    @objc func togglePanel() {
        guard let b = statusItem.button else { return }
        panelAnchorButton = b
        togglePanel(anchorButton: b)
    }

    private func togglePanel(anchorButton b: NSStatusBarButton) {
        if panelController.isShown {
            panelController.hide()
        } else {
            showPanel(anchorButton: b)
        }
    }

    private func showPanel(anchorButton button: NSStatusBarButton) {
        hoverCard.hide()   // 不论从哪条路径打开面板，悬停卡片都先收起，避免两块叠在一起
        if !RenderMode.offscreen { claudeCacheWatcher.start() }   // 启动时还没有缓存目录的话，这里补上（已在盯就什么都不做）
        store.refresh(prewarmQuotaDetail: true)
        store.dialAutoCandidates = activityTracker.dialCandidates(now: Date(), hold: dynamicSettings.hold)
        updatePanelLayout(for: button)
        panelController.show(size: panelLayout.contentSize, anchorButton: button)
        followAnchorWindow(of: button)
    }

    /// 面板开着时菜单栏按钮变宽变窄（在设置里切到「仅图标」、额度数字位数变了），状态栏
    /// 窗口会挪到新位置，面板却还停在打开时的位置，箭头就指到了旁边的图标上。
    ///
    /// 跟着状态栏窗口的 didMove / didResize 只换定位矩形：不重新 show、不改尺寸（issue #97）。
    /// 实测在改宽度的同一轮里设置没用，状态栏窗口要晚一拍才挪，所以跟着它的通知走。
    private func followAnchorWindow(of button: NSStatusBarButton) {
        anchorWindowObservers.forEach(NotificationCenter.default.removeObserver)
        anchorWindowObservers = []
        guard let window = button.window else { return }
        anchorWindowObservers = [NSWindow.didMoveNotification, NSWindow.didResizeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) {
                [weak self, weak button] _ in
                guard let self, let button, self.panelController.isShown else { return }
                self.panelController.reposition(size: self.panelLayout.contentSize, anchorButton: button)
            }
        }
    }

    /// 换到宽度不同的页面（issue #105）：按新页面重新量，再重新摆放。
    ///
    /// 现在所有页面同宽，所以平时走不到这里；只有 PanelLayoutContext 判断宽度真的变了才会来，
    /// 切页签、刷新数据都不经过这里，画布照旧固定，不会重新挑选屏幕和锚点（issue #97）。
    private func refitPanelForPage() {
        guard panelController.isShown, let button = panelAnchorButton ?? statusItem.button else { return }
        updatePanelLayout(for: button)
        panelController.reposition(size: panelLayout.contentSize, anchorButton: button)
        followAnchorWindow(of: button)
    }

    private func updatePanelLayout(for button: NSStatusBarButton) {
        panelLayout.update(
            fitting: measuredPanelSize(),
            anchorVisibleFrame: button.window?.screen?.visibleFrame,
            fallbackVisibleFrame: NSScreen.screens.first?.visibleFrame
        )
    }

    /// 量一次面板内容的自然尺寸。
    ///
    /// 用一个一次性的 host 渲染 `scrollable: false` 的同一个视图——那个分支不套
    /// 滚动视图、也不把自己钉到 layout 的尺寸上，所以报出来的就是内容本身要多大。
    /// 直接问正在显示的 host 是问不出来的：它被固定画布钉死，只会回答画布的尺寸。
    ///
    /// 只在打开之前调用，开着的时候绝不重量——见 `PanelPlacement.contentSize`。
    private func measuredPanelSize() -> CGSize {
        // 按面板当前停留的页面量：关掉时停在设置页，重开时也得按设置页的宽度来（issue #105）。
        let previous = PanelView.initialMode
        PanelView.initialMode = PanelView.PanelMode(rawValue: panelLayout.page) ?? .cards
        defer { PanelView.initialMode = previous }
        // 总览页（打开最频繁的一页）：页面、用量内容、皮肤、语言、所有设置开关、面板宽度都没变，
        // 就直接复用上次量出来的尺寸，不再新建一整棵视图树。其他页的内容是异步加载的，照旧每次重量。
        let defaults = UserDefaults.standard.dictionaryRepresentation() as NSDictionary
        let key = [panelLayout.page, "\(store.usageRevision)", store.skin.rawValue,
                   "\(Theme.panelWidth)", "\(store.peers.count)", "\(store.isRefreshing)",
                   "\(CodexResetMonitor.shared.snapshot?.fetchedAt.timeIntervalSince1970 ?? 0)"].joined(separator: "|")
        if panelLayout.page == PanelView.PanelMode.cards.rawValue, let cached = measuredSizeCache,
           cached.key == key, cached.defaults.isEqual(defaults),
           Date().timeIntervalSince(cached.at) < 300 {
            return cached.size
        }
        let probe = NSHostingController(
            rootView: PanelView(store: store, layout: panelLayout, scrollable: false))
        probe.view.layoutSubtreeIfNeeded()
        let size = probe.sizeThatFits(in: CGSize(width: CGFloat.greatestFiniteMagnitude,
                                                 height: CGFloat.greatestFiniteMagnitude))
        let result = size.width > 0 && size.height > 0 ? size : .zero
        measuredSizeCache = (key, defaults, result, Date())
        return result
    }
}

