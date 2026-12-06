import Foundation

// 订阅到期提醒的纯逻辑：不碰界面和存储，方便单独编译测试。
// 每个账号在面板里统一成一份「订阅卡片」（`SubscriptionEntry`），提醒规则只认这一份，不分是哪家工具。

/// 手填到期日的续费周期：点「已续费」时按它顺延。
public enum SubscriptionCycle: String, Codable, Equatable, Sendable {
    case month
    case year

    /// Claude 官方 `billing_interval`（monthly / yearly / annual …）换成续费周期；认不出按月。
    public static func from(billingInterval: String?) -> SubscriptionCycle {
        let raw = billingInterval?.lowercased() ?? ""
        return raw.contains("year") || raw.contains("annual") ? .year : .month
    }
}

/// 到期日从哪来：官方读到的（不能手改），还是用户手填的。
public enum SubscriptionDateSource: String, Codable, Equatable, Sendable {
    case official
    case manual
}

/// 订阅清单里的一项：一个工具的一个账号。
public struct SubscriptionEntry: Equatable, Sendable, Identifiable {
    /// 稳定键：`工具:账号`（如 `codex:a@b.com`、`claude:<组织>`）；换了账号就是新的一项。
    public var id: String
    /// 工具键（claude / codex / antigravity / grok-bot / grok），跳到对应账号卡用。
    public var tool: String
    public var toolName: String
    public var account: String?
    public var plan: String?
    public var until: Int?
    public var source: SubscriptionDateSource?
    public var cycle: SubscriptionCycle
    /// 实时额度正常读到：日期已过但额度还在时算「到期日待更新」，不当成过期。
    /// 只有 Claude、Codex 这种额度跟订阅挂钩的才报 true（Claude 手填的也沿用这条，和原来一致）；
    /// 其他工具手填的一律 false，过了就是过期。
    public var quotaFresh: Bool
    /// 用户在卡片上点过 ×：没填日期时不再出虚线条（总表里仍可填写）。
    public var hidden: Bool

    public init(id: String, tool: String, toolName: String, account: String? = nil, plan: String? = nil,
                until: Int? = nil, source: SubscriptionDateSource? = nil, cycle: SubscriptionCycle = .month,
                quotaFresh: Bool = false, hidden: Bool = false) {
        self.id = id
        self.tool = tool
        self.toolName = toolName
        self.account = account
        self.plan = plan
        self.until = until
        self.source = until == nil ? nil : source
        self.cycle = cycle
        self.quotaFresh = quotaFresh
        self.hidden = hidden
    }

    /// 官方读不到时才能手填。
    public var isManualEditable: Bool { source != .official }

    public func state(now: Int) -> CodexSubscriptionState? {
        CodexSubscriptionState.resolve(until: until, now: now, quotaFresh: quotaFresh)
    }
}

/// 用户手填的到期日（Claude 以外的工具；Claude 沿用账号管理里那一份）。
public struct ManualSubscription: Codable, Equatable, Sendable {
    public var until: Int?
    public var cycle: SubscriptionCycle
    public var hidden: Bool

    public init(until: Int? = nil, cycle: SubscriptionCycle = .month, hidden: Bool = false) {
        self.until = until
        self.cycle = cycle
        self.hidden = hidden
    }
}

/// 本机存的提醒状态：手填日期、点过「已续费」的官方日期、发过系统通知的记号。
public struct SubscriptionReminderState: Codable, Equatable, Sendable {
    public var manual: [String: ManualSubscription] = [:]
    /// 官方日期点过「已续费」：id → 当时的到期日。读到新日期后自然失效。
    public var acknowledged: [String: Int] = [:]
    /// 已发过系统通知的 `id@到期日`。
    public var notified: [String] = []

    public init() {}

    /// 把手填的日期合进只带官方信息的清单：官方有日期的不动；没有的用手填的。
    public func merged(_ entries: [SubscriptionEntry]) -> [SubscriptionEntry] {
        entries.map { base in
            var e = base
            guard e.source != .official, let saved = manual[e.id] else { return e }
            e.hidden = saved.hidden
            if e.until == nil, let until = saved.until, until > 0 {
                e.until = until
                e.source = .manual
                e.cycle = saved.cycle
                e.quotaFresh = false
            }
            return e
        }
    }
}

public enum SubscriptionReminderPolicy {
    /// 剩几天开始提醒（卡片上的有效期条同一门槛变橙，见 `CodexSubscriptionState`）。
    public static let leadDays = CodexSubscriptionState.warnDays

    /// 要进「待处理」的项：快到期或已过期，且这个到期日没点过「已续费」。
    /// 到期日待更新（官方日期过了但额度还在）不算。按剩余时间从急到缓排。
    public static func due(_ entries: [SubscriptionEntry], acknowledged: [String: Int], now: Int) -> [SubscriptionEntry] {
        entries.filter { e in
            guard let until = e.until, acknowledged[e.id] != until else { return false }
            switch e.state(now: now) {
            case .expiringSoon, .expired: return true
            default: return false
            }
        }
        .sorted { ($0.until ?? .max, $0.id) < ($1.until ?? .max, $1.id) }
    }

    /// 系统通知去重用的键：同一账号同一个到期日只发一次。
    public static func notificationKey(_ e: SubscriptionEntry) -> String { "\(e.id)@\(e.until ?? 0)" }

    /// 手填的点「已续费」：从原到期日顺延一个周期（过期很久的一直往后推到晚于现在），停在那天的 23:59:59。
    public static func renewed(until: Int, cycle: SubscriptionCycle, now: Int, timeZone: TimeZone = .current) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let component: Calendar.Component = cycle == .year ? .year : .month
        let base = Date(timeIntervalSince1970: TimeInterval(until))
        for step in 1...240 {
            guard let next = calendar.date(byAdding: component, value: step, to: base) else { break }
            let eod = ClaudeSubscriptionLogic.endOfDayEpoch(for: next, timeZone: timeZone)
            if eod > now { return eod }
        }
        return ClaudeSubscriptionLogic.endOfDayEpoch(for: base, timeZone: timeZone)
    }
}
