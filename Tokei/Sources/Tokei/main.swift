import AppKit
import SwiftUI
import Combine
import GrokBotBridge
import ServiceManagement
import CryptoKit

final class RefreshTimestampModel: ObservableObject {
    @Published var lastUpdated: String = L("加载中…")
}

final class Store: ObservableObject {
    @Published var usage: Usage? { didSet { usageRevision &+= 1 } }
    /// `usage` 每被赋值一次加一：面板拿它当缓存键（背景色、量尺寸），不用逐字段比较整份用量。
    private(set) var usageRevision = 0
    /// 面板视图树的隐藏闸门：面板收起后不再把 Store 的变化转发给视图树，见 `StoreGate`。
    lazy var gate = StoreGate(source: objectWillChange)
    @Published var localUsage: Usage?
    @Published var allDevicesUsage: Usage?
    let refreshTimestamp = RefreshTimestampModel()
    var lastUpdated: String {
        get { refreshTimestamp.lastUpdated }
        set { refreshTimestamp.lastUpdated = newValue }
    }
    @Published var loadError: String?
    @Published var peers: [PeerDevice] = []
    @Published var syncing = false
    @Published var syncStatus = ""
    @Published var syncSucceeded: Bool?
    @Published var syncDetail = ""
    @Published var syncFailStreak = 0
    @Published var peerLoadIssues: [PeerLoadIssue] = []
    // popover 的视图树启动时建好后就不再释放,面板关上也还活着。
    // 动画类视图得靠这个标志判断自己是不是真的能被看见。
    @Published var popoverVisible = false {
        // 隐藏时开始的刷新没有发布 isRefreshing（见 syncRefreshingFlag），打开时补上。
        didSet { if popoverVisible { syncRefreshingFlag() } }
    }
    /// 面板固定住：点外面、鼠标移开都不收。只在本次运行内有效，重启后回到未固定。
    @Published var panelPinned = false
    /// 当前生效的面板皮肤（设置「皮肤」+ 今天星期几算出来）。写入时同步给 `Theme` 的配色。
    @Published private(set) var skin: PanelSkin = SkinRuntime.current {
        didSet { SkinRuntime.current = skin }
    }

    /// 重新算一遍今天该用哪套皮肤：启动、打开面板、改设置、过 0 点时调用。没变就不动。
    func refreshSkin(now: Date = Date()) {
        let next = SkinChoice.resolve(SkinChoice.stored, date: now)
        // 在 init 里调用时属性观察器不触发，所以这里也直接写一次。
        SkinRuntime.current = next
        if next != skin { skin = next }
    }
    /// 复制页面图的瞬间为 true：页面里的邮箱打码、操作控件隐藏，截完立刻复原。
    @Published var captureMode = false
    /// 面板内容的承载视图，复制页面图时从它截图。
    weak var snapshotHost: NSView?
    /// 正在跑刷新。空态卡片靠它区分「这个区间真没用量」和「还没刷出来」——
    /// 两者长得一模一样，但一个是结论，一个只是还没轮到。
    @Published var isRefreshing = false
    var lastLocalSuccessAt: Date?
    @Published var lastRefreshFailed = false
    @Published var quotaNavigationTool: String?
    let quotaAlerts = QuotaAlertCoordinator()
    private var quotaAlertsSubscription: AnyCancellable?

    var refreshDetails: String {
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm:ss"
        var lines = [L("本地用量") + " · " + (lastLocalSuccessAt.map { formatter.string(from: $0) } ?? L("更新时间未知"))]
        if isRefreshing { lines[0] += " · " + L("读取中…") }
        else if lastRefreshFailed { lines[0] += " · " + L("刷新失败，保留历史数据") }
        let now = Int(Date().timeIntervalSince1970)
        for sample in localUsage?.alertSamples ?? [] where sample.used != nil {
            let status: String
            switch PresentationFreshness.resolve(updated: sample.updated, stale: sample.stale, hasValue: sample.used != nil, reset: sample.reset, now: now) {
            case .unknown: status = L("更新时间未知")
            case .stale(let date): status = L("缓存可能已过期") + (date.map { " · " + formatter.string(from: Date(timeIntervalSince1970: Double($0))) } ?? "")
            case .current(let date): status = formatter.string(from: Date(timeIntervalSince1970: Double(date)))
            }
            lines.append(sample.toolName + " " + sample.windowName + " · " + L("账号额度") + " · " + status
                + (quotaAlerts.settings.enabled && sample.identity == nil ? " · " + L("身份未知，不发送提醒") : ""))
        }
        return lines.joined(separator: "\n")
    }

    lazy var syncManager = SyncManager()
    let quotaHistory: QuotaHistoryStore
    private let offline: Bool
    let keepAwake = KeepAwake()
    let keyboardLock = KeyboardLock()
    let wipeScreen = WipeScreen()
    let sitReminder = SitReminder()
    var autoSyncTimer: Timer?
    private var autoSyncStartupWorkItem: DispatchWorkItem?

    @AppStorage("showAllDevices") var showAllDevices = true
    @AppStorage("syncEnabled") var syncEnabled = false

    private var retryCount = 0
    private var refreshInFlight = false { didSet { syncRefreshingFlag() } }
    /// 上一次发布出去的用量指纹（本机、全部设备、显示模式），内容没变就不重新赋值，免得白白唤醒界面。
    private var lastUsageFingerprint: String?

    /// `isRefreshing` 只给空态文案和刷新图标用：面板没开、且已有数据时，「开始刷新」不发布；
    /// 结束时若它还是 true 则照常发布。
    func syncRefreshingFlag() {
        guard isRefreshing != refreshInFlight else { return }
        if refreshInFlight && !popoverVisible && usage != nil { return }
        isRefreshing = refreshInFlight
    }

    private static func fingerprint(_ usage: Usage) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(usage) else { return UUID().uuidString }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func peerKeys(_ peers: [PeerDevice]) -> [String] {
        peers.map { "\($0.deviceId)|\($0.lastSync.timeIntervalSince1970)" }
    }

    private func setPeerLoadIssues(_ issues: [PeerLoadIssue]) {
        if issues.map(\.id) != peerLoadIssues.map(\.id) { peerLoadIssues = issues }
    }

