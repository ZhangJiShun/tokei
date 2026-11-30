import Foundation

/// Codex CLI 专用的纯解析与读数可信度模块：
/// 状态机、退避、通知、界面呈现全部复用 `WakeCore.swift`；
/// 本文件只保留 Codex 特有的：
/// 1. 采集器快照可信度判定（防空闲滚动重置时间误判）；
/// 2. `codex login status` 与 `codex exec --json` 输出解析。
public enum CodexSnapshotTrust {
    /// 采集器的一份额度读数能不能当成「窗口正在进行」：
    /// 读取时窗口已经开了 2 分钟以上，或者是我们刚唤醒后读的，或者读取前后本机 Codex 正在用。
    /// 刚好在读取那一刻「开始」的读数可能是空闲时的滚动值。
    public static func trusts(_ quota: WakeExternalQuota, lastWakeAt: Int?, activityNearRead: Bool) -> Bool {
        guard let reset = quota.reset5h, let readAt = quota.readAt else { return false }
        if reset - readAt < WakePolicy.windowLength - WakePolicy.grace { return true }
        if let wake = lastWakeAt, readAt >= wake, readAt - wake <= 15 * 60 { return true }
        return activityNearRead
    }

    /// 将采集器推送的外部额度融合进通用 `WakeTargetState`。
    public static func observe(
        _ state: inout WakeTargetState,
        quota: WakeExternalQuota,
        activityNearRead: Bool,
        now: Int
    ) -> WakeNotificationEvent? {
        if quota.authExpired {
            let applied = WakeStateMachine.applyAuthProbe(
                state,
                probe: .expired(reason: "Codex 登录令牌已失效，请重新登录"),
                now: now
            )
            state = applied.state
            return applied.notification
        }
        // 只要实时采集器成功读到新鲜数据且未报过期，如果此前被标为过期则立刻解除阻塞。
        if state.authExpiredAt != nil, quota.readAt != nil, (quota.reset5h != nil || quota.weekUsed != nil) {
            state.authExpiredAt = nil
            state.authExpiredReason = nil
            state.authNotifiedState = nil
            if state.phase == .needsLogin {
                state.phase = .unknown
                state.nextCheck = now
            }
        }
        WakeStateMachine.noteWeek(&state, used: quota.weekUsed, reset: quota.weekReset, now: now)
        if let reset = quota.reset5h, reset > now,
           trusts(quota, lastWakeAt: state.lastWakeAt, activityNearRead: activityNearRead) {
            state.lastKnownReset = reset
            state.idleSince = nil
            if let readAt = quota.readAt {
                state.lastQuotaAt = max(state.lastQuotaAt ?? 0, readAt)
            }
        }
        return nil
    }
}

/// `codex login status` 与 `codex exec --json` 输出解析。
public enum CodexWakeOutput {
    public static func parseLoginStatus(status: Int32?, text: String, hasAuthFile: Bool) -> WakeAuthProbeResult {
        guard let status else { return .transientError("codex login status 超时或未找到程序") }
        let lower = text.lowercased()
        if status == 0, lower.contains("logged in") {
            return .valid(email: nil, accountId: nil, expiresAt: nil)
        }
        if WakeAuthTextClassifier.isAuthFailure(text) || lower.contains("not logged") || status != 0 {
            return hasAuthFile
                ? .expired(reason: WakeAuthTextClassifier.sanitizeError(text.isEmpty ? "Codex 登录已失效" : text))
                : .unconfigured
        }
        return .transientError(WakeAuthTextClassifier.sanitizeError(text))
    }

    /// `codex exec --json` 的输出：有回话（agent_message）且这一轮完成算成功。
    public static func parse(status: Int32?, text: String, weekReset: Int? = nil) -> WakeExecutionOutcome {
        let lower = text.lowercased()
        var replied = false
        var completed = false
        var errors: [String] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("{"), let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = object["type"] as? String else { continue }
            switch type {
            case "item.completed":
                if let item = object["item"] as? [String: Any], item["type"] as? String == "agent_message" {
                    replied = true
                }
            case "turn.completed":
                completed = true
            case "error", "turn.failed":
                let message = (object["message"] as? String)
                    ?? ((object["error"] as? [String: Any])?["message"] as? String) ?? type
                errors.append(message)
            default:
                break
            }
        }
        if replied && completed && status == 0 {
            return .ok(reading: nil, estimatedReset: nil, confirmMethod: "codex-reply")
        }
        let all = (errors.joined(separator: " ") + " " + lower)
        if WakeAuthTextClassifier.isAuthFailure(all) {
            let hint = errors.last ?? text.split(whereSeparator: \.isNewline).last.map(String.init) ?? "Codex 登录已失效"
            return .authExpired(reason: WakeAuthTextClassifier.sanitizeError(hint))
        }
        let allLower = all.lowercased()
        if allLower.contains("usage limit") || allLower.contains("rate limit reached") || allLower.contains("hit your limit") {
            return .weekLimit(resetAt: weekReset)
        }
        guard status != nil else { return .failed(reason: "no output (timeout or program not found)") }
        let hint = errors.last ?? text.split(whereSeparator: \.isNewline).last.map(String.init) ?? "exit \(status!)"
        return .failed(reason: WakeAuthTextClassifier.sanitizeError(hint))
    }
}
