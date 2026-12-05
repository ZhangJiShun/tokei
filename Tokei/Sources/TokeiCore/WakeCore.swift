import Foundation

// 通用「凭据健康 + 后台额度刷新 + 自动唤醒」核心层（纯 Foundation，零 UI 依赖）。
// 所有工具（Claude、Codex 及未来新增订阅工具）共用同一套状态机、退避规则、凭据分类与界面呈现推导，
// 防止不同工具之间状态漂移、假绿灯、过期藏按钮或 2 秒空转死循环。

// MARK: - 目标标识与运行模式

public struct WakeTargetID: Codable, Hashable, Sendable {
    public var tool: String
    public var key: String

    public init(tool: String, key: String) {
        self.tool = tool
        self.key = key
    }

    public var storageKey: String { "\(tool):\(key)" }

    public static func claude(slot: Int) -> WakeTargetID {
        WakeTargetID(tool: "claude", key: "acct\(slot)")
    }

    public static let codexDefault = WakeTargetID(tool: "codex", key: "default")
}

public struct WakeTargetDescriptor: Equatable, Sendable {
    public var id: WakeTargetID
    public var displayOrder: Int
    public var configDir: String?
    public var defaultLabel: String

    public init(id: WakeTargetID, displayOrder: Int, configDir: String? = nil, defaultLabel: String) {
        self.id = id
        self.displayOrder = displayOrder
        self.configDir = configDir
        self.defaultLabel = defaultLabel
    }
}

/// 每个目标槽位的运行模式：把「后台只读刷额度」与「自动唤醒 5h 窗口」解耦。
public enum WakeChannelMode: String, Codable, Equatable, CaseIterable, Sendable {
    /// 后台刷额度 + 窗口结束后自动唤醒。
    case wakeAndRefresh
    /// 仅后台只读刷新未登录账号额度（不发唤醒消息、不花 token、不开新窗口）。
    case refreshOnly
    /// 完全停用（不跑任何后台命令）。
    case disabled
}

// MARK: - 凭据健康与窗口阶段（正交拆分）

public enum WakeAuthHealth: Equatable, Sendable {
    case binaryMissing
    case unconfigured
    case expired(since: Int?, reason: String?)
    case expiringSoon(expiresAt: Int, daysLeft: Int)
    case valid(verifiedAt: Int?, expiresAt: Int?)

    public var blocksExecution: Bool {
        switch self {
        case .binaryMissing, .unconfigured, .expired: return true
        case .expiringSoon, .valid: return false
        }
    }

    public var isExpired: Bool {
        if case .expired = self { return true }
        return false
    }
}

public enum WakeAuthProbeResult: Equatable, Sendable {
    case valid(email: String?, accountId: String?, expiresAt: Int?)
    case expired(reason: String?)
    case unconfigured
    case transientError(String)
}

public enum WakeWindowPhase: String, Codable, Equatable, Sendable {
    case unknown
    case active
    case waitingGrace
    case idle
    case weekFull
    case rateLimited
    case needsLogin
    case error
}

// MARK: - 额度读数、外部读数与唤醒结果

public struct WakeQuotaReading: Equatable, Sendable {
    public var sessionUsed: Double?
    public var sessionReset: Int?
    public var weekUsed: Double?
    public var weekReset: Int?
    public var modelWeekUsed: Double?
    public var modelWeekReset: Int?
    public var recognized: Bool
    public var authExpired: Bool
    public var unavailable: Bool

    public init(
        sessionUsed: Double? = nil,
        sessionReset: Int? = nil,
        weekUsed: Double? = nil,
        weekReset: Int? = nil,
        modelWeekUsed: Double? = nil,
        modelWeekReset: Int? = nil,
        recognized: Bool = false,
        authExpired: Bool = false,
        unavailable: Bool = false
    ) {
        self.sessionUsed = sessionUsed
        self.sessionReset = sessionReset
        self.weekUsed = weekUsed
        self.weekReset = weekReset
        self.modelWeekUsed = modelWeekUsed
        self.modelWeekReset = modelWeekReset
        self.recognized = recognized
        self.authExpired = authExpired
        self.unavailable = unavailable
    }
}

public struct WakeExternalQuota: Equatable, Sendable {
    public var reset5h: Int?
    public var weekUsed: Double?
    public var weekReset: Int?
    public var readAt: Int?
    public var authExpired: Bool

    public init(
        reset5h: Int? = nil,
        weekUsed: Double? = nil,
        weekReset: Int? = nil,
        readAt: Int? = nil,
        authExpired: Bool = false
    ) {
        self.reset5h = reset5h
        self.weekUsed = weekUsed
        self.weekReset = weekReset
        self.readAt = readAt
        self.authExpired = authExpired
    }
}

public enum WakeExecutionOutcome: Equatable, Sendable {
    case ok(reading: WakeQuotaReading?, estimatedReset: Int?, confirmMethod: String)
    case authExpired(reason: String)
    case weekLimit(resetAt: Int?)
    case rateLimited(reason: String)
    case failed(reason: String)
}