    /// 值变了才赋值：`@Published` 即使新旧相同也会发一次通知。
    private func assign<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<Store, T>, _ value: T) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }
    private var dashboardPrewarmStarted = false
    private var quotaDetailPrewarmPending = false
    /// 上一次刷新开跑的时刻。调度按它算间隔，所以「面板打开顺手刷的那次」
    /// 也算数，不会开完面板立刻又被定时器刷一遍。
    private(set) var lastRefreshStartedAt = Date.distantPast
    /// 上一次刷新实际耗时。间隔要按它退避——扫描在数据量大的机器上可能十几秒，
    /// 固定 10 秒会让刷新首尾相接，还会和自己抢扫描缓存的文件锁，越刷越慢。
    private(set) var lastRefreshDuration: TimeInterval = 0
    /// 上一轮是不是跑满了超时才放弃。是的话下一轮给足重建索引的时间，免得慢的重建永远跑不完。
    private var lastRefreshTimedOut = false

    init(offline: Bool = false) {
        self.offline = offline
        quotaHistory = offline ? QuotaHistoryStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tokei-shot-\(UUID().uuidString)/quota_history.json")
        ) : .shared
        // 清洁键盘和擦屏幕各有一层全屏遮罩，不能同时开；擦屏前先收起面板。
        wipeScreen.isBlocked = { [weak self] in self?.keyboardLock.locked ?? false }
        wipeScreen.hidePanel = { (NSApp.delegate as? AppDelegate)?.hidePanelForKeyboardLock() }
        keyboardLock.isBlocked = { [weak self] in self?.wipeScreen.active ?? false }
        quotaAlertsSubscription = quotaAlerts.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        refreshSkin()
    }

    func applyDisplayMode(updateStatusTitle: Bool = true) {
        usage = ((syncEnabled && showAllDevices) ? (allDevicesUsage ?? localUsage) : localUsage)?.quotasForPresentation()
        if updateStatusTitle {
            (NSApp.delegate as? AppDelegate)?.updateStatusTitle()
        }
    }

    func primeCachedUsage() {
        guard !offline else { return }
        guard usage == nil, let local = DataLoader.loadCachedUsage() else { return }
        localUsage = local
        var allDevices = local
        if syncEnabled {
            let report = syncManager.loadPeers()
            peers = report.peers
            peerLoadIssues = report.issues
            if !peers.isEmpty {
                allDevices = SyncManager.merge(local: local, peers: peers)
            }
        }
        allDevicesUsage = allDevices
        applyDisplayMode()
        lastUpdated = L("缓存数据 · 后台更新中")
    }

    func refresh(prewarmQuotaDetail: Bool = false) {
        guard !offline else { return }
        CodexResetMonitor.shared.refresh(enabled:
            CodexResetMonitor.isEnabled() &&
            UserDefaults.standard.object(forKey: "showCodex") as? Bool != false)
        quotaDetailPrewarmPending = quotaDetailPrewarmPending || prewarmQuotaDetail
        if refreshInFlight {
            return
        }
        refreshInFlight = true
        performRefresh()
    }

    /// 打开额度曲线页时立刻取数。
    ///
    /// 原本在主刷新进行中会改为「等刷新完再说」，可那个延后链路有两个漏口：
    /// prewarmQuotaDetailIfReady 见到还有排队的刷新就直接返回，而刷新失败的分支
    /// 压根不会走到它。面板开着时刷新变密之后，这两个口子叠起来足以让页面一天
    /// 都不取一次数，只对着上次的缓存。
    ///
    /// 取数本身很便宜——脚本会复用 60 秒内的 last_usage.json，实测 3 秒出头，
    /// 而且 QuotaDetailRepository 自己有 refreshing 门闩挡重入，不需要外面再挡一层。
    func loadQuotaDetail() {
        guard !offline else { return }
        QuotaDetailRepository.shared.load(force: true)
    }

    private func performRefresh() {
        lastRefreshStartedAt = Date()
        let startedAt = lastRefreshStartedAt
        // 还没有任何数据（首次建索引）或上一轮超时了：给足时间；平时卡住就早点放弃这一轮。
        let timeout = (usage == nil || lastRefreshTimedOut)
            ? DataLoader.fullScanTimeout : DataLoader.routineScanTimeout
        DataLoader.load(timeout: timeout) { [weak self] u in
            guard let self = self else { return }
            self.lastRefreshTimedOut = u == nil && Date().timeIntervalSince(startedAt) >= timeout - 1
            guard let loaded = u else {
                self.assign(\.lastRefreshFailed, true)
                let willRetry = self.usage == nil && self.retryCount < 3
                if willRetry {
                    self.retryCount += 1
                    self.assign(\.lastUpdated, L("加载中…(%@)", self.retryCount))
                    // finishRefresh 不再立刻续跑 pending，首次失败的 3 秒重试必须自己排上。
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.refresh() }
                } else if self.usage == nil {
                    self.assign(\.loadError, L("读取用量失败"))
                    self.assign(\.lastUpdated, L("加载失败"))
                } else {
                    self.assign(\.loadError, nil)
                    self.assign(\.lastUpdated, L("缓存数据 · 等待刷新"))
                }
                self.applyDisplayMode()
                if !willRetry { self.prewarmQuotaDetailIfReady() }
                self.lastRefreshDuration = Date().timeIntervalSince(startedAt)
                self.finishRefresh()
                return
            }
            let local = loaded.quotasForPresentation()
            self.lastRefreshDuration = Date().timeIntervalSince(startedAt)
            self.lastLocalSuccessAt = Date()
            self.assign(\.lastRefreshFailed, false)
            self.retryCount = 0
            self.assign(\.loadError, nil)
            (NSApp.delegate as? AppDelegate)?.observeToolTotals(local)
            CodexWakeManager.shared.observe(local.codex)
            self.quotaAlerts.observe(local, activeTools: (NSApp.delegate as? AppDelegate)?.quotaAlertActiveTools() ?? [])
            let syncEnabled = self.syncEnabled
            let syncing = self.syncing
            let currentPeers = self.peers
            let showAllDevices = self.showAllDevices
            let prevFingerprint = self.lastUsageFingerprint
            let hasUsage = self.usage != nil
            let syncManager = self.syncManager

            DispatchQueue.global(qos: .utility).async { [weak self] in
                var allDevices = local
                let newPeers: [PeerDevice]
                let peerIssues: [PeerLoadIssue]?
                if syncEnabled {
                    if syncing && !currentPeers.isEmpty {
                        newPeers = currentPeers
                        peerIssues = nil
                    } else {
                        // 同步进行中若内存 peers 为空(如启动初期),仍从磁盘读快照,
                        // 避免首次刷新只显示本机数据造成"暂无数据→过一会才有"的闪变
                        let report = syncManager.loadPeers()
                        newPeers = report.peers
                        peerIssues = report.issues
                    }
                    if !newPeers.isEmpty { allDevices = SyncManager.merge(local: local, peers: newPeers) }
                } else {
                    newPeers = []
                    peerIssues = []
                }
                // 指纹没变（用量内容、同步显示模式都和上次一样）就不重新赋值三份 Usage，界面不会被白白唤醒。
                let fingerprint = Store.fingerprint(local)
                    + (newPeers.isEmpty ? "" : "|" + Store.fingerprint(allDevices))
                    + "|\(syncEnabled && showAllDevices)"
                let usageChanged = fingerprint != prevFingerprint || !hasUsage

                DispatchQueue.main.async {
                    guard let self else { return }
                    if let peerIssues { self.setPeerLoadIssues(peerIssues) }
                    if usageChanged || Store.peerKeys(newPeers) != Store.peerKeys(self.peers) {
                        self.peers = newPeers
                    }
                    if usageChanged {
                        self.lastUsageFingerprint = fingerprint
                        self.localUsage = local
                        self.allDevicesUsage = allDevices
                        self.applyDisplayMode(updateStatusTitle: false)
                    }
                    self.recordQuotaHistory(local, claudeQuotaSource: allDevices)
                    let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
                    self.lastUpdated = L("更新 %@", f.string(from: Date()))
                    (NSApp.delegate as? AppDelegate)?.updateStatusTitle()
                    if !self.dashboardPrewarmStarted {
                        self.dashboardPrewarmStarted = true
                        DashboardRepository.shared.load(.all, force: true)
                    }
                    self.prewarmQuotaDetailIfReady()
                    self.finishRefresh()
                }
            }
        }
    }

    private func prewarmQuotaDetailIfReady() {
        // 不再要求「没有排队中的刷新」：面板开着时刷新很密，那个条件几乎总为真，
        // 预热就一直轮空。重入由 QuotaDetailRepository 自己的门闩挡。
        guard quotaDetailPrewarmPending, popoverVisible else { return }
        quotaDetailPrewarmPending = false
        QuotaDetailRepository.shared.load(force: true)
    }

    private func finishRefresh() {
        refreshInFlight = false
        if followUpRefresh {
            followUpRefresh = false
            DispatchQueue.main.async { [weak self] in self?.refresh() }
        }
    }

    /// 本轮刷新进行中又来了外部变化（Claude 换号）：这一轮可能已经读过旧数据，结束后再补一轮。
    private var followUpRefresh = false

    /// 外部信号要求尽快刷新：没在刷就立刻刷；正在刷就等这一轮结束再补一轮（`refresh()` 遇到进行中会直接放弃）。
    func refreshForExternalChange() {
        guard refreshInFlight else { refresh(); return }
        followUpRefresh = true
    }

    /// Codex 额度和模型 token 统计只用本机；Claude 额度本机读不到时，由其他设备合并进来，
    /// 所以三个 Claude 额度取合并后的值（没开同步或没有 peer 时，两者相同）。
    /// 这次记下的 Claude 额度是哪个账号的：只有两个以上账号、且额度读数来自本机当前登录的那个账号时才标。
    private static func liveClaudeOrg(_ usage: Usage, source: Usage) -> String? {
        guard let live = usage.claude.accounts?.first(where: { $0.live }),
              live.q_updated == source.claude.q_updated else { return nil }
        return live.org
    }

    private func recordQuotaHistory(_ usage: Usage, claudeQuotaSource: Usage) {
        let claudeRange = usage.claude.ranges.get(.today)
        let codexRange = usage.codex.ranges.get(.today)
        let claudeModels = claudeRange.models.reduce(into: [String: Int]()) { totals, model in
            guard model.name != "合成" else { return } // l10n-ignore
            totals[model.name, default: 0] += model.in + model.out + model.cr + model.cw
        }
        let codexModels = codexRange.models.reduce(into: [String: Int]()) { totals, model in
            totals[model.name, default: 0] +=
                model.in + model.out + model.cr + model.cw
        }
        let now = Date()
        let nowEpoch = now.timeIntervalSince1970
        let agyWindows = usage.antigravity.remainingByWindow(at: now).filter { key, _ in
            guard key.hasPrefix("antigravity-") && key.hasSuffix("-weekly") else { return false }
            let winUpdated = usage.antigravity.windows.first(where: { $0.id == key })?.updated
                ?? usage.antigravity.updated.map(Double.init)
            guard let winUpdated else { return false }
            return nowEpoch - winUpdated <= 600
        }
        quotaHistory.record(QuotaCapture(
            claudeFiveHourRemaining: claudeQuotaSource.claude.q5_stale == true
                ? nil : claudeQuotaSource.claude.q5.map { 100 - $0 },
            claudeWeekRemaining: claudeQuotaSource.claude.q7_stale == true
                ? nil : claudeQuotaSource.claude.q7.map { 100 - $0 },
            claudeFableWeekRemaining: claudeQuotaSource.claude.qf_stale == true
                ? nil : claudeQuotaSource.claude.qf.map { 100 - $0 },
            codexWeekRemaining: usage.codex.pw_stale == true
                ? nil : usage.codex.pw.map { 100 - $0 },
            grokRemaining: usage.grok.stale == true
                ? nil : usage.grok.pct.map { 100 - $0 },
            claudeOrg: Self.liveClaudeOrg(usage, source: claudeQuotaSource),
            claudeModelTotals: claudeModels,
            codexModelTotals: codexModels,
            antigravityRemaining: agyWindows,
            antigravityUpdated: usage.antigravity.updated,
            claudeUpdated: claudeQuotaSource.claude.q_updated,
            codexUpdated: usage.codex.q_updated,
            grokUpdated: usage.grok.q_updated
        ))
    }

    func doSync() {
        guard !offline else { return }
        guard syncEnabled, !syncing else { return }
        guard let cfg = syncManager.config else {
            syncStatus = L("同步配置不可用")
            syncSucceeded = false
            syncDetail = L("请先完成多设备同步配置")
            return
        }
        syncing = true
        syncStatus = L("正在同步")
        syncSucceeded = nil
        syncDetail = ""
        let deviceID = SyncManager.normalizedDeviceID(cfg.device_id)
        let syncDir = SyncManager.resolvedSyncDir(cfg)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let snapshotCommand = DataLoader.syncSnapshotCommand(deviceID: deviceID, syncDir: syncDir)
            DispatchQueue.main.async {
                guard let self else { return }
                self.syncManager.synchronize(snapshotCommand: snapshotCommand) { [weak self] result in
                    guard let self else { return }
                    self.syncing = false
                    self.syncDetail = L10n.syncOutput(result.output)
                    if result.succeeded {
                        self.syncSucceeded = true
                        self.syncFailStreak = 0
                        let formatter = DateFormatter()
                        formatter.dateFormat = "HH:mm"
                        self.syncStatus = L("已同步 %@", formatter.string(from: Date()))
                        self.refresh()
                    } else if result.code == .busy {
                        self.syncSucceeded = nil
                        self.syncStatus = L("同步任务已在运行")
                    } else {
                        self.syncSucceeded = false
                        self.syncFailStreak += 1
                        self.syncStatus = self.syncFailStreak > 1
                            ? L("同步失败（连续 %@ 次）", self.syncFailStreak)
                            : L("同步失败")
                    }
                    (NSApp.delegate as? AppDelegate)?.updateStatusTitle()
                }
            }
        }
    }

    func startAutoSync(minutes: Int) {
        guard !offline else { return }
        stopAutoSync()
        guard syncEnabled else { return }
        autoSyncTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(minutes * 60),
                                             repeats: true) { [weak self] _ in self?.doSync() }
        let startupWorkItem = DispatchWorkItem { [weak self] in
            self?.autoSyncStartupWorkItem = nil
            self?.doSync()
        }
        autoSyncStartupWorkItem = startupWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: startupWorkItem)
    }

    func stopAutoSync() {
        autoSyncStartupWorkItem?.cancel()
        autoSyncStartupWorkItem = nil
        autoSyncTimer?.invalidate()
        autoSyncTimer = nil
    }
}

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

    // 菜单栏额度颜色(与面板 Theme.claude/codex/grok 一致)。
    static let claudeColor = NSColor(red: 0.92, green: 0.52, blue: 0.40, alpha: 1)
    static let codexColor  = NSColor(red: 0.42, green: 0.68, blue: 0.98, alpha: 1)
    static let grokColor   = NSColor(red: 0.65, green: 0.68, blue: 0.75, alpha: 1)
    static let kimicodeColor = NSColor(red: 0.20, green: 0.78, blue: 0.66, alpha: 1)
    static let antigravityColor = NSColor(red: 0.62, green: 0.52, blue: 0.92, alpha: 1)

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

    func applicationDidFinishLaunching(_ note: Notification) {
        Self.restrictTokeiDirectory()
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
    private func seedToolActivityFromLogs() {
        let settings = dynamicSettings
        guard settings.enabled else { return }
        let roots = ActivityLogLocations.roots(home: FileManager.default.homeDirectoryForCurrentUser.path)
            .filter { settings.tools.contains($0.tool) }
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

    private func refreshToolActivityWatcher() {
        let settings = dynamicSettings
        let tools = (settings.enabled ? settings.tools : []).union(quotaAlertTools)
        if !tools.isEmpty {
            activityWatcher.refresh(tools: tools)
        } else {
            activityWatcher.stop()
        }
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
        guard (settings.enabled && settings.tools.contains(event.tool)) || quotaAlertTools.contains(event.tool) else { return }
        let previous = activityTracker.lastActive[event.tool]
        activityTracker.note(event.tool, at: event.at)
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
    func observeToolTotals(_ usage: Usage) {
        guard dynamicSettings.enabled || store.quotaAlerts.settings.enabled else { return }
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

// 离屏截图模式:Tokei --shot /path/out.png [--mode cards|quota|dashboard|projects|settings] [--scheme light|dark]
// 加 --usage /path/usage.json 时直接渲染这份数据，不跑采集器——用来看过期、空态这类
// 平时不好凑出来的状态。
enum Shot {
    static var isOffline: Bool {
        CommandLine.arguments.contains("--usage") &&
            (CommandLine.arguments.contains("--shot") || CommandLine.arguments.contains("--share-shot")
                || CommandLine.arguments.contains("--page-shot"))
    }

    private final class OfflineLoginItemService: LoginItemServicing {
        var status: SMAppService.Status { .notRegistered }
        var diagnosticName: String { "offline-shot" }
        func register() throws {}
        func unregister() throws {}
    }

    @MainActor static let offlineLoginItem = LoginItemManager(
        service: OfflineLoginItemService(),
        defaults: UserDefaults(suiteName: "com.tokei.offline-shot.\(UUID().uuidString)")!
    )

    /// `--menubar-sample`：把菜单栏动态显示的各种状态画在深 / 浅两种菜单栏上，用来检查图标和颜色。
    /// 图标目录用环境变量 TOKEI_ICON_DIR 指过去（没打成 .app 时找不到包内资源）。
    static func menuBarSample(path: String) {
        _ = NSApplication.shared
        // 另外用真实用量数据把动态显示的结果构建一遍，打印出来核对（窗口选择、百分比、悬停提示）。
        if CommandLine.arguments.contains("--with-usage") {
            let usage = DataLoader.loadSync()
            for choice in DynamicWindowChoice.allCases {
                var settings = DynamicMenuBarSettings()
                settings.window = choice
                for tool in ActivityTool.allCases {
                    let now = Date()
                    let events = [ToolActivityEvent(tool: tool, at: now),
                                  ToolActivityEvent(tool: tool == .claude ? .codex : .claude, at: now.addingTimeInterval(-20))]
                    if let r = MenuBarDynamic.result(usage: usage, events: events, settings: settings, now: now,
                                                     keepAwake: false) {
                        print("[\(choice.rawValue)] \(tool.rawValue): title=\(r.presentation.text)")
                        if choice == .tightest {
                            print(([r.hover.title] + r.hover.lines + r.hover.footnotes).map { "    " + $0 }.joined(separator: "\n"))
                        }
                    }
                }
            }
        }
        struct Sample { var tool: ActivityTool; var remaining: Double?; var stale = false; var extra = 0; var keepAwake = false; var text: String? = nil
            var bar: MenuBarPresentation.Bar? = nil; var warning = false }
        let samples: [Sample] = [
            .init(tool: .claude, remaining: 49), .init(tool: .codex, remaining: 31), .init(tool: .kimicode, remaining: 12),
            .init(tool: .grok, remaining: 76), .init(tool: .claude, remaining: 28), .init(tool: .codex, remaining: 8),
            .init(tool: .claude, remaining: 100), .init(tool: .claude, remaining: 49, extra: 1),
            .init(tool: .codex, remaining: nil), .init(tool: .claude, remaining: 49, stale: true),
            .init(tool: .claude, remaining: 49, keepAwake: true),
            .init(tool: .antigravity, remaining: 62), .init(tool: .antigravity, remaining: 29),
            .init(tool: .workbuddy, remaining: nil, text: "99"), .init(tool: .workbuddy, remaining: nil, text: "1.2万"), // l10n-ignore
            // 豆包额度包：可用点数 + 剩余细条；登录过期写「—」、右下角橙点。
            .init(tool: .doubaowork, remaining: nil, text: "1.4万", bar: .init(fraction: 0.996)), // l10n-ignore
            .init(tool: .doubaowork, remaining: nil, text: "—", bar: .init(fraction: nil), warning: true),
        ]
        let scale: CGFloat = 4
        let cell = NSSize(width: 74, height: 30)
        let backgrounds: [(NSAppearance.Name, NSColor)] = [
            (.aqua, NSColor(srgbRed: 0.93, green: 0.92, blue: 0.95, alpha: 1)),
            (.darkAqua, NSColor(srgbRed: 0.16, green: 0.15, blue: 0.2, alpha: 1)),
        ]
        let width = Int(cell.width * CGFloat(samples.count) * scale)
        let height = Int(cell.height * CGFloat(backgrounds.count) * scale)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { exit(1) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: scale, y: scale)
        for (row, (name, color)) in backgrounds.enumerated() {
            let appearance = NSAppearance(named: name)!
            let y = CGFloat(backgrounds.count - 1 - row) * cell.height
            appearance.performAsCurrentDrawingAppearance {
                color.setFill()
                NSRect(x: 0, y: y, width: cell.width * CGFloat(samples.count), height: cell.height).fill()
                for (column, sample) in samples.enumerated() {
                    let p = MenuBarDynamic.presentation(
                        tool: sample.tool, remaining: sample.remaining, stale: sample.stale, hasUsage: true,
                        extraTools: sample.extra, keepAwake: sample.keepAwake, valueText: sample.text,
                        valueBar: sample.bar, warning: sample.warning)
                    // 和真实菜单栏走同一个合成函数，样本里看到的就是按钮上那张图。
                    if let image = MenuBarComposite.image(p.segments, template: false) {
                        image.draw(at: NSPoint(x: CGFloat(column) * cell.width + 10,
                                               y: y + ((cell.height - image.size.height) / 2).rounded()),
                                   from: .zero, operation: .sourceOver, fraction: 1)
                    }
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
        exit(0)
    }

    /// `--menubar-idle-sample`：把「空闲时」的各种菜单栏样子画在深 / 浅两种菜单栏上，用来检查静音环、告急色、同工具双窗口小字。
    static func menuBarIdleSample(path: String) {
        _ = NSApplication.shared
        func quota(_ source: MenuBarQuotaSource, _ remaining: Double) -> MenuBarMetric {
            MenuBarMetric(kind: .quota(source), value: String(Int(remaining)), remaining: remaining)
        }
        let normal = [quota(.claude5h, 59), quota(.codexWeek, 41)]
        let sameTool = [quota(.claude5h, 59), quota(.claudeWeek, 54)]
        let warn = [quota(.claude5h, 12), quota(.codexWeek, 28)]
        let total = [MenuBarMetric(kind: .total, value: "5.9亿")] // l10n-ignore
        let samples: [MenuBarIdlePlan] = [
            .make(metrics: normal, density: .full, keepAwake: false, hasUsage: true),
            .make(metrics: normal, density: .lowest, keepAwake: false, hasUsage: true),
            .make(metrics: normal, density: .icon, keepAwake: false, hasUsage: true),
            .make(metrics: sameTool, density: .full, keepAwake: false, hasUsage: true),
            .make(metrics: warn, density: .full, keepAwake: false, hasUsage: true),
            .make(metrics: warn, density: .icon, keepAwake: false, hasUsage: true),
            .make(metrics: normal, density: .full, keepAwake: true, hasUsage: true),
            .make(metrics: normal, density: .icon, keepAwake: true, hasUsage: true),
            .make(metrics: total, density: .full, keepAwake: false, hasUsage: true),
            .make(metrics: [], density: .full, keepAwake: false, hasUsage: true),
            .make(metrics: [], density: .full, keepAwake: false, hasUsage: false),
        ]
        let scale: CGFloat = 4
        let cell = NSSize(width: 124, height: 30)
        let backgrounds: [(NSAppearance.Name, NSColor)] = [
            (.aqua, NSColor(srgbRed: 0.93, green: 0.92, blue: 0.95, alpha: 1)),
            (.darkAqua, NSColor(srgbRed: 0.16, green: 0.15, blue: 0.2, alpha: 1)),
        ]
        let width = Int(cell.width * CGFloat(samples.count) * scale)
        let height = Int(cell.height * CGFloat(backgrounds.count) * scale)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { exit(1) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: scale, y: scale)
        for (row, (name, color)) in backgrounds.enumerated() {
            let appearance = NSAppearance(named: name)!
            let y = CGFloat(backgrounds.count - 1 - row) * cell.height
            appearance.performAsCurrentDrawingAppearance {
                color.setFill()
                NSRect(x: 0, y: y, width: cell.width * CGFloat(samples.count), height: cell.height).fill()
                for (column, plan) in samples.enumerated() {
                    let p = MenuBarIdle.presentation(plan: plan)
                    if let image = MenuBarComposite.image(p.segments, template: false) {
                        image.draw(at: NSPoint(x: CGFloat(column) * cell.width + 10,
                                               y: y + ((cell.height - image.size.height) / 2).rounded()),
                                   from: .zero, operation: .sourceOver, fraction: 1)
                    }
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
        exit(0)
    }

    /// 豆包额度包的悬停卡片（正常 / 登录过期），走真实的 `MenuBarDynamic.result`，数字照 2026-11-25 官网页面。
    static func doubaoPackageSamples() -> [MiniPanelContent] {
        let now = Date()
        let epoch = Int(now.timeIntervalSince1970)
        func usage(status: String, updated: Int) -> Usage? {
            let zero: [String: Any] = ["sessions": 7, "session_ids": []]
            let empty: [String: Any] = [
                "hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "cached": 0, "reason": 0, "thoughts": 0,
                "tokens": 0, "cost": 0, "models": [], "sessions": 0, "tasks": 0, "completed": 0, "failed": 0]
            let ranges = Dictionary(uniqueKeysWithValues: RangeKey.allCases.map { ($0.rawValue, empty) })
            var json: [String: Any] = [:]
            for tool in ["codex", "gemini", "grok", "hermes", "openclaw", "opencode"] { json[tool] = ["ranges": ranges] }
            json["claude"] = ["ranges": ranges, "session_name": "", "session_total": 0]
            json["doubaowork"] = [
                "ranges": ["today": zero], "source": "doubaowork-local-cache",
                "quota": ["version": 1, "status": status, "updated": updated, "windows": [], "balance": [
                    "total": 14443, "summaries": [["category": 1, "remaining": 7200], ["category": 3, "remaining": 7243]],
                    "items": [["name": "小豆体验套餐", "category": 1, "used": 0, "total": 7200, "used_percent": 0, // l10n-ignore
                               "end_time_ms": (epoch + 29 * 86400) * 1000, "time_type": 2],
                              ["name": "活动赠送额度", "category": 3, "used": 57, "total": 200, "used_percent": 28.5, // l10n-ignore
                               "end_time_ms": (epoch + 9 * 86400 + 3600) * 1000, "time_type": 2]],
                    "has_more": true]]]
            return (try? JSONSerialization.data(withJSONObject: json)).flatMap { try? Usage.decode(from: $0) }
        }
        let events = [ToolActivityEvent(tool: .doubaowork, at: now)]
        return [usage(status: "connected", updated: epoch - 60), usage(status: "login_required", updated: epoch - 19 * 86400)]
            .compactMap { $0 }
            .compactMap { MenuBarDynamic.result(usage: $0, events: events, settings: DynamicMenuBarSettings(), now: now,
                                                keepAwake: false)?.hover.panel }
    }

    /// `--hover-sample`：把菜单栏悬停迷你面板的各种状态（在用 / 空闲两组 / 过期 / 已重置 / 无额度 / 多账号）
    /// 画在浅、深两种底上。毛玻璃模糊离屏画不出，只核对排版、配色和文案。
    static func hoverSample(path: String) {
        _ = NSApplication.shared
        func row(_ id: String, _ title: String, _ remaining: Double?, _ state: MiniPanelContent.Row.State = .fresh,
                 reset: String? = "2h14m", pace: Double? = 0.6, shown: Bool = false,
                 tone: MiniPanelContent.Tone = .ok) -> MiniPanelContent.Row {
            .init(id: id, title: title, remaining: remaining, state: state, resetIn: reset, pace: pace,
                  shown: shown, tone: tone)
        }
        let nowEpoch = Int(Date().timeIntervalSince1970)
        func agyWindow(_ id: String, _ remaining: Double, _ resetIn: Int, _ minutes: Double) -> MiniPanelBuilder.Window {
            .init(id: id, title: id, remaining: remaining, reset: nowEpoch + resetIn, windowMinutes: minutes, stale: false, timeBased: false)
        }
        let agyGroup = MenuBarDynamic.panelGroup(
            tool: .antigravity, status: .inUse,
            windows: [agyWindow("antigravity-gemini-weekly", 62, 5 * 86400, 10080), agyWindow("antigravity-gemini-5h", 71, 9000, 300),
                      agyWindow("antigravity-3p-weekly", 91, 5 * 86400, 10080), agyWindow("antigravity-3p-5h", 97, 14400, 300)],
            shownID: "antigravity-gemini-5h", updated: nil, now: Date())
        let samples: [MiniPanelContent] = [
            MiniPanelContent(groups: [agyGroup], also: []),
            MiniPanelContent(
                groups: [.init(toolID: "claude", name: "Claude Code", status: .inUse, rows: [
                    row("5h", "5 小时", 59, shown: true), row("week", "本周", 54, reset: "3d 4h", pace: 0.5), // l10n-ignore
                    row("fable", "周 · Fable", 12, reset: "3d 4h", pace: 0.5, tone: .crit)])], // l10n-ignore
                verdict: .init(text: "周 · Fable · 预计 1h20m 后用尽", tone: .crit), // l10n-ignore
                also: [.init(toolID: "codex", name: "Codex", remaining: 71), .init(toolID: "antigravity", name: "Antigravity", remaining: 64),
                       .init(toolID: "grok", name: "Grok", remaining: 86),
                       .init(toolID: "workbuddy", name: "WorkBuddy", text: "今日 1.2万 积分")], // l10n-ignore
                footnotes: [.init(text: "保持唤醒已开启")]), // l10n-ignore
            MiniPanelContent(
                groups: [
                    .init(toolID: "codex", name: "Codex", status: .idle, rows: [
                        row("5h", "5 小时", 80), row("week", "本周", 41, reset: "4d 2h", pace: 0.45, shown: true)]), // l10n-ignore
                    .init(toolID: "claude", name: "Claude Code", status: .none, rows: [
                        row("5h", "5 小时", 59, shown: true)]), // l10n-ignore
                ],
                verdict: .init(text: "Codex 本周 · 额度充足，预计可撑到重置", tone: .ok), // l10n-ignore
                footnotes: [.init(text: "多设备同步已连续失败 3 次，请打开设置查看", warning: true)]), // l10n-ignore
            MiniPanelContent(
                groups: [.init(toolID: "codex", name: "Codex", status: .staleReading(minutes: 42), rows: [
                    row("5h", "5 小时", 80, .stale, pace: nil), row("week", "本周", nil, .reset, reset: nil, pace: nil)])]), // l10n-ignore
            MiniPanelContent(
                groups: [.init(toolID: "workbuddy", name: "WorkBuddy", status: .inUse,
                               big: .init(value: "1.2万", label: "今日积分"))]), // l10n-ignore
            MiniPanelContent(
                groups: [.init(toolID: "workbuddy", name: "WorkBuddy", status: .inUse,
                               big: .init(value: "328.6万", label: "今日 token", // l10n-ignore
                                          parts: .init(input: 384_000, output: 71_000, cacheRead: 2_740_000, cacheWrite: 91_000),
                                          footnote: "64 积分 · 48 次请求"))]), // l10n-ignore
            MiniPanelContent(
                groups: [.init(toolID: "doubaowork", name: "Doubao Work", status: .inUse,
                               big: .init(value: "7", label: "今日新建会话", note: "在设置里连接额度后，可显示剩余 %"))]), // l10n-ignore
            MiniPanelContent(
                groups: [.init(toolID: "claude", name: "Claude Code", account: 1, status: .inUse,
                               rows: [row("5h", "5 小时", 59, shown: true), row("week", "本周", 54, reset: "3d 4h", pace: 0.5)], // l10n-ignore
                               otherAccounts: [.init(number: 2, text: "未登录 · 5 小时 88% · 本周 71%")])], // l10n-ignore
                verdict: .init(text: "5 小时 · 额度充足，预计可撑到重置", tone: .ok)), // l10n-ignore
        ]
        let allSamples: [MiniPanelContent] = samples + doubaoPackageSamples()
        let schemes: [ColorScheme] = [.light, .dark]
        let content = VStack(spacing: 0) {
            ForEach(Array(schemes.enumerated()), id: \.offset) { _, scheme in
                HStack(alignment: .top, spacing: 16) {
                    ForEach(Array(allSamples.enumerated()), id: \.offset) { _, sample in
                        MiniPanelSampleCell(content: sample)
                    }
                }
                .padding(16)
                .background(scheme == .dark ? Color(red: 0.16, green: 0.15, blue: 0.2) : Color(red: 0.93, green: 0.92, blue: 0.95))
                .environment(\.colorScheme, scheme)
            }
        }
        MainActor.assumeIsolated {
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            if let image = renderer.nsImage, let tiff = image.tiffRepresentation,
               let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
            }
        }
        exit(0)
    }

    /// 截图用的数据：加 `--usage /path/usage.json` 就直接渲染这份数据（不跑采集器），
    /// 否则跑一遍采集器读本机真实数据。
    static func loadUsage() -> Usage? { loadUsageForShot() }

    static func loadUsageForShot() -> Usage? {
        var usage: Usage?
        if let idx = CommandLine.arguments.firstIndex(of: "--usage"),
           CommandLine.arguments.count > idx + 1 {
            let url = URL(fileURLWithPath: CommandLine.arguments[idx + 1])
            do {
                return try Usage.decode(from: Data(contentsOf: url))
            } catch {
                fputs("Tokei --usage: \(error)\n", stderr)
                return nil
            }
        }
        return usage
    }

    /// `--panel-shape`：把真实面板按窗口的轮廓（四角同一圆角）裁出来，放在一条模拟菜单栏下面，
    /// 用来检查顶角、底角的样子。
    /// `--backdrop-layer --skin wed --scheme light --shot out.png`：把真实窗口用的背景动画层（SkinLayerView，
    /// 系统动画引擎播放的那一层）按 380 × 700 画成一张图，检查它和静态版（SkinBackdrop）画的是不是一样。
    /// 画的是各图层动画的第一帧（模型值）；动起来的样子要装包后看。
    static func backdropLayer(path: String) {
        _ = NSApplication.shared
        let dark = !(CommandLine.arguments.firstIndex(of: "--scheme").map { CommandLine.arguments[$0 + 1] == "light" } ?? false)
        let view = SkinLayerView(frame: NSRect(x: 0, y: 0, width: 380, height: 700))
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        view.skin = SkinRuntime.current
        view.layout()
        guard let layer = view.layer,
              let ctx = CGContext(data: nil, width: 760, height: 1400, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(1) }
        // 底下垫一层近似的毛玻璃色，看得出半透明的皮肤底色。
        ctx.setFillColor(dark ? CGColor(gray: 0.16, alpha: 1) : CGColor(gray: 0.94, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 760, height: 1400))
        ctx.scaleBy(x: 2, y: 2)
        // 单独渲染一个图层时，它自己的「y 向下」翻转不生效（窗口里由上层合成时才翻）；这里手动翻过来，和窗口里看到的一致。
        if layer.isGeometryFlipped {
            ctx.translateBy(x: 0, y: 700)
            ctx.scaleBy(x: 1, y: -1)
        }
        layer.render(in: ctx)
        if let image = ctx.makeImage(),
           let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
        exit(0)
    }

    static func panelShape(path: String, scheme: ColorScheme) {
        RenderMode.offscreen = true
        NSApp.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        let usage = loadUsageForShot()
        MainActor.assumeIsolated {
            let store = Store(offline: isOffline)
            store.usage = usage
            store.lastUpdated = L("预览")
            let content = PanelView(store: store, scrollable: false)
                .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            guard let rendered = renderer.cgImage else { exit(1) }
            // ImageRenderer 会在图片顶部 / 底部留透明边：先裁到有内容的范围，面板顶边才真正贴着菜单栏。
            let panel: CGImage = {
                guard let provider = rendered.dataProvider, let data = provider.data,
                      let bytes = CFDataGetBytePtr(data), rendered.bitsPerPixel == 32 else { return rendered }
                let rowBytes = rendered.bytesPerRow
                func rowIsEmpty(_ y: Int) -> Bool {
                    for x in stride(from: 0, to: rendered.width, by: 4) where bytes[y * rowBytes + x * 4 + 3] != 0 { return false }
                    return true
                }
                var top = 0, bottom = rendered.height - 1
                while top < bottom, rowIsEmpty(top) { top += 1 }
                while bottom > top, rowIsEmpty(bottom) { bottom -= 1 }
                return rendered.cropping(to: CGRect(x: 0, y: top, width: rendered.width, height: bottom - top + 1)) ?? rendered
            }()
            let w = panel.width, h = panel.height
            let bar = 48, margin = 40          // 菜单栏 24pt、四周留的桌面（2x 像素）
            let cs = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(data: nil, width: w + margin * 2, height: h + bar + margin, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { exit(1) }
            // 桌面
            let desk = scheme == .light
                ? [CGColor(red: 0.95, green: 0.89, blue: 0.84, alpha: 1), CGColor(red: 0.84, green: 0.89, blue: 0.96, alpha: 1)]
                : [CGColor(red: 0.17, green: 0.14, blue: 0.28, alpha: 1), CGColor(red: 0.08, green: 0.16, blue: 0.32, alpha: 1)]
            if let gradient = CGGradient(colorsSpace: cs, colors: desk as CFArray, locations: [0, 1]) {
                ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: CGFloat(h + bar + margin)),
                                       end: CGPoint(x: CGFloat(w + margin * 2), y: 0), options: [])
            }
            // 面板：按窗口轮廓裁切，顶边贴在菜单栏下沿
            ctx.saveGState()
            ctx.translateBy(x: CGFloat(margin), y: 0)
            ctx.addPath(PanelContainerView.maskPath(
                in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)),
                radius: PanelContainerView.cornerRadius * 2))
            ctx.clip()
            ctx.draw(panel, in: CGRect(x: 0, y: 0, width: w, height: h))
            ctx.restoreGState()
            // 菜单栏
            ctx.setFillColor(scheme == .light ? CGColor(gray: 1, alpha: 0.62) : CGColor(gray: 0.08, alpha: 0.6))
            ctx.fill(CGRect(x: 0, y: h, width: w + margin * 2, height: bar + margin))
            if let image = ctx.makeImage(),
               let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
            }
        }
        exit(0)
    }

    /// `--page-shot`：走和真实相机按钮同一条路径（把面板放进真实的 NSHostingView，等数据加载完，
    /// 再套上「分享版」截下来），用来检查复制页面图的成品。和 `--shot` 的区别是数据页、项目页的内容
    /// 是加载完的，不是骨架屏。
    static func pageShot(path: String) {
        _ = NSApplication.shared
        RenderMode.offscreen = true
        var scheme: ColorScheme = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
        if let i = CommandLine.arguments.firstIndex(of: "--scheme"), CommandLine.arguments.count > i + 1 {
            scheme = CommandLine.arguments[i + 1] == "light" ? .light : .dark
        }
        NSApp.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        let usage = loadUsageForShot()
        OffscreenRender.suppressTips = true
        MainActor.assumeIsolated {
            let store = Store(offline: isOffline)
            store.usage = usage
            store.lastUpdated = L("更新 %@", DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short))
            // 窗口高度默认 640（和真实面板一样的画布），逼出滚动；--window-height 可改。
            var windowHeight: CGFloat = 640
            if let i = CommandLine.arguments.firstIndex(of: "--window-height"), CommandLine.arguments.count > i + 1,
               let h = Double(CommandLine.arguments[i + 1]) { windowHeight = CGFloat(h) }
            let layout = PanelLayoutContext(contentSize: CGSize(width: Theme.panelWidth, height: windowHeight))
            if CommandLine.arguments.contains("--lazy-test") {
                // 合成的懒加载列表：检查「先滚一遍再截」能截到没滚到过的行。
                let lazyHost = NSHostingView(rootView: ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(0..<60, id: \.self) { Text("Row \($0)").frame(maxWidth: .infinity, alignment: .leading).padding(6).background(Color.blue.opacity(0.2)) }
                    }.padding(8)
                }.frame(width: Theme.panelWidth, height: windowHeight))
                lazyHost.sizingOptions = []
                let lazyWindow = PanelWindow()
                lazyWindow.setContentSize(NSSize(width: Theme.panelWidth, height: windowHeight))
                lazyWindow.alphaValue = 0
                lazyWindow.contentView = PanelContainerView(content: lazyHost)
                lazyWindow.orderFrontRegardless()
                RunLoop.current.run(until: Date().addingTimeInterval(1))
                guard let image = PageShareImage.snapshotBody(host: lazyHost), let tiff = image.tiffRepresentation,
                      let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { exit(1) }
                try? png.write(to: URL(fileURLWithPath: path))
                exit(0)
            }
            let host = NSHostingView(rootView: PanelView(store: store, layout: layout))
            host.sizingOptions = []
            store.snapshotHost = host
            // 和真实面板一样的窗口（无边框 NSPanel）；放在屏幕上的真实位置，但完全透明，用户看不到。
            let window = PanelWindow()
            window.setContentSize(NSSize(width: Theme.panelWidth, height: windowHeight))
            window.setFrameOrigin(NSPoint(x: 120, y: 120))
            window.alphaValue = 0
            window.contentView = PanelContainerView(content: host)
            window.orderFrontRegardless()
            func spin(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
            spin(4)  // 数据页、项目页的内容是异步加载的
            var image: NSImage?
            var finished = false
            let modeName = CommandLine.arguments.firstIndex(of: "--mode").flatMap { CommandLine.arguments.indices.contains($0 + 1) ? CommandLine.arguments[$0 + 1] : nil } ?? "cards"
            let context = PageShareImage.Context(
                tint: Theme.accent, label: modeName == "cards" ? RangeKey.today.label : modeName,
                footer: [L("Tokei · 知度"), UsageSummaryBuilder.formatUpdatedLine(store.lastUpdated)]
                    .compactMap { $0 }.joined(separator: " · "))
            PageShareImage.capture(host: host, store: store, context: context) { image = $0; finished = true }
            while !finished { spin(0.05) }
            guard let image, let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
                fputs("Tokei --page-shot: render failed\n", stderr)
                exit(1)
            }
            do { try png.write(to: URL(fileURLWithPath: path)) } catch {
                fputs("Tokei --page-shot: \(error)\n", stderr)
                exit(1)
            }
        }
        exit(0)
    }

    static func run(path: String) {
        if CommandLine.arguments.contains("--menubar-sample") { menuBarSample(path: path) }
        if CommandLine.arguments.contains("--menubar-idle-sample") { menuBarIdleSample(path: path) }
        if CommandLine.arguments.contains("--hover-sample") { hoverSample(path: path) }
        if CommandLine.arguments.contains("--backdrop-layer") { backdropLayer(path: path) }
        if CommandLine.arguments.contains("--panel-shape") {
            _ = NSApplication.shared
            var scheme: ColorScheme = .dark
            if let i = CommandLine.arguments.firstIndex(of: "--scheme"), CommandLine.arguments.count > i + 1 {
                scheme = CommandLine.arguments[i + 1] == "light" ? .light : .dark
            }
            panelShape(path: path, scheme: scheme)
        }
        _ = NSApplication.shared
        RenderMode.offscreen = true
        // --scheme light|dark：指定外观；不写就跟随当前系统外观。
        var scheme: ColorScheme = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
        if let i = CommandLine.arguments.firstIndex(of: "--scheme"), CommandLine.arguments.count > i + 1 {
            scheme = CommandLine.arguments[i + 1] == "light" ? .light : .dark
        }
        NSApp.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        let usage = loadUsageForShot()
        // --reset-feed <json>：用固定的公告数据渲染「额外重置动态」，不联网。
        if let idx = CommandLine.arguments.firstIndex(of: "--reset-feed"),
           CommandLine.arguments.count > idx + 1 {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[idx + 1]))
                CodexResetMonitor.shared.usePreview(try CodexResetFeed.decode(data))
                PanelView.showCodexResetForShot = true
            } catch {
                fputs("Tokei --reset-feed: \(error)\n", stderr)
            }
        }
        // --update-tag <版本号> [--update-skipped]：渲染「上游有新版本」/「已跳过」，不联网。
        if let idx = CommandLine.arguments.firstIndex(of: "--update-tag"),
           CommandLine.arguments.count > idx + 1 {
            Updater.shared.usePreview(tag: CommandLine.arguments[idx + 1],
                                      skipped: CommandLine.arguments.contains("--update-skipped"))
        }
        OffscreenRender.suppressTips = true
        defer { OffscreenRender.suppressTips = false }
        MainActor.assumeIsolated {
            let store = Store(offline: isOffline)
            store.usage = usage
            store.lastUpdated = L("预览")
            let content: AnyView
            if CommandLine.arguments.contains("--wrapped-sample") {
                // 数据页的内容是异步加载的，离屏截图里是空的；这个样本只用来检查「回顾」页的排版。
                var d = WrappedData()
                d.total_tokens = 17_430_000_000; d.total_cost = 8537.21; d.cost_cny = 1.05
                d.active_days = 134; d.streak_cur = 33; d.streak_max = 41
                d.busiest = WrappedBusiest(date: "2026-09-26", tokens: 1_090_000_000)
                d.top_model = WrappedModel(name: "GPT-5.6 Luna (Codex)", tokens: 9_000_000_000)
                d.first_day = "2026-03-23"
                d.hours = (0..<24).map { ($0 * 37) % 90 + 5 }
                // 离屏渲染画不出 ScrollView 的内容，所以这里不套滚动视图。
                content = AnyView(
                    WrappedView(data: d, period: .constant(.all))
                        .padding(Theme.outerPad)
                        .frame(width: Theme.panelWidth, alignment: .top)
                        .background { OffscreenGlass() }
                        .environment(\.colorScheme, scheme))
            } else {
                content = AnyView(PanelView(store: store, scrollable: false)
                    .environment(\.colorScheme, scheme))
            }
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            if let cg = renderer.cgImage {
                let rep = NSBitmapImageRep(cgImage: cg)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                }
            }
        }
        exit(0)
    }
}

