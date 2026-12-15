import Foundation

/// 把其他设备的用量并进本机，得到「全部设备」。规则见 docs/app-spec/sync.md 第 5 节：
/// token 类按对齐后的区间逐项相加；额度属于账号，只能整组择优、不能相加。
enum SyncUsageMerge {
    static func combine(local: Usage, peers: [PeerDevice], now: Date) -> Usage {
        var total = local
        for peer in peers {
            absorb(peer, into: &total, now: now)
        }
        return total
    }

    private static func absorb(_ peer: PeerDevice, into total: inout Usage, now: Date) {
        let pairs = SyncPeriods.pairings(peerBounds: peer.rangeBounds, now: now)
        let theirs = peer.usage
        func add<Table: SyncPeriodTable>(_ path: WritableKeyPath<Usage, Table>) where Table.Period: SyncAbsorbing {
            total[keyPath: path].absorb(theirs[keyPath: path], pairs)
        }
        func unionNames(_ path: WritableKeyPath<Usage, String?>) {
            total[keyPath: path] = ModelNameList.union(total[keyPath: path], theirs[keyPath: path])
        }

        // token 与会话：逐区间相加
        add(\.claude.ranges)
        add(\.codex.ranges)
        add(\.gemini.ranges)
        add(\.grok.ranges)
        add(\.grokBot.ranges)
        add(\.doubaoWork.ranges)
        add(\.qoderwork.ranges)
        add(\.qoder.ranges)
        add(\.qodercli.ranges)
        add(\.qodercliCN.ranges)
        add(\.hermes.ranges)
        add(\.openclaw.ranges)
        add(\.opencode.ranges) // 只并会话用量；OpenCode Go 额度属于本机账号
        for path: WritableKeyPath<Usage, TokenUsageRanges> in [
            \.zcode.ranges, \.mimocode.ranges, \.pi.ranges, \.prime_agent.ranges,
            \.workbuddy.ranges, \.workbuddyAI.ranges, \.codebuddy.ranges, \.deepseekHarness.ranges,
            \.qwencode.ranges, \.kimicode.ranges, \.musecode.ranges, \.cmdcode.ranges,
            \.copilot.ranges, \.devin.ranges, \.minimax.ranges,
        ] {
            add(path)
        }
        if let peerReserve = theirs.codex.reserveRanges {
            var reserve = total.codex.reserveRanges ?? .zeroed
            reserve.absorb(peerReserve, pairs)
            total.codex.reserveRanges = reserve
        }

        for path: WritableKeyPath<Usage, String?> in [
            \.grok.model, \.qoderwork.model, \.qoder.model, \.qodercli.model, \.qodercliCN.model,
        ] {
            unionNames(path)
        }

        if let stamp = theirs.doubaoWork.updated, stamp > (total.doubaoWork.updated ?? 0) {
            total.doubaoWork.updated = stamp
            total.doubaoWork.source = theirs.doubaoWork.source
        }

        // 额度：整组择优
        let theirClaude = ClaudeQuotaGroup.recomputingStaleness(theirs.claude, now: now)
        if ClaudeQuotaGroup.prefers(theirClaude, over: total.claude) {
            ClaudeQuotaGroup.copy(from: theirClaude, to: &total.claude)
        }
        if ProviderQuotaChoice.prefers(theirs.grokBot.quota, over: total.grokBot.quota, now: now) {
            total.grokBot.quota = theirs.grokBot.quota
        }
        if ProviderQuotaChoice.prefers(theirs.antigravity, over: total.antigravity, now: now) {
            total.antigravity = theirs.antigravity
        }
    }
}

// MARK: - 额度择优

/// Claude 额度：q5 / q7 / qf 及其 reset、stale，加 q_updated，10 个字段是一组，只能整组来自同一个来源。
enum ClaudeQuotaGroup {
    static func hasReading(_ c: ClaudeStat) -> Bool {
        c.q5 != nil || c.q7 != nil || c.qf != nil
    }

    static func anyStale(_ c: ClaudeStat) -> Bool {
        [c.q5_stale, c.q7_stale, c.qf_stale].contains(true)
    }

    /// 快照里的过期标记是写入时算的，快照可能已放了几小时，所以按「现在」重算：
    /// 有值的窗口，数据超过 TTL、时间戳缺失或超前、或 reset 已过，都算过期；没值的窗口不算过期。
    static func recomputingStaleness(_ c: ClaudeStat, now: Date) -> ClaudeStat {
        let seconds = Int(now.timeIntervalSince1970)
        func stale(_ value: Double?, _ reset: Int?) -> Bool {
            value != nil && QuotaPolicy.isWindowStale(updated: c.q_updated, reset: reset, now: seconds)
        }
        var out = c
        out.q5_stale = stale(c.q5, c.q5_reset)
        out.q7_stale = stale(c.q7, c.q7_reset)
        out.qf_stale = stale(c.qf, c.qf_reset)
        return out
    }