public enum WakeNotificationEvent: Equatable, Sendable {
    case authExpiringSoon(daysLeft: Int)
    case authExpired(reason: String?)
    case repeatedFailure(count: Int)
}

// MARK: - 统一持久化状态

public struct WakeTargetState: Codable, Equatable, Sendable {
    public var phase: WakeWindowPhase = .unknown
    public var email: String?
    /// 对应账号的稳定组织/账号标识（如 Claude 小写 orgId UUID）。
    public var accountId: String?
    public var authVerifiedAt: Int?
    public var authExpiresAt: Int?
    public var authExpiredAt: Int?
    public var authExpiredReason: String?
    /// 通知去重标记（如 `"expired"` 或 `"expiring:<epoch>"`），恢复登录后自动清零。
    public var authNotifiedState: String?
    public var nextCheck: Int = 0
    public var idleSince: Int?
    public var lastKnownReset: Int?
    public var lastCheckAt: Int?
    public var lastQuotaAt: Int?
    public var lastWakeAt: Int?
    public var lastWakeOK: Bool?
    public var lastWakeReset: Int?
    public var failCount: Int = 0
    public var failureNotified: Bool = false
    public var limitedStreak: Int = 0
    public var weekFullUntil: Int?
    public var lastErrorSummary: String?

    public init(
        phase: WakeWindowPhase = .unknown,
        email: String? = nil,
        accountId: String? = nil,
        authVerifiedAt: Int? = nil,
        authExpiresAt: Int? = nil,
        authExpiredAt: Int? = nil,
        authExpiredReason: String? = nil,
        authNotifiedState: String? = nil,
        nextCheck: Int = 0,
        idleSince: Int? = nil,
        lastKnownReset: Int? = nil,
        lastCheckAt: Int? = nil,
        lastQuotaAt: Int? = nil,
        lastWakeAt: Int? = nil,
        lastWakeOK: Bool? = nil,
        lastWakeReset: Int? = nil,
        failCount: Int = 0,
        failureNotified: Bool = false,
        limitedStreak: Int = 0,
        weekFullUntil: Int? = nil,
        lastErrorSummary: String? = nil
    ) {
        self.phase = phase
        self.email = email
        self.accountId = accountId
        self.authVerifiedAt = authVerifiedAt
        self.authExpiresAt = authExpiresAt
        self.authExpiredAt = authExpiredAt
        self.authExpiredReason = authExpiredReason
        self.authNotifiedState = authNotifiedState
        self.nextCheck = nextCheck
        self.idleSince = idleSince
        self.lastKnownReset = lastKnownReset
        self.lastCheckAt = lastCheckAt
        self.lastQuotaAt = lastQuotaAt
        self.lastWakeAt = lastWakeAt
        self.lastWakeOK = lastWakeOK
        self.lastWakeReset = lastWakeReset
        self.failCount = failCount
        self.failureNotified = failureNotified
        self.limitedStreak = limitedStreak
        self.weekFullUntil = weekFullUntil
        self.lastErrorSummary = lastErrorSummary
    }
}

// MARK: - 鉴权错误识别与日志脱敏

public enum WakeAuthTextClassifier {
    private static let authMarkers: [String] = [
        "not logged in",
        "please run /login",
        "run /login",
        "claude auth login",
        "failed to authenticate",
        "reached its time limit",
        "cannot be renewed",
        "oauth token expired",
        "token expired",
        "token_expired",
        "invalid_grant",
        "authentication_error",
        "codex login",
        "please log in",
        "refresh_token_reused",
        "session has expired",
    ]

    public static func isAuthFailure(_ text: String) -> Bool {
        let lower = text.lowercased()
        if authMarkers.contains(where: { lower.contains($0) }) {
            return true
        }
        if lower.contains("401") && (lower.contains("unauthorized") || lower.contains("authentication")) {
            return true
        }
        return false
    }

    public static func sanitizeError(_ text: String, maxLength: Int = 140) -> String {
        var cleaned = text.replacingOccurrences(
            of: #"[\w.+-]+@[\w.-]+"#,
            with: "…",
            options: .regularExpression
        )
        cleaned = cleaned.replacingOccurrences(
            of: #"(?i)\b(bearer\s+)[A-Za-z0-9._\-+/=]+"#,
            with: "$1[redacted]",
            options: .regularExpression
        )
        cleaned = cleaned.replacingOccurrences(
            of: #"\b(sk-[A-Za-z0-9_\-]{8,}|eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,})\b"#,
            with: "[redacted]",
            options: .regularExpression
        )
        cleaned = cleaned
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if cleaned.count <= maxLength { return cleaned }
        return String(cleaned.prefix(maxLength))
    }
}

// MARK: - 通用策略与状态机

public enum WakePolicy {
    public static let windowLength = 5 * 3600
    public static let grace = 120
    public static let activeCheckInterval = 5 * 60
    public static let passiveRecheckInterval = 10 * 60
    public static let idleRefreshInterval = 30 * 60
    public static let retryInterval = 15 * 60
    public static let passiveFailRetry = 5 * 60
    public static let needsLoginRecheck = 30 * 60
    public static let unreadableRecheck = 15 * 60
    public static let weekFullRecheck = 30 * 60
    public static let notifyAfterFailures = 3
    public static let expiringSoonLead = 3 * 86_400

