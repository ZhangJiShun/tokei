import Foundation

@main struct QuotaAlertPolicyCheck {
    static func main() {
        let now = 1_790_000_000
        func sample(_ used: Double? = 80, time: Int? = nil, identity: String? = "account-A", reset: Int? = nil, stale: Bool = false) -> QuotaAlertSample {
            .init(tool: "claude", window: "5h", identity: identity, used: used,
                  updated: time ?? now, reset: reset ?? now + 7200, stale: stale)
        }
        var settings = QuotaAlertSettings(); settings.enabled = true; settings.predict = false; settings.quiet = false
        let active: Set<String> = ["claude"]
        func evaluate(_ value: QuotaAlertSample, _ policy: inout QuotaAlertPolicy, minute: Int = 720) -> [QuotaAlertEvent] {
            policy.evaluate([value], settings: settings, activeTools: active, now: value.updated ?? now, minute: minute)
        }
        var policy = QuotaAlertPolicy()
        precondition(evaluate(sample(), &policy).isEmpty)
        let crossing = sample(90, time: now + 60)
        let low = evaluate(crossing, &policy)
        precondition(low.count == 1 && low[0].kind == .low)
        precondition(evaluate(crossing, &policy).count == 1, "failed scheduling must remain retryable")
        policy.acknowledge(low[0])
        precondition(evaluate(crossing, &policy).isEmpty)
        precondition(evaluate(sample(80, time: now + 120), &policy).isEmpty)
        precondition(evaluate(sample(90, time: now + 180), &policy).isEmpty, "same cycle is once only")
        precondition(evaluate(sample(80, time: now + 240, identity: "account-B"), &policy).isEmpty)
        precondition(evaluate(sample(90, time: now + 300, identity: "account-B"), &policy).count == 1)
        precondition(evaluate(sample(80, time: now + 360, reset: now + 9000), &policy).isEmpty)
        precondition(evaluate(sample(90, time: now + 420, reset: now + 9000), &policy).count == 1)

        for bad in [sample(nil), sample(-1), sample(101), sample(.nan), sample(.infinity),
                    sample(identity: nil), sample(stale: true), sample(reset: now),
                    sample(time: now - 1801), sample(time: now + 301)] {
            precondition(!bad.valid(at: now))
        }
        precondition(sample(100).valid(at: now), "zero remaining is known, not unknown")
        precondition(sample(time: now + 300).valid(at: now))
        precondition(sample(time: now - 1800).valid(at: now))
        precondition(PresentationFreshness.resolve(updated: nil, stale: false, hasValue: true, reset: nil, now: now) == .unknown)
        precondition(PresentationFreshness.resolve(updated: now, stale: false, hasValue: true, reset: now + 60, now: now) == .current(now))
        precondition(PresentationFreshness.resolve(updated: now, stale: true, hasValue: true, reset: now + 60, now: now) == .stale(now))
        // 默认 30 分钟过期；额度用尽时调用方放宽到两小时
        precondition(PresentationFreshness.resolve(updated: now - 3600, stale: false, hasValue: true, reset: now + 60, now: now) == .stale(now - 3600))
        precondition(PresentationFreshness.resolve(updated: now - 3600, stale: false, hasValue: true, reset: now + 60, now: now, maxAge: 7200) == .current(now - 3600))

        // 过期期间从阈值以上掉到阈值以下：同 identity、同 reset 恢复后必须补弹一次 low。
        policy = .init()
        _ = evaluate(sample(60), &policy)   // 剩 40%，有效基线
        precondition(policy.evaluate([sample(95, time: now + 1800, stale: true)], settings: settings,
                                     activeTools: active, now: now + 1800, minute: 720).isEmpty)
        let recovered = evaluate(sample(90, time: now + 3600), &policy)
        precondition(recovered.count == 1 && recovered[0].kind == .low, "stale gap must not swallow the low alert")
        // 窗口被取消勾选后基线清除：重新勾选后的第一次读数只建基线、不弹。
        policy = .init()
        _ = evaluate(sample(60), &policy)
        var unchecked = settings; unchecked.windows = []
        precondition(policy.evaluate([sample(60, time: now + 60)], settings: unchecked,
                                     activeTools: active, now: now + 60, minute: 720).isEmpty)
        precondition(evaluate(sample(90, time: now + 120), &policy).isEmpty, "unchecked window must drop its baseline")
        // 换周期（reset 变了）照旧重建基线，不弹。
        policy = .init()
        _ = evaluate(sample(60), &policy)
        precondition(policy.evaluate([sample(60, time: now + 1800, stale: true)], settings: settings,
                                     activeTools: active, now: now + 1800, minute: 720).isEmpty)
        precondition(evaluate(sample(90, time: now + 3600, reset: now + 20000), &policy).isEmpty,
                     "new cycle after a stale gap rebuilds the baseline")

        policy = .init(); settings.quiet = true
        precondition(settings.isQuiet(minute: 23 * 60) && settings.isQuiet(minute: 7 * 60))
        precondition(!settings.isQuiet(minute: 8 * 60) && !settings.isQuiet(minute: 21 * 60))
        _ = evaluate(sample(), &policy)
        precondition(evaluate(crossing, &policy, minute: 23 * 60).isEmpty)
        precondition(evaluate(crossing, &policy).count == 1, "quiet time must not consume the reminder")
        policy = .init(); settings.quiet = false
        _ = evaluate(sample(), &policy)
        precondition(policy.evaluate([crossing], settings: settings, activeTools: [], now: now + 60, minute: 720).isEmpty)
        precondition(evaluate(crossing, &policy).count == 1)
        policy = .init(); settings.predict = true
        _ = evaluate(sample(10), &policy)
        precondition(evaluate(sample(10), &policy).isEmpty, "cached reads must not fabricate a recent rate")
        let fast = evaluate(sample(20, time: now + 120), &policy)
        precondition(fast.count == 1 && fast[0].kind == .pace && fast[0].minutesUntilDepleted == 16)
        policy.acknowledge(fast[0])
        precondition(evaluate(sample(30, time: now + 240), &policy).isEmpty)
        policy = .init(); settings.predict = false
        _ = evaluate(sample(80), &policy)
        let accountA = evaluate(crossing, &policy)[0]
        _ = evaluate(sample(80, time: now + 120, identity: "account-B"), &policy)
        let accountB = sample(90, time: now + 180, identity: "account-B")
        precondition(evaluate(accountB, &policy).count == 1)
        policy.acknowledge(accountA)
        precondition(evaluate(accountB, &policy).count == 1, "account-A callback cannot consume account-B pending alert")
        policy = .init(); settings.predict = true
        _ = evaluate(sample(10), &policy)
        let recent = sample(20, time: now + 120)
        _ = evaluate(recent, &policy)
        let delayed = policy.evaluate([recent], settings: settings, activeTools: active, now: now + 420, minute: 720)
        precondition(delayed.first?.minutesUntilDepleted == 11, "delayed forecast must use remaining wall-clock time")
        precondition(policy.evaluate([recent], settings: settings, activeTools: active, now: now + 1081, minute: 720).isEmpty, "expired forecast must not be repeated")
        policy = .init(); settings.enabled = false
        precondition(evaluate(sample(), &policy).isEmpty && evaluate(crossing, &policy).isEmpty)
        // Antigravity：活动跟踪叫 "gemini"，提醒样本叫 "antigravity"，两边都要对得上；点通知展开总览的 "gemini" 卡。
        let keys = QuotaAlertPolicy.alertToolKeys([(id: "antigravity", usageIDs: ["gemini"])])
        precondition(keys.contains("antigravity") && keys.contains("gemini"), "Antigravity alerts must match the active tool")
        precondition(QuotaAlertPolicy.overviewCardID(forAlertTool: "antigravity") == "gemini")
        print("quota alert policy checks passed")
    }
}