    /// 候选有读数、且比现有的新（或一样新但现有的过期而候选没过期）才换。
    static func prefers(_ candidate: ClaudeStat, over current: ClaudeStat) -> Bool {
        guard hasReading(candidate) else { return false }
        guard hasReading(current) else { return true }
        let theirs = candidate.q_updated ?? 0, ours = current.q_updated ?? 0
        if theirs != ours { return theirs > ours }
        return anyStale(current) && !anyStale(candidate)
    }

    static func copy(from source: ClaudeStat, to target: inout ClaudeStat) {
        (target.q5, target.q5_reset, target.q5_stale) = (source.q5, source.q5_reset, source.q5_stale)
        (target.q7, target.q7_reset, target.q7_stale) = (source.q7, source.q7_reset, source.q7_stale)
        (target.qf, target.qf_reset, target.qf_stale) = (source.qf, source.qf_reset, source.qf_stale)
        target.q_updated = source.q_updated
    }
}

/// Grok Bot、Antigravity 这类统一格式的额度。
enum ProviderQuotaChoice {
    static func hasData(_ q: ProviderQuotaStat) -> Bool {
        q.available || q.usage != nil || !q.windows.isEmpty || !q.details.isEmpty
    }

    /// 有一个窗口读数已知、有百分比、还没到 reset 的额度，才算「当前有额度」。
    static func hasLiveReading(_ q: ProviderQuotaStat, now: Int) -> Bool {
        q.available && q.windows.contains { window in
            window.usage_known && window.used_pct != nil && (window.reset.map { $0 > now } ?? true)
        }
    }

    static func prefers(_ candidate: ProviderQuotaStat, over current: ProviderQuotaStat, now: Date) -> Bool {
        guard hasData(candidate) else { return false }
        guard hasData(current) else { return true }
        let seconds = Int(now.timeIntervalSince1970)
        let theirLive = hasLiveReading(candidate, now: seconds)
        // 更新的快照可能只带了活动统计、没有额度读数：有当前读数的一方优先。
        if theirLive != hasLiveReading(current, now: seconds) { return theirLive }
        let theirs = candidate.updated ?? 0, ours = current.updated ?? 0
        if theirs != ours { return theirs > ours }
        return current.stale && !candidate.stale
    }
}

// MARK: - 模型名列表

/// grok / qoder 系列的 `model` 字段是逗号分隔的名字列表。
enum ModelNameList {
    static func union(_ first: String?, _ second: String?) -> String? {
        var seen: [String] = []
        for list in [first, second].compactMap({ $0 }) {
            for raw in list.split(separator: ",") {
                let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty, !seen.contains(name) { seen.append(name) }
            }
        }
        return seen.isEmpty ? nil : seen.joined(separator: ", ")
    }
}

// MARK: - 区间表与逐项相加

/// 按 RangeKey 存取各区间的表（各工具的 XxxRanges）。
protocol SyncPeriodTable {
    associatedtype Period
    func get(_ k: RangeKey) -> Period
    mutating func set(_ k: RangeKey, _ v: Period)
}

/// 能把另一台设备同一区间的数并进来的区间。
protocol SyncAbsorbing {
    mutating func absorb(_ other: Self)
}

extension SyncPeriodTable where Period: SyncAbsorbing {
    /// 按对齐关系把对端的区间并进本表。
    mutating func absorb(_ peer: Self, _ pairs: [SyncPeriods.Pairing]) {
        for pair in pairs {
            var mine = get(pair.local)
            mine.absorb(peer.get(pair.peer))
            set(pair.local, mine)
        }
    }
}

extension ClaudeRanges: SyncPeriodTable {}
extension CodexRanges: SyncPeriodTable {}
extension GeminiRanges: SyncPeriodTable {}
extension GrokRanges: SyncPeriodTable {}
extension QoderRanges: SyncPeriodTable {}
extension QoderIdeRanges: SyncPeriodTable {}
extension HermesRanges: SyncPeriodTable {}
extension OpenClawRanges: SyncPeriodTable {}
extension TokenUsageRanges: SyncPeriodTable {}
extension DoubaoWorkRanges: SyncPeriodTable {}

extension CodexRanges {
    static var zeroed: CodexRanges {
        let zero = CodexRange()
        return CodexRanges(today: zero, yesterday: zero, week: zero, last_week: zero,
                           month: zero, year: zero, all: zero)
    }
}

/// 缓存命中率（百分比）：缓存读 ÷（缓存读 + 其余输入）。分母为 0 时为 0。
private func cachePercent(_ cached: Int, of others: Int...) -> Double {
    let whole = cached + others.reduce(0, +)
    return whole > 0 ? Double(cached) / Double(whole) * 100 : 0
}

