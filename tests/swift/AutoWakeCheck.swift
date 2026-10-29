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
        // MARK: 解析
        let now = Date(timeIntervalSince1970: TimeInterval(epoch("2026-10-29 15:10")))
        let sample = """
        You are currently using your subscription to power your Claude Code usage

        Current session: 5% used · resets Oct 29 at 7:40pm (Asia/Taipei)
        Current week (all models): 10% used · resets Nov 2 at 1pm (Asia/Taipei)
        """
        let r = AutoWakeUsageParser.parse(sample, now: now)
        check(r.recognized && !r.notLoggedIn, "recognized")
        check(r.session?.usedPercent == 5, "session percent")
        check(r.session?.resetEpoch == epoch("2026-10-29 19:40"), "session reset \(String(describing: r.session?.resetEpoch))")
        check(r.week?.resetEpoch == epoch("2026-11-02 13:00"), "week reset")
        check(r.week?.usedPercent == 10, "week percent")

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
        check(!AutoWakeUsageParser.parse("something unexpected", now: now).recognized, "unrecognised output")

        // MARK: 状态机
        let t0 = epoch("2026-10-29 17:19")
        func reading(sessionReset: Int?, weekUsed: Double = 10, weekReset: Int? = nil) -> AutoWakeUsageParser.Reading {
            var value = AutoWakeUsageParser.Reading()
            value.recognized = true
            value.session = .init(usedPercent: 0, resetEpoch: sessionReset)
            value.week = .init(usedPercent: weekUsed, resetEpoch: weekReset ?? t0 + 86400 * 5)
            return value
        }
        // 窗口进行中：下一次检查在结束后 2 分钟
        var d = AutoWakePlanner.decide(.init(), reading: reading(sessionReset: t0), now: t0 - 3600)
        check(d.action == .none && d.state.status == .active, "active -> none")
        check(d.state.nextCheck == t0 - 3600 + AutoWakePlanner.refreshInterval, "far window: refresh every 30 min")
        let near = AutoWakePlanner.decide(.init(), reading: reading(sessionReset: t0), now: t0 - 600)
        check(near.state.nextCheck == t0 + 120, "near window end: next check = reset + grace")
        // 结束 2 分钟后读到空闲：已知窗口结束，直接唤醒
        d = AutoWakePlanner.decide(near.state, reading: reading(sessionReset: nil), now: t0 + 120)
        check(d.action == .wake, "idle after grace -> wake")
        // 结束 1 分钟时读到空闲（理论上不会，因为 2 分钟才查）：不唤醒
        let early = AutoWakePlanner.decide(
            AutoWakePlanner.decide(.init(), reading: reading(sessionReset: t0), now: t0 - 60).state,
            reading: reading(sessionReset: nil), now: t0 + 60)
        check(early.action == .none && early.state.nextCheck == t0 + 120, "inside grace -> wait")
        // 全新启动第一次看到空闲：先等 2 分钟
        let first = AutoWakePlanner.decide(.init(), reading: reading(sessionReset: nil), now: t0)
        check(first.action == .none && first.state.nextCheck == t0 + 120 && first.state.idleSince == t0, "first idle sighting waits")
        let second = AutoWakePlanner.decide(first.state, reading: reading(sessionReset: nil), now: t0 + 120)
        check(second.action == .wake, "second idle sighting wakes")
        // 等待期间用户自己开了新会话：不唤醒，清掉等待
        let userStarted = AutoWakePlanner.decide(first.state, reading: reading(sessionReset: t0 + 18000), now: t0 + 120)
        check(userStarted.action == .none && userStarted.state.idleSince == nil, "user session cancels wake")
        // 周额度满了不唤醒
        let full = AutoWakePlanner.decide(first.state, reading: reading(sessionReset: nil, weekUsed: 100, weekReset: t0 + 86400), now: t0 + 120)
        check(full.action == .none, "weekly full -> no wake")
        // 立即测试：跳过宽限期
        let forced = AutoWakePlanner.decide(.init(), reading: reading(sessionReset: nil), now: t0, force: true)
        check(forced.action == .wake, "force wakes immediately")
        // 没登录 / 读不懂：不唤醒
        var nl = AutoWakeUsageParser.Reading(); nl.notLoggedIn = true
        check(AutoWakePlanner.decide(.init(), reading: nl, now: t0).state.status == .needsLogin, "needs login")
        let bad = AutoWakePlanner.decide(.init(), reading: .init(), now: t0, force: true)
        check(bad.action == .none && bad.state.status == .error, "unreadable never wakes")

        // 唤醒后：成功、失败、连续 3 次通知一次
        let ok = AutoWakePlanner.afterWake(second.state, commandSucceeded: true, reading: reading(sessionReset: t0 + 120 + 18000), now: t0 + 200)
        check(ok.state.lastWakeOK == true && ok.state.failCount == 0 && ok.state.nextCheck == t0 + 200 + AutoWakePlanner.refreshInterval, "wake success schedules a refresh within 30 min")
        let okNear = AutoWakePlanner.afterWake(second.state, commandSucceeded: true, reading: reading(sessionReset: t0 + 200 + 600), now: t0 + 200)
        check(okNear.state.nextCheck == t0 + 200 + 600 + 120, "wake success near end waits reset + grace")
        var fail = second.state
        var notifications = 0
        for i in 1...5 {
            let out = AutoWakePlanner.afterWake(fail, commandSucceeded: true, reading: reading(sessionReset: nil), now: t0 + 200 + i * 900)
            fail = out.state
            if out.action == .notifyFailure { notifications += 1 }
            check(out.state.nextCheck == t0 + 200 + i * 900 + 900, "retry in 15 min")
        }
        check(notifications == 1 && fail.failCount == 5, "notify once after 3 failures (got \(notifications))")
        let cmdFail = AutoWakePlanner.afterWake(.init(), commandSucceeded: false, reading: nil, now: t0)
        check(cmdFail.state.lastWakeOK == false && cmdFail.state.failCount == 1, "command failure counts")

        // MARK: 引擎（假 claude）
        var calls: [String] = []
        var usageCalls = 0
        let runner: AutoWakeEngine.Runner = { args, _ in
            calls.append(args.first == "-p" && args.count > 1 ? args[1] : args.joined(separator: " "))
            if args == AutoWakeEngine.usageArguments {
                usageCalls += 1
                // 第一次空闲，唤醒之后出现新窗口
                let text = usageCalls == 1
                    ? "Current session: 0% used\nCurrent week (all models): 3% used · resets Nov 3 at 6pm (Asia/Taipei)"
                    : "Current session: 0% used · resets Oct 29 at 11pm (Asia/Taipei)\nCurrent week (all models): 3% used · resets Nov 3 at 6pm (Asia/Taipei)"
                return .init(status: 0, text: text)
            }
            if args == AutoWakeEngine.authStatusArguments { return .init(status: 0, text: "{\"loggedIn\": true, \"email\": \"a@example.com\"}") }
            return .init(status: 0, text: "ok")
        }
        var clock = t0
        let result = AutoWakeEngine.step(state: .init(), configDir: "/x", force: true, now: { clock }, verifyDelay: 0,
                                         sleep: { clock += Int($0) }, runner: runner)
        check(result.woke && result.state.lastWakeOK == true, "engine wake confirmed")
        check(result.state.email == "a@example.com", "engine email")
        check(calls.contains("Reply with the single word: ok"), "engine sent wake message")
        let wakeArgs = AutoWakeEngine.wakeArguments
        check(wakeArgs.contains("--tools") && wakeArgs.contains("--no-session-persistence") && !wakeArgs.contains("--bare"), "wake args cheap + no --bare")

        // 窗口进行中时绝不发唤醒
        calls = []
        let activeRunner: AutoWakeEngine.Runner = { args, _ in
            calls.append(args.joined(separator: " "))
            return .init(status: 0, text: "Current session: 4% used · resets Oct 29 at 11pm (Asia/Taipei)\nCurrent week (all models): 3% used · resets Nov 3 at 6pm (Asia/Taipei)")
        }
        let quiet = AutoWakeEngine.step(state: .init(), configDir: "/x", force: true, now: { t0 }, runner: activeRunner)
        check(!quiet.woke && !calls.contains(where: { $0.contains("single word") }), "active window never wakes, even forced")

        // 找不到 claude / 超时：记错误，不唤醒
        let none = AutoWakeEngine.step(state: .init(), configDir: "/x", now: { t0 }, runner: { _, _ in nil })
        check(!none.woke && none.state.status == .error, "runner nil -> error")

        check(AutoWakeEngine.accountIdentity("{\"loggedIn\": false}") == nil, "logged out has no identity")
        let identity = AutoWakeEngine.accountIdentity("{\"loggedIn\": true, \"email\": \"a@b.c\", \"orgId\": \"BDD716B7-0000-4000-8000-000000000001\"}")
        check(identity?.email == "a@b.c" && identity?.orgId == "bdd716b7-0000-4000-8000-000000000001", "identity parses org id lowercased")
        check(AutoWakeEngine.accountIdentity("{\"loggedIn\": true, \"email\": \"a@b.c\", \"orgId\": \"nope\"}")?.orgId == nil, "bad org id dropped")

        if failures == 0 { print("auto wake checks passed") } else { exit(1) }
    }
}
