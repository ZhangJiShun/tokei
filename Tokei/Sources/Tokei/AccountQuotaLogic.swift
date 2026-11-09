import Foundation

// 账号页「额度聚合」用到的纯逻辑：不碰 SwiftUI，方便单独编译测试。

/// 同一工具的多个额度窗口，用工具色的深浅区分：窗口从短到长（5h → 周 → 月）不透明度依次变浅。
/// 表盘的同心环、账号页的额度条、图例圆点都从这里取，别处不要再写一份。
enum WindowTier {
    static let opacities: [Double] = [1, 0.68, 0.46]

    static func opacity(_ index: Int) -> Double {
        opacities[min(max(index, 0), opacities.count - 1)]
    }

    /// 剩余 ≤30%（橙、红）要最醒目，不再分层；读数过期整体变淡。
    static func isAlert(remaining: Double) -> Bool { remaining <= 30 }
    static let staleOpacity = 0.45
}

/// Codex 订阅到期条的状态。
enum CodexSubscriptionState: Equatable {
    case active(days: Int)
    case expiringSoon(days: Int)
    case expired
    /// 令牌里的到期日已过，但实时额度还读得到：订阅其实在有效期内（续费后令牌没重发），
    /// 只是本机这份到期日是旧的。不能标红「已过期」。
    case tokenOutdated

    /// 剩余天数向上取整：还剩 8 天零 3 小时算 9 天。≤3 天提醒。
    /// `quotaFresh`：实时额度正常读到（没过期）。
    static func resolve(until: Int?, now: Int, quotaFresh: Bool = false) -> CodexSubscriptionState? {
        guard let until else { return nil }
        if until <= now { return quotaFresh ? .tokenOutdated : .expired }
        let days = max(1, Int((Double(until - now) / 86_400).rounded(.up)))
        return days <= 3 ? .expiringSoon(days: days) : .active(days: days)
    }
}

/// Grok 卡片在读不到额度时该说什么。按「最可能的原因」从上到下判断。
enum GrokQuotaCardState: Equatable {
    case reading                    // 有额度，正常显示
    case authExpired                // 登录令牌过期，等 grok 下次运行续期
    case liveOff                    // 实时额度开关没开
    case noLogin                    // 开关开着，但本机没有 Grok 登录文件
    case waiting                    // 开关开着、有登录，还没读到

    static func resolve(hasQuota: Bool, authExpired: Bool, liveEnabled: Bool,
                        loginFileExists: Bool) -> GrokQuotaCardState {
        if hasQuota { return .reading }
        if !liveEnabled { return .liveOff }
        if authExpired { return .authExpired }
        return loginFileExists ? .waiting : .noLogin
    }

    /// Grok CLI 的登录文件：`$GROK_HOME/auth.json`，默认 `~/.grok/auth.json`。只看文件在不在，不读内容。
    static func loginFileExists(environment: [String: String] = ProcessInfo.processInfo.environment,
                                fileManager: FileManager = .default) -> Bool {
        let home = environment["GROK_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? NSHomeDirectory() + "/.grok"
        let dir = NSString(string: home).expandingTildeInPath
        return fileManager.fileExists(atPath: dir + "/auth.json")
    }
}
