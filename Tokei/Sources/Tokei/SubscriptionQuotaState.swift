import Foundation

/// 订阅额度卡的读数状况：在有读数的窗口（5 小时、每周……）里，过期了几个。
enum SubscriptionQuotaState {
    /// 有读数，全都新鲜。
    case available
    /// 有的新鲜、有的过期。
    case partiallyStale
    /// 有读数，但全都过期。
    case expired
    /// 一个窗口都没有读数。
    case unavailable

    static func resolve(_ windows: [(value: Double?, stale: Bool?)]) -> Self {
        let withReading = windows.filter { $0.value != nil }
        guard !withReading.isEmpty else { return .unavailable }
        let expiredCount = withReading.filter { $0.stale == true }.count
        if expiredCount == 0 { return .available }
        return expiredCount == withReading.count ? .expired : .partiallyStale
    }
}

extension SubscriptionQuotaState: Equatable {}

/// 读数过期时卡片照常画出最后一次读到的额度（压暗），不换成警告框：App 退出一晚、工具久没用，
/// 读数自然会过期，这不是故障。
enum SubscriptionQuotaPresentation {
    /// 过期的读数，而且窗口的重置时刻已经过了：那个百分比属于上一个窗口，不能再当剩余显示；
    /// 也不能当回满——网页、别的设备共用同一份额度，谎报满额比承认不知道危险得多（issue #63）。
    /// 这时界面只写「已重置」，等下一次读数。
    static func hasResetSinceReading(stale: Bool, reset: Int?, now: Date = Date()) -> Bool {
        guard stale, let resetAt = reset else { return false }
        return now >= Date(timeIntervalSince1970: TimeInterval(resetAt))
    }

    /// 剩余百分比的文字：先夹到 0–100，不到 0.5% 写「已用尽」，其余四舍五入成整数百分比。
    static func remainingLabel(_ remaining: Double) -> String {
        let ceiling: Double = 100
        let percent = Swift.min(ceiling, Swift.max(0, remaining))
        if percent < 0.5 { return L("已用尽") }
        return String(format: "%.0f%%", percent)
    }
}
