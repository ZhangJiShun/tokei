import Foundation

@main
struct AntigravityWakeCheck {
    static var failures = 0
    static func check(_ condition: Bool, _ message: String, line: Int = #line) {
        if !condition { failures += 1; print("FAIL(line \(line)): \(message)") }
    }

    static func iso(_ epoch: Int) -> String {
        ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(epoch)))
    }

    /// 与 `agy usage --json` 实际输出同构（字段名、嵌套、组名照抄）。
    static func usage(
        now: Int,
        gemini5h: (Double, Int), geminiWeek: (Double, Int),
        p5h: (Double, Int), pWeek: (Double, Int),
        prefix: String = ""
    ) -> String {
        """
        \(prefix){"conversation_id": "", "status": "SUCCESS", "response": "", "command": {"name": "usage", "data": {"groups": [
          {"name": "Gemini Models", "buckets": [
            {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": \(geminiWeek.0), "reset_time": "\(iso(geminiWeek.1))"},
            {"id": "gemini-5h", "window": "5h", "remaining_fraction": \(gemini5h.0), "reset_time": "\(iso(gemini5h.1))"}]},
          {"name": "Claude and GPT models", "buckets": [
            {"id": "3p-weekly", "window": "weekly", "remaining_fraction": \(pWeek.0), "reset_time": "\(iso(pWeek.1))"},
            {"id": "3p-5h", "window": "5h", "remaining_fraction": \(p5h.0), "reset_time": "\(iso(p5h.1))"}]}]}}}
        """
    }

    static func main() {
        let w = WakePolicy.windowLength
        let g = WakePolicy.grace
        let now = 1_800_000_000

        // MARK: 1. 两组读数分开取
        let mixed = usage(now: now, gemini5h: (0.98, now + 4 * 3600), geminiWeek: (0.43, now + 3 * 86400),
                          p5h: (1.0, now + w - 20), pWeek: (0.96, now + 6 * 86400),
                          prefix: "warning: something\n")
        let gem = AntigravityWake.parseUsage(status: 0, text: mixed, group: .gemini, now: now)
        check(gem.recognized && !gem.authExpired && !gem.unavailable, "gemini recognized")
        check(gem.sessionReset == now + 4 * 3600, "gemini running window adopted")
        check(abs((gem.sessionUsed ?? -1) - 2) < 0.001, "gemini 5h used = 2%")
        check(abs((gem.weekUsed ?? -1) - 57) < 0.001 && gem.weekReset == now + 3 * 86400, "gemini week from gemini bucket")

        let third = AntigravityWake.parseUsage(status: 0, text: mixed, group: .thirdParty, now: now)
        check(third.recognized, "3p recognized")
        check(third.sessionReset == nil && third.sessionUsed == 0, "100% + ~5h reset is the idle placeholder, not a running window")
        check(abs((third.weekUsed ?? -1) - 4) < 0.001, "3p week from 3p bucket")

        // 占位读数 → 宽限期过后唤醒；周额度用完不唤醒
        var idle = WakeTargetState(phase: .active, lastKnownReset: now - g - 10)
        let decided = WakeStateMachine.decideAfterQuotaProbe(idle, mode: .wakeAndRefresh, reading: third, now: now)
        check(decided.shouldWake && decided.state.phase == .idle, "placeholder after grace wakes")
        idle = WakeTargetState(phase: .active, lastKnownReset: now - 30)
        let early = WakeStateMachine.decideAfterQuotaProbe(idle, mode: .wakeAndRefresh, reading: third, now: now)
        check(!early.shouldWake && early.state.phase == .waitingGrace, "waits out the grace period")
        let running = WakeStateMachine.decideAfterQuotaProbe(WakeTargetState(), mode: .wakeAndRefresh, reading: gem, now: now)
        check(!running.shouldWake && running.state.phase == .active, "running window never wakes")

        let weekGone = usage(now: now, gemini5h: (1.0, now + w), geminiWeek: (0.0, now + 2 * 86400),
                             p5h: (1.0, now + w), pWeek: (0.5, now + 86400))
        let gone = AntigravityWake.parseUsage(status: 0, text: weekGone, group: .gemini, now: now)
        let held = WakeStateMachine.decideAfterQuotaProbe(WakeTargetState(lastKnownReset: now - 600),
                                                          mode: .wakeAndRefresh, reading: gone, now: now)
        check(!held.shouldWake && held.state.phase == .weekFull, "empty week holds instead of waking")

        // 满额但重置在 3 小时后：窗口确实开着（不是滚动占位）
        let fullButStarted = usage(now: now, gemini5h: (1.0, now + 3 * 3600), geminiWeek: (0.5, now + 86400),
                                   p5h: (0.9, now + 3600), pWeek: (0.5, now + 86400))
        check(AntigravityWake.parseUsage(status: 0, text: fullButStarted, group: .gemini, now: now).sessionReset == now + 3 * 3600,
              "full but fixed reset counts as running")

        // 重置时间已过 → 空闲
        let past = usage(now: now, gemini5h: (0.7, now - 60), geminiWeek: (0.5, now + 86400),
                         p5h: (0.9, now + 3600), pWeek: (0.5, now + 86400))
        check(AntigravityWake.parseUsage(status: 0, text: past, group: .gemini, now: now).sessionReset == nil, "past reset is idle")

        // MARK: 2. 读不出、没登录、超时
        let loggedOut = AntigravityWake.parseUsage(status: 1, text: "Error: not logged in. Run agy to sign in.", group: .gemini, now: now)
        check(loggedOut.authExpired && !loggedOut.recognized, "logged out detected")
        let garbage = AntigravityWake.parseUsage(status: 0, text: "{\"status\":\"ERROR\"}", group: .gemini, now: now)
        check(garbage.unavailable && !garbage.recognized && !garbage.authExpired, "unknown failure is unavailable")
        let timeout = AntigravityWake.parseUsage(status: nil, text: "", group: .gemini, now: now)
        check(timeout.unavailable && !timeout.recognized, "timeout is unavailable")

        if case .valid = AntigravityWake.parseAuth(status: 0, text: mixed) {} else { check(false, "auth valid on SUCCESS") }
        if case .expired = AntigravityWake.parseAuth(status: 1, text: "You are not logged in") {} else { check(false, "auth expired") }
        if case .transientError = AntigravityWake.parseAuth(status: nil, text: "") {} else { check(false, "auth timeout is transient") }

        // 只认明确的「没登录」说法：网络签名错误、带 login 的源码路径都不算
        for noise in ["Error: error signing request: x509 certificate", "panic at /src/auth/login.go:123", "catalog in use"] {
            let r = AntigravityWake.parseUsage(status: 1, text: noise, group: .gemini, now: now)
            check(!r.authExpired && r.unavailable, "not a login failure: \(noise)")
            if case .expired = AntigravityWake.parseAuth(status: 1, text: noise) { check(false, "auth not expired: \(noise)") }
        }
        check(AntigravityWake.parseUsage(status: 1, text: "Please sign in again", group: .gemini, now: now).authExpired, "sign in again")

        // 账号里有哪几组：没有 Claude · GPT 那组的账号不显示、不唤醒那一行
        let geminiOnly = """
        {"status": "SUCCESS", "command": {"data": {"groups": [{"name": "Gemini Models", "buckets": [
          {"id": "gemini-5h", "window": "5h", "remaining_fraction": 1.0, "reset_time": "\(iso(now + w))"}]}]}}}
        """
        check(AntigravityWake.availableGroups(status: 0, text: geminiOnly) == [.gemini], "gemini-only account")
        check(AntigravityWake.availableGroups(status: 0, text: mixed) == Set(AntigravityWakeGroup.allCases), "both groups")
        check(AntigravityWake.availableGroups(status: 1, text: "Error: not logged in") == nil, "unknown when unreadable")
        check(AntigravityWake.availableGroups(status: nil, text: "") == nil, "unknown on timeout")

        // 有组无此组：认不出、不唤醒
        let missing = AntigravityWake.parseUsage(status: 0, text: geminiOnly, group: .thirdParty, now: now)
        check(!missing.recognized && !missing.unavailable && !missing.authExpired, "missing group is unrecognized")
        let noWake = WakeStateMachine.decideAfterQuotaProbe(WakeTargetState(), mode: .wakeAndRefresh, reading: missing, now: now)
        check(!noWake.shouldWake, "missing group never wakes")

        // 唤醒后隔一分多钟两次读数：重置时间不动 = 真开了；跟着挪 = 占位数
        let gap = AntigravityWake.confirmReadGap
        let r1 = usage(now: now, gemini5h: (1.0, now + w), geminiWeek: (0.5, now + 86400), p5h: (1.0, now + w), pWeek: (0.5, now + 86400))
        let later = usage(now: now + gap, gemini5h: (1.0, now + w), geminiWeek: (0.5, now + 86400),
                          p5h: (1.0, now + gap + w), pWeek: (0.5, now + 86400))
        check(AntigravityWake.startedBetweenReads(first: r1, firstAt: now, second: later, secondAt: now + gap, group: .gemini) == now + w,
              "fixed reset across reads means the window started")
        check(AntigravityWake.startedBetweenReads(first: r1, firstAt: now, second: later, secondAt: now + gap, group: .thirdParty) == nil,
              "sliding reset is still the placeholder")
        check(AntigravityWake.startedBetweenReads(first: r1, firstAt: now, second: r1, secondAt: now + 5, group: .gemini) == nil,
              "reads too close together prove nothing")
        // 服务端缓存或取整：两次占位数一样，但贴着「第二次读数 + 5 小时」，不能当成开了
        let cachedA = usage(now: now, gemini5h: (1.0, now + gap + w), geminiWeek: (0.5, now + 86400), p5h: (1.0, now + w), pWeek: (0.5, now + 86400))
        check(AntigravityWake.startedBetweenReads(first: cachedA, firstAt: now, second: cachedA, secondAt: now + gap, group: .gemini) == nil,
              "identical placeholder hugging read time + 5h is not a started window")

        // MARK: 3. 唤醒结果
        let reply = "{\"conversation_id\":\"7ba838bf-35c3-4d83-87cc-a25b7cdc57f7\",\"status\":\"SUCCESS\",\"response\":\"ok\\n\",\"num_turns\":1}"
        if case .ok = AntigravityWake.parseWake(status: 0, text: reply) {} else { check(false, "reply is ok") }
        check(AntigravityWake.conversationId(in: reply) == "7ba838bf-35c3-4d83-87cc-a25b7cdc57f7", "conversation id parsed")
        check(AntigravityWake.conversationId(in: "{\"conversation_id\":\"--all\"}") == nil, "odd ids never reach the clean command")
        check(AntigravityWake.conversationId(in: "{\"conversation_id\":\"\"}") == nil, "empty id ignored")
        check(AntigravityWake.conversationId(in: "{\"conversation_id\":\"-a\"}") == nil, "flag-like hex rejected")
        check(AntigravityWake.conversationId(in: "{\"conversation_id\":\"abc-1\"}") == nil, "non-uuid rejected")
        // 结果后面又混进一行带大括号的日志，也要认出成功
        if case .ok = AntigravityWake.parseWake(status: 0, text: reply + "\nlog: {detail} done") {} else { check(false, "trailing log line tolerated") }
        check(AntigravityWake.conversationId(in: "warn\n" + reply + "\n{x}") == "7ba838bf-35c3-4d83-87cc-a25b7cdc57f7", "id found among noise")

        let empty = "{\"conversation_id\":\"abc\",\"status\":\"SUCCESS\",\"response\":\"\"}"
        if case .failed = AntigravityWake.parseWake(status: 0, text: empty) {} else { check(false, "no reply is a failure") }
        if case .authExpired = AntigravityWake.parseWake(status: 1, text: "Error: please sign in again") {} else { check(false, "auth failure") }
        if case .weekLimit(let at) = AntigravityWake.parseWake(status: 1, text: "RESOURCE_EXHAUSTED: quota", weekReset: now + 100) {
            check(at == now + 100, "week limit carries the known reset")
        } else { check(false, "quota exhausted maps to week limit") }
        if case .failed(let reason) = AntigravityWake.parseWake(status: nil, text: "") {
            check(reason.contains("2 分半钟"), "timeout explains itself")
        } else { check(false, "timeout is failure") }

        // MARK: 4. 命令形状
        for group in AntigravityWakeGroup.allCases {
            let args = AntigravityWake.wakeArguments(for: group)
            check(args.contains("--sandbox") && args.contains("--disable-slash-commands"), "wake runs sandboxed")
            check(!args.contains("--dangerously-skip-permissions"), "wake never auto-approves tools")
            check(args.contains(group.wakeModel), "wake uses the group's model")
            check(AntigravityWakeGroup.from(group.targetID) == group, "target id round-trips")
        }
        check(AntigravityWakeGroup.gemini.wakeModel.hasPrefix("gemini-"), "gemini group wakes with a Gemini model")
        check(AntigravityWakeGroup.thirdParty.wakeModel.hasPrefix("claude-"), "3p group wakes with a Claude model")
        check(AntigravityWakeGroup.from(WakeTargetID(tool: "codex", key: "gemini")) == nil, "other tools never map")
        check(AntigravityWake.cleanArguments(conversationId: "abc-1") == ["conversations", "clean", "--yes", "abc-1"],
              "flags go before the id (agy stops parsing flags at the first id)")

        if failures == 0 {
            print("antigravity wake checks passed")
        } else {
            print("\(failures) failure(s)")
            exit(1)
        }
    }
}