// PR / 文档用单工具分享图（与卡片「复制此工具用量图」同一路径，避免 --shot 整面板截图）。
enum ShareShot {
    static func run(path: String) {
        _ = NSApplication.shared
        guard let usage = Shot.loadUsage() else { exit(1) }
        guard let toolIdx = CommandLine.arguments.firstIndex(of: "--tool"),
              CommandLine.arguments.count > toolIdx + 1 else {
            fputs("Tokei --share-shot: missing --tool <id>\n", stderr)
            exit(1)
        }
        let toolID = CommandLine.arguments[toolIdx + 1]
        let range: RangeKey = {
            if let rIdx = CommandLine.arguments.firstIndex(of: "--range"),
               CommandLine.arguments.count > rIdx + 1,
               let key = RangeKey(rawValue: CommandLine.arguments[rIdx + 1]) {
                return key
            }
            return .today
        }()
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        MainActor.assumeIsolated {
            guard let line = UsageSummaryBuilder.line(
                forToolID: toolID, usage: usage, range: range, visibility: .allVisible
            ) else {
                fputs("Tokei --share-shot: no usage for tool \(toolID)\n", stderr)
                exit(1)
            }
            guard let png = UsageShareImage.pngData(
                line: line, range: range, updated: L("更新于 %@", stamp)
            ) else {
                fputs("Tokei --share-shot: render failed\n", stderr)
                exit(1)
            }
            do {
                try png.write(to: URL(fileURLWithPath: path))
            } catch {
                fputs("Tokei --share-shot: \(error)\n", stderr)
                exit(1)
            }
        }
        exit(0)
    }
}

