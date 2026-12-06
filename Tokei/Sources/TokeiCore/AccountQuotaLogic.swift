import Foundation

// 账号页「额度聚合」用到的纯逻辑：不碰 SwiftUI，方便单独编译测试。

/// 同一工具的多个额度窗口，用工具色的深浅区分：窗口从短到长（5h → 周 → 月）不透明度依次变浅。
/// 表盘的同心环、账号页的额度条、图例圆点都从 `QuotaPolicy` 统一取数。
public enum WindowTier {
    public static let opacities: [Double] = QuotaPolicy.windowTierOpacities

    public static func opacity(_ index: Int) -> Double {
        QuotaPolicy.tierOpacity(forIndex: index)
    }

    /// 剩余 ≤30%（橙、红）要最醒目，不再分层；读数过期整体变淡。
    public static func isAlert(remaining: Double) -> Bool { QuotaPolicy.alertLevel(remainingPct: remaining) != .ok }
    public static let staleOpacity = QuotaPolicy.staleOpacity
}

/// 订阅到期条的状态（Codex 起的名字，现在各家账号共用）。
public enum CodexSubscriptionState: Equatable, Sendable {
    case active(days: Int)
    case expiringSoon(days: Int)
    case expired
    /// 令牌里的到期日已过，但实时额度还读得到：订阅其实在有效期内（续费后令牌没重发），
    /// 只是本机这份到期日是旧的。不能标红「已过期」。
    case tokenOutdated

    /// 剩几天变橙，也是提醒中心开始提醒的门槛（`SubscriptionReminderPolicy.leadDays`）。
    public static let warnDays = 5

    /// 剩余天数向上取整：还剩 8 天零 3 小时算 9 天。≤5 天提醒。
    /// `quotaFresh`：实时额度正常读到（没过期）。
    public static func resolve(until: Int?, now: Int, quotaFresh: Bool = false) -> CodexSubscriptionState? {
        guard let until else { return nil }
        if until <= now { return quotaFresh ? .tokenOutdated : .expired }
        let days = max(1, Int((Double(until - now) / 86_400).rounded(.up)))
        return days <= warnDays ? .expiringSoon(days: days) : .active(days: days)
    }
}

/// Claude 订阅到期日来源：网页信用卡订阅可从桌面缓存 `subscription_details` 自动读到（`official`）；
/// Apple 内购官方不返回到期日，由用户在「账号管理」确认一次（`manual`）。
public enum ClaudeSubscriptionSource: String, Codable, Equatable, Sendable {
    case official
    case manual
}

public struct ClaudeSubscriptionDetails: Equatable, Sendable {
    /// 官方返回的到期 / 下次扣款时刻（秒）；Apple 内购通常为 nil。
    public var until: Int?
    public var billingInterval: String?
    public var detailsURL: String?

    public init(until: Int? = nil, billingInterval: String? = nil, detailsURL: String? = nil) {
        self.until = until
        self.billingInterval = billingInterval
        self.detailsURL = detailsURL
    }
}

public struct ClaudeSubscriptionResolution: Equatable, Sendable {
    public var until: Int
    public var source: ClaudeSubscriptionSource
    public var state: CodexSubscriptionState

    public init(until: Int, source: ClaudeSubscriptionSource, state: CodexSubscriptionState) {
        self.until = until
        self.source = source
        self.state = state
    }
}

public enum ClaudeSubscriptionLogic {
    /// 优先使用官方精确到期日；官方没有时回退到用户确认的手动到期日。
    public static func resolve(
        officialUntil: Int?,
        manualUntil: Int?,
        now: Int,
        quotaFresh: Bool = false
    ) -> ClaudeSubscriptionResolution? {
        let chosen: (Int, ClaudeSubscriptionSource)?
        if let official = officialUntil, official > 0 {
            chosen = (official, .official)
        } else if let manual = manualUntil, manual > 0 {
            chosen = (manual, .manual)
        } else {
            chosen = nil
        }
        guard let (until, source) = chosen,
              let state = CodexSubscriptionState.resolve(until: until, now: now, quotaFresh: quotaFresh) else {
            return nil
        }
        return ClaudeSubscriptionResolution(until: until, source: source, state: state)
    }

