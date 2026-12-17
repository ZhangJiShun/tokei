import Foundation

/// 把其他设备的用量并进本机，得到「全部设备」。规则见 docs/app-spec/sync.md 第 5 节：
/// token 类按对齐后的区间逐项相加；额度属于账号，只能整组择优、不能相加。
enum SyncUsageMerge {
    static func combine(local: UsageSnapshot, peers: [PeerDevice], now: Date) -> UsageSnapshot {
        var total = local
        for peer in peers {
            absorb(peer, into: &total, now: now)
        }
        return total
    }

    private static func absorb(_ peer: PeerDevice, into total: inout UsageSnapshot, now: Date) {
        let pairs = SyncPeriods.pairings(peerBounds: peer.rangeBounds, now: now)
        let theirs = peer.usage
        func add<Table: SyncPeriodTable>(_ path: WritableKeyPath<UsageSnapshot, Table>) where Table.Period: SyncAbsorbing {
            total[keyPath: path].absorb(theirs[keyPath: path], pairs)
        }
        func unionNames(_ path: WritableKeyPath<UsageSnapshot, String?>) {
            total[keyPath: path] = ModelNameList.union(total[keyPath: path], theirs[keyPath: path])
        }

        // token 与会话：逐区间相加
        add(\.claudeStat.periods)
        add(\.codexStat.periods)
        add(\.geminiStat.periods)
        add(\.grokStat.periods)
        add(\.grokBotStat.periods)
        add(\.doubaoWorkStat.periods)
        add(\.qoderworkStat.periods)
        add(\.qoderStat.periods)
        add(\.qodercliStat.periods)
        add(\.qodercliCNStat.periods)
        add(\.hermesStat.periods)
        add(\.openclawStat.periods)
        add(\.opencodeStat.periods) // 只并会话用量；OpenCode Go 额度属于本机账号
        for path: WritableKeyPath<UsageSnapshot, TokenUsageSpans> in [
            \.zcodeStat.periods, \.mimocodeStat.periods, \.piStat.periods, \.primeAgentStat.periods,
            \.workbuddyStat.periods, \.workbuddyAIStat.periods, \.codebuddyStat.periods, \.deepseekHarnessStat.periods,
            \.qwencodeStat.periods, \.kimicodeStat.periods, \.musecodeStat.periods, \.cmdcodeStat.periods,
            \.copilotStat.periods, \.devinStat.periods, \.minimaxStat.periods,
        ] {
            add(path)
        }
        if let peerReserve = theirs.codexStat.reservePeriods {
            var reserve = total.codexStat.reservePeriods ?? .zeroed
            reserve.absorb(peerReserve, pairs)
            total.codexStat.reservePeriods = reserve
        }

        for path: WritableKeyPath<UsageSnapshot, String?> in [
            \.grokStat.activeModel, \.qoderworkStat.activeModel, \.qoderStat.activeModel, \.qodercliStat.activeModel, \.qodercliCNStat.activeModel,
        ] {
            unionNames(path)
        }

        if let stamp = theirs.doubaoWorkStat.updatedEpoch, stamp > (total.doubaoWorkStat.updatedEpoch ?? 0) {
            total.doubaoWorkStat.updatedEpoch = stamp
            total.doubaoWorkStat.dataSource = theirs.doubaoWorkStat.dataSource
        }

        // 额度：整组择优
        let theirClaude = ClaudeQuotaGroup.recomputingStaleness(theirs.claudeStat, now: now)
        if ClaudeQuotaGroup.prefers(theirClaude, over: total.claudeStat) {
            ClaudeQuotaGroup.copy(from: theirClaude, to: &total.claudeStat)
        }
        if ProviderQuotaChoice.prefers(theirs.grokBotStat.quotaSnapshot, over: total.grokBotStat.quotaSnapshot, now: now) {
            total.grokBotStat.quotaSnapshot = theirs.grokBotStat.quotaSnapshot
        }
        if ProviderQuotaChoice.prefers(theirs.antigravityStat, over: total.antigravityStat, now: now) {
            total.antigravityStat = theirs.antigravityStat
        }
    }
}

