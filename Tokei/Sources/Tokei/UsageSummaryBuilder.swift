import Foundation

/// 设置里每个工具的开关（与 PanelView 里的 `@AppStorage("show…")` 一一对应，按这个顺序逐个传进来）。
struct UsageToolVisibility: Equatable {
    var claude = true, codex = true, gemini = true
    var cursor = true, zed = true, sub2api = true, zai = true
    var grok = true, grokBot = true, doubaoWork = true
    var qoder = true, qoderwork = true, qodercli = true, qodercliCN = true
    var hermes = true, zcode = true, mimocode = true, openclaw = true
    var pi = true, primeAgent = true, workbuddy = true, workbuddyAI = true
    var codebuddy = true, deepseekHarness = true, opencode = true, qwencode = true
    var kimicode = true, musecode = true, cmdcode = true, copilot = true
    var devin = true, minimax = true

    static let allVisible = UsageToolVisibility()
}

/// 把一段时间里各工具的用量整理成「每个工具一行」，再算合计、拼成可复制的文字。
/// 口径见 docs/app-spec/stats.md 第 1 节；只做计算，不碰界面。
enum UsageSummaryBuilder {
    /// 一个工具在所选时间范围里的用量。缺的项是 nil，不是 0。
    struct Line: Equatable, Identifiable {
        var id: String
        var name: String
        var cost_cny: Double?
        var cost: Double? = nil
        /// 大字显示的 token 总数（和卡片同一口径）。
        var tokens: Int? = nil
        var sessions: Int? = nil
        var calls: Int? = nil
        var input: Int? = nil
        var output: Int? = nil
        var cacheRead: Int? = nil
        var cacheWrite: Int? = nil
        var reason: Int? = nil
        /// 缓存命中率，0–100。
        var hit: Double? = nil
        var extra: String? = nil
        /// 只看活动的工具（没有 token）：会话数后面跟的说法，0 也算有效。
        var activityLabel: String?
        var sourceCaption: String?

        /// 什么都没有的行不出现。注意人民币成本不算「有」——只有它的行同样不出现。
        var isEmpty: Bool {
            guard activityLabel == nil, (extra ?? "").isEmpty else { return false }
            let breakdown = [input, output, cacheRead, cacheWrite, reason].reduce(0) { $0 + ($1 ?? 0) }
            return (tokens ?? 0) <= 0 && (sessions ?? 0) <= 0 && (calls ?? 0) <= 0
                && (cost ?? 0) <= 0 && breakdown <= 0
        }
    }

    struct Totals: Equatable {
        var cost_cny = 0.0
        var cost: Double
        var tokens: Int
        var sessions: Int
        var calls: Int
        var tools: Int
        var input: Int
        var output: Int
        var cacheRead: Int
        var cacheWrite: Int
        var reason: Int
    }

    /// 账号级数据（Cursor、z.ai）和本机工具会重复，不进合计。
    private static let accountLevelIDs: Set<String> = ["cursor", "zai"]

    static func totals(for lines: [Line]) -> Totals {
        let counted = lines.filter { !accountLevelIDs.contains($0.id) }
        func sum(_ key: KeyPath<Line, Int?>) -> Int { counted.reduce(0) { $0 + ($1[keyPath: key] ?? 0) } }
        func money(_ key: KeyPath<Line, Double?>) -> Double { counted.reduce(0) { $0 + ($1[keyPath: key] ?? 0) } }
        return Totals(cost_cny: money(\.cost_cny), cost: money(\.cost),
                      tokens: sum(\.tokens), sessions: sum(\.sessions), calls: sum(\.calls),
                      tools: counted.count,
                      input: sum(\.input), output: sum(\.output),
                      cacheRead: sum(\.cacheRead), cacheWrite: sum(\.cacheWrite), reason: sum(\.reason))
    }

    // MARK: - 复制出去的文字

    static func text(usage: UsageSnapshot, range: TimeSpan, visibility: UsageToolVisibility,
                     updated: String? = nil) -> String {
        let perTool = toolLines(usage: usage, range: range, visibility: visibility)
        var rows = [L("Tokei 用量 · %@", range.label)]
        if perTool.isEmpty {
            rows.append(L("（当前范围无可复制的用量）"))
        } else {
            rows += perTool.map(describe)
            rows += totalRows(totals(for: perTool))
        }
        if let stamp = formatUpdatedLine(updated) { rows.append(stamp) }
        return rows.joined(separator: "\n")
    }