// 品牌 Logo(用于 app icon / 通知图标):珊瑚渐变 squircle + 白色知度符号。
struct LogoView: View {
    var body: some View {
        ZStack {
            ZStack {
                RoundedRectangle(cornerRadius: 185, style: .continuous)
                    .fill(LinearGradient(colors: [
                        Color(red: 0.97, green: 0.64, blue: 0.50),
                        Color(red: 0.90, green: 0.46, blue: 0.37),
                        Color(red: 0.82, green: 0.38, blue: 0.33)],
                        startPoint: .top, endPoint: .bottom))
                RoundedRectangle(cornerRadius: 185, style: .continuous)
                    .fill(LinearGradient(colors: [.white.opacity(0.28), .clear],
                        startPoint: .top, endPoint: .center))
                Image(systemName: "timer")
                    .font(.system(size: 440, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.20), radius: 22, y: 10)
            }
            .frame(width: 824, height: 824)
            .shadow(color: .black.opacity(0.28), radius: 34, y: 20)
        }
        .frame(width: 1024, height: 1024)
    }
}

enum Icon {
    static func run(path: String) {
        _ = NSApplication.shared
        MainActor.assumeIsolated {
            let r = ImageRenderer(content: LogoView())
            r.scale = 1
            if let cg = r.cgImage {
                let rep = NSBitmapImageRep(cgImage: cg)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                }
            }
        }
        exit(0)
    }
}

