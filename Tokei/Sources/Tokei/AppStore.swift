import AppKit
import SwiftUI
import Combine
import GrokBotBridge
import ServiceManagement
import CryptoKit

final class RefreshTimestampModel: ObservableObject {
    @Published var lastUpdated: String = L("加载中…")
    private(set) var isVisible: Bool = RenderMode.offscreen
    private var pendingUpdated: String?

    func update(_ value: String) {
        if isVisible || RenderMode.offscreen {
            pendingUpdated = nil
            if lastUpdated != value { lastUpdated = value }
        } else {
            pendingUpdated = value
        }
    }

    func setVisible(_ visible: Bool) {
        isVisible = visible
        if visible, let pending = pendingUpdated {
            pendingUpdated = nil
            if lastUpdated != pending { lastUpdated = pending }
        }
    }
}

final class Store: ObservableObject {
    @Published var usage: UsageSnapshot? { didSet { usageRevision &+= 1 } }
    /// `usage` 每被赋值一次加一：面板拿它当缓存键（背景色等），不用逐字段比较整份用量。
    private(set) var usageRevision = 0
    /// 面板视图树的隐藏闸门：面板收起后不再把 Store 的变化转发给视图树，见 `StoreGate`。
    lazy var gate = StoreGate(source: objectWillChange)
    let panelTrimModel = PanelTrimModel()
    @Published var localUsage: UsageSnapshot? { didSet { recordResetEvidence(localUsage) } }
    @Published var allDevicesUsage: UsageSnapshot?
    let refreshTimestamp = RefreshTimestampModel()
    var lastUpdated: String {
        get { refreshTimestamp.lastUpdated }
        set { refreshTimestamp.update(newValue) }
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
    /// 打开面板那一刻正在用的工具（统计 id，优先的在前）：表盘这次先停在它们身上，见 `ActivityDialChoice`。
    var dialAutoCandidates: [String] = []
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
    /// 复制单张工具卡成图的瞬间为 true（和 `captureMode` 一起开）：卡片里的额度部分不进图。
    @Published var cardCaptureMode = false
    /// 面板内容的承载视图，复制页面图时从它截图。
    weak var snapshotHost: NSView?
    /// 正在跑刷新。空态卡片靠它区分「这个区间真没用量」和「还没刷出来」——
    /// 两者长得一模一样，但一个是结论，一个只是还没轮到。
    @Published var isRefreshing = false
    var lastLocalSuccessAt: Date?
    @Published var lastRefreshFailed = false
    @Published var quotaNavigationTool: String?
    /// 点了订阅到期通知要跳到的账号卡（工具键）；面板处理完清回 nil。
    @Published var subscriptionNavigationTool: String?
    let quotaAlerts = QuotaAlertCoordinator()
    private var quotaAlertsSubscription: AnyCancellable?

    // 外层应用接线回调（由启动壳层注入，保持 Store 单向解耦）。
    var onHidePanel: (() -> Void)?
    var onStatusNeedsRefresh: (() -> Void)?
    var onDynamicSettingsChanged: (() -> Void)?
    var onLocalUsageObserved: ((UsageSnapshot) -> Void)?
    var onQuotaAlertActiveTools: (() -> Set<String>)?
    var onRefreshSettled: (() -> Void)?

    func notifyStatusNeedsRefresh() { onStatusNeedsRefresh?() }
    func notifyDynamicSettingsChanged() { onDynamicSettingsChanged?() }

    var refreshDetails: String {
        let formatter = Fmt.hmsFormatter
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
    let quotaHistory: QuotaTrailStore
    private let offline: Bool
    let keepAwake = AwakeHold()
    let keyboardLock = KeyboardLock()
    let wipeScreen = WipeScreen()
    let sitReminder = SeatBreakReminder()
    var autoSyncTimer: Timer?
    private var autoSyncStartupWorkItem: DispatchWorkItem?
    private var autoSyncPaused = false
    private var autoSyncInterval: TimeInterval?
    private var lastSyncStartedAt: Date?

    @AppStorage("showAllDevices") var showAllDevices = true
    @AppStorage("syncEnabled") var syncEnabled = false

    private var retryCount = 0
    private var refreshInFlight = false { didSet { syncRefreshingFlag() } }
    var isRefreshRunning: Bool { refreshInFlight }
    private var forceQuotaPending = false
    /// 上一次发布出去的用量指纹（本机、全部设备、显示模式），内容没变就不重新赋值，免得白白唤醒界面。
    private var lastUsageFingerprint: String?

    /// `isRefreshing` 只给空态文案和刷新图标用：面板没开、且已有数据时，「开始刷新」不发布；
    /// 结束时若它还是 true 则照常发布。
    func syncRefreshingFlag() {
        guard isRefreshing != refreshInFlight else { return }
        if refreshInFlight && !popoverVisible && usage != nil { return }
        isRefreshing = refreshInFlight
    }

    private static func fingerprint(_ usage: UsageSnapshot) -> String {
        autoreleasepool {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(usage) else { return UUID().uuidString }
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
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
        quotaHistory = offline ? QuotaTrailStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tokei-shot-\(UUID().uuidString)/quota_history.json")
        ) : .shared
        // 清洁键盘和擦屏幕各有一层全屏遮罩，不能同时开；擦屏前先收起面板。
        wipeScreen.isBlocked = { [weak self] in self?.keyboardLock.locked ?? false }
        wipeScreen.hidePanel = { [weak self] in self?.onHidePanel?() }
        keyboardLock.hidePanel = { [weak self] in self?.onHidePanel?() }
        keepAwake.onStateChange = { [weak self] in self?.onStatusNeedsRefresh?() }
        keyboardLock.isBlocked = { [weak self] in self?.wipeScreen.active ?? false }
        quotaAlertsSubscription = quotaAlerts.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        refreshSkin()
    }

    func applyDisplayMode(updateStatusTitle: Bool = true) {
        usage = ((syncEnabled && showAllDevices) ? (allDevicesUsage ?? localUsage) : localUsage)?.quotasForPresentation()
        if updateStatusTitle {
            onStatusNeedsRefresh?()
        }
    }

    /// 本机读到的周额度交给额外重置提醒做佐证（周额度提前回满 = 发生了额外重置，见 `ResetLocalEvidence`）。
    /// 只看本机读数；离屏截图和只读 fixture 不记。
    private func recordResetEvidence(_ usage: UsageSnapshot?) {
        guard let usage, !offline, !RenderMode.offscreen else { return }
        let now = Int(Date().timeIntervalSince1970)
        let codex = usage.codexStat
        if codex.weekIsStale != true, let used = codex.weekPercent, let reset = codex.weekResetTime {
            ResetLocalEvidence.shared.observe(ResetSource.codex.slug, .init(key: "codex", used: used, reset: reset,
                                                            at: codex.quotaUpdatedAt ?? now))
        }
        let claude = usage.claudeStat
        if let live = claude.accountRows?.first(where: \.isSignedIn) {
            if live.weekStale != true, let used = live.weekPct, let reset = live.weekResetAt {
                ResetLocalEvidence.shared.observe(ResetSource.claude.slug, .init(key: "claude|" + live.orgKey, used: used, reset: reset,
                                                                 at: live.quotaUpdatedAt ?? now))
            }
        } else if claude.weekStale != true, let used = claude.weekPct, let reset = claude.weekResetAt {
            ResetLocalEvidence.shared.observe(ResetSource.claude.slug, .init(key: "claude", used: used, reset: reset,
                                                             at: claude.quotaUpdatedAt ?? now))
        }
    }

    func primeCachedUsage() {
        guard !offline else { return }
        guard usage == nil, let local = UsageFeedLoader.loadCachedUsage() else { return }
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

    func refresh(prewarmQuotaDetail: Bool = false, forceQuotaRefresh: Bool = false) {
        guard !offline else { return }
        ResetMonitor.refreshAll()
        quotaDetailPrewarmPending = quotaDetailPrewarmPending || prewarmQuotaDetail
        if forceQuotaRefresh { forceQuotaPending = true }
        if refreshInFlight {
            if forceQuotaRefresh { followUpRefresh = true }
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
        QuotaDetailSource.shared.load(force: true)
    }

    private func performRefresh() {
        lastRefreshStartedAt = Date()
        let startedAt = lastRefreshStartedAt
        // 还没有任何数据（首次建索引）或上一轮超时了：给足时间；平时卡住就早点放弃这一轮。
        let timeout = (usage == nil || lastRefreshTimedOut)
            ? UsageFeedLoader.fullScanTimeout : UsageFeedLoader.routineScanTimeout
        let forceQuota = forceQuotaPending
        forceQuotaPending = false
        UsageFeedLoader.load(timeout: timeout, forceQuotaRefresh: forceQuota) { [weak self] u in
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
            self.assign(\.lastRefreshFailed, false)
            self.retryCount = 0
            self.assign(\.loadError, nil)
            self.onLocalUsageObserved?(local)
            WakeOrchestrator.shared.observeCodex(local.codexStat)
            self.quotaAlerts.observe(local, activeTools: self.onQuotaAlertActiveTools?() ?? [])
            SubscriptionReminderNotifier.observe(local)
            self.mergePeersAndPublish(local: local, isFullRefresh: true)
        }
    }

    private func mergePeersAndPublish(local: UsageSnapshot, isFullRefresh: Bool) {
        if mergeInFlight {
            if isFullRefresh {
                pendingFullMergeLocal = local
            } else {
                pendingPeerReloadDuringMerge = true
            }
            return
        }
        mergeInFlight = true

        let syncEnabled = self.syncEnabled
        let syncing = self.syncing
        let currentPeers = self.peers
        let showAllDevices = self.showAllDevices
        let prevFingerprint = self.lastUsageFingerprint
        let hasUsage = self.usage != nil
        let syncManager = self.syncManager
        let skippedPeerReloadForActiveSync = isFullRefresh && syncEnabled && syncing && !currentPeers.isEmpty
        if !skippedPeerReloadForActiveSync {
            pendingPeerReloadAfterRefresh = false
            pendingPeerReloadDuringMerge = false
        }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            var allDevices = local
            let newPeers: [PeerDevice]
            let peerIssues: [PeerLoadIssue]?
            if syncEnabled {
                if skippedPeerReloadForActiveSync {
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
                if isFullRefresh {
                    self.lastLocalSuccessAt = Date()
                    self.recordQuotaHistory(local, claudeQuotaSource: allDevices)
                    self.lastUpdated = L("更新 %@", Fmt.hmsFormatter.string(from: Date()))
                }
                self.onStatusNeedsRefresh?()
                if isFullRefresh {
                    self.prewarmQuotaDetailIfReady()
                }

                self.mergeInFlight = false
                if let nextLocal = self.pendingFullMergeLocal {
                    self.pendingFullMergeLocal = nil
                    self.mergePeersAndPublish(local: nextLocal, isFullRefresh: true)
                } else if self.pendingPeerReloadDuringMerge {
                    self.pendingPeerReloadDuringMerge = false
                    if let latestLocal = self.localUsage {
                        self.mergePeersAndPublish(local: latestLocal, isFullRefresh: false)
                    }
                }

                if isFullRefresh {
                    self.finishRefresh()
                }
            }
        }
    }

    private func prewarmQuotaDetailIfReady() {
        // 不再要求「没有排队中的刷新」：面板开着时刷新很密，那个条件几乎总为真，
        // 预热就一直轮空。重入由 QuotaDetailRepository 自己的门闩挡，且 60 秒内周期未变直接复用内存结果。
        guard quotaDetailPrewarmPending, popoverVisible else { return }
        quotaDetailPrewarmPending = false
        QuotaDetailSource.shared.load(force: false)
    }

    private func finishRefresh() {
        refreshInFlight = false
        if followUpRefresh {
            followUpRefresh = false
            DispatchQueue.main.async { [weak self] in self?.refresh() }
        } else if pendingPeerReloadAfterRefresh {
            pendingPeerReloadAfterRefresh = false
            if let local = localUsage {
                mergePeersAndPublish(local: local, isFullRefresh: false)
            }
        }
        onRefreshSettled?()
    }

    /// 面板长时间关闭后释放重型视图与数据缓存（保留磁盘文件，下次打开秒读）。
    func trimIdleMemoryCaches() {
        guard !popoverVisible else { return }
        panelTrimModel.isTrimmed = true
        panelTrimModel.token &+= 1
        DashboardRepository.shared.clearMemoryCache()
        QuotaDetailSource.shared.clearMemoryCache()
    }

    func restoreFromIdleTrim() {
        if panelTrimModel.isTrimmed {
            panelTrimModel.isTrimmed = false
        }
    }

    /// 本轮刷新进行中又来了外部变化（Claude 换号）：这一轮可能已经读过旧数据，结束后再补一轮。
    private var followUpRefresh = false
    /// 同步进行中若当前这轮刷新跳过了对端重读或完整刷新失败，刷新收尾时补一次对端重读（不再重扫本机）。
    private var pendingPeerReloadAfterRefresh = false
    /// 串行化完整刷新与仅重读 peers 的合并发布，防止并发交错或旧结果覆盖新结果。
    private var mergeInFlight = false
    private var pendingFullMergeLocal: UsageSnapshot?
    private var pendingPeerReloadDuringMerge = false
    /// 同步成功后直接复用本机刷新结果的最长有效期（秒）；过期或上次失败时走完整刷新。
    static let syncLocalReuseTTL: TimeInterval = 60

    /// 外部信号要求尽快刷新：没在刷就立刻刷；正在刷就等这一轮结束再补一轮（`refresh()` 遇到进行中会直接放弃）。
    func refreshForExternalChange() {
        guard refreshInFlight else { refresh(); return }
        followUpRefresh = true
    }

    /// Codex 额度和模型 token 统计只用本机；Claude 额度本机读不到时，由其他设备合并进来，
    /// 所以三个 Claude 额度取合并后的值（没开同步或没有 peer 时，两者相同）。
    /// 这次记下的 Claude 额度是哪个账号的：只有两个以上账号、且额度读数来自本机当前登录的那个账号时才标。
    private static func liveClaudeOrg(_ usage: UsageSnapshot, source: UsageSnapshot) -> String? {
        guard let live = usage.claudeStat.accountRows?.first(where: { $0.isSignedIn }),
              live.quotaUpdatedAt == source.claudeStat.quotaUpdatedAt else { return nil }
        return live.orgKey
    }

    private func recordQuotaHistory(_ usage: UsageSnapshot, claudeQuotaSource: UsageSnapshot) {
        let claudeRange = usage.claudeStat.periods.get(.today)
        let codexRange = usage.codexStat.periods.get(.today)
        let claudeModels = claudeRange.modelRows.reduce(into: [String: Int]()) { totals, model in
            guard model.modelName != "合成" else { return } // l10n-ignore
            totals[model.modelName, default: 0] += model.inputTokens + model.outputTokens + model.cacheReadTokens + model.cacheWriteTokens
        }
        let codexModels = codexRange.modelRows.reduce(into: [String: Int]()) { totals, model in
            totals[model.modelName, default: 0] +=
                model.inputTokens + model.outputTokens + model.cacheReadTokens + model.cacheWriteTokens
        }
        let now = Date()
        let nowEpoch = now.timeIntervalSince1970
        let agyWindows = usage.antigravityStat.remainingByWindow(at: now).filter { key, _ in
            guard key.hasPrefix("antigravity-") && key.hasSuffix("-weekly") else { return false }
            let winUpdated = usage.antigravityStat.quotaWindows.first(where: { $0.id == key })?.updatedEpoch
                ?? usage.antigravityStat.updatedEpoch.map(Double.init)
            guard let winUpdated else { return false }
            return nowEpoch - winUpdated <= 600
        }
        quotaHistory.record(QuotaCapture(
            claudeFiveHourRemaining: claudeQuotaSource.claudeStat.fiveHourStale == true
                ? nil : claudeQuotaSource.claudeStat.fiveHourPct.map { 100 - $0 },
            claudeWeekRemaining: claudeQuotaSource.claudeStat.weekStale == true
                ? nil : claudeQuotaSource.claudeStat.weekPct.map { 100 - $0 },
            claudeFableWeekRemaining: claudeQuotaSource.claudeStat.fableWeekStale == true
                ? nil : claudeQuotaSource.claudeStat.fableWeekPct.map { 100 - $0 },
            codexWeekRemaining: usage.codexStat.weekIsStale == true
                ? nil : usage.codexStat.weekPercent.map { 100 - $0 },
            grokRemaining: usage.grokStat.staleFlag == true
                ? nil : usage.grokStat.usedPctNow.map { 100 - $0 },
            claudeOrg: Self.liveClaudeOrg(usage, source: claudeQuotaSource),
            claudeModelTotals: claudeModels,
            codexModelTotals: codexModels,
            antigravityRemaining: agyWindows,
            antigravityUpdated: usage.antigravityStat.updatedEpoch,
            claudeUpdated: claudeQuotaSource.claudeStat.quotaUpdatedAt,
            codexUpdated: usage.codexStat.quotaUpdatedAt,
            grokUpdated: usage.grokStat.quotaUpdatedAt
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
        lastSyncStartedAt = Date()
        syncing = true
        syncStatus = L("正在同步")
        syncSucceeded = nil
        syncDetail = ""
        let deviceID = SyncManager.normalizedDeviceID(cfg.device_id)
        let syncDir = SyncManager.resolvedSyncDir(cfg)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let snapshotCommand = UsageFeedLoader.syncSnapshotCommand(deviceID: deviceID, syncDir: syncDir)
            DispatchQueue.main.async {
                guard let self else { return }
                self.syncManager.synchronize(snapshotCommand: snapshotCommand) { [weak self] result in
                    guard let self else { return }
                    self.syncing = false
                    self.syncDetail = Lingo.normalizedSyncOutput(result.output)
                    if result.succeeded {
                        self.syncSucceeded = true
                        self.syncFailStreak = 0
                        self.syncStatus = L("已同步 %@", Fmt.hmFormatter.string(from: Date()))
                        self.refreshAfterSuccessfulSync()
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
                    self.onStatusNeedsRefresh?()
                }
            }
        }
    }

    static func shouldReuseLocalUsageAfterSync(
        localUsage: UsageSnapshot?,
        lastLocalSuccessAt: Date?,
        lastRefreshFailed: Bool,
        now: Date = Date(),
        maxAge: TimeInterval = syncLocalReuseTTL
    ) -> Bool {
        guard !lastRefreshFailed, localUsage != nil else { return false }
        guard let lastLocalSuccessAt else { return false }
        let age = now.timeIntervalSince(lastLocalSuccessAt)
        return age >= 0 && age <= maxAge
    }

    private func refreshAfterSuccessfulSync() {
        guard !refreshInFlight else {
            pendingPeerReloadAfterRefresh = true
            return
        }
        if Self.shouldReuseLocalUsageAfterSync(
            localUsage: localUsage,
            lastLocalSuccessAt: lastLocalSuccessAt,
            lastRefreshFailed: lastRefreshFailed
        ), let local = localUsage {
            mergePeersAndPublish(local: local, isFullRefresh: false)
            return
        }
        refresh()
    }

    func startAutoSync(minutes: Int) {
        guard !offline else { return }
        stopAutoSync()
        guard syncEnabled else { return }
        let interval = TimeInterval(minutes * 60)
        autoSyncInterval = interval
        guard !autoSyncPaused else { return }
        scheduleAutoSync(after: interval)
        let startupWorkItem = DispatchWorkItem { [weak self] in
            guard let self, !self.autoSyncPaused, self.autoSyncInterval != nil else { return }
            self.autoSyncStartupWorkItem = nil
            self.doSync()
        }
        autoSyncStartupWorkItem = startupWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: startupWorkItem)
    }

    private func scheduleAutoSync(after delay: TimeInterval) {
        guard !autoSyncPaused, let interval = autoSyncInterval else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: max(0.01, delay), repeats: false) { [weak self] _ in
            guard let self, !self.autoSyncPaused, self.autoSyncInterval != nil else { return }
            self.doSync()
            self.scheduleAutoSync(after: interval)
        }
        timer.tolerance = min(max(interval * 0.1, 10), 60)
        autoSyncTimer = timer
    }

    func setAutoSyncPaused(_ paused: Bool) {
        guard autoSyncPaused != paused else { return }
        autoSyncPaused = paused
        autoSyncStartupWorkItem?.cancel()
        autoSyncStartupWorkItem = nil
        autoSyncTimer?.invalidate()
        autoSyncTimer = nil
        guard !autoSyncPaused, let interval = autoSyncInterval, syncEnabled, !offline else { return }
        scheduleAutoSync(after: BackgroundPausePolicy.delay(lastRun: lastSyncStartedAt, interval: interval, now: Date()))
    }

    func stopAutoSync() {
        autoSyncStartupWorkItem?.cancel()
        autoSyncStartupWorkItem = nil
        autoSyncTimer?.invalidate()
        autoSyncTimer = nil
        autoSyncInterval = nil
    }
}
