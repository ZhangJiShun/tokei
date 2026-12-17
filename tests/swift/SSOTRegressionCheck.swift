import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message: message) }
}

@main
struct SSOTRegressionCheck {
    static func main() throws {
        // 1. Canonical tool ID normalization (fixes workbuddy-ai vs workbuddy_ai bug)
        try expect(ToolRegistry.canonicalID("workbuddy_ai") == "workbuddy-ai", "workbuddy_ai must normalize to workbuddy-ai")
        try expect(ToolRegistry.canonicalID("workbuddy-ai") == "workbuddy-ai", "workbuddy-ai must remain canonical")
        try expect(ToolRegistry.canonicalID("grok_bot") == "grok-bot", "grok_bot must normalize to grok-bot")
        try expect(ToolRegistry.canonicalID("Claude Code") == "claude", "display name must resolve to canonical id")
        try expect(ToolRegistry.canonicalID("antigravity") == "gemini", "antigravity alias must resolve to gemini")

        // 2. ActivityTool colors match ToolRegistry with zero drift
        for tool in ActivityTool.all {
            let expected = ToolRegistry.rgb(for: tool.id)
            try expect(expected != nil, "ToolRegistry missing RGB for ActivityTool \(tool.id)")
            if let expected {
                try expect(
                    abs(tool.tint.r - expected.r) < 1e-9 &&
                    abs(tool.tint.g - expected.g) < 1e-9 &&
                    abs(tool.tint.b - expected.b) < 1e-9,
                    "ActivityTool.\(tool.id) color drifted from ToolRegistry"
                )
            }
        }

        // 3. QuotaPolicy thresholds & Claude exhausted 2h staleness
        try expect(QuotaPolicy.alertLevel(remainingPct: 15) == .critical, "15% must be critical")
        try expect(QuotaPolicy.alertLevel(remainingPct: 15.1) == .warning, "15.1% must be warning")
        try expect(QuotaPolicy.alertLevel(remainingPct: 30) == .warning, "30% must be warning")
        try expect(QuotaPolicy.alertLevel(remainingPct: 30.1) == .ok, "30.1% must be ok")
        let now = 2_000_000_000
        try expect(
            QuotaPolicy.claudeMaxAge(q5: 100, q5Reset: now + 3600, q7: 50, q7Reset: now + 86400, now: now) == 7200,
            "exhausted Claude window before reset must allow 2h stale TTL"
        )
        try expect(
            QuotaPolicy.claudeMaxAge(q5: 100, q5Reset: now - 10, q7: 50, q7Reset: now + 86400, now: now) == 1800,
            "exhausted Claude window after reset must return to 30m TTL"
        )
        try expect(
            QuotaPolicy.claudeMaxAge(q5: 80, q5Reset: now + 3600, q7: 50, q7Reset: now + 86400, now: now) == 1800,
            "non-exhausted Claude window must use 30m TTL"
        )

        // 4. UsageMetrics canonical token formulas (prime_agent included, copilot output-only, musecode no double reason)
        let empty: [String: Any] = [
            "hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0,
            "cached": 0, "thoughts": 0, "reason": 0, "cost": 0,
            "sessions": 0, "models": [], "tasks": 0, "completed": 0, "failed": 0,
        ]
        let ranges = Dictionary(uniqueKeysWithValues: TimeSpan.allCases.map { ($0.rawValue, empty) })
        var payload: [String: Any] = [:]
        for key in ["claude", "codex", "gemini", "grok", "hermes", "openclaw", "opencode"] {
            payload[key] = ["ranges": ranges, "session_name": "fixture", "session_total": 0]
        }
        var openclawToday = empty
        openclawToday["in"] = 10
        openclawToday["out"] = 20
        openclawToday["reason"] = 5
        var openclawRanges = ranges
        openclawRanges["today"] = openclawToday
        payload["openclaw"] = ["ranges": openclawRanges, "session_name": "fixture", "session_total": 0]

        payload["antigravity"] = [
            "available": true,
            "updated": now,
            "windows": [
                ["id": "antigravity-gemini-5h", "title": "Gemini 5h", "used_pct": 40, "usage_known": true, "reset": now + 3600, "window_minutes": 300],
                ["id": "antigravity-gemini-weekly", "title": "Gemini 周", "used_pct": 20, "usage_known": true, "reset": now + 86400, "window_minutes": 10080],
                ["id": "antigravity-3p-5h", "title": "Claude/GPT 5h", "used_pct": 88, "usage_known": true, "reset": now + 3600, "window_minutes": 300],
                ["id": "antigravity-3p-weekly", "title": "Claude/GPT 周", "used_pct": 60, "usage_known": true, "reset": now + 86400, "window_minutes": 10080],
                ["id": "antigravity-gemini-argon-weekly", "title": "Argon 周", "used_pct": 90, "usage_known": true, "reset": now + 86400, "window_minutes": 10080],
            ],
        ]
        var usage = try JSONDecoder().decode(UsageSnapshot.self, from: JSONSerialization.data(withJSONObject: payload))
        var primeRange = TokenUsageSpan(); primeRange.inputTokens = 100; primeRange.outputTokens = 50; primeRange.reasoningTokens = 25
        usage.primeAgentStat.periods.today = primeRange
        var copilotRange = TokenUsageSpan(); copilotRange.inputTokens = 999; copilotRange.outputTokens = 40; copilotRange.reasoningTokens = 10
        usage.copilotStat.periods.today = copilotRange
        var museRange = TokenUsageSpan(); museRange.inputTokens = 100; museRange.outputTokens = 60; museRange.reasoningTokens = 20
        usage.musecodeStat.periods.today = museRange

        try expect(UsageMetrics.tokens(for: "prime_agent", in: usage, range: .today) == 175, "prime_agent tokens must be 175")
        try expect(UsageMetrics.tokens(for: "copilot", in: usage, range: .today) == 50, "copilot must count out+reason only (50)")
        try expect(UsageMetrics.tokens(for: "musecode", in: usage, range: .today) == 160, "musecode must not double-count reason (160)")
        try expect(UsageMetrics.tokens(for: "openclaw", in: usage, range: .today) == 35, "openclaw must include reason (35)")
        try expect(UsageMetrics.totalTokens(in: usage, range: .today) == 175 + 50 + 160 + 35, "totalTokens must equal sum of canonical tools")

        // 5. Antigravity all 5 alert windows emitted by Usage.alertSamples
        let agyKeys = Set(usage.alertSamples.filter { $0.tool == "antigravity" && $0.used != nil }.map(\.id))
        let expectedKeys: Set<String> = [
            "antigravity:gemini-5h",
            "antigravity:gemini-week",
            "antigravity:claude-gpt-5h",
            "antigravity:claude-gpt-week",
            "antigravity:argon-week",
        ]
        try expect(agyKeys == expectedKeys, "Antigravity alertSamples mismatch: got \(agyKeys)")

        print("ssot invariants checks passed")
    }
}