/// 可缺省计数相加：缺的当 0，结果总有值。
private func sumOptional(_ a: Int?, _ b: Int?) -> Int? {
    max(0, (a ?? 0) + (b ?? 0))
}

/// 按权重平均（整数，向下取整）；总权重为 0 时为 0。
private func weighted(_ a: Int?, _ wa: Int, _ b: Int?, _ wb: Int) -> Int? {
    let weight = wa + wb
    return weight > 0 ? ((a ?? 0) * wa + (b ?? 0) * wb) / weight : 0
}

private func weighted(_ a: Double, _ wa: Int, _ b: Double, _ wb: Int) -> Double {
    let weight = wa + wb
    return weight > 0 ? (a * Double(wa) + b * Double(wb)) / Double(weight) : 0
}

extension ClaudeRange: SyncAbsorbing {
    mutating func absorb(_ o: ClaudeRange) {
        self.in += o.in; out += o.out; cr += o.cr; cw += o.cw
        cost += o.cost; sessions += o.sessions
        hit = cachePercent(cr, of: self.in, cw)
        models = ModelRows.merge(models, o.models)
        perf = PerfStat.merged(perf, o.perf)
    }
}

extension CodexRange: SyncAbsorbing {
    mutating func absorb(_ o: CodexRange) {
        self.in += o.in; out += o.out; cached += o.cached; reason += o.reason
        cost += o.cost; sessions += o.sessions
        hit = cachePercent(cached, of: self.in)
        models = ModelRows.merge(models, o.models)
        perf = PerfStat.merged(perf, o.perf)
    }
}

extension GeminiRange: SyncAbsorbing {
    mutating func absorb(_ o: GeminiRange) {
        self.in += o.in; out += o.out; cached += o.cached; thoughts += o.thoughts
        cost += o.cost; sessions += o.sessions
        hit = cachePercent(cached, of: self.in)
        models = ModelRows.merge(models, o.models)
        perf = PerfStat.merged(perf, o.perf)
    }
}

extension GrokRange: SyncAbsorbing {
    mutating func absorb(_ o: GrokRange) {
        // 延迟按各自的轮次（没有就按会话）加权，权重取合并前的值。
        let myWeight = max(turns ?? 0, sessions), theirWeight = max(o.turns ?? 0, o.sessions)
        self.in += o.in; out += o.out; cr += o.cr; cw += o.cw; reason += o.reason
        cost += o.cost
        usage_available = usage_available || o.usage_available
        usage_calls += o.usage_calls; usage_sessions += o.usage_sessions
        // 有真实用量时总量按分项重算；只有估算值时直接相加。
        tokens = usage_available ? self.in + out + cr + cw + reason : tokens + o.tokens
        hit = cachePercent(cr, of: self.in, cw)
        models = ModelRows.merge(models, o.models)
        sessions += o.sessions
        turns = sumOptional(turns, o.turns)
        tools = sumOptional(tools, o.tools)
        duration = sumOptional(duration, o.duration)
        ctx_used = sumOptional(ctx_used, o.ctx_used)
        ctx_window = sumOptional(ctx_window, o.ctx_window)
        errors = sumOptional(errors, o.errors)
        cancellations = sumOptional(cancellations, o.cancellations)
        ttft = weighted(ttft, myWeight, o.ttft, theirWeight)
        response = weighted(response, myWeight, o.response, theirWeight)
        let window = ctx_window ?? 0
        ctx = window > 0 ? Double(ctx_used ?? 0) / Double(window) * 100 : 0
        perf = PerfStat.merged(perf, o.perf)
    }
}

extension QoderRange: SyncAbsorbing {
    mutating func absorb(_ o: QoderRange) {
        ctx = weighted(ctx, sessions, o.ctx, o.sessions)
        self.in += o.in; out += o.out; cr += o.cr; cw += o.cw
        credits += o.credits; usage_calls += o.usage_calls
        usage_available = usage_available || o.usage_available
        sessions += o.sessions; calls += o.calls; sub_agents += o.sub_agents
        turns += o.turns; duration += o.duration; tools += o.tools; est += o.est
        hit = cachePercent(cr, of: self.in, cw)
        models = ModelRows.merge(models, o.models)
        perf = PerfStat.merged(perf, o.perf)
    }
}

extension QoderIdeRange: SyncAbsorbing {
    mutating func absorb(_ o: QoderIdeRange) {
        ctx = weighted(ctx, sessions, o.ctx, o.sessions)
        self.in += o.in; out += o.out; cached += o.cached
        sessions += o.sessions; sub_agents += o.sub_agents; calls += o.calls
        messages += o.messages; duration += o.duration
    }
}

