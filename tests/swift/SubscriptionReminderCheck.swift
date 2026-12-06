import Foundation

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        print("FAIL: \(message)")
        exit(1)
    }
}

@main
struct SubscriptionReminderCheck {
    static func main() {
        let utc = TimeZone(secondsFromGMT: 0)!
        let now = ClaudeSubscriptionLogic.parseDateEpoch("2026-12-06T10:00:00Z")!
        let day = 86_400

        // 门槛：剩 5 天提醒，6 天不提醒；卡片变橙和提醒同一门槛
        check(SubscriptionReminderPolicy.leadDays == 5, "lead days is 5")
        check(CodexSubscriptionState.resolve(until: now + 5 * day, now: now) == .expiringSoon(days: 5), "5 days warns")
        check(CodexSubscriptionState.resolve(until: now + 5 * day + 60, now: now) == .active(days: 6), "just over 5 days is 6 → active")

        let soon = SubscriptionEntry(id: "codex:a", tool: "codex", toolName: "Codex", until: now + 4 * day, source: .official)
        let far = SubscriptionEntry(id: "claude:o", tool: "claude", toolName: "Claude", until: now + 20 * day, source: .official)
        let expired = SubscriptionEntry(id: "grok", tool: "grok", toolName: "Grok", until: now - day, source: .manual)
        let outdated = SubscriptionEntry(id: "codex:b", tool: "codex", toolName: "Codex", until: now - day,
                                         source: .official, quotaFresh: true)
        let empty = SubscriptionEntry(id: "antigravity:x", tool: "antigravity", toolName: "Antigravity")

        let due = SubscriptionReminderPolicy.due([far, soon, expired, outdated, empty], acknowledged: [:], now: now)
        check(due.map(\.id) == ["grok", "codex:a"], "due = expired + expiring, most urgent first; outdated/far/empty skipped (got \(due.map(\.id)))")

        // 其他工具手填的日期合进来后不吃「额度还在」的宽限：过了就是过期
        var leniencyState = SubscriptionReminderState()
        leniencyState.manual["grok"] = ManualSubscription(until: now - 10)
        let manualFresh = leniencyState.merged([SubscriptionEntry(id: "grok", tool: "grok", toolName: "Grok", quotaFresh: true)])[0]
        check(manualFresh.state(now: now) == .expired, "generic manual past date is expired even with fresh quota")
        // Claude 手填（账号管理里那份）沿用原来的规矩：额度还在就算「待更新」，不进待处理
        let claudeManual = SubscriptionEntry(id: "claude:o2", tool: "claude", toolName: "Claude", until: now - 10,
                                             source: .manual, quotaFresh: true)
        check(claudeManual.state(now: now) == .tokenOutdated, "claude manual past date with fresh quota stays tokenOutdated")
        check(SubscriptionReminderPolicy.due([claudeManual], acknowledged: [:], now: now).isEmpty, "tokenOutdated not due")

        // 已续费（官方）：同一到期日收起，换了新日期重新算
        check(SubscriptionReminderPolicy.due([soon], acknowledged: ["codex:a": soon.until!], now: now).isEmpty, "acknowledged hides")
        check(SubscriptionReminderPolicy.due([soon], acknowledged: ["codex:a": soon.until! - day], now: now).count == 1,
              "acknowledgement of an older date doesn't hide the new one")

        // 没日期就没 source；有官方日期的不能手改
        check(empty.source == nil && empty.isManualEditable, "no date → no source, editable")
        check(!soon.isManualEditable, "official date is not manually editable")

        // 手填合并：只给官方读不到的补上；官方有日期的不被手填覆盖
        var state = SubscriptionReminderState()
        state.manual["antigravity:x"] = ManualSubscription(until: now + 3 * day, cycle: .year)
        state.manual["codex:a"] = ManualSubscription(until: now + 30 * day)
        state.manual["grok"] = ManualSubscription(until: nil, hidden: true)
        let merged = state.merged([empty, soon, SubscriptionEntry(id: "grok", tool: "grok", toolName: "Grok")])
        check(merged[0].until == now + 3 * day && merged[0].source == .manual && merged[0].cycle == .year, "manual fills empty entry")
        check(merged[1].until == soon.until && merged[1].source == .official, "official date wins over manual")
        check(merged[2].until == nil && merged[2].hidden, "hidden flag carried without a date")

        // 顺延：按月 / 按年，停在当天 23:59:59；过期很久的推到晚于现在
        let jan31 = ClaudeSubscriptionLogic.parseDateEpoch("2026-01-31", timeZone: utc)!
        let afterJan = ClaudeSubscriptionLogic.parseDateEpoch("2026-02-01T00:00:00Z")!
        let feb = SubscriptionReminderPolicy.renewed(until: jan31, cycle: .month, now: afterJan, timeZone: utc)
        check(feb == ClaudeSubscriptionLogic.parseDateEpoch("2026-02-28", timeZone: utc), "Jan 31 + 1 month → Feb 28 end of day")
        let dec10 = ClaudeSubscriptionLogic.parseDateEpoch("2026-12-10", timeZone: utc)!
        check(SubscriptionReminderPolicy.renewed(until: dec10, cycle: .year, now: now, timeZone: utc)
              == ClaudeSubscriptionLogic.parseDateEpoch("2027-12-10", timeZone: utc), "yearly renewal")
        let longAgo = ClaudeSubscriptionLogic.parseDateEpoch("2026-09-01", timeZone: utc)!
        check(SubscriptionReminderPolicy.renewed(until: longAgo, cycle: .month, now: now, timeZone: utc)
              == ClaudeSubscriptionLogic.parseDateEpoch("2027-01-01", timeZone: utc), "stale manual date rolls past now")

        // 周期识别、通知去重键
        check(SubscriptionCycle.from(billingInterval: "yearly") == .year, "yearly")
        check(SubscriptionCycle.from(billingInterval: "Annual") == .year, "annual")
        check(SubscriptionCycle.from(billingInterval: "monthly") == .month && SubscriptionCycle.from(billingInterval: nil) == .month, "monthly default")
        var moved = soon
        moved.until = soon.until! + 30 * day
        check(SubscriptionReminderPolicy.notificationKey(soon) != SubscriptionReminderPolicy.notificationKey(moved),
              "new due date → new notification key")

        // 存储格式能来回
        let data = try! JSONEncoder().encode(state)
        check((try? JSONDecoder().decode(SubscriptionReminderState.self, from: data)) == state, "state round-trips")

        print("subscription reminder checks passed")
    }
}
