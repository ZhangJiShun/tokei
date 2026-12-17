import AppKit
import Foundation
import CoreGraphics

/// 统一的多工具、多账号「凭据健康 + 后台额度刷新 + 自动唤醒」编排引擎。
/// 替代原先各自为政的 `AutoWakeManager` 与 `CodexWakeManager`，所有工具共用：
/// - 单一壁钟调度器（不轮询、`.needsLogin` 严格受 30 分钟冷却约束，杜绝 2 秒空转死循环）；
/// - 睡眠/合盖暗唤醒防护（暗唤醒不启子进程，醒来清退避并留 2 分钟宽限）；
/// - 按工具串行工作队列 + 指数退避 + 原子落盘 + 日志轮转；
/// - `FSEventWatcher` 登录目录自愈（处于需登录/快到期态时，终端授权完即刻自动恢复绿灯与额度）；
/// - 统一的到期预警、失效提醒与连续失败通知。
final class WakeOrchestrator: ObservableObject {
    static let shared = WakeOrchestrator()

    @Published private(set) var busy: Set<WakeTargetID> = []
    @Published private(set) var binaryFound: [String: Bool] = [:]
    /// 状态或目标变化递增版本，驱动订阅它的 SwiftUI 视图精确刷新。
    @Published private(set) var revision: Int = 0

    /// 后台读到新额度或唤醒成功时，由 `AppDelegate` 注入以立刻刷新面板数据。
    var onUsageRefreshNeeded: (() -> Void)?

    private let providers: [String: WakeProvider]
    private let providerOrder: [String]
    private let stateURL: URL
    private let logURL: URL
    private let isAnyDisplayAwake: () -> Bool

    private let queue = DispatchQueue(label: "com.tokei.wake.orchestrator")
    private var workerQueues: [String: DispatchQueue] = [:]
    private let lock = NSLock()
    private let saveLock = NSLock()

    private var states: [WakeTargetID: WakeTargetState] = [:]
    private var running: Set<WakeTargetID> = []
    private var failureStreak: [WakeTargetID: Int] = [:]
    private var externalQuotaReady: Set<String> = []
    private var timer: DispatchSourceTimer?
    private var systemAwake = true
    private var started = false
    private var observers: [NSObjectProtocol] = []
    private var lastPreferenceSignature: String = ""

    /// 登录恢复自愈监听：仅当存在未登录/过期/快到期目标时才开启，零空闲开销。
    private let authWatcher = FSEventWatcher()
    private var watchedDirs: [String] = []
    private var authVerifyWorkItem: DispatchWorkItem?
    /// 上一次 `probeAuth` 时每个目标凭据文件的 `(mtime, size)` 指纹；仅当指纹真的变化时才由 FSEvents 自动复验。
    private var credentialSignatures: [WakeTargetID: String] = [:]
    /// 用户本次会话主动点过「登录/重新登录」的目标；回到 Tokei 面板时补做一次轻量验证后清除。
    private var pendingReloginTargets: Set<WakeTargetID> = []

    private struct PersistedStore: Codable {
        var version = 1
        var targets: [String: WakeTargetState] = [:]
    }

    init(
        providers: [WakeProvider] = [ClaudeWakeProvider(), CodexWakeProvider(), AntigravityWakeProvider()],
        stateURL: URL = TokeiPaths.wakeOrchestratorStateFile(),
        logURL: URL = TokeiPaths.wakeLogFile(),
        isAnyDisplayAwake: @escaping () -> Bool = WakeOrchestrator.anyDisplayAwake
    ) {
        var map: [String: WakeProvider] = [:]
        var order: [String] = []
        var initialBinaryFound: [String: Bool] = [:]
        var initialWorkers: [String: DispatchQueue] = [:]
        for provider in providers {
            map[provider.toolId] = provider
            order.append(provider.toolId)
            initialWorkers[provider.toolId] = DispatchQueue(
                label: "com.tokei.wake.worker.\(provider.toolId)",
                qos: .utility
            )
            initialBinaryFound[provider.toolId] = true
        }
        self.providers = map
        self.providerOrder = order
        self.stateURL = stateURL
        self.logURL = logURL
        self.isAnyDisplayAwake = isAnyDisplayAwake
        self.systemAwake = isAnyDisplayAwake()
        self.workerQueues = initialWorkers
        self.binaryFound = initialBinaryFound

        UserDefaults.standard.register(defaults: [
            AppPreferences.autoWakeEnabled.name: AppPreferences.autoWakeEnabled.defaultValue,
            AppPreferences.autoWakeAccountEnabledKey(1): true,
            AppPreferences.autoWakeAccountEnabledKey(2): true,
            AppPreferences.claudeBackgroundQuotaRefresh.name: AppPreferences.claudeBackgroundQuotaRefresh.defaultValue,
            AppPreferences.codexAutoWakeEnabled.name: AppPreferences.codexAutoWakeEnabled.defaultValue,
        ])
        loadOrMigrateStates()
    }

