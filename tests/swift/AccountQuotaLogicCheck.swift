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
        check(CodexSubscriptionState.resolve(until: now + 5 * 86_400, now: now) == .expiringSoon(days: 5), "5 days warns")
        check(CodexSubscriptionState.resolve(until: now + 6 * 86_400, now: now) == .active(days: 6), "6 days stays green")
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


        // 窗口脚注：到点只写「即将重置」，不再套「后重置」
        func f(_ v: Bool, _ st: Bool, _ r: Bool, _ s: Double?, _ ra: Bool) -> AccountWindowFoot {
            AccountWindowFoot.resolve(hasValue: v, stale: st, resetSinceReading: r, secondsToReset: s, hasReadAt: ra)
        }
        check(f(true, false, false, 3600, false) == .countdown, "fresh window counts down")
        check(f(true, false, false, 0, false) == .resetting, "due window says resetting, not 'resetting later'")
        check(f(true, false, false, -30, false) == .resetting, "overdue window says resetting")
        check(f(true, true, false, 3600, true) == .readAt, "signed-out account shows read time")
        check(f(true, true, false, 3600, false) == .stale, "stale without read time")
        check(f(true, true, true, -10, true) == .newWindowPending, "window turned over since reading")
        check(f(false, false, false, nil, false) == .blank, "no value no foot")

        // 分段控件默认显示：点过的优先，其次当前登录，再其次编号最小
        check(AccountSegment.shown(numbers: [1, 2], live: [2], picked: nil) == 2, "live account first")
        check(AccountSegment.shown(numbers: [1, 2], live: [2], picked: 1) == 1, "picked wins")
        check(AccountSegment.shown(numbers: [1, 2], live: [], picked: 3) == 1, "stale pick falls back to lowest")
        check(AccountSegment.shown(numbers: [], live: [], picked: nil) == nil, "no accounts")

        check(AccountSegment.order(numbers: [1, 2], live: [2]) == [2, 1], "live account goes first")
        check(AccountSegment.order(numbers: [2, 1], live: [1]) == [1, 2], "after switching, the new live one is first")
        check(AccountSegment.order(numbers: [3, 1, 2], live: []) == [1, 2, 3], "nobody live: by number")

        // Claude 订阅详情解析与优先级（官方网页订阅优先，Apple 内购返回空时回退手动确认日期）
        let appleJSON = Data("""
        {"plan_ending_at":null,"next_charge_date":null,"next_charge_at":null,"status":"active","billing_interval":"monthly","subscription_details_url":"https://apps.apple.com/account/subscriptions"}
        """.utf8)
        let appleDetails = ClaudeSubscriptionLogic.parseDetailsJSON(appleJSON)
        check(appleDetails?.until == nil, "Apple IAP has nil official until")
        check(appleDetails?.billingInterval == "monthly", "Apple IAP billing interval")
        check(appleDetails?.detailsURL == "https://apps.apple.com/account/subscriptions", "Apple IAP manage URL")

        let stripeJSON = Data("""
        {"plan_ending_at":null,"next_charge_at":"2026-12-29T12:00:00Z","billing_interval":"monthly","subscription_details_url":"https://claude.ai/settings/billing"}
        """.utf8)
        let stripeDetails = ClaudeSubscriptionLogic.parseDetailsJSON(stripeJSON)
        check(stripeDetails?.until != nil && stripeDetails!.until! > 1_790_000_000, "Stripe ISO next_charge_at parsed")

        let dateOnlyJSON = Data("""
        {"next_charge_date":"2026-12-29","billing_interval":"monthly"}
        """.utf8)
        let utc = TimeZone(secondsFromGMT: 0)!
        let dateOnly = ClaudeSubscriptionLogic.parseDetailsJSON(dateOnlyJSON, timeZone: utc)
        check(dateOnly?.until != nil, "yyyy-MM-dd next_charge_date parsed")

        let offRes = ClaudeSubscriptionLogic.resolve(officialUntil: now + 10 * 86_400, manualUntil: now + 2 * 86_400, now: now)
        check(offRes?.source == .official && offRes?.state == .active(days: 10), "official beats manual")
        let manRes = ClaudeSubscriptionLogic.resolve(officialUntil: nil, manualUntil: now + 2 * 86_400, now: now)
        check(manRes?.source == .manual && manRes?.state == .expiringSoon(days: 2), "manual fills in when official nil")
        let outdatedMan = ClaudeSubscriptionLogic.resolve(officialUntil: nil, manualUntil: now - 10, now: now, quotaFresh: true)
        check(outdatedMan?.state == .tokenOutdated, "expired manual date with fresh quota shows tokenOutdated, not red expired")

        // 首次开通日推算参考续费日（仅用于编辑框预填）
        let tz8 = TimeZone(identifier: "Asia/Shanghai")!
        let createdSep29 = ClaudeSubscriptionLogic.parseDateEpoch("2026-09-29T12:40:40.611258Z")!
        let nowDec1 = ClaudeSubscriptionLogic.parseDateEpoch("2026-12-01T00:10:00+08:00")!
        let suggested = ClaudeSubscriptionLogic.suggestedNextRenewal(
            createdAtEpoch: createdSep29,
            billingInterval: "monthly",
            now: nowDec1,
            timeZone: tz8
        )
        check(suggested != nil, "suggested renewal computed")
        let df = DateFormatter(); df.timeZone = tz8; df.dateFormat = "yyyy-MM-dd"
        check(df.string(from: Date(timeIntervalSince1970: TimeInterval(suggested!))) == "2026-12-29", "Sep 29 monthly on Dec 1 suggests Dec 29")

        print("account quota logic checks passed")
    }
}
