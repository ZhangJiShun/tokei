import Foundation

@main
struct WakeCoreCheck {
    static var failures = 0
    static func check(_ condition: Bool, _ message: String, line: Int = #line) {
        if !condition { failures += 1; print("FAIL(line \(line)): \(message)") }
    }

    static func main() {
        let now = 1_800_000_000

        // MARK: 1. 穷举式防「假绿灯」与「过期藏按钮」不变量校验
        let modes: [WakeChannelMode] = [.wakeAndRefresh, .refreshOnly, .disabled]
        let phases: [WakeWindowPhase] = [.unknown, .active, .waitingGrace, .idle, .weekFull, .rateLimited, .needsLogin, .error]
        let expiryVariants: [Int?] = [nil, now - 60, now + 86_400, now + 10 * 86_400]

        for mode in modes {
            for binaryFound in [false, true] {
                for hasLocalLogin in [false, true] {
                    for phase in phases {
                        for failCount in [0, 1, 54] {
                            for lastWakeOK in [nil as Bool?, true, false] {
                                for authExpiredAt in [nil as Int?, now - 3600] {
                                    for authExpiresAt in expiryVariants {
                                        var st = WakeTargetState(
                                            phase: phase,
                                            authExpiresAt: authExpiresAt,
                                            authExpiredAt: authExpiredAt,
                                            lastKnownReset: now + 3600,
                                            lastWakeAt: now - 300,
                                            lastWakeOK: lastWakeOK,
                                            failCount: failCount
                                        )
                                        if phase == .weekFull { st.weekFullUntil = now + 7200 }
                                        let p = WakePresentationBuilder.resolve(
                                            mode: mode,
                                            binaryFound: binaryFound,
                                            hasLocalLogin: hasLocalLogin,
                                            supportsBackgroundQuota: true,
                                            state: st,
                                            now: now
                                        )
                                        let health = WakeStateMachine.authHealth(
                                            state: st,
                                            hasLocalLogin: hasLocalLogin,
                                            binaryFound: binaryFound,
                                            now: now
                                        )
                                        // 不变量 A：任何缺程序 / 未登录 / 过期 / 报错 / 连续失败态，绝对不能亮绿灯！
                                        let broken = !binaryFound || !hasLocalLogin || health.isExpired
                                            || phase == .needsLogin || phase == .error
                                            || (mode == .wakeAndRefresh && lastWakeOK == false && failCount > 0)
                                        if broken {
                                            check(
                                                p.summaryTone != .ok,
                                                "false green dot! mode=\(mode) bin=\(binaryFound) file=\(hasLocalLogin) phase=\(phase) fail=\(failCount) ok=\(String(describing: lastWakeOK)) expAt=\(String(describing: authExpiredAt))"
                                            )
                                        }
                                        // 不变量 B：登录过期时（即便磁盘配置文件仍在！），必给 `.relogin` 入口。
                                        if binaryFound && hasLocalLogin && health.isExpired {
                                            check(
                                                p.action == .relogin,
                                                "expired login must expose relogin action even when file exists (mode=\(mode), phase=\(phase))"
                                            )
                                            check(!p.canTest, "expired login cannot test wake")
                                            if mode != .disabled {
                                                check(p.summaryTone == .warning && p.summaryLabel == "需重登", "expired summary must be warning 需重登")
                                            }
                                        }
                                        // 不变量 C：从未登录时必给 `.login` 入口。
                                        if binaryFound && !hasLocalLogin {
                                            check(p.action == .login && p.summaryTone == .warning, "unconfigured must expose login action")
                                        }
                                        // 不变量 D：快到期（≤3 天且无更严重异常）时必预警并给续期入口。
                                        if case .expiringSoon(_, let days) = health,
                                           mode != .disabled,
                                           phase != .error,
                                           !(mode == .wakeAndRefresh && lastWakeOK == false && failCount > 0) {
                                            check(p.summaryTone == .warning && p.action == .renew(daysLeft: days), "expiringSoon must warn and offer renew")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // MARK: 2. 防「.needsLogin 2 秒死循环」不变量
        var expired = WakeTargetState(phase: .needsLogin, authExpiredAt: now - 10, nextCheck: 0, lastCheckAt: now)
        let due1 = WakeStateMachine.nextScheduledDue(
            state: expired, mode: .wakeAndRefresh, hasLocalLogin: true, binaryFound: true, now: now
        )
        check(due1 != nil && due1! >= now + WakePolicy.needsLoginRecheck, "needsLogin must respect 30m cooldown, got \(String(describing: due1))")
        expired.lastCheckAt = nil
        expired.nextCheck = 0
        let due2 = WakeStateMachine.nextScheduledDue(
            state: expired, mode: .wakeAndRefresh, hasLocalLogin: true, binaryFound: true, now: now
        )
        check(due2 != nil && due2! >= now + WakePolicy.needsLoginRecheck, "needsLogin without lastCheckAt never spins at now")
        let dueDisabled = WakeStateMachine.nextScheduledDue(
            state: WakeTargetState(), mode: .disabled, hasLocalLogin: true, binaryFound: true, now: now
        )
        check(dueDisabled == nil, "disabled target never schedules")

        // MARK: 3. 凭据探测：过期立停、到期前 3 天提醒一次、恢复自动清零
        var s = WakeTargetState(phase: .active, lastKnownReset: now - 600, failCount: 2)
        let expOut = WakeStateMachine.applyAuthProbe(s, probe: .expired(reason: "time limit"), now: now)
        check(expOut.state.phase == .needsLogin && expOut.state.nextCheck == now + WakePolicy.needsLoginRecheck, "expired auth -> needsLogin + 30m")
        check(expOut.state.failCount == 2, "auth expiry does not inflate runtime failCount")
        check(expOut.notification == .authExpired(reason: "time limit"), "first auth expiry notifies once")
        let expAgain = WakeStateMachine.applyAuthProbe(expOut.state, probe: .expired(reason: "time limit"), now: now + 1800)
        check(expAgain.notification == nil, "repeated auth expiry does not spam")
        check(!WakeStateMachine.wakeDue(expOut.state, mode: .wakeAndRefresh, now: now + 3600), "expired auth blocks wakeDue")

        // 恢复登录，且 2 天后到期 -> 清掉过期态并提前发一次快到期预警
        let rec = WakeStateMachine.applyAuthProbe(
            expOut.state,
            probe: .valid(email: "a@b.com", accountId: "org-1", expiresAt: now + 2 * 86_400),
            now: now + 2000
        )
        check(rec.state.phase == .unknown && rec.state.authExpiredAt == nil && rec.state.failCount == 0, "valid auth recovers state cleanly")
        check(rec.notification == .authExpiringSoon(daysLeft: 2), "expiring in 2 days notifies once")
        let recAgain = WakeStateMachine.applyAuthProbe(
            rec.state,
            probe: .valid(email: "a@b.com", accountId: "org-1", expiresAt: now + 2 * 86_400),
            now: now + 3000
        )
        check(recAgain.notification == nil, "expiring soon notifies only once per expiry timestamp")

        // MARK: 4. 唤醒失败必置 `.error`（绝不保留 `.active`）
        var active = WakeTargetState(phase: .active, lastKnownReset: now - 600)
        let failed1 = WakeStateMachine.applyWakeOutcome(active, outcome: .failed(reason: "network down for user@example.com"), supportsBackgroundQuota: true, now: now)
        check(failed1.state.phase == .error && failed1.state.failCount == 1 && failed1.state.lastWakeOK == false, "wake failure must set phase=.error")
        check(failed1.state.lastErrorSummary?.contains("user@example.com") == false, "error summary scrubs email")
        let authFail = WakeStateMachine.applyWakeOutcome(active, outcome: .authExpired(reason: "Failed to authenticate"), supportsBackgroundQuota: true, now: now)
        check(authFail.state.phase == .needsLogin && authFail.state.failCount == 0, "wake auth failure -> needsLogin without failCount")
        active.phase = .active

        // MARK: 5. 解耦模式 `.refreshOnly`：绝不唤醒，但照常刷新未登录账号额度
        let idleReading = WakeQuotaReading(sessionUsed: 0, sessionReset: nil, weekUsed: 20, weekReset: now + 86_400, recognized: true)
        let refreshDecision = WakeStateMachine.decideAfterQuotaProbe(
            WakeTargetState(phase: .idle, idleSince: now - 600),
            mode: .refreshOnly,
            reading: idleReading,
            now: now
        )
        check(!refreshDecision.shouldWake, "refreshOnly mode never wakes even when idle past grace")
        check(refreshDecision.state.nextCheck == now + WakePolicy.idleRefreshInterval, "refreshOnly schedules next read in 30m")
        check(
            WakeStateMachine.shouldReadActiveQuota(
                WakeTargetState(phase: .active, lastKnownReset: now + 7200, lastCheckAt: now - 1900),
                mode: .refreshOnly,
                now: now,
                desktopCovers: false,
                activitySinceLastRead: false
            ),
            "refreshOnly reads non-desktop account after 30m"
        )
        check(
            !WakeStateMachine.shouldReadActiveQuota(
                WakeTargetState(phase: .active, lastKnownReset: now + 7200, lastCheckAt: now - 1900),
                mode: .refreshOnly,
                now: now,
                desktopCovers: true,
                activitySinceLastRead: true
            ),
            "refreshOnly still skips when desktop covers"
        )

        // MARK: 6. 鉴权报错文本分类与脱敏
        let realExpiredMsg = "Failed to authenticate: this login reached its time limit and cannot be renewed. Run `claude auth login` to sign in again"
        check(WakeAuthTextClassifier.isAuthFailure(realExpiredMsg), "recognizes real Claude 30-day expiry message")
        check(WakeAuthTextClassifier.isAuthFailure("Error: refresh_token_reused"), "recognizes Codex refresh_token_reused")
        check(WakeAuthTextClassifier.isAuthFailure("HTTP 401 Unauthorized"), "recognizes 401 Unauthorized")
        check(!WakeAuthTextClassifier.isAuthFailure("Error: connect ENOTFOUND api.example.com"), "does not misclassify network error as auth failure")
        let scrubbed = WakeAuthTextClassifier.sanitizeError("Bearer sk-ant-secret12345678 for alice@example.com failed")
        check(!scrubbed.contains("alice@example.com") && !scrubbed.contains("sk-ant-secret"), "sanitizes email and bearer token")

        // MARK: 7. 防「FSEvents 监听状态文件目录导致 2–3 秒自触发闪烁死循环」守卫
        let stateFile = URL(fileURLWithPath: "/tmp/tokei-home/.tokei/wake_state.json")
        let logFile = URL(fileURLWithPath: "/tmp/tokei-home/.tokei/wake.log")
        let safeDirs = WakeAuthWatchFilter.safeWatchedDirectories(
            [
                "/tmp/tokei-home",
                "/tmp/tokei-home/.tokei",
                "/tmp/tokei-home/.tokei/claude-acct1",
                "/tmp/tokei-home/.tokei/claude-acct2",
                "/tmp/tokei-home/.codex",
            ],
            excludingStateFiles: [stateFile, logFile]
        )
        check(
            safeDirs == [
                "/tmp/tokei-home/.codex",
                "/tmp/tokei-home/.tokei/claude-acct1",
                "/tmp/tokei-home/.tokei/claude-acct2",
            ],
            "must exclude state/log ancestor dirs from FSEvents watch: got \(safeDirs)"
        )
        let credMap: [WakeTargetID: [String]] = [
            .claude(slot: 1): ["/tmp/tokei-home/.tokei/claude-acct1/.claude.json", "/tmp/tokei-home/.tokei/claude-acct1/.credentials.json"],
            .claude(slot: 2): ["/tmp/tokei-home/.tokei/claude-acct2/.claude.json", "/tmp/tokei-home/.tokei/claude-acct2/.credentials.json"],
            .codexDefault: ["/tmp/tokei-home/.codex/auth.json"],
        ]
        check(
            WakeAuthWatchFilter.matchingTargets(
                changedPaths: [
                    "/tmp/tokei-home/.tokei/wake_state.json",
                    "/tmp/tokei-home/.tokei/wake.log",
                    "/tmp/tokei-home/.tokei/last_usage.json",
                    "/tmp/tokei-home/.tokei/claude-acct1/sessions/abc.json",
                    "/tmp/tokei-home/.tokei/claude-acct1/cache/foo",
                ],
                credentialFilesByTarget: credMap
            ).isEmpty,
            "state/log/session/cache writes must never trigger auth recovery probe"
        )
        check(
            WakeAuthWatchFilter.matchingTargets(
                changedPaths: ["/tmp/tokei-home/.tokei/claude-acct2/.claude.json"],
                credentialFilesByTarget: credMap
            ) == [.claude(slot: 2)],
            "changing acct2 credential file matches ONLY acct2"
        )

        if failures == 0 { print("wake core checks passed") } else { exit(1) }
    }
}
