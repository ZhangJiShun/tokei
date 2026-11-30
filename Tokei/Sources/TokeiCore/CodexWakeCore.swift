import Foundation

/// Codex 自动唤醒的纯逻辑：根据采集器读到的额度、本机 Codex 会话动静和上次唤醒结果，决定「等 / 唤醒」。
/// 不碰进程、文件、界面，方便单独编译测试（`tests/swift/CodexWakeCheck.swift`）。
///
/// 和 Claude 的做法不同：Codex 命令行没有「读额度」的子命令，所以窗口状态来自采集器的额度读数（`codex.r5`），
/// 唤醒是否成功看 `codex exec` 有没有回话。官方额度接口在窗口没开始时怎么报重置时间没有文档，
/// 所以「刚好在读取那一刻开始」的读数不当真（可能是空闲时的滚动值），宁可多唤醒一次（不改变已开窗口的重置时间）。
public struct CodexQuotaSnapshot: Equatable {
    /// 5 小时窗口的重置时刻。
    public var reset5h: Int?
    /// 周额度已用百分比（0～100）。
    public var weekUsed: Double?
    public var weekReset: Int?
    /// 这份额度读数的时间（采集器的 `q_updated`）。
    public var readAt: Int?

    public init(reset5h: Int? = nil, weekUsed: Double? = nil, weekReset: Int? = nil, readAt: Int? = nil) {
        self.reset5h = reset5h
        self.weekUsed = weekUsed
        self.weekReset = weekReset
        self.readAt = readAt
    }
}

public struct CodexWakeState: Codable, Equatable {
    public enum Status: String, Codable {
        case unknown, active, waiting, idle, weekFull, needsLogin, error
    }

    public var status: Status = .unknown
    public var nextCheck = 0
    public var lastKnownReset: Int?
    /// 已知窗口结束的时刻（或第一次发现窗口不在进行中的时刻），从它起等满宽限期才唤醒。
    public var idleSince: Int?
    public var lastWakeAt: Int?
    public var lastWakeOK: Bool?
    public var failCount = 0
    public var failureNotified = false
    public var weekFullUntil: Int?

    public init(
        status: Status = .unknown,
        nextCheck: Int = 0,
        lastKnownReset: Int? = nil,
        idleSince: Int? = nil,
        lastWakeAt: Int? = nil,
        lastWakeOK: Bool? = nil,
        failCount: Int = 0,
        failureNotified: Bool = false,
        weekFullUntil: Int? = nil
    ) {
        self.status = status
        self.nextCheck = nextCheck
        self.lastKnownReset = lastKnownReset
        self.idleSince = idleSince
        self.lastWakeAt = lastWakeAt
        self.lastWakeOK = lastWakeOK
        self.failCount = failCount
        self.failureNotified = failureNotified
        self.weekFullUntil = weekFullUntil
    }
}

public enum CodexWakeOutcome: Equatable {
    case ok
    case notLoggedIn
    case usageLimit
    case failed(String)
}

public enum CodexWakePlanner {
    public static let window = 5 * 3600
    /// 窗口结束后等多久，没有新会话才唤醒。
    public static let grace = 120
    /// 窗口进行中最长多久本地复查一次（不联网，只看采集器读数有没有变）。
    public static let recheck = 10 * 60
    public static let needsLoginRecheck = 30 * 60
    public static let weekFullRecheck = 30 * 60
    public static let notifyAfterFailures = 3

    /// 采集器的一份额度读数能不能当成「窗口正在进行」：读取时窗口已经开了 2 分钟以上，
    /// 或者是我们刚唤醒后读的，或者读取前后本机 Codex 正在用。刚好在读取那一刻「开始」的读数可能是空闲时的滚动值。
    public static func trusts(_ quota: CodexQuotaSnapshot, lastWakeAt: Int?, activityNearRead: Bool) -> Bool {
        guard let reset = quota.reset5h, let readAt = quota.readAt else { return false }
        if reset - readAt < window - grace { return true }
        if let wake = lastWakeAt, readAt >= wake, readAt - wake <= 15 * 60 { return true }
        return activityNearRead
    }

    /// 记下采集器的读数：周额度用尽与否、可信的 5 小时重置时刻。
    public static func observe(_ state: inout CodexWakeState, quota: CodexQuotaSnapshot?, activityNearRead: Bool, now: Int) {
        guard let quota else { return }
        if let used = quota.weekUsed {
            if used >= 100, let reset = quota.weekReset, reset > now {
                state.weekFullUntil = reset
            } else if used < 100 {
                state.weekFullUntil = nil
            }
        }
        if let reset = quota.reset5h, reset > now,
           trusts(quota, lastWakeAt: state.lastWakeAt, activityNearRead: activityNearRead) {
            state.lastKnownReset = reset
            state.idleSince = nil
        }
    }