    public static let limitedBaseDelay = 3 * 60
    public static let limitedMaxDelay = 30 * 60
    public static let limitedNearWindow = 10 * 60

    public static let backoffBase = 5 * 60
    public static let backoffMax = 2 * 3600

    public static func backoffDelay(streak: Int) -> Int {
        guard streak > 0 else { return 0 }
        return min(backoffBase << min(streak - 1, 10), backoffMax)
    }

    public static func limitedDelay(streak: Int, nearWindowEnd: Bool) -> Int {
        if nearWindowEnd { return limitedBaseDelay }
        let doubled = limitedBaseDelay << max(0, min(streak - 1, 8))
        return min(doubled, limitedMaxDelay)
    }
}

public enum WakeStateMachine {
    /// 综合判断当前凭据健康度（不把“文件还在”当成“登录有效”）。
    public static func authHealth(
        state: WakeTargetState,
        hasLocalLogin: Bool,
        binaryFound: Bool,
        now: Int
    ) -> WakeAuthHealth {
        if !binaryFound { return .binaryMissing }
        if !hasLocalLogin { return .unconfigured }
        if state.phase == .needsLogin || state.authExpiredAt != nil {
            return .expired(since: state.authExpiredAt, reason: state.authExpiredReason)
        }
        if let exp = state.authExpiresAt {
            if exp <= now {
                return .expired(since: exp, reason: "登录已到期")
            }
            if exp - now <= WakePolicy.expiringSoonLead {
                let days = max(1, Int((Double(exp - now) / 86_400).rounded(.up)))
                return .expiringSoon(expiresAt: exp, daysLeft: days)
            }
        }
        return .valid(verifiedAt: state.authVerifiedAt, expiresAt: state.authExpiresAt)
    }

    public static func weekFull(_ state: WakeTargetState, now: Int) -> Bool {
        (state.weekFullUntil ?? 0) > now
    }

    public static func noteWeek(_ state: inout WakeTargetState, used: Double?, reset: Int?, now: Int) {
        guard let used else { return }
        if used >= 100, let reset, reset > now {
            state.weekFullUntil = reset
        } else if used < 100 {
            state.weekFullUntil = nil
        }
    }

    public static func holdForWeek(_ old: WakeTargetState, now: Int) -> WakeTargetState {
        var state = old
        state.phase = .weekFull
        let until = state.weekFullUntil ?? now
        state.nextCheck = min(until + WakePolicy.grace, now + WakePolicy.weekFullRecheck)
        return state
    }

    public static func activeNextCheck(reset: Int, now: Int, desktopCovers: Bool, mode: WakeChannelMode) -> Int {
        switch mode {
        case .wakeAndRefresh:
            return desktopCovers ? reset + WakePolicy.grace : min(reset + WakePolicy.grace, now + WakePolicy.activeCheckInterval)
        case .refreshOnly:
            return desktopCovers ? now + WakePolicy.idleRefreshInterval : now + WakePolicy.activeCheckInterval
        case .disabled:
            return now + WakePolicy.idleRefreshInterval
        }
    }

    /// 定时器下次到期时刻；返回 nil 表示不调度。
    /// 关键不变量：`.needsLogin` 永远受 `needsLoginRecheck`（30 分钟）节流，绝不返回 `now` 造成 2 秒死循环。
    public static func nextScheduledDue(
        state: WakeTargetState,
        mode: WakeChannelMode,
        hasLocalLogin: Bool,
        binaryFound: Bool,
        readyForScheduling: Bool = true,
        now: Int
    ) -> Int? {
        guard mode != .disabled, binaryFound, hasLocalLogin, readyForScheduling else { return nil }
        if state.phase == .needsLogin || state.authExpiredAt != nil {
            let minNext = (state.lastCheckAt ?? 0) > 0
                ? (state.lastCheckAt ?? 0) + WakePolicy.needsLoginRecheck
                : now + WakePolicy.needsLoginRecheck
            return max(state.nextCheck, minNext)
        }
        return state.nextCheck
    }