    /// 合计一行、明细一行；各项为正才写，整行没内容就不写。
    private static func totalRows(_ t: Totals) -> [String] {
        var headline: [String] = []
        if t.cost > 0 || t.cost_cny > 0 { headline.append(nativeMoney(t.cost, t.cost_cny)) }
        if t.tokens > 0 { headline.append("\(Fmt.compactCount(t.tokens)) tok") }
        if t.sessions > 0 { headline.append(L("%@ 会话", t.sessions)) }
        if t.tools > 0 { headline.append(L("%@ 工具", t.tools)) }

        let breakdown: [(Int, String)] = [
            (t.input, "输入 %@"), (t.output, "输出 %@"), (t.cacheRead, "缓存读 %@"), // l10n-ignore
            (t.cacheWrite, "缓存写 %@"), (t.reason, "推理 %@"), // l10n-ignore
        ]
        var detail = breakdown.filter { $0.0 > 0 }.map { L($0.1, Fmt.compactCount($0.0)) }
        if t.calls > 0 { detail.append(L("调用 %@", t.calls)) }

        var rows: [String] = []
        if !headline.isEmpty { rows.append(L("合计  %@", headline.joined(separator: " · "))) }
        if !detail.isEmpty { rows.append(detail.joined(separator: " · ")) }
        return rows
    }

    private static func describe(_ line: Line) -> String {
        if let label = line.activityLabel {
            let parts = ["\(Fmt.compactCount(line.sessions ?? 0)) \(label)"] + [line.sourceCaption].compactMap { $0 }
            return "\(line.name)  " + parts.joined(separator: " · ")
        }
        var parts: [String] = []
        if (line.cost ?? 0) > 0 || (line.cost_cny ?? 0) > 0 { parts.append(nativeMoney(line.cost ?? 0, line.cost_cny)) }
        if let tokens = line.tokens, tokens > 0 { parts.append("\(Fmt.compactCount(tokens)) tok") }
        if let sessions = line.sessions, sessions > 0 { parts.append(L("%@ 会话", sessions)) }
        if let calls = line.calls, calls > 0 { parts.append(L("%@ 次调用", calls)) }
        if let extra = line.extra, !extra.isEmpty { parts.append(extra) }
        return parts.isEmpty ? line.name : "\(line.name)  " + parts.joined(separator: " · ")
    }