if GrokBotHelperManager.runIfRequested() {
    exit(0)
}

if GrokBotQuotaBridge.runIfRequested() {
    exit(0)
}

if ProviderCredentialStore.runIfRequested() {
    exit(0)
}

if LoginItemCommandLine.runIfRequested() {
    exit(0)
}

if let idx = CommandLine.arguments.firstIndex(of: "--make-icon") {
    let out = CommandLine.arguments.count > idx + 1
        ? CommandLine.arguments[idx + 1] : "/tmp/tokei_icon.png"
    Icon.run(path: out)
}

if let idx = CommandLine.arguments.firstIndex(of: "--lang"),
   CommandLine.arguments.count > idx + 1 {
    // 离屏截图检查各语言排版用：Tokei --lang en --shot /tmp/en.png
    L10n.forcedLanguage = AppLanguage(rawValue: CommandLine.arguments[idx + 1])
}

if CommandLine.arguments.contains("--no-backdrop") { RenderMode.transparentBackdrop = true }
if let idx = CommandLine.arguments.firstIndex(of: "--skin"),
   CommandLine.arguments.count > idx + 1 {
    // 离屏截图检查各皮肤用：Tokei --skin wed --shot /tmp/wed.png（rotate / glass / mon…sun），不改用户设置。
    SkinChoice.overrideForShot = CommandLine.arguments[idx + 1]
    // 悬停卡片样本这类不建 Store 的截图也要用上这套皮肤。
    SkinRuntime.current = SkinChoice.resolve(SkinChoice.stored, date: Date())
} else if CommandLine.arguments.contains(where: { $0.hasPrefix("--") && $0.hasSuffix("shot") || $0.hasSuffix("-sample") }),
          Bundle.main.bundleIdentifier != "com.tokei.app",
          let installed = UserDefaults(suiteName: "com.tokei.app")?.string(forKey: SkinChoice.defaultsKey) {
    // 没指定 --skin 的离屏截图：照装好的 Tokei 当前用的皮肤画（只读，不改设置）。
    // swift build 出来的裸程序不在 .app 包里、没有 com.tokei.app 这个身份，
    // 默认读的是另一份空设置（~/Library/Preferences/Tokei.plist），会按「每日轮换」画成别的皮肤。
    SkinChoice.overrideForShot = installed
    SkinRuntime.current = SkinChoice.resolve(installed, date: Date())
}

