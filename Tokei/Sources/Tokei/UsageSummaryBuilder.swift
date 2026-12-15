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
        var cost_cny: Double? = nil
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
        var activityLabel: String? = nil
        var sourceCaption: String? = nil

        /// 什么都没有的行不出现。注意人民币成本不算「有」——只有它的行同样不出现。
        var isEmpty: Bool {
            guard activityLabel == nil, (extra ?? "").isEmpty else { return false }
            let breakdown = [input, output, cacheRead, cacheWrite, reason].reduce(0) { $0 + ($1 ?? 0) }
            return (tokens ?? 0) <= 0 && (sessions ?? 0) <= 0 && (calls ?? 0) <= 0
                && (cost ?? 0) <= 0 && breakdown <= 0
        }
    }

    struct Totals: Equatable {
        var cost_cny: Double = 0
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

    static func text(usage: Usage, range: RangeKey, visibility: UsageToolVisibility,
                     updated: String? = nil) -> String {
        let lines = toolLines(usage: usage, range: range, visibility: visibility)
        var rows = [L("Tokei 用量 · %@", range.label)]
        if lines.isEmpty {
            rows.append(L("（当前范围无可复制的用量）"))
        } else {
            rows += lines.map(describe)
            rows += totalRows(totals(for: lines))
        }
        if let stamp = formatUpdatedLine(updated) { rows.append(stamp) }
        return rows.joined(separator: "\n")
    }

    /// 合计一行、明细一行；各项为正才写，整行没内容就不写。
    private static func totalRows(_ t: Totals) -> [String] {
        var headline: [String] = []
        if t.cost > 0 || t.cost_cny > 0 { headline.append(nativeMoney(t.cost, t.cost_cny)) }
        if t.tokens > 0 { headline.append("\(Fmt.human(t.tokens)) tok") }
        if t.sessions > 0 { headline.append(L("%@ 会话", t.sessions)) }
        if t.tools > 0 { headline.append(L("%@ 工具", t.tools)) }

        let breakdown: [(Int, String)] = [
            (t.input, "输入 %@"), (t.output, "输出 %@"), (t.cacheRead, "缓存读 %@"), // l10n-ignore
            (t.cacheWrite, "缓存写 %@"), (t.reason, "推理 %@"), // l10n-ignore
        ]
        var detail = breakdown.filter { $0.0 > 0 }.map { L($0.1, Fmt.human($0.0)) }
        if t.calls > 0 { detail.append(L("调用 %@", t.calls)) }

        var rows: [String] = []
        if !headline.isEmpty { rows.append(L("合计  %@", headline.joined(separator: " · "))) }
        if !detail.isEmpty { rows.append(detail.joined(separator: " · ")) }
        return rows
    }

    private static func describe(_ line: Line) -> String {
        if let label = line.activityLabel {
            let parts = ["\(Fmt.human(line.sessions ?? 0)) \(label)"] + [line.sourceCaption].compactMap { $0 }
            return "\(line.name)  " + parts.joined(separator: " · ")
        }
        var parts: [String] = []
        if (line.cost ?? 0) > 0 || (line.cost_cny ?? 0) > 0 { parts.append(nativeMoney(line.cost ?? 0, line.cost_cny)) }
        if let tokens = line.tokens, tokens > 0 { parts.append("\(Fmt.human(tokens)) tok") }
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

    static func line(forToolID id: String, usage: Usage, range: RangeKey,
                     visibility: UsageToolVisibility) -> Line? {
        toolLines(usage: usage, range: range, visibility: visibility).first { $0.id == id }
    }

    static func toolLines(usage: Usage, range: RangeKey, visibility: UsageToolVisibility) -> [Line] {
        catalog.flatMap { entry -> [Line] in
            guard visibility[keyPath: entry.shown] else { return [] }
            return entry.lines(usage, range).filter { !$0.isEmpty }
        }
    }

    /// 一个工具在汇总里的位置、开关和取数方式。顺序就是输出顺序。
    private struct Entry {
        let shown: KeyPath<UsageToolVisibility, Bool>
        let lines: (Usage, RangeKey) -> [Line]
    }

    private static func one(_ shown: KeyPath<UsageToolVisibility, Bool>,
                            _ make: @escaping (Usage, RangeKey) -> Line?) -> Entry {
        Entry(shown: shown) { usage, range in make(usage, range).map { [$0] } ?? [] }
    }

    /// 普通 token 类工具：只差 id、名字和取哪份数据。
    private static func plain(_ shown: KeyPath<UsageToolVisibility, Bool>, _ id: String, _ name: String,
                              _ policy: TokenPolicy = .standard,
                              _ ranges: @escaping (Usage) -> TokenUsageRanges) -> Entry {
        one(shown) { usage, range in tokenLine(id: id, name: name, ranges(usage).get(range), policy) }
    }

    private static let catalog: [Entry] = [
        one(\.claude) { u, k in claudeLine(u.claude.ranges.get(k)) },
        Entry(shown: \.codex) { u, k in codexLines(u, k) },
        one(\.gemini) { u, k in geminiLine(u.gemini.ranges.get(k)) },
        one(\.cursor) { u, k in u.cursor.usage.map { accountLine(id: "cursor", name: "Cursor", $0.ranges.get(k)) } },
        one(\.zai) { u, k in u.zai.usage.map { accountLine(id: "zai", name: "z.ai", $0.ranges.get(k)) } },
        one(\.grok) { u, k in grokLine(u.grok.ranges.get(k)) },
        one(\.grokBot) { u, k in grokBotLine(u, k) },
        one(\.doubaoWork) { u, k in doubaoWorkLine(u.doubaoWork, k) },
        one(\.qoder) { u, k in qoderDesktopLine(u.qoder.ranges.get(k)) },
        one(\.qoderwork) { u, k in qoderWorkLine(u.qoderwork.ranges.get(k)) },
        one(\.qodercli) { u, k in qoderCliLine(id: "qodercli", name: "Qoder CLI", u.qodercli.ranges.get(k)) },
        one(\.qodercliCN) { u, k in qoderCliLine(id: "qodercli_cn", name: "Qoder CN", u.qodercliCN.ranges.get(k)) },
        one(\.hermes) { u, k in hermesLine(u.hermes.ranges.get(k)) },
        plain(\.zcode, "zcode", "ZCode") { $0.zcode.ranges },
        plain(\.mimocode, "mimocode", "MiMoCode") { $0.mimocode.ranges },
        one(\.openclaw) { u, k in openClawLine(u.openclaw.ranges.get(k)) },
        plain(\.pi, "pi", "Pi") { $0.pi.ranges },
        plain(\.primeAgent, "prime_agent", "Prime Agent") { $0.prime_agent.ranges },
        plain(\.workbuddy, "workbuddy", "WorkBuddy") { $0.workbuddy.ranges },
        plain(\.workbuddyAI, "workbuddy-ai", "WorkBuddy Intl.") { $0.workbuddyAI.ranges },
        plain(\.codebuddy, "codebuddy", "CodeBuddy", TokenPolicy(cost: false, credits: true)) { $0.codebuddy.ranges },
        plain(\.deepseekHarness, "deepseek_harness", "DeepSeek Harness") { $0.deepseekHarness.ranges },
        plain(\.opencode, "opencode", "OpenCode") { $0.opencode.ranges },
        plain(\.qwencode, "qwencode", "Qwen Code") { $0.qwencode.ranges },
        // 卡片刻意不显示 Kimi 的成本，汇总和分享图里也不能凭空冒出一个数。
        plain(\.kimicode, "kimicode", "Kimi Code", TokenPolicy(cost: false)) { $0.kimicode.ranges },
        plain(\.musecode, "musecode", "Muse Code", TokenPolicy(reasonInsideOutput: true)) { $0.musecode.ranges },
        plain(\.cmdcode, "cmdcode", "Command Code") { $0.cmdcode.ranges },
        one(\.copilot) { u, k in copilotLine(u.copilot.ranges.get(k)) },
        plain(\.devin, "devin", "Devin") { $0.devin.ranges },
        plain(\.minimax, "minimax", "MiniMax Code") { $0.minimax.ranges },
    ]

    private static func positive(_ value: Int) -> Int? { value > 0 ? value : nil }
    private static func positive(_ value: Double) -> Double? { value > 0 ? value : nil }

    private static func claudeLine(_ r: ClaudeRange) -> Line {
        Line(id: "claude", name: "Claude Code", cost: r.cost, tokens: r.in + r.out + r.cr + r.cw,
             sessions: r.sessions, input: r.in, output: r.out, cacheRead: r.cr, cacheWrite: r.cw,
             hit: positive(r.hit))
    }

    /// Codex 后面紧跟 Luna Reserve（采集器有 reserve 数据时）。
    private static func codexLines(_ usage: Usage, _ range: RangeKey) -> [Line] {
        func make(_ id: String, _ name: String, _ r: CodexRange) -> Line {
            Line(id: id, name: name, cost: r.cost, tokens: r.tokens, sessions: r.sessions,
                 input: r.in, output: r.out, cacheRead: r.cached,
                 reason: positive(r.reason), hit: positive(r.hit))
        }
        var lines = [make("codex", "Codex", usage.codex.ranges.get(range))]
        if let reserve = usage.codex.reserveRanges?.get(range) {
            lines.append(make("codex_reserve", "Luna Reserve", reserve))
        }
        return lines
    }

    private static func geminiLine(_ r: GeminiRange) -> Line {
        Line(id: "gemini", name: "Gemini", cost: r.cost, tokens: r.in + r.cached + r.out + r.thoughts,
             sessions: r.sessions, input: r.in, output: r.out, cacheRead: r.cached,
             reason: positive(r.thoughts), hit: positive(r.hit))
    }

    /// Cursor、z.ai 这类账号级数据：每一项都是有才写。
    private static func accountLine(id: String, name: String, _ r: TokenUsageRange) -> Line {
        Line(id: id, name: name, cost_cny: (r.cost_cny ?? 0) > 0 ? r.cost_cny : nil, cost: positive(r.cost),
             tokens: positive(r.totalTokens), sessions: positive(r.sessions), calls: positive(r.requests),
             input: r.hasComponents ? r.in : nil, output: r.hasComponents ? r.out : nil,
             cacheRead: positive(r.cr), cacheWrite: positive(r.cw), reason: positive(r.reason),
             hit: positive(r.hit))
    }

    private static func grokLine(_ r: GrokRange) -> Line {
        let itemized = r.usage_available
        return Line(id: "grok", name: "Grok", cost: positive(r.cost),
                    tokens: itemized ? r.in + r.out + r.cr + r.reason : r.tokens,
                    sessions: max(r.sessions, r.usage_sessions), calls: positive(r.usage_calls),
                    input: itemized ? r.in : nil, output: itemized ? r.out : nil, cacheRead: itemized ? r.cr : nil,
                    reason: itemized ? positive(r.reason) : nil, hit: itemized ? positive(r.hit) : nil)
    }

    /// Grok Bot：token、成本来自账号用量；会话、调用先看本机记录，没有再用账号的。
    private static func grokBotLine(_ usage: Usage, _ range: RangeKey) -> Line {
        let local = usage.grokBot.ranges.get(range)
        let account = usage.grokBot.quota.usage?.ranges.get(range) ?? TokenUsageRange()
        return Line(id: "grok-bot", name: "Grok Bot",
                    cost_cny: (account.cost_cny ?? 0) > 0 ? account.cost_cny : nil, cost: positive(account.cost),
                    tokens: positive(account.totalTokens),
                    sessions: positive(local.sessions) ?? positive(account.sessions),
                    calls: positive(account.requests) ?? positive(local.calls) ?? positive(local.turns),
                    input: account.hasComponents ? account.in : nil, output: account.hasComponents ? account.out : nil,
                    cacheRead: positive(account.cr), cacheWrite: positive(account.cw),
                    reason: positive(account.reason), hit: positive(account.hit),
                    extra: local.turns > 0 ? L("%@ 条消息", local.turns) : nil)
    }

    /// Doubao Work 没有 token，只看活动：有活动才出现。
    private static func doubaoWorkLine(_ stat: DoubaoWorkStat, _ range: RangeKey) -> Line? {
        guard stat.hasActivity else { return nil }
        return Line(id: "doubaowork", name: "Doubao Work", sessions: stat.ranges.get(range).sessions,
                    extra: stat.quota?.summary, activityLabel: DoubaoWorkStat.activityLabel(for: range),
                    sourceCaption: stat.displaySourceCaption)
    }

    private static func qoderDesktopLine(_ r: QoderIdeRange) -> Line {
        // 「命中率」那一格放的是上下文占用 ctx。
        Line(id: "qoder", name: "Qoder Desktop", tokens: r.in + r.cached + r.out, sessions: r.sessions,
             calls: r.calls, input: r.in, output: r.out, cacheRead: r.cached, hit: positive(r.ctx))
    }

    private static func qoderWorkLine(_ r: QoderRange) -> Line {
        Line(id: "qoderwork", name: "QoderWork", tokens: r.in + r.out, sessions: r.sessions, calls: r.calls,
             input: r.in, output: r.out)
    }

    private static func qoderCliLine(id: String, name: String, _ r: QoderRange) -> Line {
        Line(id: id, name: name, tokens: r.totalTokens, sessions: r.sessions, calls: r.calls,
             input: r.in, output: r.out, cacheRead: r.cr, cacheWrite: r.cw, hit: positive(r.hit),
             extra: r.credits > 0 ? "\(Fmt.credits(r.credits)) Credits" : nil)
    }

    private static func hermesLine(_ r: HermesRange) -> Line {
        Line(id: "hermes", name: "Hermes", cost: r.cost, tokens: r.in + r.out + r.cr + r.cw + r.reason,
             sessions: r.sessions, input: r.in, output: r.out, cacheRead: r.cr, cacheWrite: r.cw,
             reason: positive(r.reason), hit: positive(r.hit))
    }

    private static func openClawLine(_ r: OpenClawRange) -> Line {
        Line(id: "openclaw", name: "OpenClaw", cost: r.cost, tokens: r.in + r.out + r.cr + r.cw + r.reason,
             sessions: r.sessions, calls: positive(r.tasks), input: r.in, output: r.out,
             cacheRead: r.cr, cacheWrite: r.cw, reason: positive(r.reason), hit: positive(r.hit))
    }

    /// 普通 token 类工具的取舍：成本带不带、积分写不写、推理是不是已经算在输出里。
    private struct TokenPolicy {
        var cost = true
        var credits = false
        var reasonInsideOutput = false
        static let standard = TokenPolicy()
    }

    private static func tokenLine(id: String, name: String, _ r: TokenUsageRange, _ policy: TokenPolicy) -> Line {
        let total = r.in + r.out + r.cr + r.cw + (policy.reasonInsideOutput ? 0 : r.reason)
        return Line(id: id, name: name,
                    cost_cny: policy.cost ? r.cost_cny : nil, cost: policy.cost ? r.cost : nil,
                    tokens: total, sessions: r.sessions,
                    input: r.in, output: r.out, cacheRead: r.cr, cacheWrite: r.cw,
                    reason: positive(r.reason), hit: positive(r.hit),
                    extra: policy.credits && r.credits > 0 ? "\(Fmt.credits(r.credits)) Credits" : nil)
    }

    /// Copilot 只知道输出：输入、缓存、成本、命中率都不写，标「仅输出」；什么都没有时整行不出现。
    private static func copilotLine(_ r: TokenUsageRange) -> Line? {
        let total = r.out + r.reason
        guard total != 0 || r.sessions != 0 || r.credits != 0 else { return nil }
        let premium = r.credits > 0 ? " · \(Fmt.credits(r.credits)) Premium Requests" : ""
        return Line(id: "copilot", name: "GitHub Copilot", tokens: total, sessions: r.sessions,
                    output: r.out, reason: positive(r.reason), extra: L("仅输出") + premium)
    }
}
