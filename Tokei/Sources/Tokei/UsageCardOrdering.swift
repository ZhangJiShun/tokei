import Foundation

/// 总览里工具卡片的先后：当前范围用得越多越靠前。
enum ToolCardSorting {
    // 排序和计数口径写在同一处，改一个工具的口径时不会漏掉另一头。
    /// 按 token 从多到少排（负数当 0）；一样多的（包括只有额度、没有用量的卡）保持传进来的先后。
    static func sorted<SurfaceCard>(_ cards: [SurfaceCard], tokens: (SurfaceCard) -> Int) -> [SurfaceCard] {
        let weights = cards.map { Swift.max(0, tokens($0)) }
        let positions = Array(cards.indices).sorted { left, right in
            if weights[left] == weights[right] { return left < right }
            return weights[left] > weights[right]
        }
        return positions.map { cards[$0] }
    }
    /// 工具 id → 当前范围里这张卡片的 token 数。口径和各自的卡片一致；
    /// 额度百分比、credits、上下文窗口大小都不是用量，不算。
    private static let tokenCounters: [String: (UsageSnapshot, TimeSpan) -> Int] = {
        /// 输入 + 输出 + 缓存读写 + 推理，是大多数工具卡片的合计口径。
        func everything(_ r: TokenUsageSpan) -> Int { r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens + r.reasoningTokens }
        return [
            "claude": { $0.claudeStat.periods.get($1).tokensReported },
            "codex": { u, k in u.codexStat.periods.get(k).tokensReported + (u.codexStat.reservePeriods?.get(k).tokensReported ?? 0) },
            "gemini": { $0.geminiStat.periods.get($1).totalTokens },
            "cursor": { $0.cursorStat.usageStats?.periods.get($1).totalTokens ?? 0 },
            "zai": { $0.zaiStat.usageStats?.periods.get($1).totalTokens ?? 0 },
            "grok": { u, k in
                let r = u.grokStat.periods.get(k)
                return r.hasUsageDetail ? r.tokensReported : 0
            },
            "grok-bot": { $0.grokBotStat.quotaSnapshot.usageStats?.periods.get($1).totalTokens ?? 0 },
            "doubaowork": { _, _ in 0 },   // 总量未知，只用来排序
            "qoder": { u, k in
                let r = u.qoderStat.periods.get(k)
                return r.inputTokens + r.cachedTokens + r.outputTokens
            },
            "qoderwork": { $0.qoderworkStat.periods.get($1).totalTokens },
            "qodercli": { $0.qodercliStat.periods.get($1).totalTokens },
            "qodercli_cn": { $0.qodercliCNStat.periods.get($1).totalTokens },
            "hermes": { u, k in
                let r = u.hermesStat.periods.get(k)
                return r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens + r.reasoningTokens
            },
            "openclaw": { u, k in
                let r = u.openclawStat.periods.get(k)
                return r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens
            },
            "devin": { $0.devinStat.periods.get($1).totalTokens },
            "minimax": { $0.minimaxStat.periods.get($1).totalTokens },
            "copilot": { u, k in
                let r = u.copilotStat.periods.get(k)
                return r.outputTokens + r.reasoningTokens
            },
            "musecode": { u, k in
                let r = u.musecodeStat.periods.get(k)
                return r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens
            },
            "zcode": { everything($0.zcodeStat.periods.get($1)) },
            "mimocode": { everything($0.mimocodeStat.periods.get($1)) },
            "pi": { everything($0.piStat.periods.get($1)) },
            "prime_agent": { everything($0.primeAgentStat.periods.get($1)) },
            "workbuddy": { everything($0.workbuddyStat.periods.get($1)) },
            "workbuddy-ai": { everything($0.workbuddyAIStat.periods.get($1)) },
            "codebuddy": { everything($0.codebuddyStat.periods.get($1)) },
            "deepseek_harness": { everything($0.deepseekHarnessStat.periods.get($1)) },
            "opencode": { everything($0.opencodeStat.periods.get($1)) },
            "qwencode": { everything($0.qwencodeStat.periods.get($1)) },
            "kimicode": { everything($0.kimicodeStat.periods.get($1)) },
            "cmdcode": { everything($0.cmdcodeStat.periods.get($1)) },
        ]
    }()

    /// 某张卡在这个范围里的 token；不认识的工具 id 算 0。
    static func tokens(for id: String, usage: UsageSnapshot, range: TimeSpan) -> Int {
        guard let count = tokenCounters[id] else { return 0 }
        return count(usage, range)
    }
}