    /// 店里记的时间可能是「更新 21:51:18」或「更新于 09:00」：统一成「更新于 …」，不叠成「更新于 更新 …」。
    /// 加载中、加载失败、预览这类状态字样不算时间，不写。按当前界面语言识别。
    static func formatUpdatedLine(_ updated: String?) -> String? {
        let raw = (updated ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw != L("加载失败"), raw != L("预览"), !raw.hasPrefix(L("加载中")) else { return nil }
        // 长的前缀先试：「更新」也是「更新于」的开头。
        let prefixes = ["更新于 %@", "更新 %@"].map { L($0, "").trimmingCharacters(in: .whitespaces) } // l10n-ignore
        let time = prefixes.first { !$0.isEmpty && raw.hasPrefix($0) }
            .map { String(raw.dropFirst($0.count)).trimmingCharacters(in: .whitespaces) } ?? raw
        return time.isEmpty ? nil : L("更新于 %@", time)
    }

    // MARK: - 每个工具一行

    static func line(forToolID id: String, usage: UsageSnapshot, range: TimeSpan,
                     visibility: UsageToolVisibility) -> Line? {
        toolLines(usage: usage, range: range, visibility: visibility).first { $0.id == id }
    }

    static func toolLines(usage: UsageSnapshot, range: TimeSpan, visibility: UsageToolVisibility) -> [Line] {
        catalog.flatMap { entry -> [Line] in
            guard visibility[keyPath: entry.shown] else { return [] }
            return entry.lines(usage, range).filter { !$0.isEmpty }
        }
    }

    /// 一个工具在汇总里的位置、开关和取数方式。顺序就是输出顺序。
    private struct Entry {
        let shown: KeyPath<UsageToolVisibility, Bool>
        let lines: (UsageSnapshot, TimeSpan) -> [Line]
    }

    private static func one(_ shown: KeyPath<UsageToolVisibility, Bool>,
                            _ make: @escaping (UsageSnapshot, TimeSpan) -> Line?) -> Entry {
        Entry(shown: shown) { usage, range in make(usage, range).map { [$0] } ?? [] }
    }

    /// 普通 token 类工具：只差 id、名字和取哪份数据。
    private static func plain(_ shown: KeyPath<UsageToolVisibility, Bool>, _ id: String, _ name: String,
                              _ policy: TokenPolicy = .standard,
                              _ ranges: @escaping (UsageSnapshot) -> TokenUsageSpans) -> Entry {
        one(shown) { usage, range in tokenLine(id: id, name: name, ranges(usage).get(range), policy) }
    }

    private static let catalog: [Entry] = [
        one(\.claude) { u, k in claudeLine(u.claudeStat.periods.get(k)) },
        Entry(shown: \.codex) { u, k in codexLines(u, k) },
        one(\.gemini) { u, k in geminiLine(u.geminiStat.periods.get(k)) },
        one(\.cursor) { u, k in u.cursorStat.usageStats.map { accountLine(id: "cursor", name: "Cursor", $0.periods.get(k)) } },
        one(\.zai) { u, k in u.zaiStat.usageStats.map { accountLine(id: "zai", name: "z.ai", $0.periods.get(k)) } },
        one(\.grok) { u, k in grokLine(u.grokStat.periods.get(k)) },
        one(\.grokBot) { u, k in grokBotLine(u, k) },
        one(\.doubaoWork) { u, k in doubaoWorkLine(u.doubaoWorkStat, k) },
        one(\.qoder) { u, k in qoderDesktopLine(u.qoderStat.periods.get(k)) },
        one(\.qoderwork) { u, k in qoderWorkLine(u.qoderworkStat.periods.get(k)) },
        one(\.qodercli) { u, k in qoderCliLine(id: "qodercli", name: "Qoder CLI", u.qodercliStat.periods.get(k)) },
        one(\.qodercliCN) { u, k in qoderCliLine(id: "qodercli_cn", name: "Qoder CN", u.qodercliCNStat.periods.get(k)) },
        one(\.hermes) { u, k in hermesLine(u.hermesStat.periods.get(k)) },
        plain(\.zcode, "zcode", "ZCode") { $0.zcodeStat.periods },
        plain(\.mimocode, "mimocode", "MiMoCode") { $0.mimocodeStat.periods },
        one(\.openclaw) { u, k in openClawLine(u.openclawStat.periods.get(k)) },
        plain(\.pi, "pi", "Pi") { $0.piStat.periods },
        plain(\.primeAgent, "prime_agent", "Prime Agent") { $0.primeAgentStat.periods },
        plain(\.workbuddy, "workbuddy", "WorkBuddy") { $0.workbuddyStat.periods },
        plain(\.workbuddyAI, "workbuddy-ai", "WorkBuddy Intl.") { $0.workbuddyAIStat.periods },
        plain(\.codebuddy, "codebuddy", "CodeBuddy", TokenPolicy(cost: false, credits: true)) { $0.codebuddyStat.periods },
        plain(\.deepseekHarness, "deepseek_harness", "DeepSeek Harness") { $0.deepseekHarnessStat.periods },
        plain(\.opencode, "opencode", "OpenCode") { $0.opencodeStat.periods },
        plain(\.qwencode, "qwencode", "Qwen Code") { $0.qwencodeStat.periods },
        // 卡片刻意不显示 Kimi 的成本，汇总和分享图里也不能凭空冒出一个数。
        plain(\.kimicode, "kimicode", "Kimi Code", TokenPolicy(cost: false)) { $0.kimicodeStat.periods },
        plain(\.musecode, "musecode", "Muse Code", TokenPolicy(reasonInsideOutput: true)) { $0.musecodeStat.periods },
        plain(\.cmdcode, "cmdcode", "Command Code") { $0.cmdcodeStat.periods },
        one(\.copilot) { u, k in copilotLine(u.copilotStat.periods.get(k)) },
        plain(\.devin, "devin", "Devin") { $0.devinStat.periods },
        plain(\.minimax, "minimax", "MiniMax Code") { $0.minimaxStat.periods },
    ]

    private static func positive(_ value: Int) -> Int? { value > 0 ? value : nil }
    private static func positive(_ value: Double) -> Double? { value > 0 ? value : nil }

    private static func claudeLine(_ r: ClaudeSpan) -> Line {
        Line(id: "claude", name: "Claude Code", cost: r.costUSD, tokens: r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens,
             sessions: r.sessionCount, input: r.inputTokens, output: r.outputTokens, cacheRead: r.cacheReadTokens, cacheWrite: r.cacheWriteTokens,
             hit: positive(r.cacheHitRate))
    }

    /// Codex 后面紧跟 Luna Reserve（采集器有 reserve 数据时）。
    private static func codexLines(_ usage: UsageSnapshot, _ range: TimeSpan) -> [Line] {
        func make(_ id: String, _ name: String, _ r: CodexSpan) -> Line {
            Line(id: id, name: name, cost: r.costUSD, tokens: r.tokensReported, sessions: r.sessionCount,
                 input: r.inputTokens, output: r.outputTokens, cacheRead: r.cachedTokens,
                 reason: positive(r.reasoningTokens), hit: positive(r.cacheHitRate))
        }
        var result = [make("codex", "Codex", usage.codexStat.periods.get(range))]
        if let reserve = usage.codexStat.reservePeriods?.get(range) {
            result.append(make("codex_reserve", "Luna Reserve", reserve))
        }
        return result
    }

    private static func geminiLine(_ r: GeminiSpan) -> Line {
        Line(id: "gemini", name: "Gemini", cost: r.costUSD, tokens: r.inputTokens + r.cachedTokens + r.outputTokens + r.thoughtTokens,
             sessions: r.sessionCount, input: r.inputTokens, output: r.outputTokens, cacheRead: r.cachedTokens,
             reason: positive(r.thoughtTokens), hit: positive(r.cacheHitRate))
    }

    /// Cursor、z.ai 这类账号级数据：每一项都是有才写。
    private static func accountLine(id: String, name: String, _ r: TokenUsageSpan) -> Line {
        Line(id: id, name: name, cost_cny: (r.costYuan ?? 0) > 0 ? r.costYuan : nil, cost: positive(r.costUSD),
             tokens: positive(r.totalTokens), sessions: positive(r.sessionCount), calls: positive(r.requestCount),
             input: r.hasComponents ? r.inputTokens : nil, output: r.hasComponents ? r.outputTokens : nil,
             cacheRead: positive(r.cacheReadTokens), cacheWrite: positive(r.cacheWriteTokens), reason: positive(r.reasoningTokens),
             hit: positive(r.cacheHitRate))
    }

    private static func grokLine(_ r: GrokSpan) -> Line {
        let itemized = r.hasUsageDetail
        return Line(id: "grok", name: "Grok", cost: positive(r.costUSD),
                    tokens: itemized ? r.inputTokens + r.outputTokens + r.cacheReadTokens + r.reasoningTokens : r.tokensReported,
                    sessions: max(r.sessionCount, r.usageSessionCount), calls: positive(r.usageCallCount),
                    input: itemized ? r.inputTokens : nil, output: itemized ? r.outputTokens : nil, cacheRead: itemized ? r.cacheReadTokens : nil,
                    reason: itemized ? positive(r.reasoningTokens) : nil, hit: itemized ? positive(r.cacheHitRate) : nil)
    }

    /// Grok Bot：token、成本来自账号用量；会话、调用先看本机记录，没有再用账号的。
    private static func grokBotLine(_ usage: UsageSnapshot, _ range: TimeSpan) -> Line {
        let local = usage.grokBotStat.periods.get(range)
        let account = usage.grokBotStat.quotaSnapshot.usageStats?.periods.get(range) ?? TokenUsageSpan()
        return Line(id: "grok-bot", name: "Grok Bot",
                    cost_cny: (account.costYuan ?? 0) > 0 ? account.costYuan : nil, cost: positive(account.costUSD),
                    tokens: positive(account.totalTokens),
                    sessions: positive(local.sessionCount) ?? positive(account.sessionCount),
                    calls: positive(account.requestCount) ?? positive(local.callCount) ?? positive(local.turnCount),
                    input: account.hasComponents ? account.inputTokens : nil, output: account.hasComponents ? account.outputTokens : nil,
                    cacheRead: positive(account.cacheReadTokens), cacheWrite: positive(account.cacheWriteTokens),
                    reason: positive(account.reasoningTokens), hit: positive(account.cacheHitRate),
                    extra: local.turnCount > 0 ? L("%@ 条消息", local.turnCount) : nil)
    }

    /// Doubao Work 没有 token，只看活动：有活动才出现。
    private static func doubaoWorkLine(_ stat: DoubaoWorkReport, _ range: TimeSpan) -> Line? {
        guard stat.hasAnyActivity else { return nil }
        return Line(id: "doubaowork", name: "Doubao Work", sessions: stat.periods.get(range).sessionCount,
                    extra: stat.quotaSnapshot?.oneLiner, activityLabel: DoubaoWorkReport.sessionCaption(for: range),
                    sourceCaption: stat.provenanceText)
    }

    private static func qoderDesktopLine(_ r: QoderIdeSpan) -> Line {
        // 「命中率」那一格放的是上下文占用 ctx。
        Line(id: "qoder", name: "Qoder Desktop", tokens: r.inputTokens + r.cachedTokens + r.outputTokens, sessions: r.sessionCount,
             calls: r.callCount, input: r.inputTokens, output: r.outputTokens, cacheRead: r.cachedTokens, hit: positive(r.contextFill))
    }

    private static func qoderWorkLine(_ r: QoderSpan) -> Line {
        Line(id: "qoderwork", name: "QoderWork", tokens: r.inputTokens + r.outputTokens, sessions: r.sessionCount, calls: r.callCount,
             input: r.inputTokens, output: r.outputTokens)
    }

    private static func qoderCliLine(id: String, name: String, _ r: QoderSpan) -> Line {
        Line(id: id, name: name, tokens: r.totalTokens, sessions: r.sessionCount, calls: r.callCount,
             input: r.inputTokens, output: r.outputTokens, cacheRead: r.cacheReadTokens, cacheWrite: r.cacheWriteTokens, hit: positive(r.cacheHitRate),
             extra: r.creditPoints > 0 ? "\(Fmt.credits(r.creditPoints)) Credits" : nil)
    }

    private static func hermesLine(_ r: HermesSpan) -> Line {
        Line(id: "hermes", name: "Hermes", cost: r.costUSD, tokens: r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens + r.reasoningTokens,
             sessions: r.sessionCount, input: r.inputTokens, output: r.outputTokens, cacheRead: r.cacheReadTokens, cacheWrite: r.cacheWriteTokens,
             reason: positive(r.reasoningTokens), hit: positive(r.cacheHitRate))
    }

    private static func openClawLine(_ r: OpenClawSpan) -> Line {
        Line(id: "openclaw", name: "OpenClaw", cost: r.costUSD, tokens: r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens + r.reasoningTokens,
             sessions: r.sessionCount, calls: positive(r.taskCount), input: r.inputTokens, output: r.outputTokens,
             cacheRead: r.cacheReadTokens, cacheWrite: r.cacheWriteTokens, reason: positive(r.reasoningTokens), hit: positive(r.cacheHitRate))
    }

    /// 普通 token 类工具的取舍：成本带不带、积分写不写、推理是不是已经算在输出里。
    private struct TokenPolicy {
        var cost = true
        var credits = false
        var reasonInsideOutput = false
        static let standard = TokenPolicy()
    }

    private static func tokenLine(id: String, name: String, _ r: TokenUsageSpan, _ policy: TokenPolicy) -> Line {
        let total = r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens + (policy.reasonInsideOutput ? 0 : r.reasoningTokens)
        return Line(id: id, name: name,
                    cost_cny: policy.cost ? r.costYuan : nil, cost: policy.cost ? r.costUSD : nil,
                    tokens: total, sessions: r.sessionCount,
                    input: r.inputTokens, output: r.outputTokens, cacheRead: r.cacheReadTokens, cacheWrite: r.cacheWriteTokens,
                    reason: positive(r.reasoningTokens), hit: positive(r.cacheHitRate),
                    extra: policy.credits && r.creditPoints > 0 ? "\(Fmt.credits(r.creditPoints)) Credits" : nil)
    }

    /// Copilot 只知道输出：输入、缓存、成本、命中率都不写，标「仅输出」；什么都没有时整行不出现。
    private static func copilotLine(_ r: TokenUsageSpan) -> Line? {
        let total = r.outputTokens + r.reasoningTokens
        guard total != 0 || r.sessionCount != 0 || r.creditPoints != 0 else { return nil }
        let premium = r.creditPoints > 0 ? " · \(Fmt.credits(r.creditPoints)) Premium Requests" : ""
        return Line(id: "copilot", name: "GitHub Copilot", tokens: total, sessions: r.sessionCount,
                    output: r.outputTokens, reason: positive(r.reasoningTokens), extra: L("仅输出") + premium)
    }
}