// MARK: - 额度择优

/// Claude 额度：q5 / q7 / qf 及其 reset、stale，加 q_updated，10 个字段是一组，只能整组来自同一个来源。
enum ClaudeQuotaGroup {
    static func hasReading(_ c: ClaudeReport) -> Bool {
        c.fiveHourPct != nil || c.weekPct != nil || c.fableWeekPct != nil
    }

    static func anyStale(_ c: ClaudeReport) -> Bool {
        [c.fiveHourStale, c.weekStale, c.fableWeekStale].contains(true)
    }

    /// 快照里的过期标记是写入时算的，快照可能已放了几小时，所以按「现在」重算：
    /// 有值的窗口，数据超过 TTL、时间戳缺失或超前、或 reset 已过，都算过期；没值的窗口不算过期。
    static func recomputingStaleness(_ c: ClaudeReport, now: Date) -> ClaudeReport {
        let seconds = Int(now.timeIntervalSince1970)
        func stale(_ value: Double?, _ reset: Int?) -> Bool {
            value != nil && QuotaPolicy.isWindowStale(updated: c.quotaUpdatedAt, reset: reset, now: seconds)
        }
        var out = c
        out.fiveHourStale = stale(c.fiveHourPct, c.fiveHourResetAt)
        out.weekStale = stale(c.weekPct, c.weekResetAt)
        out.fableWeekStale = stale(c.fableWeekPct, c.fableWeekResetAt)
        return out
    }

    /// 候选有读数、且比现有的新（或一样新但现有的过期而候选没过期）才换。
    static func prefers(_ candidate: ClaudeReport, over current: ClaudeReport) -> Bool {
        guard hasReading(candidate) else { return false }
        guard hasReading(current) else { return true }
        let theirs = candidate.quotaUpdatedAt ?? 0, ours = current.quotaUpdatedAt ?? 0
        if theirs != ours { return theirs > ours }
        return anyStale(current) && !anyStale(candidate)
    }

    static func copy(from source: ClaudeReport, to target: inout ClaudeReport) {
        (target.fiveHourPct, target.fiveHourResetAt, target.fiveHourStale) = (source.fiveHourPct, source.fiveHourResetAt, source.fiveHourStale)
        (target.weekPct, target.weekResetAt, target.weekStale) = (source.weekPct, source.weekResetAt, source.weekStale)
        (target.fableWeekPct, target.fableWeekResetAt, target.fableWeekStale) = (source.fableWeekPct, source.fableWeekResetAt, source.fableWeekStale)
        target.quotaUpdatedAt = source.quotaUpdatedAt
    }
}

/// Grok Bot、Antigravity 这类统一格式的额度。
enum ProviderQuotaChoice {
    static func hasData(_ q: ProviderQuotaReport) -> Bool {
        q.isAvailable || q.usageStats != nil || !q.quotaWindows.isEmpty || !q.detailRows.isEmpty
    }

    /// 有一个窗口读数已知、有百分比、还没到 reset 的额度，才算「当前有额度」。
    static func hasLiveReading(_ q: ProviderQuotaReport, now: Int) -> Bool {
        q.isAvailable && q.quotaWindows.contains { window in
            window.usageKnown && window.usedShare != nil && (window.resetEpoch.map { $0 > now } ?? true)
        }
    }