if let idx = CommandLine.arguments.firstIndex(of: "--mode"),
   CommandLine.arguments.count > idx + 1 {
    let modes: [String: PanelView.PanelMode] = [
        "cards": .cards, "settings": .settings, "dashboard": .dashboard,
        "quota": .quotaHistory, "tools": .tools, "accounts": .accounts, "projects": .projects,
    ]
    PanelView.initialMode = modes[CommandLine.arguments[idx + 1]] ?? .cards
}

if let idx = CommandLine.arguments.firstIndex(of: "--expand"), CommandLine.arguments.count > idx + 1 {
    PanelView.initialExpandedTools = Set(CommandLine.arguments[idx + 1].split(separator: ",").map(String.init))
}
// 只读 fixture 只能用于卡片/额度离屏截图，不进入常规应用启动路径。
let offlineShot = Shot.isOffline
QuotaDetailRepository.fixtureMode = offlineShot
if let idx = CommandLine.arguments.firstIndex(of: "--quota-detail-json") {
    guard offlineShot, CommandLine.arguments.contains("--shot"),
          CommandLine.arguments.count > idx + 1,
          !CommandLine.arguments[idx + 1].hasPrefix("--"),
          PanelView.initialMode == .cards || PanelView.initialMode == .quotaHistory else {
        fputs("Tokei --quota-detail-json requires --usage <file> --shot <file> and cards/quota mode\n", stderr)
        exit(64)
    }
    let url = URL(fileURLWithPath: CommandLine.arguments[idx + 1])
    do {
        _ = try JSONDecoder().decode(QuotaDetailPayload.self, from: Data(contentsOf: url))
        QuotaDetailRepository.fixtureURL = url
    } catch {
        fputs("Tokei --quota-detail-json: \(error)\n", stderr)
        exit(65)
    }
}