    /// 处理凭据探测结果：一旦确认登出/过期，立刻转 `.needsLogin` 并进入 30 分钟低频复查，绝不发唤醒。
    public static func applyAuthProbe(
        _ old: WakeTargetState,
        probe: WakeAuthProbeResult,
        now: Int
    ) -> (state: WakeTargetState, notification: WakeNotificationEvent?) {
        var state = old
        switch probe {
        case .valid(let email, let accountId, let expiresAt):
            if let email, !email.isEmpty { state.email = email }
            if let accountId, !accountId.isEmpty { state.accountId = accountId }
            state.authVerifiedAt = now
            state.authExpiresAt = expiresAt
            let wasBlocked = state.phase == .needsLogin || state.authExpiredAt != nil
            state.authExpiredAt = nil
            state.authExpiredReason = nil
            if wasBlocked {
                state.phase = .unknown
                state.failCount = 0
                state.failureNotified = false
                state.lastErrorSummary = nil
                state.authNotifiedState = nil
                state.nextCheck = now
            }
            if let exp = expiresAt, exp > now, exp - now <= WakePolicy.expiringSoonLead {
                let days = max(1, Int((Double(exp - now) / 86_400).rounded(.up)))
                let marker = "expiring:\(exp)"
                if state.authNotifiedState != marker {
                    state.authNotifiedState = marker
                    return (state, .authExpiringSoon(daysLeft: days))
                }
            } else if let exp = expiresAt, exp > now + WakePolicy.expiringSoonLead {
                state.authNotifiedState = nil
            }
            return (state, nil)

        case .expired(let reason):
            let cleanReason = reason.map { WakeAuthTextClassifier.sanitizeError($0) }
            state.phase = .needsLogin
            state.lastCheckAt = now
            state.authExpiredAt = state.authExpiredAt ?? now
            state.authExpiredReason = cleanReason ?? "命令行登录已过期"
            state.lastErrorSummary = state.authExpiredReason
            state.nextCheck = now + WakePolicy.needsLoginRecheck
            if state.authNotifiedState != "expired" {
                state.authNotifiedState = "expired"
                return (state, .authExpired(reason: state.authExpiredReason))
            }
            return (state, nil)

        case .unconfigured:
            state.phase = .needsLogin
            state.lastCheckAt = now
            state.nextCheck = now + WakePolicy.needsLoginRecheck
            return (state, nil)

        case .transientError:
            return (state, nil)
        }
    }

    /// 判断此时是否已过窗口结束 + 宽限期，可直接跳过 `/usage` 发起唤醒（仅在 `.wakeAndRefresh` 且凭据未失效时成立）。
    public static func wakeDue(_ state: WakeTargetState, mode: WakeChannelMode, now: Int) -> Bool {
        guard mode == .wakeAndRefresh else { return false }
        guard state.phase != .needsLogin, state.authExpiredAt == nil else { return false }
        guard !weekFull(state, now: now) else { return false }
        guard state.phase == .active, let reset = state.lastKnownReset else { return false }
        return now >= reset + WakePolicy.grace
    }

    /// 主动读额度工具（如 Claude）到点时，决定是否真要打一次 `/usage` 接口。
    public static func shouldReadActiveQuota(
        _ state: WakeTargetState,
        mode: WakeChannelMode,
        now: Int,
        desktopCovers: Bool,
        activitySinceLastRead: Bool,
        force: Bool = false
    ) -> Bool {
        if force { return true }
        guard mode != .disabled else { return false }
        guard state.phase != .needsLogin, state.authExpiredAt == nil else { return false }
        if state.phase == .active, let reset = state.lastKnownReset {
            if mode == .wakeAndRefresh, now >= reset + WakePolicy.grace { return true }
            if desktopCovers { return false }
            if activitySinceLastRead { return true }
            return now - (state.lastCheckAt ?? 0) >= WakePolicy.idleRefreshInterval
        }
        if mode == .refreshOnly {
            if desktopCovers { return false }
            if activitySinceLastRead { return true }
            return now - (state.lastCheckAt ?? 0) >= WakePolicy.idleRefreshInterval
        }
        return true
    }

    /// 主动读额度工具（如 Claude）拿到 `/usage` 读数后的状态推进与唤醒决策。
    public static func decideAfterQuotaProbe(
        _ old: WakeTargetState,
        mode: WakeChannelMode,
        reading: WakeQuotaReading,
        now: Int,
        force: Bool = false,
        desktopCovers: Bool = false
    ) -> (state: WakeTargetState, shouldWake: Bool, notification: WakeNotificationEvent?) {
        var state = old
        state.lastCheckAt = now

        if reading.authExpired {
            let applied = applyAuthProbe(state, probe: .expired(reason: "命令行登录已过期"), now: now)
            return (applied.state, false, applied.notification)
        }
        noteWeek(&state, used: reading.weekUsed, reset: reading.weekReset, now: now)
        if reading.unavailable, !reading.recognized {
            if !force, weekFull(state, now: now) {
                state.limitedStreak += 1
                return (holdForWeek(state, now: now), false, nil)
            }
            state.phase = (state.lastKnownReset.map { $0 > now } ?? false) ? .active : .rateLimited
            state.limitedStreak += 1
            let near = state.lastKnownReset.map { $0 - now <= WakePolicy.limitedNearWindow } ?? true
            state.nextCheck = now + WakePolicy.limitedDelay(streak: state.limitedStreak, nearWindowEnd: near)
            let ended = state.lastKnownReset.map { $0 + WakePolicy.grace <= now } ?? true
            let allowWake = (mode == .wakeAndRefresh || force) && ended
            return (state, allowWake, nil)
        }
        guard reading.recognized else {
            state.phase = .error
            state.lastErrorSummary = "额度返回格式无法识别"
            state.nextCheck = now + WakePolicy.unreadableRecheck
            return (state, false, nil)
        }
        state.limitedStreak = 0
        state.lastQuotaAt = now
        state.authExpiredAt = nil
        state.authExpiredReason = nil
        state.lastErrorSummary = nil

        if let reset = reading.sessionReset, reset > now {
            state.phase = .active
            state.idleSince = nil
            state.lastKnownReset = reset
            state.nextCheck = activeNextCheck(reset: reset, now: now, desktopCovers: desktopCovers, mode: mode)
            return (state, false, nil)
        }

        // 窗口空闲。
        let base: Int
        if let since = state.idleSince {
            base = since
        } else if let known = state.lastKnownReset, known <= now {
            base = known
        } else {
            base = now
        }
        state.idleSince = base
        state.phase = .idle

        // 仅后台刷额度模式下绝不发唤醒消息（除非用户手动点「立即测试」）。
        if !force, mode != .wakeAndRefresh {
            state.nextCheck = now + WakePolicy.idleRefreshInterval
            return (state, false, nil)
        }

        let allowAt = base + WakePolicy.grace
        if !force && now < allowAt {
            state.phase = .waitingGrace
            state.nextCheck = allowAt
            return (state, false, nil)
        }
        if !force, weekFull(state, now: now) {
            return (holdForWeek(state, now: now), false, nil)
        }
        state.nextCheck = now + WakePolicy.retryInterval
        return (state, true, nil)
    }

