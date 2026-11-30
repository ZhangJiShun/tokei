import Foundation

/// Single Source of Truth for per-tool token & cost calculation rules across
/// Status Bar fallback, Dashboard totals, and Usage summaries.
enum UsageMetrics {
    static func tokenUsageTotal(_ r: TokenUsageRange, reasonIncludedInOutput: Bool = false) -> Int {
        r.in + r.out + r.cr + r.cw + (reasonIncludedInOutput ? 0 : r.reason)
    }

    static func copilotKnownOutputTotal(_ r: TokenUsageRange) -> Int {
        r.out + r.reason
    }

    /// Canonical token total for a single tool in a given `RangeKey`.
    /// Eliminates formula drift across `AppDelegate`, `DashboardView`, `UsageCardOrdering`, and `UsageSummaryBuilder`.
    static func tokens(for toolKey: String, in usage: Usage, range: RangeKey) -> Int {
        switch ToolRegistry.canonicalID(toolKey) {
        case "claude":
            let r = usage.claude.ranges.get(range)
            return r.in + r.out + r.cr + r.cw
        case "codex":
            let r = usage.codex.ranges.get(range)
            let reserve = usage.codex.reserveRanges?.get(range) ?? CodexRange()
            return r.tokens + reserve.tokens
        case "gemini":
            let r = usage.gemini.ranges.get(range)
            return r.in + r.out + r.cached + r.thoughts
        case "grok":
            let r = usage.grok.ranges.get(range)
            return r.usage_available ? r.tokens : 0
        case "grok-bot":
            let accountTotal = usage.grokBot.quota.usage?.ranges.get(range).totalTokens ?? 0
            return accountTotal > 0 ? accountTotal : usage.grokBot.ranges.get(range).totalTokens
        case "hermes":
            let r = usage.hermes.ranges.get(range)
            return r.in + r.out + r.cr + r.cw + r.reason
        case "zcode":
            return tokenUsageTotal(usage.zcode.ranges.get(range))
        case "mimocode":
            return tokenUsageTotal(usage.mimocode.ranges.get(range))
        case "openclaw":
            let r = usage.openclaw.ranges.get(range)
            return r.in + r.out + r.cr + r.cw + r.reason
        case "pi":
            return tokenUsageTotal(usage.pi.ranges.get(range))
        case "prime_agent":
            return tokenUsageTotal(usage.prime_agent.ranges.get(range))
        case "workbuddy":
            return tokenUsageTotal(usage.workbuddy.ranges.get(range))
        case "workbuddy-ai":
            return tokenUsageTotal(usage.workbuddyAI.ranges.get(range))
        case "codebuddy":
            return tokenUsageTotal(usage.codebuddy.ranges.get(range))
        case "deepseek_harness":
            return tokenUsageTotal(usage.deepseekHarness.ranges.get(range))
        case "opencode":
            return tokenUsageTotal(usage.opencode.ranges.get(range))
        case "qwencode":
            return tokenUsageTotal(usage.qwencode.ranges.get(range))
        case "kimicode":
            return tokenUsageTotal(usage.kimicode.ranges.get(range))
        case "musecode":
            return tokenUsageTotal(usage.musecode.ranges.get(range), reasonIncludedInOutput: true)
        case "cmdcode":
            return tokenUsageTotal(usage.cmdcode.ranges.get(range))
        case "copilot":
            return copilotKnownOutputTotal(usage.copilot.ranges.get(range))
        case "devin":
            return tokenUsageTotal(usage.devin.ranges.get(range))
        case "minimax":
            return tokenUsageTotal(usage.minimax.ranges.get(range))
        case "qoder":
            let r = usage.qoder.ranges.get(range)
            return r.in + r.out + r.cached
        case "qoderwork":
            let r = usage.qoderwork.ranges.get(range)
            return r.in + r.out
        case "qodercli":
            return usage.qodercli.ranges.get(range).totalTokens
        case "qodercli_cn":
            return usage.qodercliCN.ranges.get(range).totalTokens
        default:
            return 0
        }
    }

    /// Canonical list of token-bearing local usage tools aggregated in Dashboard and status fallback.
    static let trackedUsageToolIDs: [String] = [
        "claude", "codex", "gemini", "grok", "hermes", "zcode", "mimocode",
        "openclaw", "pi", "prime_agent", "workbuddy", "workbuddy-ai", "codebuddy",
        "deepseek_harness", "opencode", "qwencode", "kimicode", "musecode",
        "cmdcode", "copilot", "devin", "minimax", "qoder", "qoderwork",
        "qodercli", "qodercli_cn",
    ]

    /// Total tokens across all tracked local usage tools for a given `RangeKey` (Dashboard total).
    static func totalTokens(in usage: Usage, range: RangeKey) -> Int {
        trackedUsageToolIDs.reduce(0) { $0 + tokens(for: $1, in: usage, range: range) }
    }

    /// Total visible today tokens for menu-bar idle fallback (respecting each tool's `show*` preference).
    static func totalVisibleTodayTokens(in usage: Usage, defaults: UserDefaults = .standard) -> Int {
        var total = 0
        for id in trackedUsageToolIDs + ["grok-bot"] {
            guard AppPreferences.isToolVisible(id, in: defaults) else { continue }
            total += tokens(for: id, in: usage, range: .today)
        }
        return total
    }

    /// Total USD cost across all cost-bearing local usage tools for a given `RangeKey`.
    static func totalCost(in usage: Usage, range: RangeKey) -> Double {
        usage.claude.ranges.get(range).cost
            + usage.codex.ranges.get(range).cost
            + (usage.codex.reserveRanges?.get(range).cost ?? 0)
            + usage.gemini.ranges.get(range).cost
            + usage.hermes.ranges.get(range).cost
            + usage.zcode.ranges.get(range).cost
            + usage.mimocode.ranges.get(range).cost
            + usage.openclaw.ranges.get(range).cost
            + usage.pi.ranges.get(range).cost
            + usage.prime_agent.ranges.get(range).cost
            + usage.workbuddy.ranges.get(range).cost
            + usage.workbuddyAI.ranges.get(range).cost
            + usage.codebuddy.ranges.get(range).cost
            + usage.deepseekHarness.ranges.get(range).cost
            + usage.opencode.ranges.get(range).cost
            + usage.qwencode.ranges.get(range).cost
            + usage.kimicode.ranges.get(range).cost
            + usage.musecode.ranges.get(range).cost
            + usage.cmdcode.ranges.get(range).cost
            + usage.copilot.ranges.get(range).cost
            + usage.devin.ranges.get(range).cost
            + usage.minimax.ranges.get(range).cost
    }
}