if CommandLine.arguments.contains("--expand-models") {
    PanelView.expandModelsForShot = true
}
// 设置子页：--settings-page appearance|menubar|aiTools|privacy|sync|data；不写 = 目录。
// 旧名字（--tab general|reminders|tools、backup、maintenance）映射到现在装着它内容的子页，见 SettingsPage.named。
if let idx = CommandLine.arguments.firstIndex(of: "--settings-page") ?? CommandLine.arguments.firstIndex(of: "--tab"),
   CommandLine.arguments.count > idx + 1 {
    PanelView.initialSettingsPage = SettingsPage.named(CommandLine.arguments[idx + 1])
}
if let idx = CommandLine.arguments.firstIndex(of: "--settings-open"), CommandLine.arguments.count > idx + 1 {
    PanelView.initialSettingsOpen = Set(CommandLine.arguments[idx + 1].split(separator: ",").map(String.init))
}

if let idx = CommandLine.arguments.firstIndex(of: "--share-shot") {
    let out = CommandLine.arguments.count > idx + 1
        ? CommandLine.arguments[idx + 1] : "/tmp/tokei_share.png"
    ShareShot.run(path: out)
}

if let idx = CommandLine.arguments.firstIndex(of: "--shot") {
    let out = CommandLine.arguments.count > idx + 1
        ? CommandLine.arguments[idx + 1] : "/tmp/tokei_shot.png"
    Shot.run(path: out)
}

if let idx = CommandLine.arguments.firstIndex(of: "--page-shot") {
    let out = CommandLine.arguments.count > idx + 1
        ? CommandLine.arguments[idx + 1] : "/tmp/tokei_page.png"
    Shot.pageShot(path: out)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