    /// 被动额度工具（如 Codex：额度由采集器推送）在到点时的唤醒决策。
    public static func decidePassiveWake(
        _ old: WakeTargetState,
        mode: WakeChannelMode,
        now: Int,
        userActiveSinceEnd: Bool,
        force: Bool = false
    ) -> (state: WakeTargetState, shouldWake: Bool) {
        var state = old
        if force { return (state, true) }
        guard mode == .wakeAndRefresh else {
            state.nextCheck = now + WakePolicy.idleRefreshInterval
            return (state, false)
        }
        if state.phase == .needsLogin || state.authExpiredAt != nil {
            state.nextCheck = now + WakePolicy.needsLoginRecheck
            return (state, false)
        }
        if let until = state.weekFullUntil, until > now {
            state.phase = .weekFull
            state.nextCheck = min(until + WakePolicy.grace, now + WakePolicy.weekFullRecheck)
            return (state, false)
        }
        if let reset = state.lastKnownReset, reset > now {
            state.phase = .active
            state.idleSince = nil
            clearStaleFailure(&state)
            state.nextCheck = min(reset + WakePolicy.grace, now + WakePolicy.passiveRecheckInterval)
            return (state, false)
        }
        let end = state.idleSince ?? state.lastKnownReset ?? now
        state.idleSince = end
        if userActiveSinceEnd {
            state.phase = .active
            state.idleSince = nil
            state.lastKnownReset = now + WakePolicy.windowLength
            clearStaleFailure(&state)
            state.nextCheck = now + WakePolicy.passiveRecheckInterval
            return (state, false)
        }
        if now < end + WakePolicy.grace {
            state.phase = .waitingGrace
            state.nextCheck = end + WakePolicy.grace
            return (state, false)
        }
        state.phase = .idle
        return (state, true)
    }

    /// 新窗口已经开着（用户自己在用）时，之前那次没确认的唤醒已经没有意义，清掉旧的失败记录，避免界面一直挂着「异常」。
    private static func clearStaleFailure(_ state: inout WakeTargetState) {
        state.failCount = 0
        state.failureNotified = false
        state.lastWakeOK = nil
        state.lastErrorSummary = nil
    }

    /// 唤醒命令执行完成后的统一状态收敛：
    /// - 鉴权失效 -> 立刻转 `.needsLogin`（绝不记普通失败、绝不保活 `.active`）
    /// - 失败 -> 必须将 `phase` 置为 `.error`（绝不允许残留 `.active` 骗过绿灯）
    /// - 周额度用尽 -> `.weekFull` 暂停至重置
    public static func applyWakeOutcome(
        _ old: WakeTargetState,
        outcome: WakeExecutionOutcome,
        supportsBackgroundQuota: Bool,
        mode: WakeChannelMode = .wakeAndRefresh,
        now: Int
    ) -> (state: WakeTargetState, notification: WakeNotificationEvent?) {
        var state = old
        state.lastCheckAt = now
        switch outcome {
        case .ok(let reading, let estimatedReset, _):
            state.lastWakeAt = now
            state.lastWakeOK = true
            state.failCount = 0
            state.failureNotified = false
            state.limitedStreak = 0
            state.lastErrorSummary = nil
            state.authExpiredAt = nil
            state.authExpiredReason = nil
            state.idleSince = nil
            if let reading {
                noteWeek(&state, used: reading.weekUsed, reset: reading.weekReset, now: now)
                if reading.recognized { state.lastQuotaAt = now }
            }
            let reset = reading?.sessionReset ?? estimatedReset ?? (now + WakePolicy.windowLength)
            state.lastWakeReset = reset
            state.lastKnownReset = reset
            state.phase = .active
            state.nextCheck = supportsBackgroundQuota
                ? activeNextCheck(reset: reset, now: now, desktopCovers: false, mode: mode)
                : now + WakePolicy.passiveRecheckInterval
            return (state, nil)

        case .authExpired(let reason):
            return applyAuthProbe(state, probe: .expired(reason: reason), now: now)

        case .weekLimit(let resetAt):
            state.lastWakeAt = now
            state.lastWakeOK = nil
            state.idleSince = nil
            let until = (resetAt ?? 0) > now ? resetAt! : (now + WakePolicy.weekFullRecheck)
            state.weekFullUntil = max(state.weekFullUntil ?? 0, until)
            return (holdForWeek(state, now: now), nil)

        case .rateLimited(let reason):
            state.limitedStreak += 1
            state.lastErrorSummary = WakeAuthTextClassifier.sanitizeError(reason)
            state.phase = (state.lastKnownReset.map { $0 > now } ?? false) ? .active : .rateLimited
            let near = state.lastKnownReset.map { $0 - now <= WakePolicy.limitedNearWindow } ?? true
            state.nextCheck = now + WakePolicy.limitedDelay(streak: state.limitedStreak, nearWindowEnd: near)
            return (state, nil)

        case .failed(let reason):
            state.lastWakeAt = now
            state.lastWakeOK = false
            state.failCount += 1
            state.phase = .error
            state.lastErrorSummary = WakeAuthTextClassifier.sanitizeError(reason)
            let baseRetry = supportsBackgroundQuota ? WakePolicy.retryInterval : WakePolicy.passiveFailRetry
            state.nextCheck = now + baseRetry
            if state.failCount >= WakePolicy.notifyAfterFailures, !state.failureNotified {
                state.failureNotified = true
                return (state, .repeatedFailure(count: state.failCount))
            }
            return (state, nil)
        }
    }
}