    static func prefers(_ candidate: ProviderQuotaReport, over current: ProviderQuotaReport, now: Date) -> Bool {
        guard hasData(candidate) else { return false }
        guard hasData(current) else { return true }
        let seconds = Int(now.timeIntervalSince1970)
        let theirLive = hasLiveReading(candidate, now: seconds)
        // 更新的快照可能只带了活动统计、没有额度读数：有当前读数的一方优先。
        if theirLive != hasLiveReading(current, now: seconds) { return theirLive }
        let theirs = candidate.updatedEpoch ?? 0, ours = current.updatedEpoch ?? 0
        if theirs != ours { return theirs > ours }
        return current.staleFlag && !candidate.staleFlag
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

/// 按 RangeKey 存取各区间的表（各工具的 XxxRanges，即 `PeriodTable`）。
protocol SyncPeriodTable {
    associatedtype Period
    func get(_ k: TimeSpan) -> Period
    mutating func set(_ k: TimeSpan, _ v: Period)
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

extension SpanTable: SyncPeriodTable {}

extension CodexSpans {
    static var zeroed: CodexSpans {
        let zero = CodexSpan()
        return CodexSpans(today: zero, yesterday: zero, week: zero, previousWeek: zero,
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

extension ClaudeSpan: SyncAbsorbing {
    mutating func absorb(_ o: ClaudeSpan) {
        self.inputTokens += o.inputTokens; outputTokens += o.outputTokens; cacheReadTokens += o.cacheReadTokens; cacheWriteTokens += o.cacheWriteTokens
        costUSD += o.costUSD; sessionCount += o.sessionCount
        cacheHitRate = cachePercent(cacheReadTokens, of: self.inputTokens, cacheWriteTokens)
        modelRows = ModelRows.merge(modelRows, o.modelRows)
        speed = SpeedReading.merged(speed, o.speed)
    }
}

extension CodexSpan: SyncAbsorbing {
    mutating func absorb(_ o: CodexSpan) {
        self.inputTokens += o.inputTokens; outputTokens += o.outputTokens; cachedTokens += o.cachedTokens; reasoningTokens += o.reasoningTokens
        costUSD += o.costUSD; sessionCount += o.sessionCount
        cacheHitRate = cachePercent(cachedTokens, of: self.inputTokens)
        modelRows = ModelRows.merge(modelRows, o.modelRows)
        speed = SpeedReading.merged(speed, o.speed)
    }
}

extension GeminiSpan: SyncAbsorbing {
    mutating func absorb(_ o: GeminiSpan) {
        self.inputTokens += o.inputTokens; outputTokens += o.outputTokens; cachedTokens += o.cachedTokens; thoughtTokens += o.thoughtTokens
        costUSD += o.costUSD; sessionCount += o.sessionCount
        cacheHitRate = cachePercent(cachedTokens, of: self.inputTokens)
        modelRows = ModelRows.merge(modelRows, o.modelRows)
        speed = SpeedReading.merged(speed, o.speed)
    }
}

extension GrokSpan: SyncAbsorbing {
    mutating func absorb(_ o: GrokSpan) {
        // 延迟按各自的轮次（没有就按会话）加权，权重取合并前的值。
        let myWeight = max(turnCount ?? 0, sessionCount), theirWeight = max(o.turnCount ?? 0, o.sessionCount)
        self.inputTokens += o.inputTokens; outputTokens += o.outputTokens; cacheReadTokens += o.cacheReadTokens; cacheWriteTokens += o.cacheWriteTokens; reasoningTokens += o.reasoningTokens
        costUSD += o.costUSD
        hasUsageDetail = hasUsageDetail || o.hasUsageDetail
        usageCallCount += o.usageCallCount; usageSessionCount += o.usageSessionCount
        // 有真实用量时总量按分项重算；只有估算值时直接相加。
        tokensReported = hasUsageDetail ? self.inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens + reasoningTokens : tokensReported + o.tokensReported
        cacheHitRate = cachePercent(cacheReadTokens, of: self.inputTokens, cacheWriteTokens)
        modelRows = ModelRows.merge(modelRows, o.modelRows)
        sessionCount += o.sessionCount
        turnCount = sumOptional(turnCount, o.turnCount)
        toolCallCount = sumOptional(toolCallCount, o.toolCallCount)
        durationMs = sumOptional(durationMs, o.durationMs)
        contextUsedTokens = sumOptional(contextUsedTokens, o.contextUsedTokens)
        contextWindowTokens = sumOptional(contextWindowTokens, o.contextWindowTokens)
        errorCount = sumOptional(errorCount, o.errorCount)
        cancelCount = sumOptional(cancelCount, o.cancelCount)
        firstTokenLatency = weighted(firstTokenLatency, myWeight, o.firstTokenLatency, theirWeight)
        responseLatency = weighted(responseLatency, myWeight, o.responseLatency, theirWeight)
        let window = contextWindowTokens ?? 0
        contextFill = window > 0 ? Double(contextUsedTokens ?? 0) / Double(window) * 100 : 0
        speed = SpeedReading.merged(speed, o.speed)
    }
}

extension QoderSpan: SyncAbsorbing {
    mutating func absorb(_ o: QoderSpan) {
        contextFill = weighted(contextFill, sessionCount, o.contextFill, o.sessionCount)
        self.inputTokens += o.inputTokens; outputTokens += o.outputTokens; cacheReadTokens += o.cacheReadTokens; cacheWriteTokens += o.cacheWriteTokens
        creditPoints += o.creditPoints; usageCallCount += o.usageCallCount
        hasUsageDetail = hasUsageDetail || o.hasUsageDetail
        sessionCount += o.sessionCount; callCount += o.callCount; subAgentCount += o.subAgentCount
        turnCount += o.turnCount; durationMs += o.durationMs; toolCallCount += o.toolCallCount; estimatedCount += o.estimatedCount
        cacheHitRate = cachePercent(cacheReadTokens, of: self.inputTokens, cacheWriteTokens)
        modelRows = ModelRows.merge(modelRows, o.modelRows)
        speed = SpeedReading.merged(speed, o.speed)
    }
}

extension QoderIdeSpan: SyncAbsorbing {
    mutating func absorb(_ o: QoderIdeSpan) {
        contextFill = weighted(contextFill, sessionCount, o.contextFill, o.sessionCount)
        self.inputTokens += o.inputTokens; outputTokens += o.outputTokens; cachedTokens += o.cachedTokens
        sessionCount += o.sessionCount; subAgentCount += o.subAgentCount; callCount += o.callCount
        messageCount += o.messageCount; durationMs += o.durationMs
    }
}

extension HermesSpan: SyncAbsorbing {
    mutating func absorb(_ o: HermesSpan) {
        self.inputTokens += o.inputTokens; outputTokens += o.outputTokens; cacheReadTokens += o.cacheReadTokens; cacheWriteTokens += o.cacheWriteTokens; reasoningTokens += o.reasoningTokens
        costUSD += o.costUSD; sessionCount += o.sessionCount
        cacheHitRate = cachePercent(cacheReadTokens, of: self.inputTokens, cacheWriteTokens)
        modelRows = ModelRows.merge(modelRows, o.modelRows)
        speed = SpeedReading.merged(speed, o.speed)
    }
}

extension OpenClawSpan: SyncAbsorbing {
    mutating func absorb(_ o: OpenClawSpan) {
        taskCount += o.taskCount; completedCount += o.completedCount; failedCount += o.failedCount
        self.inputTokens += o.inputTokens; outputTokens += o.outputTokens; cacheReadTokens += o.cacheReadTokens; cacheWriteTokens += o.cacheWriteTokens; reasoningTokens += o.reasoningTokens
        costUSD += o.costUSD; sessionCount += o.sessionCount
        cacheHitRate = cachePercent(cacheReadTokens, of: self.inputTokens, cacheWriteTokens)
        modelRows = ModelRows.merge(modelRows, o.modelRows)
        speed = SpeedReading.merged(speed, o.speed)
    }
}

extension TokenUsageSpan: SyncAbsorbing {
    /// 注意：`tokens`、`requests` 不相加（沿用现有行为，见规格第 5.1 节）。
    mutating func absorb(_ o: TokenUsageSpan) {
        self.inputTokens += o.inputTokens; outputTokens += o.outputTokens; cacheReadTokens += o.cacheReadTokens; cacheWriteTokens += o.cacheWriteTokens; reasoningTokens += o.reasoningTokens
        costUSD += o.costUSD; creditPoints += o.creditPoints; sessionCount += o.sessionCount
        costYuan = (costYuan ?? 0) + (o.costYuan ?? 0)
        cacheHitRate = cachePercent(cacheReadTokens, of: self.inputTokens, cacheWriteTokens)
        modelRows = ModelRows.merge(modelRows, o.modelRows)
        speed = SpeedReading.merged(speed, o.speed)
    }
}

extension DoubaoWorkSpan: SyncAbsorbing {
    mutating func absorb(_ o: DoubaoWorkSpan) {
        self = merged(with: o)
    }
}

// MARK: - 模型行

/// 各区间的模型明细：同一模型的行相加，新模型追加，最后按费用从高到低排。
enum ModelRows {
    static func merge(_ mine: [ClaudeModelRow], _ theirs: [ClaudeModelRow]) -> [ClaudeModelRow] {
        combine(mine, theirs, sameModel: { $0.modelName == $1.modelName }) { row, o in
            row.inputTokens += o.inputTokens; row.outputTokens += o.outputTokens; row.cacheReadTokens += o.cacheReadTokens; row.cacheWriteTokens += o.cacheWriteTokens; row.costUSD += o.costUSD
            // 联网搜索 / 抓取次数是新字段，老快照没有：有值的一边才计入。
            if let n = o.webSearchCount { row.webSearchCount = (row.webSearchCount ?? 0) + n }
            if let n = o.webFetchCount { row.webFetchCount = (row.webFetchCount ?? 0) + n }
        }
    }

    static func merge(_ mine: [GeminiModelRow], _ theirs: [GeminiModelRow]) -> [GeminiModelRow] {
        combine(mine, theirs, sameModel: { $0.modelName == $1.modelName }) { row, o in
            row.inputTokens += o.inputTokens; row.outputTokens += o.outputTokens; row.cachedTokens += o.cachedTokens
            row.thoughtTokens += o.thoughtTokens; row.costUSD += o.costUSD
        }
    }

    static func merge(_ mine: [TokenModelRow], _ theirs: [TokenModelRow]) -> [TokenModelRow] {
        // 有 model_id 的按 id 对齐；没有的只和同样没有 id、名字相同的行对齐。
        let sameModel: (TokenModelRow, TokenModelRow) -> Bool = { row, o in
            o.modelKey.map { row.modelKey == $0 } ?? (row.modelKey == nil && row.modelName == o.modelName)
        }
        return combine(mine, theirs, sameModel: sameModel) { row, o in
            row.inputTokens += o.inputTokens; row.outputTokens += o.outputTokens; row.cacheReadTokens += o.cacheReadTokens; row.cacheWriteTokens += o.cacheWriteTokens; row.reasoningTokens += o.reasoningTokens
            row.costUSD += o.costUSD; row.creditPoints += o.creditPoints
            row.costYuan = (row.costYuan ?? 0) + (o.costYuan ?? 0)
            // 本机这行没带单价（旧版采集器）而对端带了：整组用对端的，免得合并后单价消失。
            if row.inputPrice == 0, row.outputPrice == 0, o.inputPrice > 0 || o.outputPrice > 0 {
                (row.inputPrice, row.outputPrice, row.cacheReadPrice, row.priceBasis) = (o.inputPrice, o.outputPrice, o.cacheReadPrice, o.priceBasis)
            }
            let unknown = "未知" // l10n-ignore
            if row.modelName == unknown, o.modelName != unknown { row.modelName = o.modelName }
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
        rows.sort { $0.costUSD > $1.costUSD }
        return rows
    }
}

/// 有费用、可按费用排序的模型行。
protocol CostRanked { var costUSD: Double { get } }
extension ClaudeModelRow: CostRanked {}
extension GeminiModelRow: CostRanked {}
extension TokenModelRow: CostRanked {}
