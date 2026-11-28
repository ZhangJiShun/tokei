import Foundation

@main
struct CodexWakeCheck {
    static var failures = 0
    static func check(_ condition: Bool, _ message: String, line: Int = #line) {
        if !condition { failures += 1; print("FAIL(line \(line)): \(message)") }
    }

    static func main() {
        let w = CodexWakePlanner.window
        let g = CodexWakePlanner.grace
        let now = 1_800_000_000

        // MARK: 读数可信度
        // 窗口开了一阵子才读到：可信。
        var s = CodexWakeState()
        CodexWakePlanner.observe(&s, quota: .init(reset5h: now + 3600, weekUsed: 40, weekReset: now + 86400, readAt: now - 60),
                                 activityNearRead: false, now: now)
        check(s.lastKnownReset == now + 3600, "running window adopted")
        check(s.weekFullUntil == nil, "week not full")

        // 刚好在读取那一刻「开始」的窗口（可能是空闲时的滚动值）：本机没动静、不是我们刚唤醒的 → 不采纳。
        var idle = CodexWakeState(lastKnownReset: now - 600)
        CodexWakePlanner.observe(&idle, quota: .init(reset5h: now - 30 + w, weekUsed: 40, weekReset: nil, readAt: now - 30),
                                 activityNearRead: false, now: now)
        check(idle.lastKnownReset == now - 600, "fresh-looking reading ignored without activity")
        // 同样的读数，但读取前后本机在用 Codex：采纳。
        var used = CodexWakeState(lastKnownReset: now - 600)
        CodexWakePlanner.observe(&used, quota: .init(reset5h: now - 30 + w, weekUsed: 40, weekReset: nil, readAt: now - 30),
                                 activityNearRead: true, now: now)
        check(used.lastKnownReset == now - 30 + w, "fresh reading adopted with activity")
        // 我们刚唤醒后读到的：采纳（校正估算值）。
        var woke = CodexWakeState(lastKnownReset: now + w, lastWakeAt: now - 100)
        CodexWakePlanner.observe(&woke, quota: .init(reset5h: now - 100 + w, weekUsed: 41, weekReset: nil, readAt: now - 40),
                                 activityNearRead: false, now: now)
        check(woke.lastKnownReset == now - 100 + w, "reading right after our wake corrects estimate")
        // 已过期的重置时刻不采纳。
        var past = CodexWakeState(lastKnownReset: now + 100)
        CodexWakePlanner.observe(&past, quota: .init(reset5h: now - 5, weekUsed: nil, weekReset: nil, readAt: now - 9000),
                                 activityNearRead: false, now: now)
        check(past.lastKnownReset == now + 100, "past reset ignored")
        // 周额度用尽 / 恢复。
        var week = CodexWakeState()
        CodexWakePlanner.observe(&week, quota: .init(reset5h: nil, weekUsed: 100, weekReset: now + 7200, readAt: now),
                                 activityNearRead: false, now: now)
        check(week.weekFullUntil == now + 7200, "week full noted")
        CodexWakePlanner.observe(&week, quota: .init(reset5h: nil, weekUsed: 3, weekReset: now + 86400, readAt: now),
                                 activityNearRead: false, now: now)
        check(week.weekFullUntil == nil, "week full cleared")

        // MARK: 决策
        // 窗口进行中：不唤醒，下次检查不晚于结束后 2 分钟、最长 10 分钟。
        var p = CodexWakePlanner.plan(CodexWakeState(lastKnownReset: now + 300), now: now, userActiveSinceEnd: false)
        check(!p.wake && p.state.status == .active, "active no wake")
        check(p.state.nextCheck == now + 300 + g, "next check after end + grace")
        p = CodexWakePlanner.plan(CodexWakeState(lastKnownReset: now + 3 * 3600), now: now, userActiveSinceEnd: false)
        check(p.state.nextCheck == now + CodexWakePlanner.recheck, "long window rechecks locally")

        // 刚结束、宽限期内：等待。
        p = CodexWakePlanner.plan(CodexWakeState(lastKnownReset: now - 30), now: now, userActiveSinceEnd: false)
        check(!p.wake && p.state.status == .waiting && p.state.nextCheck == now - 30 + g, "waiting within grace")
        // 宽限期过了、没人用：唤醒。
        p = CodexWakePlanner.plan(p.state, now: now + g, userActiveSinceEnd: false)
        check(p.wake, "wake after grace")
        // 宽限期过了、你已经用上了：不唤醒，估算新窗口。
        p = CodexWakePlanner.plan(CodexWakeState(lastKnownReset: now - 600), now: now, userActiveSinceEnd: true)
        check(!p.wake && p.state.status == .active && p.state.lastKnownReset == now + w, "user started window")
        // 从没读到过窗口：从现在算宽限期。
        p = CodexWakePlanner.plan(CodexWakeState(), now: now, userActiveSinceEnd: false)
        check(!p.wake && p.state.status == .waiting && p.state.idleSince == now, "unknown starts grace now")
        // 周额度用尽：不唤醒，重置后再看。
        p = CodexWakePlanner.plan(CodexWakeState(lastKnownReset: now - 900, weekFullUntil: now + 600), now: now,
                                  userActiveSinceEnd: false)
        check(!p.wake && p.state.status == .weekFull && p.state.nextCheck == now + 600 + g, "week full holds")
        // 立即测试：直接发。
        p = CodexWakePlanner.plan(CodexWakeState(lastKnownReset: now + 3600), now: now, userActiveSinceEnd: false, force: true)
        check(p.wake, "force wakes")

        // MARK: 唤醒之后
        var a = CodexWakePlanner.afterWake(CodexWakeState(failCount: 2), outcome: .ok, weekReset: nil, now: now)
        check(a.state.status == .active && a.state.lastWakeOK == true && a.state.failCount == 0, "ok resets failures")
        check(a.state.lastKnownReset == now + w && a.state.lastWakeAt == now, "ok estimates window")
        var f = CodexWakeState()
        for _ in 0..<2 { f = CodexWakePlanner.afterWake(f, outcome: .failed("x"), weekReset: nil, now: now).state }
        a = CodexWakePlanner.afterWake(f, outcome: .failed("x"), weekReset: nil, now: now)
        check(a.notify && a.state.failCount == 3 && a.state.status == .error, "third failure notifies")
        a = CodexWakePlanner.afterWake(a.state, outcome: .failed("x"), weekReset: nil, now: now)
        check(!a.notify, "notify only once")
        a = CodexWakePlanner.afterWake(CodexWakeState(), outcome: .usageLimit, weekReset: now + 5000, now: now)
        check(a.state.status == .weekFull && a.state.weekFullUntil == now + 5000 && a.state.failCount == 0, "limit holds for week")
        a = CodexWakePlanner.afterWake(CodexWakeState(), outcome: .notLoggedIn, weekReset: nil, now: now)
        check(a.state.status == .needsLogin, "needs login")

        // MARK: 输出解析（实测 codex-cli 0.172 的 --json 输出）
        let ok = """
        {"type":"thread.started","thread_id":"x"}
        {"type":"turn.started"}
        {"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"ok"}}
        {"type":"turn.completed","usage":{"input_tokens":30437,"output_tokens":5}}
        Reading additional input from stdin...
        """
        check(CodexWakeOutput.parse(status: 0, text: ok) == .ok, "parse ok")
        check(CodexWakeOutput.parse(status: 1, text: ok) != .ok, "nonzero exit not ok")
        let limit = """
        {"type":"turn.started"}
        {"type":"error","message":"You've hit your usage limit. Try again later."}
        {"type":"turn.failed","error":{"message":"You've hit your usage limit."}}
        """
        check(CodexWakeOutput.parse(status: 1, text: limit) == .usageLimit, "parse usage limit")
        check(CodexWakeOutput.parse(status: 1, text: "Error: Not logged in. Run codex login") == .notLoggedIn, "parse login")
        check(CodexWakeOutput.parse(status: nil, text: "") == .failed("no output (timeout or program not found)"), "timeout")
        if case .failed(let hint) = CodexWakeOutput.parse(status: 1, text: "boom for a@b.com") {
            check(!hint.contains("a@b.com"), "email scrubbed")
        } else { check(false, "generic failure") }

        if failures == 0 { print("codex wake checks passed") } else { exit(1) }
    }
}