// MARK: - 单一界面呈现推导器（杜绝假绿灯与过期藏按钮）

public enum WakeTone: Equatable, Sendable {
    case ok
    case warning
    case critical
    case muted
}

public enum WakePrimaryAction: Equatable, Sendable {
    case none
    case login
    case relogin
    case renew(daysLeft: Int)
}

public enum WakeStatusKind: Equatable, Sendable {
    case binaryMissing
    case unconfigured
    case authExpired(reason: String?)
    case authExpiringSoon(daysLeft: Int, activeReset: Int?)
    case pausedRefreshOnly(activeReset: Int?)
    case pausedDisabled
    case weekFull(until: Int?)
    case active(reset: Int)
    case windowEndedWaiting
    case idleWaking
    case rateLimited
    case error(failCount: Int, lastWakeAt: Int?, summary: String?)
    case checking
}

public struct WakePresentation: Equatable, Sendable {
    public var summaryTone: WakeTone
    public var summaryLabel: String
    public var rowTone: WakeTone
    public var statusKind: WakeStatusKind
    public var action: WakePrimaryAction
    public var canTest: Bool
    public var canToggle: Bool
    public var showLastWake: Bool

    public init(
        summaryTone: WakeTone,
        summaryLabel: String,
        rowTone: WakeTone,
        statusKind: WakeStatusKind,
        action: WakePrimaryAction,
        canTest: Bool,
        canToggle: Bool,
        showLastWake: Bool
    ) {
        self.summaryTone = summaryTone
        self.summaryLabel = summaryLabel
        self.rowTone = rowTone
        self.statusKind = statusKind
        self.action = action
        self.canTest = canTest
        self.canToggle = canToggle
        self.showLastWake = showLastWake
    }
}