    /// 到了检查时刻：更新状态，并说明要不要现在唤醒。`userActiveSinceEnd` = 窗口结束之后本机用过 Codex（你自己开了新窗口）。
    /// `force` 用于「立即测试」：直接唤醒。
    public static func plan(_ old: CodexWakeState, now: Int, userActiveSinceEnd: Bool, force: Bool = false)
        -> (state: CodexWakeState, wake: Bool) {
        var state = old
        if force { return (state, true) }
        if let until = state.weekFullUntil, until > now {
            state.status = .weekFull
            state.nextCheck = min(until + grace, now + weekFullRecheck)
            return (state, false)
        }
        if let reset = state.lastKnownReset, reset > now {
            state.status = .active
            state.idleSince = nil
            state.nextCheck = min(reset + grace, now + recheck)
            return (state, false)
        }
        let end = state.idleSince ?? state.lastKnownReset ?? now
        state.idleSince = end
        if userActiveSinceEnd {
            // 你自己已经用上了：新窗口从那时开始，按「从现在起 5 小时」估，采集器读到真实值后会校正。
            state.status = .active
            state.idleSince = nil
            state.lastKnownReset = now + window
            state.nextCheck = now + recheck
            return (state, false)
        }
        if now < end + grace {
            state.status = .waiting
            state.nextCheck = end + grace
            return (state, false)
        }
        state.status = .idle
        return (state, true)
    }

    /// 唤醒命令跑完之后。返回的 `notify` 为 true 时，调用方发一条「连续失败」通知。
    public static func afterWake(_ old: CodexWakeState, outcome: CodexWakeOutcome, weekReset: Int?, now: Int)
        -> (state: CodexWakeState, notify: Bool) {
        var state = old
        switch outcome {
        case .ok:
            state.lastWakeAt = now
            state.lastWakeOK = true
            state.failCount = 0
            state.failureNotified = false
            state.status = .active
            state.idleSince = nil
            state.lastKnownReset = now + window
            state.nextCheck = now + recheck
            return (state, false)
        case .notLoggedIn:
            state.status = .needsLogin
            state.nextCheck = now + needsLoginRecheck
            return (state, false)
        case .usageLimit:
            // 窗口已经结束还被挡回，只能是周额度用尽：不算失败，暂停到周额度重置（不知道时刻就半小时后再看）。
            state.lastWakeAt = now
            state.lastWakeOK = nil
            state.weekFullUntil = max(state.weekFullUntil ?? 0, (weekReset ?? 0) > now ? weekReset! : now + weekFullRecheck)
            state.status = .weekFull
            state.nextCheck = min(state.weekFullUntil! + grace, now + weekFullRecheck)
            return (state, false)
        case .failed:
            state.lastWakeAt = now
            state.lastWakeOK = false
            state.failCount += 1
            state.status = .error
            state.nextCheck = now + 5 * 60
            if state.failCount >= notifyAfterFailures, !state.failureNotified {
                state.failureNotified = true
                return (state, true)
            }
            return (state, false)
        }
    }
}

/// `codex exec --json` 的输出：有回话（agent_message）且这一轮完成算成功。
public enum CodexWakeOutput {
    public static func parse(status: Int32?, text: String) -> CodexWakeOutcome {
        let lower = text.lowercased()
        var replied = false
        var completed = false
        var errors: [String] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("{"), let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = object["type"] as? String else { continue }
            switch type {
            case "item.completed":
                if let item = object["item"] as? [String: Any], item["type"] as? String == "agent_message" {
                    replied = true
                }
            case "turn.completed":
                completed = true
            case "error", "turn.failed":
                let message = (object["message"] as? String)
                    ?? ((object["error"] as? [String: Any])?["message"] as? String) ?? type
                errors.append(message)
            default:
                break
            }
        }
        if replied && completed && status == 0 { return .ok }
        let all = (errors.joined(separator: " ") + " " + lower).lowercased()
        if all.contains("usage limit") || all.contains("rate limit reached") || all.contains("hit your limit") {
            return .usageLimit
        }
        if all.contains("not logged in") || all.contains("codex login") || all.contains("please log in")
            || all.contains("401") && all.contains("unauthorized") {
            return .notLoggedIn
        }
        guard status != nil else { return .failed("no output (timeout or program not found)") }
        let hint = errors.last ?? text.split(whereSeparator: \.isNewline).last.map(String.init) ?? "exit \(status!)"
        let scrubbed = hint.replacingOccurrences(of: #"[\w.+-]+@[\w.-]+"#, with: "…", options: .regularExpression)
        return .failed(String(scrubbed.prefix(140)))
    }
}