    deinit {
        timer?.cancel()
        authVerifyWorkItem?.cancel()
        authWatcher.stop()
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    // MARK: - 生命周期

    func start() {
        guard !started else { return }
        started = true
        log("启动统一调度器（已注册：\(providerOrder.joined(separator: ", "))）")
        refreshBinaries()
        queue.async { [weak self] in
            guard let self else { return }
            self.lastPreferenceSignature = self.preferenceSignature()
            self.rearm()
            self.syncAuthWatcher()
        }

        observers.append(NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self else { return }
                let sig = self.preferenceSignature()
                guard sig != self.lastPreferenceSignature else { return }
                let prevClaudePath = self.lastPreferenceSignature.components(separatedBy: "|").last
                let newClaudePath = sig.components(separatedBy: "|").last
                self.lastPreferenceSignature = sig
                if prevClaudePath != newClaudePath { self.refreshBinaries() }
                self.rearm()
                self.syncAuthWatcher()
                self.publish()
            }
        })

        let ws = NSWorkspace.shared.notificationCenter
        observers.append(ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.systemDidWake()
        })
        observers.append(ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { self?.systemAwake = false }
        })
        observers.append(ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async {
                guard let self, !self.systemAwake else { return }
                self.systemDidWake()
            }
        })
    }

    func refreshBinaries() {
        for toolId in providerOrder {
            guard let provider = providers[toolId] else { continue }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let found = provider.locateBinary() != nil
                DispatchQueue.main.async {
                    guard let self else { return }
                    if self.binaryFound[toolId] != found {
                        self.binaryFound[toolId] = found
                        self.revision &+= 1
                    }
                }
            }
        }
    }

    // MARK: - 公开查询与偏好接口

    func provider(for toolId: String) -> WakeProvider? {
        providers[toolId]
    }

    func targets(for toolId: String) -> [WakeTargetDescriptor] {
        providers[toolId]?.discoverTargets() ?? []
    }

    func state(for id: WakeTargetID) -> WakeTargetState {
        lock.lock()
        defer { lock.unlock() }
        return states[id] ?? WakeTargetState()
    }

    func isBinaryFound(for toolId: String) -> Bool {
        binaryFound[toolId] ?? true
    }

    func hasLocalLogin(for target: WakeTargetDescriptor) -> Bool {
        providers[target.id.tool]?.hasLocalLogin(target: target) ?? false
    }

    func isAutoWakeEnabled(_ id: WakeTargetID) -> Bool {
        let key = AppPreferences.wakeTargetEnabledKey(tool: id.tool, key: id.key)
        if UserDefaults.standard.object(forKey: key) == nil { return true }
        return UserDefaults.standard.bool(forKey: key)
    }

    func setAutoWakeEnabled(_ id: WakeTargetID, _ enabled: Bool) {
        let key = AppPreferences.wakeTargetEnabledKey(tool: id.tool, key: id.key)
        UserDefaults.standard.set(enabled, forKey: key)
        queue.async { [weak self] in
            self?.rearm()
            self?.syncAuthWatcher()
        }
        publish()
    }

    var claudeBackgroundRefreshEnabled: Bool {
        UserDefaults.standard.value(for: AppPreferences.claudeBackgroundQuotaRefresh)
    }

    /// 综合计算某个目标当前的运行模式：
    /// - 开了自动唤醒 -> `.wakeAndRefresh`
    /// - 关了自动唤醒：Claude 若开启「关唤醒时仍后台刷额度」则降级为 `.refreshOnly`（这个开关只管 Claude），否则 `.disabled`。
    func mode(for id: WakeTargetID) -> WakeChannelMode {
        let masterClaudeOn = id.tool != "claude" || UserDefaults.standard.value(for: AppPreferences.autoWakeEnabled)
        if masterClaudeOn && isAutoWakeEnabled(id) {
            return .wakeAndRefresh
        }
        if id.tool == "claude", let provider = providers[id.tool], provider.supportsBackgroundQuota, claudeBackgroundRefreshEnabled {
            return .refreshOnly
        }
        return .disabled
    }

    func presentation(for target: WakeTargetDescriptor, now: Int = Int(Date().timeIntervalSince1970)) -> WakePresentation {
        let st = state(for: target.id)
        let provider = providers[target.id.tool]
        return WakePresentationBuilder.resolve(
            mode: mode(for: target.id),
            binaryFound: isBinaryFound(for: target.id.tool),
            hasLocalLogin: provider?.hasLocalLogin(target: target) ?? false,
            supportsBackgroundQuota: provider?.supportsBackgroundQuota ?? false,
            state: st,
            now: now
        )
    }

    /// Claude 账号（按 orgId 或编号）映射到对应的后台通道目标。
    func claudeTarget(forOrg org: String?, number: Int) -> WakeTargetDescriptor? {
        let list = targets(for: "claude")
        if let org = org?.lowercased(),
           let hit = list.first(where: { state(for: $0.id).accountId?.lowercased() == org }) {
            return hit
        }
        let registry = ClaudeAccounts.load().accounts
        if let hit = list.first(where: { state(for: $0.id).accountId.flatMap { registry[$0]?.number } == number }) {
            return hit
        }
        return list.first(where: { ClaudeWakeProvider.slotNumber(from: $0.id) == number })
    }

    func claudeDisplayNumber(for target: WakeTargetDescriptor) -> Int {
        if let org = state(for: target.id).accountId?.lowercased(),
           let number = ClaudeAccounts.load().accounts[org]?.number {
            return number
        }
        return ClaudeWakeProvider.slotNumber(from: target.id) ?? target.displayOrder
    }

    /// 为账号页提供「为什么这个未登录账号读数过期」的直接诊断（例如后台登录已过期或从未登录）。
    func claudeQuotaDiagnostic(forOrg org: String, number: Int, now: Int = Int(Date().timeIntervalSince1970)) -> WakeAuthHealth? {
        guard let target = claudeTarget(forOrg: org, number: number) else { return nil }
        let health = WakeStateMachine.authHealth(
            state: state(for: target.id),
            hasLocalLogin: hasLocalLogin(for: target),
            binaryFound: isBinaryFound(for: "claude"),
            now: now
        )
        switch health {
        case .binaryMissing, .unconfigured, .expired:
            return health
        case .expiringSoon, .valid:
            return nil
        }
    }

    // MARK: - 外部联动事件

    /// 采集器每轮读到 Codex 额度后喂入（含 `auth_expired` 信号）。
    func observeCodex(_ codex: CodexReport) {
        let snapshot = WakeExternalQuota(
            reset5h: codex.fiveHourIsStale == true ? nil : codex.fiveHourResetTime,
            weekUsed: codex.weekIsStale == true ? nil : codex.weekPercent,
            weekReset: codex.weekResetTime,
            readAt: codex.quotaUpdatedAt,
            authExpired: codex.loginExpired == true
        )
        queue.async { [weak self] in
            guard let self, let provider = self.providers["codex"] else { return }
            let id = WakeTargetID.codexDefault
            let now = Self.now()
            self.lock.lock()
            let first = !self.externalQuotaReady.contains("codex")
            self.externalQuotaReady.insert("codex")
            var st = self.states[id] ?? WakeTargetState()
            let before = st
            self.lock.unlock()

            let notifyEvent = provider.applyExternalQuota(snapshot, into: &st, now: now)

            if st != before {
                self.setState(id, st)
                self.saveStates()
                self.syncAuthWatcher()
            }
            if let notifyEvent {
                self.deliverNotification(notifyEvent, targetId: id, displayLabel: "Codex")
            }
            if first || st != before {
                self.rearm()
            }
        }
    }

    /// 桌面端完成一键换号或检测到手动换号时调用：立刻重算 `desktopCovers` 并重排定时器。
    func notifyDesktopAccountChanged() {
        queue.async { [weak self] in
            guard let self else { return }
            let now = Self.now()
            guard let provider = self.providers["claude"] else { return }
            for target in provider.discoverTargets() {
                var st = self.state(for: target.id)
                let covers = provider.desktopCovers(target: target, state: st, now: now)
                if !covers && st.phase == .active && st.nextCheck > now + WakePolicy.activeCheckInterval {
                    st.nextCheck = now + WakePolicy.activeCheckInterval
                    self.setState(target.id, st)
                }
            }
            self.saveStates()
            self.rearm()
        }
    }

    // MARK: - 手动触发动作

    func triggerNow(_ id: WakeTargetID) {
        queue.async { [weak self] in
            self?.launchStep(id, force: true, authOnly: false)
        }
    }

    /// 终端重新登录后主动验证：只跑轻量 `probeAuth`，有效时立刻切回绿灯并顺手刷新一次额度。
    func verifyAuthNow(_ id: WakeTargetID) {
        queue.async { [weak self] in
            self?.launchStep(id, force: false, authOnly: true)
        }
    }

    func openLoginTerminal(for target: WakeTargetDescriptor, emailHint: String?) {
        guard let provider = providers[target.id.tool] else { return }
        let hint = emailHint ?? state(for: target.id).email
        provider.openLoginTerminal(target: target, emailHint: hint)
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingReloginTargets.insert(target.id)
            self.credentialSignatures[target.id] = self.credentialSignature(for: target, provider: provider)
            self.syncAuthWatcher(forceWatchTool: target.id.tool)
        }
    }

    /// 用户在终端完成授权并切回 Tokei 面板时触发一次轻量验证（只对本次点过「登录/重登」的目标跑一次，随后清空，绝不循环）。
    func verifyPendingReloginsIfNeeded() {
        queue.async { [weak self] in
            guard let self, self.systemAwake, !self.pendingReloginTargets.isEmpty else { return }
            let pending = self.pendingReloginTargets
            self.pendingReloginTargets.removeAll()
            for id in pending {
                self.launchStep(id, force: false, authOnly: true)
            }
        }
    }

    // MARK: - 调度器核心

    private func rearm() {
        timer?.cancel()
        let now = Self.now()
        lock.lock()
        let busyNow = running
        let readySet = externalQuotaReady
        lock.unlock()

        var earliest = now + 600
        for toolId in providerOrder {
            guard let provider = providers[toolId] else { continue }
            let binOK = isBinaryFound(for: toolId)
            let ready = provider.supportsBackgroundQuota || readySet.contains(toolId)
            for target in provider.discoverTargets() {
                if busyNow.contains(target.id) { continue }
                let st = state(for: target.id)
                let targetMode = mode(for: target.id)
                guard let due = WakeStateMachine.nextScheduledDue(
                    state: st,
                    mode: targetMode,
                    hasLocalLogin: provider.hasLocalLogin(target: target),
                    binaryFound: binOK,
                    readyForScheduling: ready,
                    now: now
                ) else { continue }
                earliest = min(earliest, due)
            }
        }
        let delay = systemAwake ? max(2, min(earliest - now, 600)) : 600
        WakeRuntimeSupport.armTimer(current: &timer, on: queue, delaySeconds: delay) { [weak self] in
            self?.tick()
            self?.rearm()
        }
    }

    private static func anyDisplayAwake() -> Bool {
        var count: UInt32 = 0
        // 没有在线显示器（无头 Mac、外接屏掉线）时无从判断暗唤醒，按醒着处理，免得唤醒一直停摆。
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return true }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return false }
        return displays.prefix(Int(count)).contains { CGDisplayIsAsleep($0) == 0 }
    }

    private func systemDidWake() {
        queue.async { [weak self] in
            guard let self else { return }
            // Power Nap 暗唤醒也会发 didWake，但显示器没亮；这时不算醒来，等 screensDidWake 再接手。
            guard self.isAnyDisplayAwake() else { self.systemAwake = false; return }
            self.systemAwake = true
            self.lock.lock()
            self.failureStreak.removeAll()
            self.lock.unlock()

            let now = Self.now()
            var changed = false
            for toolId in self.providerOrder {
                guard let provider = self.providers[toolId] else { continue }
                for target in provider.discoverTargets() {
                    var st = self.state(for: target.id)
                    // 处于登录过期态不因为醒来就清掉冷却；仅对正常窗口和睡眠打断导致的普通错误留 2 分钟宽限。
                    guard st.phase != .needsLogin, st.authExpiredAt == nil else { continue }
                    let lastFailed = st.phase == .error || st.lastWakeOK == false
                    if st.nextCheck <= now + WakePolicy.grace || lastFailed {
                        st.nextCheck = now + WakePolicy.grace
                        self.setState(target.id, st)
                        changed = true
                    }
                }
            }
            if changed { self.saveStates() }
            self.rearm()
        }
    }

    private func tick() {
        // 兜底纠正：暗唤醒后若错过了 screensDidWake，这里发现显示器已亮就恢复。
        if !systemAwake && isAnyDisplayAwake() { systemAwake = true }
        guard systemAwake else { return }
        let now = Self.now()
        lock.lock()
        let readySet = externalQuotaReady
        lock.unlock()

        for toolId in providerOrder {
            guard let provider = providers[toolId] else { continue }
            let binOK = isBinaryFound(for: toolId)
            let ready = provider.supportsBackgroundQuota || readySet.contains(toolId)
            for target in provider.discoverTargets() {
                let st = state(for: target.id)
                let targetMode = mode(for: target.id)
                guard let due = WakeStateMachine.nextScheduledDue(
                    state: st,
                    mode: targetMode,
                    hasLocalLogin: provider.hasLocalLogin(target: target),
                    binaryFound: binOK,
                    readyForScheduling: ready,
                    now: now
                ) else { continue }
                guard due <= now else { continue }
                let authBlocked = st.phase == .needsLogin || st.authExpiredAt != nil
                launchStep(target.id, force: false, authOnly: authBlocked)
            }
        }
    }

    private func launchStep(_ id: WakeTargetID, force: Bool, authOnly: Bool) {
        guard let worker = workerQueues[id.tool] else { return }
        lock.lock()
        let already = running.contains(id)
        if !already { running.insert(id) }
        lock.unlock()
        guard !already else { return }
        DispatchQueue.main.async { self.busy.insert(id) }
        worker.async { [weak self] in
            self?.runStep(id, force: force, authOnly: authOnly)
        }
    }

    private func runStep(_ id: WakeTargetID, force: Bool, authOnly: Bool) {
        defer {
            lock.lock()
            running.remove(id)
            lock.unlock()
            DispatchQueue.main.async { self.busy.remove(id) }
            queue.async { [weak self] in
                self?.rearm()
                self?.syncAuthWatcher()
            }
        }

        // 手动「立即唤醒」不受暗唤醒判断限制。
        guard force || queue.sync(execute: { systemAwake }) else { return }
        guard let provider = providers[id.tool],
              let target = provider.discoverTargets().first(where: { $0.id == id }) else { return }

        let now = Self.now()
        var st = state(for: id)
        let targetMode = mode(for: id)
        let label = displayLabel(for: target, provider: provider)

        guard provider.hasLocalLogin(target: target) else {
            if st.phase != .needsLogin {
                st.phase = .needsLogin
                st.nextCheck = now + WakePolicy.needsLoginRecheck
                setState(id, st)
                saveStates()
            }
            return
        }

        guard let binary = provider.locateBinary() else {
            DispatchQueue.main.async {
                if self.binaryFound[id.tool] != false {
                    self.binaryFound[id.tool] = false
                    self.revision &+= 1
                }
            }
            st.phase = .error
            st.lastErrorSummary = provider.missingBinaryMessage
            st.nextCheck = now + WakePolicy.unreadableRecheck
            if !force { st.nextCheck = backedOff(id, baseNext: st.nextCheck, failed: true, now: now) }
            setState(id, st)
            saveStates()
            return
        }
        DispatchQueue.main.async {
            if self.binaryFound[id.tool] != true {
                self.binaryFound[id.tool] = true
                self.revision &+= 1
            }
        }

        // 1. 主动通道（Claude）在本地门控前先看值不值得启动子进程（避免无谓消耗 CPU 和额度接口限流）。
        let covers = provider.desktopCovers(target: target, state: st, now: now)
        if !force && !authOnly && provider.supportsBackgroundQuota {
            let active = provider.hasRecentLocalActivity(after: st.lastCheckAt ?? 0)
            let isWindowWakeDue = WakeStateMachine.wakeDue(st, mode: targetMode, now: now)
            if !isWindowWakeDue && !WakeStateMachine.shouldReadActiveQuota(
                st,
                mode: targetMode,
                now: now,
                desktopCovers: covers,
                activitySinceLastRead: active
            ) {
                st.nextCheck = WakeStateMachine.activeNextCheck(
                    reset: st.lastKnownReset ?? now,
                    now: now,
                    desktopCovers: covers,
                    mode: targetMode
                )
                setState(id, st)
                saveStates()
                log("\(label) 本轮不读：窗口进行中，下次 \(TokeiLog.timestamp(st.nextCheck))")
                return
            }
        }

        // 2. 先做轻量凭据校验（主动通道每轮必验；被动通道在 authOnly / 疑似过期 / 强制测试时验）。
        let shouldProbeAuth = provider.supportsBackgroundQuota || authOnly || st.phase == .needsLogin || st.authExpiredAt != nil
        var justRecoveredFromAuth = false
        if shouldProbeAuth {
            let wasBlocked = st.phase == .needsLogin || st.authExpiredAt != nil
            let sigNow = credentialSignature(for: target, provider: provider)
            queue.async { [weak self] in self?.credentialSignatures[id] = sigNow }
            let authProbe = provider.probeAuth(target: target, binary: binary)
            let applied = WakeStateMachine.applyAuthProbe(st, probe: authProbe, now: now)
            st = applied.state
            if let event = applied.notification {
                deliverNotification(event, targetId: id, displayLabel: label)
            }
            if let org = st.accountId, let email = st.email, id.tool == "claude" {
                ClaudeAccounts.observeEmail(org: org, email: email)
            }
            // 凭据确认失效：立刻收手，绝对不调用 `/usage` 或 `executeWake`！
            if case .expired = authProbe {
                setState(id, st)
                saveStates()
                log("\(label) 凭据已过期，暂停执行，下次复查 \(TokeiLog.timestamp(st.nextCheck))")
                return
            }
            if case .unconfigured = authProbe {
                setState(id, st)
                saveStates()
                return
            }
            if wasBlocked, case .valid = authProbe {
                justRecoveredFromAuth = true
                log("\(label) 凭据已恢复有效")
                if !provider.supportsBackgroundQuota {
                    setState(id, st)
                    saveStates()
                    DispatchQueue.main.async { [weak self] in self?.onUsageRefreshNeeded?() }
                    return
                }
            } else if authOnly {
                setState(id, st)
                saveStates()
                return
            }
        }

        // 3. 吸收外部已知的周额度用尽提示。
        if let weekFullHint = provider.knownWeekFullUntil(target: target, state: st, now: now), weekFullHint > now {
            st.weekFullUntil = max(st.weekFullUntil ?? 0, weekFullHint)
        }
        if !force && WakeStateMachine.weekFull(st, now: now) && targetMode == .wakeAndRefresh {
            st.lastCheckAt = now
            st = WakeStateMachine.holdForWeek(st, now: now)
            setState(id, st)
            saveStates()
            log("\(label) 周额度已用尽，暂停至 \(TokeiLog.timestamp(st.nextCheck))")
            return
        }

        // 4. 分流执行：主动额度通道（Claude） vs 被动额度通道（Codex）。
        if provider.supportsBackgroundQuota {
            runActiveChannelStep(
                provider: provider,
                target: target,
                binary: binary,
                state: st,
                mode: targetMode,
                desktopCovers: covers,
                force: force || justRecoveredFromAuth,
                allowForcedWake: force,
                label: label
            )
        } else {
            runPassiveChannelStep(
                provider: provider,
                target: target,
                binary: binary,
                state: st,
                mode: targetMode,
                force: force,
                label: label
            )
        }
    }

    private func runActiveChannelStep(
        provider: WakeProvider,
        target: WakeTargetDescriptor,
        binary: String,
        state initial: WakeTargetState,
        mode: WakeChannelMode,
        desktopCovers: Bool,
        force: Bool,
        allowForcedWake: Bool,
        label: String
    ) {
        let now = Self.now()
        var st = initial
        var shouldWake = false
        var observedReading: WakeQuotaReading?

        if !force && !provider.readsQuotaForFree && WakeStateMachine.wakeDue(st, mode: mode, now: now) {
            shouldWake = true
        } else {
            guard let reading = provider.probeQuota(target: target, binary: binary, now: now) else {
                st.phase = .error
                st.lastCheckAt = now
                st.lastErrorSummary = "读取额度超时"
                st.nextCheck = backedOff(target.id, baseNext: now + WakePolicy.unreadableRecheck, failed: !force, now: now)
                setState(target.id, st)
                saveStates()
                log("\(label) 读额度超时，下次 \(TokeiLog.timestamp(st.nextCheck))")
                return
            }
            observedReading = reading
            let decision = WakeStateMachine.decideAfterQuotaProbe(
                st,
                mode: mode,
                reading: reading,
                now: now,
                force: allowForcedWake,
                desktopCovers: desktopCovers
            )
            st = decision.state
            shouldWake = decision.shouldWake
            if let event = decision.notification {
                deliverNotification(event, targetId: target.id, displayLabel: label)
            }
            // 上次唤醒没成、这次又要唤醒时不清零连续失败：否则每轮都从第 1 次算起，退避永远拉不长。
            if reading.recognized && !reading.authExpired && !(shouldWake && st.lastWakeOK == false) {
                _ = backedOff(target.id, baseNext: st.nextCheck, failed: false, now: now)
            }
        }

        if shouldWake {
            let outcome = provider.executeWake(target: target, binary: binary, now: Self.now())
            let doneAt = Self.now()
            let applied = WakeStateMachine.applyWakeOutcome(
                st,
                outcome: outcome,
                supportsBackgroundQuota: true,
                mode: mode,
                now: doneAt
            )
            st = applied.state
            if case .ok(let wakeReading, _, let how) = outcome {
                if let wakeReading { observedReading = wakeReading }
                _ = backedOff(target.id, baseNext: st.nextCheck, failed: false, now: doneAt)
                log("\(label)\(allowForcedWake ? "（手动）" : "") 唤醒成功 confirm=\(how) 重置=\(TokeiLog.timestamp(st.lastKnownReset)) 下次=\(TokeiLog.timestamp(st.nextCheck))")
            } else if case .failed(let reason) = outcome {
                if !allowForcedWake {
                    st.nextCheck = backedOff(target.id, baseNext: st.nextCheck, failed: true, now: doneAt)
                }
                log("\(label)\(allowForcedWake ? "（手动）" : "") 唤醒失败 连续=\(st.failCount) 下次=\(TokeiLog.timestamp(st.nextCheck)) | \(reason)")
            } else {
                log("\(label) 唤醒结束 状态=\(st.phase.rawValue) 下次=\(TokeiLog.timestamp(st.nextCheck))")
            }
            if let event = applied.notification {
                deliverNotification(event, targetId: target.id, displayLabel: label)
            }
        } else {
            log("\(label) 检查完成 模式=\(mode.rawValue) 状态=\(st.phase.rawValue) 重置=\(TokeiLog.timestamp(st.lastKnownReset)) 下次=\(TokeiLog.timestamp(st.nextCheck))")
        }

        setState(target.id, st)
        saveStates()

        if let reading = observedReading,
           provider.didObserveReading(target: target, state: st, reading: reading, now: Self.now()) {
            DispatchQueue.main.async { [weak self] in
                self?.onUsageRefreshNeeded?()
            }
        }
    }

    private func runPassiveChannelStep(
        provider: WakeProvider,
        target: WakeTargetDescriptor,
        binary: String,
        state initial: WakeTargetState,
        mode: WakeChannelMode,
        force: Bool,
        label: String
    ) {
        let now = Self.now()
        let end = initial.idleSince ?? initial.lastKnownReset ?? now
        let windowOver = (initial.lastKnownReset ?? 0) <= now
        let active = windowOver && provider.hasRecentLocalActivity(after: end)
        let decision = WakeStateMachine.decidePassiveWake(
            initial,
            mode: mode,
            now: now,
            userActiveSinceEnd: active,
            force: force
        )
        var st = decision.state
        setState(target.id, st)
        saveStates()
        guard decision.shouldWake else { return }

        let outcome = provider.executeWake(target: target, binary: binary, now: Self.now())
        let doneAt = Self.now()
        let applied = WakeStateMachine.applyWakeOutcome(
            st,
            outcome: outcome,
            supportsBackgroundQuota: false,
            mode: mode,
            now: doneAt
        )
        st = applied.state
        if case .failed = outcome, !force {
            st.nextCheck = backedOff(target.id, baseNext: st.nextCheck, failed: true, now: doneAt)
        } else if case .ok = outcome {
            _ = backedOff(target.id, baseNext: st.nextCheck, failed: false, now: doneAt)
        }
        setState(target.id, st)
        saveStates()

        log("\(label)\(force ? "（手动）" : "") 唤醒 状态=\(st.phase.rawValue) 重置≈\(TokeiLog.timestamp(st.lastKnownReset)) 下次=\(TokeiLog.timestamp(st.nextCheck))")
        if let event = applied.notification {
            deliverNotification(event, targetId: target.id, displayLabel: label)
        }
        if case .ok = outcome {
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                self?.onUsageRefreshNeeded?()
            }
        }
    }

    // MARK: - 登录目录自愈监听（FSEventWatcher）

    private func credentialSignature(for target: WakeTargetDescriptor, provider: WakeProvider) -> String {
        let fm = FileManager.default
        return provider.credentialFilePaths(for: target).map { path in
            guard let attrs = try? fm.attributesOfItem(atPath: path) else { return "\(path):missing" }
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            return "\(path):\(Int64(mtime * 1000)):\(size)"
        }.joined(separator: "|")
    }

    private func syncAuthWatcher(forceWatchTool: String? = nil) {
        let now = Self.now()
        var rawDirs: [String] = []
        for toolId in providerOrder {
            guard let provider = providers[toolId] else { continue }
            let targets = provider.discoverTargets()
            let needsWatch = (forceWatchTool == toolId) || targets.contains { target in
                let health = WakeStateMachine.authHealth(
                    state: state(for: target.id),
                    hasLocalLogin: provider.hasLocalLogin(target: target),
                    binaryFound: isBinaryFound(for: toolId),
                    now: now
                )
                switch health {
                case .unconfigured, .expired, .expiringSoon: return true
                case .binaryMissing, .valid: return false
                }
            }
            if needsWatch {
                for target in targets where credentialSignatures[target.id] == nil {
                    credentialSignatures[target.id] = credentialSignature(for: target, provider: provider)
                }
                rawDirs.append(contentsOf: provider.watchedAuthDirectories().map { FSEventWatcher.canonicalPath($0) })
            }
        }
        // 严格过滤掉任何覆盖 wake_state.json / wake.log 的目录，结构性杜绝自触发死循环。
        let sortedDirs = WakeAuthWatchFilter.safeWatchedDirectories(
            rawDirs,
            excludingStateFiles: [stateURL, logURL]
        )
        guard sortedDirs != watchedDirs else { return }
        watchedDirs = sortedDirs
        authWatcher.stop()
        guard !sortedDirs.isEmpty else { return }
        authWatcher.start(paths: sortedDirs, latency: 1.0, noDefer: false, queue: queue) { [weak self] paths, _ in
            self?.scheduleAuthRecoveryProbe(changedPaths: paths)
        }
    }

    private func scheduleAuthRecoveryProbe(changedPaths: [String]) {
        var credMap: [WakeTargetID: [String]] = [:]
        var targetLookup: [WakeTargetID: (WakeProvider, WakeTargetDescriptor)] = [:]
        for toolId in providerOrder {
            guard let provider = providers[toolId] else { continue }
            for target in provider.discoverTargets() {
                credMap[target.id] = provider.credentialFilePaths(for: target).map { FSEventWatcher.canonicalPath($0) }
                targetLookup[target.id] = (provider, target)
            }
        }
        let matched = WakeAuthWatchFilter.matchingTargets(
            changedPaths: changedPaths.map { FSEventWatcher.canonicalPath($0) },
            credentialFilesByTarget: credMap
        )
        guard !matched.isEmpty else { return }

        authVerifyWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.systemAwake else { return }
            let now = Self.now()
            for id in matched {
                guard let (provider, target) = targetLookup[id],
                      provider.hasLocalLogin(target: target) else { continue }
                let newSig = self.credentialSignature(for: target, provider: provider)
                guard newSig != self.credentialSignatures[id] else { continue }
                let health = WakeStateMachine.authHealth(
                    state: self.state(for: id),
                    hasLocalLogin: true,
                    binaryFound: self.isBinaryFound(for: id.tool),
                    now: now
                )
                switch health {
                case .expired, .expiringSoon, .unconfigured:
                    self.credentialSignatures[id] = newSig
                    self.launchStep(id, force: false, authOnly: true)
                case .valid, .binaryMissing:
                    break
                }
            }
        }
        authVerifyWorkItem = work
        queue.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    // MARK: - 退避、通知、持久化与日志

    private func backedOff(_ id: WakeTargetID, baseNext: Int, failed: Bool, now: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard failed else {
            failureStreak[id] = 0
            return baseNext
        }
        let streak = (failureStreak[id] ?? 0) + 1
        failureStreak[id] = streak
        return max(baseNext, now + WakePolicy.backoffDelay(streak: streak))
    }

    private func deliverNotification(_ event: WakeNotificationEvent, targetId: WakeTargetID, displayLabel: String) {
        switch event {
        case .authExpiringSoon(let days):
            WakeRuntimeSupport.notify(
                identifier: "tokei-wake-expiring-\(targetId.storageKey)",
                title: L("命令行登录即将到期"),
                body: L("%@ 命令行登录还有 %@ 天到期，打开「账号」页可一键续期。", displayLabel, "\(days)")
            )
        case .authExpired:
            WakeRuntimeSupport.notify(
                identifier: "tokei-wake-expired-\(targetId.storageKey)",
                title: L("命令行登录已过期"),
                body: L("%@ 命令行登录已过期，后台额度刷新与自动唤醒已暂停，打开「账号」页点击「重新登录」即可恢复。", displayLabel)
            )
        case .repeatedFailure(let count):
            WakeRuntimeSupport.notify(
                identifier: "tokei-wake-fail-\(targetId.storageKey)",
                title: L("自动唤醒失败"),
                body: L("%@ 连续 %@ 次自动唤醒失败，可以在「账号」页查看详情。", displayLabel, "\(count)")
            )
        }
    }

    private func displayLabel(for target: WakeTargetDescriptor, provider: WakeProvider) -> String {
        if target.id.tool == "claude" {
            let num = claudeDisplayNumber(for: target)
            return L("Claude 账号 %@", "\(num)")
        }
        if let group = AntigravityWakeGroup.from(target.id) {
            return "Antigravity · " + L(group.label)
        }
        return provider.displayName
    }

    private func preferenceSignature() -> String {
        let d = UserDefaults.standard
        let parts = [
            "\(d.value(for: AppPreferences.autoWakeEnabled))",
            "\(d.value(for: AppPreferences.claudeBackgroundQuotaRefresh))",
            "\(d.value(for: AppPreferences.codexAutoWakeEnabled))",
            providerOrder.flatMap { toolId in
                targets(for: toolId).map { "\(toolId):\($0.id.key)=\(isAutoWakeEnabled($0.id))" }
            }.joined(separator: ","),
            d.value(for: AppPreferences.autoWakeClaudePath),
        ]
        return parts.joined(separator: "|")
    }

    private func setState(_ id: WakeTargetID, _ state: WakeTargetState) {
        lock.lock()
        let changed = states[id] != state
        states[id] = state
        lock.unlock()
        if changed { publish() }
    }

    private func publish() {
        DispatchQueue.main.async { [weak self] in
            self?.revision &+= 1
        }
    }

    private func loadOrMigrateStates() {
        if let data = try? Data(contentsOf: stateURL),
           let store = try? JSONDecoder().decode(PersistedStore.self, from: data),
           store.version == 1 {
            var loaded: [WakeTargetID: WakeTargetState] = [:]
            for (rawKey, value) in store.targets {
                let parts = rawKey.split(separator: ":", maxSplits: 1).map(String.init)
                if parts.count == 2 {
                    loaded[WakeTargetID(tool: parts[0], key: parts[1])] = value
                }
            }
            lock.lock()
            states = loaded
            lock.unlock()
            return
        }

        // 首次升级：从旧版 autowake_state.json / codex_autowake_state.json 只读迁移，保留全部历史账号绑定与进度。
        var migrated: [WakeTargetID: WakeTargetState] = [:]
        for toolId in providerOrder {
            guard let provider = providers[toolId] else { continue }
            for (id, st) in provider.loadLegacyStates() {
                migrated[id] = st
            }
        }
        if !migrated.isEmpty {
            lock.lock()
            states = migrated
            lock.unlock()
            saveStates()
        }
    }

    private func saveStates() {
        lock.lock()
        let map = Dictionary(uniqueKeysWithValues: states.map { ($0.key.storageKey, $0.value) })
        lock.unlock()
        let store = PersistedStore(version: 1, targets: map)
        saveLock.lock()
        defer { saveLock.unlock() }
        try? AtomicFileStore.writePrivateJSON(store, to: stateURL, outputFormatting: [.sortedKeys], syncDirectory: false)
    }

    private func log(_ message: String) {
        TokeiLog.appendRotating(to: logURL, message: message, now: Self.now())
    }

    private static func now() -> Int { Int(Date().timeIntervalSince1970) }
}
