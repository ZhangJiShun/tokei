import Foundation

@main
struct AutoWakeCheck {
    static var failures = 0
    static func check(_ condition: Bool, _ message: String, line: Int = #line) {
        if !condition { failures += 1; print("FAIL(line \(line)): \(message)") }
    }

    static func epoch(_ iso: String, zone: String = "Asia/Taipei") -> Int {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: zone)
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return Int(f.date(from: iso)!.timeIntervalSince1970)
    }

    static func main() {
        // MARK: 1. `/usage` 与 `rate_limit_event` 解析
        let now = Date(timeIntervalSince1970: TimeInterval(epoch("2026-10-29 15:10")))
        let sample = """
        You are currently using your subscription to power your Claude Code usage

        Current session: 5% used · resets Oct 29 at 7:40pm (Asia/Taipei)
        Current week (all models): 10% used · resets Nov 2 at 1pm (Asia/Taipei)
        """
        let r = AutoWakeUsageParser.parse(sample, now: now)
        check(r.recognized && !r.notLoggedIn, "recognized")
        check(r.session?.usedPercent == 5, "session percent")
        check(r.session?.resetEpoch == epoch("2026-10-29 19:40"), "session reset")
        check(r.week?.resetEpoch == epoch("2026-11-02 13:00"), "week reset")
        check(r.week?.usedPercent == 10, "week percent")
        check(r.modelWeek == nil, "no model week line")
        let withFable = AutoWakeUsageParser.parse(sample + "\nCurrent week (Fable): 40% used · resets Nov 2 at 1pm (Asia/Taipei)", now: now)
        check(withFable.modelWeek?.usedPercent == 40 && withFable.modelWeek?.resetEpoch == epoch("2026-11-02 13:00"), "fable week")
        check(withFable.week?.usedPercent == 10, "all-models week untouched by fable line")

        let noon = AutoWakeUsageParser.parse("Current session: 0% used · resets 12am (Asia/Taipei)", now: now)
        check(noon.session?.resetEpoch == epoch("2026-10-30 00:00"), "12am no date rolls to next day")
        let pm12 = AutoWakeUsageParser.parse("Current session: 0% used · resets Oct 30 at 12pm (Asia/Taipei)", now: now)
        check(pm12.session?.resetEpoch == epoch("2026-10-30 12:00"), "12pm is noon")
        let newYear = AutoWakeUsageParser.parse("Current week (all models): 1% used · resets Jan 2 at 9am (Asia/Taipei)",
                                                now: Date(timeIntervalSince1970: TimeInterval(epoch("2026-12-30 10:00"))))
        check(newYear.week?.resetEpoch == epoch("2027-01-02 09:00"), "year rollover")
        let idle = AutoWakeUsageParser.parse("Current session: 0% used\nCurrent week (all models): 0% used · resets Nov 3 at 6pm (Asia/Taipei)", now: now)
        check(idle.recognized && idle.session?.resetEpoch == nil, "idle session has no reset")
        check(AutoWakeUsageParser.parse("Not logged in · Please run /login", now: now).notLoggedIn, "not logged in")
        check(AutoWakeUsageParser.parse("Failed to authenticate: this login reached its time limit and cannot be renewed.", now: now).notLoggedIn, "time limit expiry detected")
        check(!AutoWakeUsageParser.parse("something unexpected", now: now).recognized, "unrecognised output")
        let limited = AutoWakeUsageParser.parse("You are currently using your subscription to power your Claude Code usage\n", now: now)
        check(limited.unavailable && !limited.recognized, "header only = rate limited")

        // MARK: 2. `claude auth status` 实机输出解析（含 `loggedIn: false` 与 `loginExpiresAt`）
        let realLoggedOut = """
        {
        "loggedIn":false,
        "authMethod":"none",
        "apiProvider":"firstParty",
        "loginExpiresAt":null
        }
        """
        if case .expired = AutoWakeUsageParser.parseAuthStatus(realLoggedOut, hasLocalLoginFile: true) {
            // ok
        } else {
            check(false, "loggedIn=false with local file must parse as .expired")
        }
        check(AutoWakeUsageParser.parseAuthStatus(realLoggedOut, hasLocalLoginFile: false) == .unconfigured, "loggedIn=false without file -> .unconfigured")
        let validAuth = """
        {"loggedIn": true, "email": "a@b.c", "orgId": "BDD716B7-0000-4000-8000-000000000001", "loginExpiresAt": "2026-12-28T10:00:00Z"}
        """
        if case .valid(let email, let org, let exp) = AutoWakeUsageParser.parseAuthStatus(validAuth, hasLocalLoginFile: true) {
            check(email == "a@b.c", "valid email")
            check(org == "bdd716b7-0000-4000-8000-000000000001", "lowercased orgId")
            check(exp != nil && exp! > 1_790_000_000, "ISO loginExpiresAt parsed")
        } else {
            check(false, "valid auth status must parse")
        }
        check(AutoWakeUsageParser.parseExpiry(1_796_000_000_000 as NSNumber) == 1_796_000_000, "ms timestamp normalized to seconds")
        check(AutoWakeUsageParser.parseExpiry(1_796_000_000 as NSNumber) == 1_796_000_000, "second timestamp preserved")

        // MARK: 3. 状态机集成校验（使用统一 WakeStateMachine）
        let t0 = epoch("2026-10-29 17:19")
        func reading(sessionReset: Int?, weekUsed: Double = 10, weekReset: Int? = nil) -> WakeQuotaReading {
            WakeQuotaReading(
                sessionUsed: 0,
                sessionReset: sessionReset,
                weekUsed: weekUsed,
                weekReset: weekReset ?? t0 + 86400 * 5,
                recognized: true
            )
        }
        var d = WakeStateMachine.decideAfterQuotaProbe(.init(), mode: .wakeAndRefresh, reading: reading(sessionReset: t0), now: t0 - 3600)
        check(!d.shouldWake && d.state.phase == .active, "active -> none")
        check(d.state.nextCheck == t0 - 3600 + WakePolicy.activeCheckInterval, "far window checks every 5m locally")
        let covered = WakeStateMachine.decideAfterQuotaProbe(.init(), mode: .wakeAndRefresh, reading: reading(sessionReset: t0), now: t0 - 3600, desktopCovers: true)
        check(covered.state.nextCheck == t0 + 120, "desktop covers: no mid-window read")
        let near = WakeStateMachine.decideAfterQuotaProbe(.init(), mode: .wakeAndRefresh, reading: reading(sessionReset: t0), now: t0 - 120)
        d = WakeStateMachine.decideAfterQuotaProbe(near.state, mode: .wakeAndRefresh, reading: reading(sessionReset: nil), now: t0 + 120)
        check(d.shouldWake, "idle after grace -> wake")

        // 限流指数退避 3/6/12/24/30 分钟
        var lim = WakeQuotaReading(unavailable: true)
        var backoff = WakeTargetState(lastKnownReset: t0)
        var delays: [Int] = []
        for i in 0..<6 {
            let before = t0 - 7200 + i * 10
            let out = WakeStateMachine.decideAfterQuotaProbe(backoff, mode: .wakeAndRefresh, reading: lim, now: before)
            delays.append(out.state.nextCheck - before)
            backoff = out.state
        }
        check(delays == [180, 360, 720, 1440, 1800, 1800], "limited backoff doubles to 30m cap: \(delays)")
        lim.unavailable = false

        // MARK: 4. `rate_limit_event` 与周额度报错解析
        let eventLine = "{\"type\": \"rate_limit_event\", \"rate_limit_info\": {\"status\": \"allowed\", \"resetsAt\": 1793274000, \"rateLimitType\": \"five_hour\", \"unifiedWindows\": {\"five_hour\": {\"utilization\": 0.64, \"resetsAt\": 1793274000, \"status\": \"allowed\"}, \"seven_day\": {\"utilization\": 0.16, \"resetsAt\": 1793595600, \"status\": \"allowed\"}}}}"
        let ev = AutoWakeUsageParser.parseRateLimitEvent("{\"type\": \"system\"}\n" + eventLine + "\n{\"type\": \"result\"}\n")
        check(ev?.recognized == true && ev?.session?.resetEpoch == 1793274000, "event five_hour reset")
        check(abs((ev?.session?.usedPercent ?? 0) - 64) < 0.001 && abs((ev?.week?.usedPercent ?? 0) - 16) < 0.001, "event utilization")
        let limitText = "You've hit your weekly limit · resets 6pm (Asia/Taipei)"
        check(AutoWakeUsageParser.weeklyLimitReset(limitText, now: now) == epoch("2026-10-29 18:00"), "weekly limit reset")
        check(AutoWakeUsageParser.replySucceeded("{\"type\":\"result\",\"is_error\":false}\n"), "replySucceeded true")
        check(!AutoWakeUsageParser.replySucceeded("{\"type\":\"result\",\"is_error\":true}\n"), "replySucceeded false")

        // MARK: 5. 失败退避曲线（5m 起翻倍，封顶 2h）
        check(WakePolicy.backoffDelay(streak: 0) == 0, "no backoff without failures")
        check(WakePolicy.backoffDelay(streak: 1) == 300 && WakePolicy.backoffDelay(streak: 2) == 600 && WakePolicy.backoffDelay(streak: 3) == 1200, "backoff doubles from 5m")
        check(WakePolicy.backoffDelay(streak: 6) == 7200 && WakePolicy.backoffDelay(streak: 99) == 7200, "backoff caps at 2h")

        if failures == 0 { print("auto wake checks passed") } else { exit(1) }
    }
}