public enum WakePresentationBuilder {
    public static func resolve(
        mode: WakeChannelMode,
        binaryFound: Bool,
        hasLocalLogin: Bool,
        supportsBackgroundQuota: Bool,
        state: WakeTargetState,
        now: Int
    ) -> WakePresentation {
        let health = WakeStateMachine.authHealth(
            state: state,
            hasLocalLogin: hasLocalLogin,
            binaryFound: binaryFound,
            now: now
        )
        let activeReset = (state.lastKnownReset.map { $0 > now } ?? false) ? state.lastKnownReset : nil

        // 1. 缺命令行：所有模式都不可运行。
        if case .binaryMissing = health {
            return WakePresentation(
                summaryTone: .warning,
                summaryLabel: "未就绪",
                rowTone: .warning,
                statusKind: .binaryMissing,
                action: .none,
                canTest: false,
                canToggle: false,
                showLastWake: false
            )
        }

        // 2. 从未登录过。
        if case .unconfigured = health {
            return WakePresentation(
                summaryTone: .warning,
                summaryLabel: "未登录",
                rowTone: .warning,
                statusKind: .unconfigured,
                action: .login,
                canTest: false,
                canToggle: false,
                showLastWake: false
            )
        }

        // 3. 登录已过期（即便配置文件仍在磁盘上！）。
        if case .expired(_, let reason) = health {
            let summary: (WakeTone, String) = (mode == .disabled) ? (.muted, "关") : (.warning, "需重登")
            return WakePresentation(
                summaryTone: summary.0,
                summaryLabel: summary.1,
                rowTone: .warning,
                statusKind: .authExpired(reason: reason),
                action: .relogin,
                canTest: false,
                canToggle: true,
                showLastWake: false
            )
        }

        // 4. 用户完全停用。
        if mode == .disabled {
            let renewAction: WakePrimaryAction
            if case .expiringSoon(_, let days) = health {
                renewAction = .renew(daysLeft: days)
            } else {
                renewAction = .none
            }
            return WakePresentation(
                summaryTone: .muted,
                summaryLabel: "关",
                rowTone: .muted,
                statusKind: .pausedDisabled,
                action: renewAction,
                canTest: false,
                canToggle: true,
                showLastWake: false
            )
        }

        // 5. 连续唤醒失败或报错（绝对不允许在收起态亮绿灯！）。
        let hasFailure = state.phase == .error || (mode == .wakeAndRefresh && state.lastWakeOK == false && state.failCount > 0)
        if hasFailure {
            return WakePresentation(
                summaryTone: .critical,
                summaryLabel: "异常",
                rowTone: .critical,
                statusKind: .error(failCount: state.failCount, lastWakeAt: state.lastWakeAt, summary: state.lastErrorSummary),
                action: .none,
                canTest: true,
                canToggle: true,
                showLastWake: false
            )
        }

        // 6. 仅后台刷额度模式（关闭了自动唤醒，但保持未登录账号额度持续更新）。
        if mode == .refreshOnly {
            if case .expiringSoon(_, let days) = health {
                return WakePresentation(
                    summaryTone: .warning,
                    summaryLabel: "快到期",
                    rowTone: .warning,
                    statusKind: .authExpiringSoon(daysLeft: days, activeReset: activeReset),
                    action: .renew(daysLeft: days),
                    canTest: true,
                    canToggle: true,
                    showLastWake: false
                )
            }
            return WakePresentation(
                summaryTone: .muted,
                summaryLabel: supportsBackgroundQuota ? "仅刷额度" : "关",
                rowTone: .muted,
                statusKind: .pausedRefreshOnly(activeReset: activeReset),
                action: .none,
                canTest: supportsBackgroundQuota,
                canToggle: true,
                showLastWake: false
            )
        }

        // 7. 快到期（≤3 天）：橙点主动预警并提供一键续期入口。
        if case .expiringSoon(_, let days) = health {
            return WakePresentation(
                summaryTone: .warning,
                summaryLabel: "快到期",
                rowTone: .warning,
                statusKind: .authExpiringSoon(daysLeft: days, activeReset: activeReset),
                action: .renew(daysLeft: days),
                canTest: true,
                canToggle: true,
                showLastWake: true
            )
        }

        // 8. 正常自动唤醒运行态。
        switch state.phase {
        case .weekFull:
            return WakePresentation(
                summaryTone: .warning,
                summaryLabel: "周用尽",
                rowTone: .warning,
                statusKind: .weekFull(until: state.weekFullUntil),
                action: .none,
                canTest: true,
                canToggle: true,
                showLastWake: false
            )
        case .active:
            if let reset = activeReset {
                return WakePresentation(
                    summaryTone: .ok,
                    summaryLabel: "开",
                    rowTone: .ok,
                    statusKind: .active(reset: reset),
                    action: .none,
                    canTest: true,
                    canToggle: true,
                    showLastWake: true
                )
            }
            return WakePresentation(
                summaryTone: .ok,
                summaryLabel: "开",
                rowTone: .muted,
                statusKind: .windowEndedWaiting,
                action: .none,
                canTest: true,
                canToggle: true,
                showLastWake: true
            )
        case .waitingGrace:
            return WakePresentation(
                summaryTone: .ok,
                summaryLabel: "开",
                rowTone: .muted,
                statusKind: .windowEndedWaiting,
                action: .none,
                canTest: true,
                canToggle: true,
                showLastWake: true
            )
        case .idle:
            return WakePresentation(
                summaryTone: .ok,
                summaryLabel: "开",
                rowTone: .muted,
                statusKind: .idleWaking,
                action: .none,
                canTest: true,
                canToggle: true,
                showLastWake: true
            )
        case .rateLimited:
            if let reset = activeReset {
                return WakePresentation(
                    summaryTone: .ok,
                    summaryLabel: "开",
                    rowTone: .ok,
                    statusKind: .active(reset: reset),
                    action: .none,
                    canTest: true,
                    canToggle: true,
                    showLastWake: true
                )
            }
            return WakePresentation(
                summaryTone: .ok,
                summaryLabel: "开",
                rowTone: .muted,
                statusKind: .rateLimited,
                action: .none,
                canTest: true,
                canToggle: true,
                showLastWake: true
            )
        case .unknown:
            return WakePresentation(
                summaryTone: .muted,
                summaryLabel: "开",
                rowTone: .muted,
                statusKind: .checking,
                action: .none,
                canTest: true,
                canToggle: true,
                showLastWake: false
            )
        case .needsLogin:
            return WakePresentation(
                summaryTone: .warning,
                summaryLabel: "需重登",
                rowTone: .warning,
                statusKind: .authExpired(reason: state.authExpiredReason),
                action: .relogin,
                canTest: false,
                canToggle: true,
                showLastWake: false
            )
        case .error:
            return WakePresentation(
                summaryTone: .critical,
                summaryLabel: "异常",
                rowTone: .critical,
                statusKind: .error(failCount: state.failCount, lastWakeAt: state.lastWakeAt, summary: state.lastErrorSummary),
                action: .none,
                canTest: true,
                canToggle: true,
                showLastWake: false
            )
        }
    }
}

