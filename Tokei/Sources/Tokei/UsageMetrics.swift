import Foundation

/// Single Source of Truth for per-tool token & cost calculation rules across
/// Status Bar fallback, Dashboard totals, and Usage summaries.
enum UsageMetrics {
    static func tokenUsageTotal(_ r: TokenUsageSpan, reasonIncludedInOutput: Bool = false) -> Int {
        r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens + (reasonIncludedInOutput ? 0 : r.reasoningTokens)
    }

    static func copilotKnownOutputTotal(_ r: TokenUsageSpan) -> Int {
        r.outputTokens + r.reasoningTokens
    }

    /// Canonical token total for a single tool in a given `RangeKey`.
    /// Eliminates formula drift across `AppDelegate`, `DashboardView`, `UsageCardOrdering`, and `UsageSummaryBuilder`.
    static func tokens(for toolKey: String, in usage: UsageSnapshot, range: TimeSpan) -> Int {
        switch ToolRegistry.canonicalID(toolKey) {
        case "claude":
            let r = usage.claudeStat.periods.get(range)
            return r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens
        case "codex":
            let r = usage.codexStat.periods.get(range)
            let reserve = usage.codexStat.reservePeriods?.get(range) ?? CodexSpan()
            return r.tokensReported + reserve.tokensReported
        case "gemini":
            let r = usage.geminiStat.periods.get(range)
            return r.inputTokens + r.outputTokens + r.cachedTokens + r.thoughtTokens
        case "grok":
            let r = usage.grokStat.periods.get(range)
            return r.hasUsageDetail ? r.tokensReported : 0
        case "grok-bot":
            let accountTotal = usage.grokBotStat.quotaSnapshot.usageStats?.periods.get(range).totalTokens ?? 0
            return accountTotal > 0 ? accountTotal : usage.grokBotStat.periods.get(range).totalTokens
        case "hermes":
            let r = usage.hermesStat.periods.get(range)
            return r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens + r.reasoningTokens
        case "zcode":
            return tokenUsageTotal(usage.zcodeStat.periods.get(range))
        case "mimocode":
            return tokenUsageTotal(usage.mimocodeStat.periods.get(range))
        case "openclaw":
            let r = usage.openclawStat.periods.get(range)
            return r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens + r.reasoningTokens
        case "pi":
            return tokenUsageTotal(usage.piStat.periods.get(range))
        case "prime_agent":
            return tokenUsageTotal(usage.primeAgentStat.periods.get(range))
        case "workbuddy":
            return tokenUsageTotal(usage.workbuddyStat.periods.get(range))
        case "workbuddy-ai":
            return tokenUsageTotal(usage.workbuddyAIStat.periods.get(range))
        case "codebuddy":
            return tokenUsageTotal(usage.codebuddyStat.periods.get(range))
        case "deepseek_harness":
            return tokenUsageTotal(usage.deepseekHarnessStat.periods.get(range))
        case "opencode":
            return tokenUsageTotal(usage.opencodeStat.periods.get(range))
        case "qwencode":
            return tokenUsageTotal(usage.qwencodeStat.periods.get(range))
        case "kimicode":
            return tokenUsageTotal(usage.kimicodeStat.periods.get(range))
        case "musecode":
            return tokenUsageTotal(usage.musecodeStat.periods.get(range), reasonIncludedInOutput: true)
        case "cmdcode":
            return tokenUsageTotal(usage.cmdcodeStat.periods.get(range))
        case "copilot":
            return copilotKnownOutputTotal(usage.copilotStat.periods.get(range))
        case "devin":
            return tokenUsageTotal(usage.devinStat.periods.get(range))
        case "minimax":
            return tokenUsageTotal(usage.minimaxStat.periods.get(range))
        case "qoder":
            let r = usage.qoderStat.periods.get(range)
            return r.inputTokens + r.outputTokens + r.cachedTokens
        case "qoderwork":
            let r = usage.qoderworkStat.periods.get(range)
            return r.inputTokens + r.outputTokens
        case "qodercli":
            return usage.qodercliStat.periods.get(range).totalTokens
        case "qodercli_cn":
            return usage.qodercliCNStat.periods.get(range).totalTokens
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
    static func totalTokens(in usage: UsageSnapshot, range: TimeSpan) -> Int {
        trackedUsageToolIDs.reduce(0) { $0 + tokens(for: $1, in: usage, range: range) }
    }

    /// Total visible today tokens for menu-bar idle fallback (respecting each tool's `show*` preference).
    static func totalVisibleTodayTokens(in usage: UsageSnapshot, defaults: UserDefaults = .standard) -> Int {
        var total = 0
        for id in trackedUsageToolIDs + ["grok-bot"] {
            guard AppPreferences.isToolVisible(id, in: defaults) else { continue }
            total += tokens(for: id, in: usage, range: .today)
        }
        return total
    }

    /// Total USD cost across all cost-bearing local usage tools for a given `RangeKey`.
    static func totalCost(in usage: UsageSnapshot, range: TimeSpan) -> Double {
        usage.claudeStat.periods.get(range).costUSD
            + usage.codexStat.periods.get(range).costUSD
            + (usage.codexStat.reservePeriods?.get(range).costUSD ?? 0)
            + usage.geminiStat.periods.get(range).costUSD
            + usage.hermesStat.periods.get(range).costUSD
            + usage.zcodeStat.periods.get(range).costUSD
            + usage.mimocodeStat.periods.get(range).costUSD
            + usage.openclawStat.periods.get(range).costUSD
            + usage.piStat.periods.get(range).costUSD
            + usage.primeAgentStat.periods.get(range).costUSD
            + usage.workbuddyStat.periods.get(range).costUSD
            + usage.workbuddyAIStat.periods.get(range).costUSD
            + usage.codebuddyStat.periods.get(range).costUSD
            + usage.deepseekHarnessStat.periods.get(range).costUSD
            + usage.opencodeStat.periods.get(range).costUSD
            + usage.qwencodeStat.periods.get(range).costUSD
            + usage.kimicodeStat.periods.get(range).costUSD
            + usage.musecodeStat.periods.get(range).costUSD
            + usage.cmdcodeStat.periods.get(range).costUSD
            + usage.copilotStat.periods.get(range).costUSD
            + usage.devinStat.periods.get(range).costUSD
            + usage.minimaxStat.periods.get(range).costUSD
    }
}
