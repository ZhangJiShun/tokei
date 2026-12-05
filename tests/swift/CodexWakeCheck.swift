import Foundation

@main
struct CodexWakeCheck {
    static var failures = 0
    static func check(_ condition: Bool, _ message: String, line: Int = #line) {
        if !condition { failures += 1; print("FAIL(line \(line)): \(message)") }
    }

    static func main() {
        let w = WakePolicy.windowLength
        let g = WakePolicy.grace
        let now = 1_800_000_000

        // MARK: 1. 读数可信度与过期自愈
        var s = WakeTargetState()
        _ = CodexSnapshotTrust.observe(
            &s,
            quota: .init(reset5h: now + 3600, weekUsed: 40, weekReset: now + 86400, readAt: now - 60),
            activityNearRead: false,
            now: now
        )
        check(s.lastKnownReset == now + 3600 && s.weekFullUntil == nil, "running window adopted")

        // 空闲滚动值不采纳
        var idle = WakeTargetState(lastKnownReset: now - 600)
        _ = CodexSnapshotTrust.observe(
            &idle,
            quota: .init(reset5h: now - 30 + w, weekUsed: 40, weekReset: nil, readAt: now - 30),
            activityNearRead: false,
            now: now
        )
        check(idle.lastKnownReset == now - 600, "fresh-looking reading ignored without activity")

        // 本机在用时采纳
        var used = WakeTargetState(lastKnownReset: now - 600)
        _ = CodexSnapshotTrust.observe(
            &used,
            quota: .init(reset5h: now - 30 + w, weekUsed: 40, weekReset: nil, readAt: now - 30),
            activityNearRead: true,
            now: now
        )
        check(used.lastKnownReset == now - 30 + w, "fresh reading adopted with activity")

        // 刚唤醒后采纳校正值
        var woke = WakeTargetState(lastKnownReset: now + w, lastWakeAt: now - 100)
        _ = CodexSnapshotTrust.observe(
            &woke,
            quota: .init(reset5h: now - 100 + w, weekUsed: 41, weekReset: nil, readAt: now - 40),
            activityNearRead: false,
            now: now
        )
        check(woke.lastKnownReset == now - 100 + w, "reading right after wake corrects estimate")

        // 采集器报 401/403 auth_expired -> 立刻转 .needsLogin 并通知一次，恢复后自动清除
        var authState = WakeTargetState(phase: .active, lastKnownReset: now + 3600)
        let expNotify = CodexSnapshotTrust.observe(&authState, quota: .init(authExpired: true), activityNearRead: false, now: now)
        check(authState.phase == .needsLogin && authState.authExpiredAt == now && expNotify != nil, "collector auth_expired flips to needsLogin and notifies")
        _ = CodexSnapshotTrust.observe(
            &authState,
            quota: .init(reset5h: now + 3600, weekUsed: 10, weekReset: now + 86400, readAt: now + 60, authExpired: false),
            activityNearRead: false,
            now: now + 60
        )
        check(authState.phase != .needsLogin && authState.authExpiredAt == nil, "fresh non-expired reading clears authExpired")

        // MARK: 2. 决策（复用通用 WakeStateMachine.decidePassiveWake）
        var p = WakeStateMachine.decidePassiveWake(WakeTargetState(lastKnownReset: now + 300), mode: .wakeAndRefresh, now: now, userActiveSinceEnd: false)
        check(!p.shouldWake && p.state.phase == .active && p.state.nextCheck == now + 300 + g, "active no wake")
        p = WakeStateMachine.decidePassiveWake(WakeTargetState(lastKnownReset: now - 30), mode: .wakeAndRefresh, now: now, userActiveSinceEnd: false)
        check(!p.shouldWake && p.state.phase == .waitingGrace && p.state.nextCheck == now - 30 + g, "waiting within grace")
        p = WakeStateMachine.decidePassiveWake(p.state, mode: .wakeAndRefresh, now: now + g, userActiveSinceEnd: false)
        check(p.shouldWake, "wake after grace")
        p = WakeStateMachine.decidePassiveWake(WakeTargetState(lastKnownReset: now - 600), mode: .wakeAndRefresh, now: now, userActiveSinceEnd: true)
        check(!p.shouldWake && p.state.phase == .active && p.state.lastKnownReset == now + w, "user started window")
        p = WakeStateMachine.decidePassiveWake(WakeTargetState(phase: .needsLogin, authExpiredAt: now - 60, lastKnownReset: now - 600), mode: .wakeAndRefresh, now: now, userActiveSinceEnd: false)
        check(!p.shouldWake && p.state.nextCheck == now + WakePolicy.needsLoginRecheck, "expired login blocks passive wake")

        // 上次唤醒失败后，窗口又被用户开起来：旧失败记录清掉，不再挂「异常」
        p = WakeStateMachine.decidePassiveWake(WakeTargetState(phase: .error, lastKnownReset: now + 300, lastWakeOK: false, failCount: 1, lastErrorSummary: "x"), mode: .wakeAndRefresh, now: now, userActiveSinceEnd: false)
        check(p.state.phase == .active && p.state.failCount == 0 && p.state.lastWakeOK == nil && p.state.lastErrorSummary == nil, "stale failure cleared when window running")
        p = WakeStateMachine.decidePassiveWake(WakeTargetState(phase: .error, lastKnownReset: now - 600, lastWakeOK: false, failCount: 1), mode: .wakeAndRefresh, now: now, userActiveSinceEnd: true)
        check(p.state.failCount == 0 && p.state.lastWakeOK == nil, "stale failure cleared when user started window")

        // MARK: 3. 唤醒之后
        var a = WakeStateMachine.applyWakeOutcome(WakeTargetState(failCount: 2), outcome: .ok(reading: nil, estimatedReset: nil, confirmMethod: "codex-reply"), supportsBackgroundQuota: false, now: now)
        check(a.state.phase == .active && a.state.lastWakeOK == true && a.state.failCount == 0 && a.state.lastKnownReset == now + w, "ok resets failures and estimates window")
        var f = WakeTargetState()
        for _ in 0..<2 { f = WakeStateMachine.applyWakeOutcome(f, outcome: .failed(reason: "x"), supportsBackgroundQuota: false, now: now).state }
        a = WakeStateMachine.applyWakeOutcome(f, outcome: .failed(reason: "x"), supportsBackgroundQuota: false, now: now)
        check(a.notification == .repeatedFailure(count: 3) && a.state.failCount == 3 && a.state.phase == .error, "third failure notifies")
        a = WakeStateMachine.applyWakeOutcome(a.state, outcome: .failed(reason: "x"), supportsBackgroundQuota: false, now: now)
        check(a.notification == nil, "notify only once")

        // MARK: 4. `codex login status` & `codex exec --json` 输出解析
        check(CodexWakeOutput.parseLoginStatus(status: 0, text: "Logged in using ChatGPT\n", hasAuthFile: true) == .valid(email: nil, accountId: nil, expiresAt: nil), "login status ok")
        if case .expired = CodexWakeOutput.parseLoginStatus(status: 1, text: "Not logged in\n", hasAuthFile: true) {
            // ok
        } else {
            check(false, "login status expired")
        }

        let ok = """
        {"type":"thread.started","thread_id":"x"}
        {"type":"turn.started"}
        {"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"ok"}}
        {"type":"turn.completed","usage":{"input_tokens":30437,"output_tokens":5}}
        """
        if case .ok = CodexWakeOutput.parse(status: 0, text: ok) {} else { check(false, "parse ok") }
        if case .ok = CodexWakeOutput.parse(status: 1, text: ok) { check(false, "nonzero exit not ok") }
        let limit = """
        {"type":"error","message":"You've hit your usage limit. Try again later."}
        """
        if case .weekLimit(let reset) = CodexWakeOutput.parse(status: 1, text: limit, weekReset: now + 5000) {
            check(reset == now + 5000, "parse usage limit preserves weekReset")
        } else { check(false, "parse usage limit") }
        if case .authExpired = CodexWakeOutput.parse(status: 1, text: "Error: refresh_token_reused") {} else { check(false, "parse refresh_token_reused as authExpired") }
        if case .authExpired = CodexWakeOutput.parse(status: 1, text: "Error: Not logged in. Run codex login") {} else { check(false, "parse login") }
        if case .failed(let hint) = CodexWakeOutput.parse(status: 1, text: "boom for a@b.com") {
            check(!hint.contains("a@b.com"), "email scrubbed")
        } else { check(false, "generic failure") }

        if failures == 0 { print("codex wake checks passed") } else { exit(1) }
    }
}
