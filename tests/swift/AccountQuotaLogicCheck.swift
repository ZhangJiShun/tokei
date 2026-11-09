import Foundation

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        print("FAIL: \(message)")
        exit(1)
    }
}

@main
struct AccountQuotaLogicCheck {
    static func main() {
        // 窗口深浅：5h 满色，周、月逐级变浅，越界取边界值
        check(WindowTier.opacity(0) == 1, "5h full")
        check(WindowTier.opacity(1) == 0.68, "week tier")
        check(WindowTier.opacity(2) == 0.46, "month tier")
        check(WindowTier.opacity(9) == 0.46, "clamp high")
        check(WindowTier.opacity(-1) == 1, "clamp low")
        check(WindowTier.isAlert(remaining: 30) && !WindowTier.isAlert(remaining: 40), "alert line is 30")

        // 订阅到期
        let now = 1_000_000
        check(CodexSubscriptionState.resolve(until: nil, now: now) == nil, "no data → no strip")
        check(CodexSubscriptionState.resolve(until: now - 1, now: now) == .expired, "past is expired")
        check(CodexSubscriptionState.resolve(until: now, now: now) == .expired, "equal is expired")
        check(CodexSubscriptionState.resolve(until: now - 1, now: now, quotaFresh: true) == .tokenOutdated, "past but live quota ok → token outdated, not expired")
        check(CodexSubscriptionState.resolve(until: now + 60, now: now, quotaFresh: true) == .expiringSoon(days: 1), "future date unaffected by quotaFresh")
        check(CodexSubscriptionState.resolve(until: now + 8 * 86_400 + 3 * 3600, now: now) == .active(days: 9), "round up")
        check(CodexSubscriptionState.resolve(until: now + 3 * 86_400, now: now) == .expiringSoon(days: 3), "3 days warns")
        check(CodexSubscriptionState.resolve(until: now + 60, now: now) == .expiringSoon(days: 1), "under a day is 1")

        // Grok 空态：有额度最优先；开关关着先说开关；开着再区分过期 / 没登录 / 等待
        func s(_ q: Bool, _ e: Bool, _ l: Bool, _ f: Bool) -> GrokQuotaCardState {
            GrokQuotaCardState.resolve(hasQuota: q, authExpired: e, liveEnabled: l, loginFileExists: f)
        }
        check(s(true, false, false, false) == .reading, "has quota wins")
        check(s(false, false, false, true) == .liveOff, "switch off")
        check(s(false, true, true, true) == .authExpired, "token expired")
        check(s(false, false, true, false) == .noLogin, "no login file")
        check(s(false, false, true, true) == .waiting, "waiting for first read")

        // 登录文件探测：GROK_HOME 优先
        let dir = NSTemporaryDirectory() + "grok-probe-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        check(!GrokQuotaCardState.loginFileExists(environment: ["GROK_HOME": dir]), "empty dir has no login")
        FileManager.default.createFile(atPath: dir + "/auth.json", contents: Data("{}".utf8))
        check(GrokQuotaCardState.loginFileExists(environment: ["GROK_HOME": dir]), "login file seen")

        print("account quota logic checks passed")
    }
}
