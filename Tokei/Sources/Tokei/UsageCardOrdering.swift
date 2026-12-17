import Foundation

/// 总览里工具卡片的先后：当前范围用得越多越靠前。
enum UsageCardOrdering {
    // 排序和计数口径写在同一处，改一个工具的口径时不会漏掉另一头。
    /// 按 token 从多到少排（负数当 0）；一样多的（包括只有额度、没有用量的卡）保持传进来的先后。
    static func sorted<Card>(_ cards: [Card], tokens: (Card) -> Int) -> [Card] {
        let weights = cards.map { Swift.max(0, tokens($0)) }
        let positions = Array(cards.indices).sorted { left, right in
            if weights[left] == weights[right] { return left < right }
            return weights[left] > weights[right]
        }
        return positions.map { cards[$0] }
    }
    /// 工具 id → 当前范围里这张卡片的 token 数。口径和各自的卡片一致；
    /// 额度百分比、credits、上下文窗口大小都不是用量，不算。
    private static let tokenCounters: [String: (Usage, RangeKey) -> Int] = {
        /// 输入 + 输出 + 缓存读写 + 推理，是大多数工具卡片的合计口径。
        func everything(_ r: TokenUsageRange) -> Int { r.in + r.out + r.cr + r.cw + r.reason }
        return [
            "claude": { $0.claude.ranges.get($1).tokens },
            "codex": { u, k in u.codex.ranges.get(k).tokens + (u.codex.reserveRanges?.get(k).tokens ?? 0) },
            "gemini": { $0.gemini.ranges.get($1).totalTokens },
            "cursor": { $0.cursor.usage?.ranges.get($1).totalTokens ?? 0 },
            "zai": { $0.zai.usage?.ranges.get($1).totalTokens ?? 0 },
            "grok": { u, k in
                let r = u.grok.ranges.get(k)
                return r.usage_available ? r.tokens : 0
            },
            "grok-bot": { $0.grokBot.quota.usage?.ranges.get($1).totalTokens ?? 0 },
            "doubaowork": { _, _ in 0 },   // 总量未知，只用来排序
            "qoder": { u, k in
                let r = u.qoder.ranges.get(k)
                return r.in + r.cached + r.out
            },
            "qoderwork": { $0.qoderwork.ranges.get($1).totalTokens },
            "qodercli": { $0.qodercli.ranges.get($1).totalTokens },
            "qodercli_cn": { $0.qodercliCN.ranges.get($1).totalTokens },
            "hermes": { u, k in
                let r = u.hermes.ranges.get(k)
                return r.in + r.out + r.cr + r.cw + r.reason
            },
            "openclaw": { u, k in
                let r = u.openclaw.ranges.get(k)
                return r.in + r.out + r.cr + r.cw
            },
            "devin": { $0.devin.ranges.get($1).totalTokens },
            "minimax": { $0.minimax.ranges.get($1).totalTokens },
            "copilot": { u, k in
                let r = u.copilot.ranges.get(k)
                return r.out + r.reason
            },
            "musecode": { u, k in
                let r = u.musecode.ranges.get(k)
                return r.in + r.out + r.cr + r.cw
            },
            "zcode": { everything($0.zcode.ranges.get($1)) },
            "mimocode": { everything($0.mimocode.ranges.get($1)) },
            "pi": { everything($0.pi.ranges.get($1)) },
            "prime_agent": { everything($0.prime_agent.ranges.get($1)) },
            "workbuddy": { everything($0.workbuddy.ranges.get($1)) },
            "workbuddy-ai": { everything($0.workbuddyAI.ranges.get($1)) },
            "codebuddy": { everything($0.codebuddy.ranges.get($1)) },
            "deepseek_harness": { everything($0.deepseekHarness.ranges.get($1)) },
            "opencode": { everything($0.opencode.ranges.get($1)) },
            "qwencode": { everything($0.qwencode.ranges.get($1)) },
            "kimicode": { everything($0.kimicode.ranges.get($1)) },
            "cmdcode": { everything($0.cmdcode.ranges.get($1)) },
        ]
    }()

    /// 某张卡在这个范围里的 token；不认识的工具 id 算 0。
    static func tokens(for id: String, usage: Usage, range: RangeKey) -> Int {
        guard let count = tokenCounters[id] else { return 0 }
        return count(usage, range)
    }
}
