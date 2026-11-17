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
        check(!AutoWakeUsageParser.parse("something unexpected", now: now).recognized, "unrecognised output")
        let limitedText = "You are currently using your subscription to power your Claude Code usage\n"
        let limited = AutoWakeUsageParser.parse(limitedText, now: now)
        check(limited.unavailable && !limited.recognized, "header only = rate limited")
        check(!AutoWakeUsageParser.parse(sample, now: now).unavailable, "normal output is not limited")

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
        check(d.state.nextCheck == t0 - 3600 + AutoWakePlanner.activeCheckInterval, "far window without desktop reading: local check every 5 min")
        let covered = AutoWakePlanner.decide(.init(), reading: reading(sessionReset: t0), now: t0 - 3600, desktopCovers: true)
        check(covered.state.nextCheck == t0 + 120, "desktop covers: no mid-window read")
        let near = AutoWakePlanner.decide(.init(), reading: reading(sessionReset: t0), now: t0 - 120)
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
        // 被限流：不唤醒；临近窗口结束 3 分钟后重试，离得远 15 分钟；窗口信息保留
        var lim = AutoWakeUsageParser.Reading(); lim.unavailable = true
        var known = AutoWakeAccountState(); known.lastKnownReset = t0
        let limNear = AutoWakePlanner.decide(known, reading: lim, now: t0 - 60, force: true)
        check(limNear.action == .none && limNear.state.status == .active && limNear.state.nextCheck == t0 - 60 + 180, "limited while window known active keeps active display, retries in 3 min")
        let limUnknown = AutoWakePlanner.decide(.init(), reading: lim, now: t0 - 60)
        check(limUnknown.state.status == .limited, "limited with no known window shows limited")
        check(limNear.state.lastKnownReset == t0, "limited keeps last known window")
        // 逐步退避：3、6、12、24、30（封顶）分钟；读到正常数据后清零
        var backoff = AutoWakeAccountState(); backoff.lastKnownReset = t0
        var delays: [Int] = []
        for i in 0..<6 {
            let before = t0 - 7200 + i * 10
            let out = AutoWakePlanner.decide(backoff, reading: lim, now: before)
            delays.append(out.state.nextCheck - before)
            backoff = out.state
        }
        check(delays == [180, 360, 720, 1440, 1800, 1800], "limited backoff doubles to a 30 min cap: \(delays)")
        let recovered = AutoWakePlanner.decide(backoff, reading: reading(sessionReset: t0), now: t0 - 3000)
        check(recovered.state.limitedStreak == 0, "good reading resets backoff")

        // 要不要真去问接口
        var act = AutoWakeAccountState(); act.status = .active; act.lastKnownReset = t0; act.lastCheckAt = t0 - 3000
        check(!AutoWakePlanner.shouldRead(act, now: t0 - 2000, desktopCovers: false, activitySinceLastRead: false), "active window, idle, <30 min: skip read")
        check(AutoWakePlanner.shouldRead(act, now: t0 - 2000, desktopCovers: false, activitySinceLastRead: true), "active window with local activity: read")
        check(AutoWakePlanner.shouldRead(act, now: t0 - 1000, desktopCovers: false, activitySinceLastRead: false), "30 min since last read: read")
        check(!AutoWakePlanner.shouldRead(act, now: t0 - 100, desktopCovers: true, activitySinceLastRead: true), "desktop covers: never read mid-window")
        check(AutoWakePlanner.shouldRead(act, now: t0 + 120, desktopCovers: true, activitySinceLastRead: false), "window end: always read")
        check(AutoWakePlanner.shouldRead(act, now: t0 - 100, desktopCovers: true, activitySinceLastRead: false, force: true), "force always reads")
        var idleState = act; idleState.status = .idle
        check(AutoWakePlanner.shouldRead(idleState, now: t0 - 100, desktopCovers: true, activitySinceLastRead: false), "non-active states always read")
        let bad = AutoWakePlanner.decide(.init(), reading: .init(), now: t0, force: true)
        check(bad.action == .none && bad.state.status == .error, "unreadable never wakes")

        // 唤醒后：成功、失败、连续 3 次通知一次
        let ok = AutoWakePlanner.afterWake(second.state, commandSucceeded: true, reading: reading(sessionReset: t0 + 120 + 18000), now: t0 + 200)
        check(ok.state.lastWakeOK == true && ok.state.failCount == 0 && ok.state.nextCheck == t0 + 200 + AutoWakePlanner.activeCheckInterval, "wake success schedules a local check in 5 min")
        let okNear = AutoWakePlanner.afterWake(second.state, commandSucceeded: true, reading: reading(sessionReset: t0 + 200 + 120), now: t0 + 200)
        check(okNear.state.nextCheck == t0 + 200 + 120 + 120, "wake success near end waits reset + grace")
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

        // MARK: 发消息返回流里的 rate_limit_event
        let eventLine = "{\"type\": \"rate_limit_event\", \"rate_limit_info\": {\"status\": \"allowed\", \"resetsAt\": 1793274000, \"rateLimitType\": \"five_hour\", \"unifiedWindows\": {\"five_hour\": {\"utilization\": 0.64, \"resetsAt\": 1793274000, \"status\": \"allowed\"}, \"seven_day\": {\"utilization\": 0.16, \"resetsAt\": 1793595600, \"status\": \"allowed\"}}}}"
        let stream = "{\"type\": \"system\"}\n" + eventLine + "\n{\"type\": \"result\"}\n"
        let ev = AutoWakeUsageParser.parseRateLimitEvent(stream)
        check(ev?.recognized == true && ev?.session?.resetEpoch == 1793274000, "event five_hour reset")
        check(abs((ev?.session?.usedPercent ?? 0) - 64) < 0.001 && abs((ev?.week?.usedPercent ?? 0) - 16) < 0.001, "event utilization fraction becomes percent")
        check(ev?.week?.resetEpoch == 1793595600, "event week reset")
        check(AutoWakeUsageParser.parseRateLimitEvent("{\"type\": \"system\"}\nnot json") == nil, "no event -> nil")

        // 读不到额度：窗口按已知信息早已结束（或从没读到过）就直接唤醒；窗口还没结束则不动
        var endedKnown = AutoWakeAccountState(); endedKnown.status = .active; endedKnown.lastKnownReset = t0
        var limitedReading = AutoWakeUsageParser.Reading(); limitedReading.unavailable = true
        check(AutoWakePlanner.decide(endedKnown, reading: limitedReading, now: t0 + 120).action == .wake, "limited + window ended -> wake")
        check(AutoWakePlanner.decide(.init(), reading: limitedReading, now: t0).action == .wake, "limited + never known -> wake as probe")
        check(AutoWakePlanner.decide(endedKnown, reading: limitedReading, now: t0 + 60).action == .none, "limited inside grace -> wait")
        check(AutoWakePlanner.wakeDue(endedKnown, now: t0 + 120) && !AutoWakePlanner.wakeDue(endedKnown, now: t0 + 119), "wakeDue after grace")
        var idleKnown = endedKnown; idleKnown.status = .idle
        check(!AutoWakePlanner.wakeDue(idleKnown, now: t0 + 500), "wakeDue only for active windows")

        // 引擎：窗口结束后直接唤醒，不先读 /usage；用返回流里的事件确认，不再回读 /usage
        var seenArgs: [[String]] = []
        let directRunner: AutoWakeEngine.Runner = { args, _ in
            seenArgs.append(args)
            if args == AutoWakeEngine.authStatusArguments { return .init(status: 0, text: "{\"loggedIn\": true, \"email\": \"a@b.c\"}") }
            if args == AutoWakeEngine.wakeArguments {
                let reset = t0 + 120 + 18000
                return .init(status: 0, text: "{\"type\":\"rate_limit_event\",\"rate_limit_info\":{\"unifiedWindows\":{\"five_hour\":{\"utilization\":0,\"resetsAt\":\(reset)},\"seven_day\":{\"utilization\":0.1,\"resetsAt\":\(t0 + 400000)}}}}\n")
            }
            return .init(status: 1, text: "unexpected")
        }
        let direct = AutoWakeEngine.step(state: endedKnown, configDir: "/x", now: { t0 + 120 }, verifyDelay: 0, runner: directRunner)
        check(direct.woke && direct.state.lastWakeOK == true && direct.state.lastKnownReset == t0 + 120 + 18000, "direct wake confirmed by event")
        check(!seenArgs.contains(AutoWakeEngine.usageArguments), "direct wake never touches the usage endpoint")
        check(direct.reading?.week?.resetEpoch == t0 + 400000, "event reading is handed back for the accounts page")


        // 命令成功回了话、返回流里没有事件、额度接口又读不到：按「从现在起 5 小时」估算，算唤醒成功，不重复发
        let okReply = "{\"type\":\"result\",\"is_error\":false,\"subtype\":\"success\",\"result\":\"ok\"}\n"
        let silentRunner: AutoWakeEngine.Runner = { args, _ in
            if args == AutoWakeEngine.authStatusArguments { return .init(status: 0, text: "{\"loggedIn\": true, \"email\": \"a@b.c\"}") }
            if args == AutoWakeEngine.wakeArguments { return .init(status: 0, text: okReply) }
            return .init(status: 0, text: "You are currently using your subscription to power your Claude Code usage\n")
        }
        let estimated = AutoWakeEngine.step(state: endedKnown, configDir: "/x", now: { t0 + 120 }, verifyDelay: 0, runner: silentRunner)
        check(estimated.state.lastWakeOK == true && estimated.state.lastKnownReset == t0 + 120 + 18000, "successful reply without window info -> estimated window")
        check(estimated.diagnostic.contains("confirm=estimated"), "diagnostic says the window was estimated")
        // 命令失败：照旧算失败，并在记录里写出原因
        let failRunner: AutoWakeEngine.Runner = { args, _ in
            if args == AutoWakeEngine.authStatusArguments { return .init(status: 0, text: "{\"loggedIn\": true, \"email\": \"a@b.c\"}") }
            return .init(status: 1, text: "Error: connect ENOTFOUND api.anthropic.com for a@b.c")
        }
        let failed = AutoWakeEngine.step(state: endedKnown, configDir: "/x", now: { t0 + 120 }, verifyDelay: 0, runner: failRunner)
        check(failed.state.lastWakeOK == false && failed.state.failCount == 1, "failed command is still a failure")
        check(failed.diagnostic.contains("ENOTFOUND") && !failed.diagnostic.contains("a@b.c"), "failure reason logged without email")
        check(AutoWakeEngine.replySucceeded(okReply) && !AutoWakeEngine.replySucceeded("{\"type\":\"result\",\"is_error\":true}"), "replySucceeded")

        // MARK: 周额度用尽：等周额度重置，不唤醒、不记失败
        let weekReset = t0 + 5 * 3600
        let wf = AutoWakePlanner.decide(first.state, reading: reading(sessionReset: nil, weekUsed: 100, weekReset: weekReset), now: t0 + 120)
        check(wf.action == .none && wf.state.status == .weekFull && wf.state.weekFullUntil == weekReset, "week full -> weekFull status")
        check(wf.state.nextCheck == t0 + 120 + AutoWakePlanner.weekFullRecheck, "week full: local recheck in 30 min")
        // 记住周额度用尽后，读额度被限流也不唤醒
        let wfLimited = AutoWakePlanner.decide(wf.state, reading: lim, now: t0 + 600)
        check(wfLimited.action == .none && wfLimited.state.status == .weekFull, "week full + rate limited -> no wake")
        // 窗口按已知信息早已结束，也不直接唤醒
        var wfEnded = AutoWakeAccountState(); wfEnded.status = .active; wfEnded.lastKnownReset = t0; wfEnded.weekFullUntil = weekReset
        check(!AutoWakePlanner.wakeDue(wfEnded, now: t0 + 600), "week full blocks wakeDue")
        // 临近重置：下一次检查在重置后 2 分钟
        check(AutoWakePlanner.holdForWeek(wfEnded, now: weekReset - 60).nextCheck == weekReset + 120, "hold until reset + grace")
        // 过了重置时刻自动解除；读到没用满立刻清掉
        check(!AutoWakePlanner.weekFull(wfEnded, now: weekReset), "week full expires at reset")
        let cleared = AutoWakePlanner.decide(wf.state, reading: reading(sessionReset: nil, weekUsed: 20), now: t0 + 900)
        check(cleared.state.weekFullUntil == nil && cleared.action == .wake, "week below 100% clears hold and wakes")
        // 唤醒后返回的事件说周额度用尽：不算失败
        var wfEvent = AutoWakeUsageParser.Reading(); wfEvent.recognized = true
        wfEvent.week = .init(usedPercent: 100, resetEpoch: weekReset)
        let wfAfter = AutoWakePlanner.afterWake(.init(), commandSucceeded: true, reading: wfEvent, now: t0)
        check(wfAfter.state.failCount == 0 && wfAfter.state.status == .weekFull && wfAfter.action == .none, "wake rejected by week limit is not a failure")
        // 引擎：账号页已知周额度用尽（提示），不读额度、不发消息
        calls = []
        let hinted = AutoWakeEngine.step(state: wfEnded, configDir: "/x", weekFullHint: weekReset, now: { t0 + 600 }, runner: activeRunner)
        check(!hinted.woke && hinted.state.status == .weekFull
              && !calls.contains(where: { $0.contains("single word") || $0.contains("/usage") }), "engine holds on week-full hint without any call")
        // 提示的重置时刻已过：照常处理
        let staleHint = AutoWakeEngine.step(state: .init(), configDir: "/x", weekFullHint: t0 - 10, now: { t0 }, runner: activeRunner)
        check(staleHint.state.status == .active, "past week-full hint ignored")

        // 唤醒消息被周额度挡回：从报错里取重置时刻，不算失败
        let limitText = "You've hit your weekly limit · resets 6pm (Asia/Taipei)"
        check(AutoWakeUsageParser.weeklyLimitReset(limitText, now: now) == epoch("2026-10-29 18:00"), "weekly limit message reset")
        var endedState = AutoWakeAccountState(); endedState.status = .active; endedState.lastKnownReset = t0 - 600
        let weekRunner: AutoWakeEngine.Runner = { args, _ in
            if args == AutoWakeEngine.wakeArguments { return .init(status: 1, text: limitText) }
            return .init(status: 0, text: "{}")
        }
        let blocked = AutoWakeEngine.step(state: endedState, configDir: "/x", now: { t0 }, verifyDelay: 0, runner: weekRunner)
        check(blocked.woke && blocked.state.status == .weekFull && blocked.state.failCount == 0
              && blocked.state.weekFullUntil == epoch("2026-10-29 18:00"), "wake blocked by weekly limit -> hold, not failure")

        check(AutoWakeBackoff.delay(streak: 0) == 0, "no backoff without failures")
        check(AutoWakeBackoff.delay(streak: 1) == 300 && AutoWakeBackoff.delay(streak: 2) == 600
              && AutoWakeBackoff.delay(streak: 3) == 1200, "backoff doubles from 5 minutes")
        check(AutoWakeBackoff.delay(streak: 6) == 7200 && AutoWakeBackoff.delay(streak: 99) == 7200, "backoff caps at 2 hours")

        // 真实进程调用：用假的 claude 脚本，确认能拿到输出、退出码和注入的配置目录；超时仍能杀掉进程
        let fakeDir = FileManager.default.temporaryDirectory.appendingPathComponent("autowake-fake-\(getpid())")
        try? FileManager.default.createDirectory(at: fakeDir, withIntermediateDirectories: true)
        let fake = fakeDir.appendingPathComponent("claude")
        try? "#!/bin/sh\nif [ \"$1\" = slow ]; then sleep 30; fi\necho \"dir=$CLAUDE_CONFIG_DIR\"\nexit 3\n"
            .write(to: fake, atomically: true, encoding: .utf8)
        _ = chmod(fake.path, 0o755)
        let real = AutoWakeProcessRunner.makeRunner(claudePath: fake.path, workingDirectory: fakeDir)
        let ran = real(["fast"], "/cfg")
        check(ran?.status == 3 && ran?.text.contains("dir=/cfg") == true, "real runner returns output, status and config dir")
        let started = Date()
        let slow = AutoWakeProcessRunner.makeRunner(claudePath: fake.path, workingDirectory: fakeDir, timeout: 1)(["slow"], "/cfg")
        check(slow == nil && Date().timeIntervalSince(started) < 10, "real runner kills a command past its timeout")
        try? FileManager.default.removeItem(at: fakeDir)

        if failures == 0 { print("auto wake checks passed") } else { exit(1) }
    }
}