// MARK: - 登录目录自愈过滤（防 FSEvents 自触发死循环）

public enum WakeAuthWatchFilter {
    /// 从待监听目录里剔除任何会覆盖 `wake_state.json` / `wake.log` 等状态文件的目录（如 `~/.tokei/` 本身），
    /// 从结构上杜绝「写入状态/日志 -> 触发 FSEvents -> 再跑探测 -> 再写状态/日志」的 2–3 秒自触发闪烁循环。
    public static func safeWatchedDirectories(
        _ directories: [String],
        excludingStateFiles stateFiles: [URL]
    ) -> [String] {
        let forbiddenAncestors: [String] = stateFiles.map { url in
            url.standardizedFileURL.deletingLastPathComponent().path
        }
        var kept: Set<String> = []
        for raw in directories {
            let dir = URL(fileURLWithPath: raw).standardizedFileURL.path
            guard !dir.isEmpty else { continue }
            let coversState = forbiddenAncestors.contains { stateDir in
                stateDir == dir || stateDir.hasPrefix(dir + "/")
            }
            if !coversState {
                kept.insert(dir)
            }
        }
        return kept.sorted()
    }

    /// 仅匹配本次事件里实际变动的凭据文件对应的目标，不误触发同工具其他账号或非凭据文件（如 sessions/cache）。
    public static func matchingTargets(
        changedPaths: [String],
        credentialFilesByTarget: [WakeTargetID: [String]]
    ) -> Set<WakeTargetID> {
        guard !changedPaths.isEmpty else { return [] }
        let normalizedEvents = changedPaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        var matched: Set<WakeTargetID> = []
        for (targetId, credFiles) in credentialFilesByTarget {
            let normalizedCreds = credFiles.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            let credParents = Set(normalizedCreds.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path })
            let hit = normalizedEvents.contains { eventPath in
                // 精确命中凭据文件，或 macOS FSEvents 仅上报凭据文件所在的直接目录路径（不命中子目录 sessions/cache）。
                normalizedCreds.contains(eventPath) || credParents.contains(eventPath)
            }
            if hit {
                matched.insert(targetId)
            }
        }
        return matched
    }
}

// MARK: - 通用工具适配器协议（放到 TokeiCore，杜绝文件循环依赖）

public protocol WakeProvider: AnyObject {
    var toolId: String { get }
    var displayName: String { get }
    /// 是否由该通道主动探测额度（Claude = true；Codex = false，额度由采集器推送）。
    var supportsBackgroundQuota: Bool { get }
    var missingBinaryMessage: String { get }

    func locateBinary() -> String?
    func discoverTargets() -> [WakeTargetDescriptor]
    func hasLocalLogin(target: WakeTargetDescriptor) -> Bool
    /// 该目标的精确凭据文件路径（用于 FSEvents 精确过滤与签名比对，绝不含状态/日志文件）。
    func credentialFilePaths(for target: WakeTargetDescriptor) -> [String]
    func watchedAuthDirectories() -> [String]
    func desktopCovers(target: WakeTargetDescriptor, state: WakeTargetState, now: Int) -> Bool
    func hasRecentLocalActivity(after epoch: Int) -> Bool
    func knownWeekFullUntil(target: WakeTargetDescriptor, state: WakeTargetState, now: Int) -> Int?

    /// 轻量凭据探测（不消耗 token、不打 `/usage` 额度接口）。
    func probeAuth(target: WakeTargetDescriptor, binary: String) -> WakeAuthProbeResult
    /// 主动读额度（仅 `supportsBackgroundQuota == true` 时调用）。
    func probeQuota(target: WakeTargetDescriptor, binary: String, now: Int) -> WakeQuotaReading?
    /// 执行唤醒。
    func executeWake(target: WakeTargetDescriptor, binary: String, now: Int) -> WakeExecutionOutcome
    /// 把外部采集器读到的额度融合进状态（被动额度工具如 Codex 使用），必要时返回通知事件。
    @discardableResult
    func applyExternalQuota(_ quota: WakeExternalQuota, into state: inout WakeTargetState, now: Int) -> WakeNotificationEvent?
    /// 读到有效额度后的回写回调（如写入 ClaudeAccounts 并失效扫描复用缓存）。
    func didObserveReading(target: WakeTargetDescriptor, state: WakeTargetState, reading: WakeQuotaReading, now: Int) -> Bool
    /// 打开终端执行登录/重登。
    func openLoginTerminal(target: WakeTargetDescriptor, emailHint: String?)
    /// 根据旧版状态文件做一次性只读迁移（可选）。
    func loadLegacyStates() -> [WakeTargetID: WakeTargetState]
    /// 读额度不花钱也不限流（如 Antigravity 的 `agy usage`）：窗口到点时先读一次再决定唤不唤，
    /// 不按上次记下的重置时间直接唤醒（用户可能已经自己用起来了）。
    var readsQuotaForFree: Bool { get }
}

public extension WakeProvider {
    var readsQuotaForFree: Bool { false }
}