extension HermesRange: SyncAbsorbing {
    mutating func absorb(_ o: HermesRange) {
        self.in += o.in; out += o.out; cr += o.cr; cw += o.cw; reason += o.reason
        cost += o.cost; sessions += o.sessions
        hit = cachePercent(cr, of: self.in, cw)
        models = ModelRows.merge(models, o.models)
        perf = PerfStat.merged(perf, o.perf)
    }
}

extension OpenClawRange: SyncAbsorbing {
    mutating func absorb(_ o: OpenClawRange) {
        tasks += o.tasks; completed += o.completed; failed += o.failed
        self.in += o.in; out += o.out; cr += o.cr; cw += o.cw; reason += o.reason
        cost += o.cost; sessions += o.sessions
        hit = cachePercent(cr, of: self.in, cw)
        models = ModelRows.merge(models, o.models)
        perf = PerfStat.merged(perf, o.perf)
    }
}

extension TokenUsageRange: SyncAbsorbing {
    /// 注意：`tokens`、`requests` 不相加（沿用现有行为，见规格第 5.1 节）。
    mutating func absorb(_ o: TokenUsageRange) {
        self.in += o.in; out += o.out; cr += o.cr; cw += o.cw; reason += o.reason
        cost += o.cost; credits += o.credits; sessions += o.sessions
        cost_cny = (cost_cny ?? 0) + (o.cost_cny ?? 0)
        hit = cachePercent(cr, of: self.in, cw)
        models = ModelRows.merge(models, o.models)
        perf = PerfStat.merged(perf, o.perf)
    }
}

extension DoubaoWorkRange: SyncAbsorbing {
    mutating func absorb(_ o: DoubaoWorkRange) {
        self = merged(with: o)
    }
}

// MARK: - 模型行

/// 各区间的模型明细：同一模型的行相加，新模型追加，最后按费用从高到低排。
enum ModelRows {
    static func merge(_ mine: [ClaudeModelStat], _ theirs: [ClaudeModelStat]) -> [ClaudeModelStat] {
        combine(mine, theirs, sameModel: { $0.name == $1.name }) { row, o in
            row.in += o.in; row.out += o.out; row.cr += o.cr; row.cw += o.cw; row.cost += o.cost
            // 联网搜索 / 抓取次数是新字段，老快照没有：有值的一边才计入。
            if let n = o.web_searches { row.web_searches = (row.web_searches ?? 0) + n }
            if let n = o.web_fetches { row.web_fetches = (row.web_fetches ?? 0) + n }
        }
    }

    static func merge(_ mine: [GeminiModelStat], _ theirs: [GeminiModelStat]) -> [GeminiModelStat] {
        combine(mine, theirs, sameModel: { $0.name == $1.name }) { row, o in
            row.in += o.in; row.out += o.out; row.cached += o.cached
            row.thoughts += o.thoughts; row.cost += o.cost
        }
    }

    static func merge(_ mine: [TokenModelStat], _ theirs: [TokenModelStat]) -> [TokenModelStat] {
        // 有 model_id 的按 id 对齐；没有的只和同样没有 id、名字相同的行对齐。
        let sameModel: (TokenModelStat, TokenModelStat) -> Bool = { row, o in
            o.modelId.map { row.modelId == $0 } ?? (row.modelId == nil && row.name == o.name)
        }
        return combine(mine, theirs, sameModel: sameModel) { row, o in
            row.in += o.in; row.out += o.out; row.cr += o.cr; row.cw += o.cw; row.reason += o.reason
            row.cost += o.cost; row.credits += o.credits
            row.cost_cny = (row.cost_cny ?? 0) + (o.cost_cny ?? 0)
            // 本机这行没带单价（旧版采集器）而对端带了：整组用对端的，免得合并后单价消失。
            if row.pin == 0, row.pout == 0, o.pin > 0 || o.pout > 0 {
                (row.pin, row.pout, row.pcr, row.pref) = (o.pin, o.pout, o.pcr, o.pref)
            }
            let unknown = "未知" // l10n-ignore
            if row.name == unknown, o.name != unknown { row.name = o.name }
        }
    }

    private static func combine<Row>(_ mine: [Row], _ theirs: [Row],
                                     sameModel: (Row, Row) -> Bool,
                                     add: (inout Row, Row) -> Void) -> [Row] where Row: CostRanked {
        var rows = mine
        for incoming in theirs {
            if let at = rows.firstIndex(where: { sameModel($0, incoming) }) {
                add(&rows[at], incoming)
            } else {
                rows.append(incoming)
            }
        }
        rows.sort { $0.cost > $1.cost }
        return rows
    }
}

/// 有费用、可按费用排序的模型行。
protocol CostRanked { var cost: Double { get } }
extension ClaudeModelStat: CostRanked {}
extension GeminiModelStat: CostRanked {}
extension TokenModelStat: CostRanked {}