    /// 解析桌面版缓存里的 `organizations/<uuid>/subscription_details` JSON。
    /// 网页订阅通常在 `plan_ending_at` / `plan_ending_before` / `next_charge_at` / `next_charge_date` 给出具体日期；
    /// Apple 内购这些字段为 null，仅带 `billing_interval` 与 `subscription_details_url`。
    public static func parseDetailsJSON(_ data: Data, timeZone: TimeZone = .current) -> ClaudeSubscriptionDetails? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let until = [
            obj["plan_ending_at"],
            obj["plan_ending_before"],
            obj["next_charge_at"],
            obj["next_charge_date"],
        ].compactMap { parseDateEpoch($0, timeZone: timeZone) }.first
        let interval = (obj["billing_interval"] as? String).flatMap { $0.isEmpty ? nil : $0.lowercased() }
        let url = (obj["subscription_details_url"] as? String).flatMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("https://") else { return nil }
            return trimmed
        }
        guard until != nil || interval != nil || url != nil else { return nil }
        return ClaudeSubscriptionDetails(until: until, billingInterval: interval, detailsURL: url)
    }

    /// 兼容 ISO-8601（带或不带小数秒）、`yyyy-MM-dd` 日期串以及 Unix 秒/毫秒数字。
    public static func parseDateEpoch(_ raw: Any?, timeZone: TimeZone = .current) -> Int? {
        guard let raw, !(raw is NSNull) else { return nil }
        if let num = raw as? NSNumber {
            let value = num.doubleValue
            guard value.isFinite, value > 0 else { return nil }
            return value > 1_000_000_000_000 ? Int(value / 1000) : Int(value)
        }
        guard let text = raw as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = Double(trimmed), direct.isFinite, direct > 0 {
            return direct > 1_000_000_000_000 ? Int(direct / 1000) : Int(direct)
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) {
            return Int(date.timeIntervalSince1970)
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: trimmed) {
            return Int(date.timeIntervalSince1970)
        }
        let dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.timeZone = timeZone
        dayFormatter.dateFormat = "yyyy-MM-dd"
        if let dayStart = dayFormatter.date(from: trimmed) {
            return endOfDayEpoch(for: dayStart, timeZone: timeZone)
        }
        return nil
    }

    /// 仅用于编辑框预填参考日期：从「首次开通时间」按月（或按年）向前推进到第一个晚于 `now` 的自然日末尾。
    /// 绝不自动当作真实到期日直接展示，必须由用户核对保存后生效。
    public static func suggestedNextRenewal(
        createdAtEpoch: Int,
        billingInterval: String?,
        now: Int,
        timeZone: TimeZone = .current
    ) -> Int? {
        guard createdAtEpoch > 0 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let base = Date(timeIntervalSince1970: TimeInterval(createdAtEpoch))
        let isYearly = billingInterval?.lowercased().contains("year") == true
            || billingInterval?.lowercased().contains("annual") == true
        let component: Calendar.Component = isYearly ? .year : .month
        for step in 1...240 {
            guard let candidate = calendar.date(byAdding: component, value: step, to: base) else { break }
            let eod = endOfDayEpoch(for: candidate, timeZone: timeZone)
            if eod > now { return eod }
        }
        return nil
    }

    public static func endOfDayEpoch(for date: Date, timeZone: TimeZone = .current) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var parts = calendar.dateComponents([.year, .month, .day], from: date)
        parts.hour = 23
        parts.minute = 59
        parts.second = 59
        let resolved = calendar.date(from: parts) ?? date
        return Int(resolved.timeIntervalSince1970)
    }
}

/// Grok 卡片在读不到额度时该说什么。按「最可能的原因」从上到下判断。
public enum GrokQuotaCardState: Equatable {
    case reading                    // 有额度，正常显示
    case authExpired                // 登录令牌过期，等 grok 下次运行续期
    case liveOff                    // 实时额度开关没开
    case noLogin                    // 开关开着，但本机没有 Grok 登录文件
    case waiting                    // 开关开着、有登录，还没读到

    public static func resolve(hasQuota: Bool, authExpired: Bool, liveEnabled: Bool,
                               loginFileExists: Bool) -> GrokQuotaCardState {
        if hasQuota { return .reading }
        if !liveEnabled { return .liveOff }
        if authExpired { return .authExpired }
        return loginFileExists ? .waiting : .noLogin
    }

    /// Grok CLI 的登录文件：`$GROK_HOME/auth.json`，默认 `~/.grok/auth.json`。只看文件在不在，不读内容。
    public static func loginFileExists(environment: [String: String] = ProcessInfo.processInfo.environment,
                                       fileManager: FileManager = .default) -> Bool {
        let home = environment["GROK_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? NSHomeDirectory() + "/.grok"
        let dir = NSString(string: home).expandingTildeInPath
        return fileManager.fileExists(atPath: dir + "/auth.json")
    }
}

/// 额度窗口脚注左边写什么（界面再把它翻成文字）。
/// 倒计时到点、新读数还没来的那几十秒写「即将重置」本身，不能再套「%@ 后重置」（曾显示成「即将重置 后重置」）。
public enum AccountWindowFoot: Equatable {
    case countdown          // 「2h35m 后重置」
    case resetting          // 「即将重置」
    case readAt             // 「读于 11-17 23:02」（没登录的账号）
    case stale              // 「读数已过期」
    case newWindowPending   // 「还没读到新窗口的额度」（读数之后窗口已经翻篇）
    case blank

    public static func resolve(hasValue: Bool, stale: Bool, resetSinceReading: Bool,
                               secondsToReset: Double?, hasReadAt: Bool) -> AccountWindowFoot {
        if resetSinceReading { return .newWindowPending }
        if stale { return hasReadAt ? .readAt : .stale }
        guard hasValue, let seconds = secondsToReset else { return .blank }
        return seconds <= 0 ? .resetting : .countdown
    }
}

/// 多账号工具卡（分段控件）此刻显示哪个账号：点过的那个还在就沿用，否则显示当前登录的，都没有就编号最小的。
public enum AccountSegment {
    public static func shown(numbers: [Int], live: [Int], picked: Int?) -> Int? {
        if let picked, numbers.contains(picked) { return picked }
        return live.first(where: numbers.contains) ?? numbers.min()
    }
}

public extension AccountSegment {
    /// 分段控件的排列：当前登录的账号排第一（最左边），其余按编号从小到大。
    static func order(numbers: [Int], live: [Int]) -> [Int] {
        let sorted = Array(Set(numbers)).sorted()
        let first = sorted.filter { live.contains($0) }
        return first + sorted.filter { !live.contains($0) }
    }
}
