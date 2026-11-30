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

/// Codex 订阅到期条的状态。
public enum CodexSubscriptionState: Equatable {
    case active(days: Int)
    case expiringSoon(days: Int)
    case expired
    /// 令牌里的到期日已过，但实时额度还读得到：订阅其实在有效期内（续费后令牌没重发），
    /// 只是本机这份到期日是旧的。不能标红「已过期」。
    case tokenOutdated

    /// 剩余天数向上取整：还剩 8 天零 3 小时算 9 天。≤3 天提醒。
    /// `quotaFresh`：实时额度正常读到（没过期）。
    public static func resolve(until: Int?, now: Int, quotaFresh: Bool = false) -> CodexSubscriptionState? {
        guard let until else { return nil }
        if until <= now { return quotaFresh ? .tokenOutdated : .expired }
        let days = max(1, Int((Double(until - now) / 86_400).rounded(.up)))
        return days <= 3 ? .expiringSoon(days: days) : .active(days: days)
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
