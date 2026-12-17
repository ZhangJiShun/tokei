import Foundation

/// 统计 → 用量要显示的数据：本机采集到的看板（`Base`），按「只看本机 / 合并所有设备」换算成页面上的一份
/// （`Shown`）。口径见 docs/app-spec/stats.md 第 5 节。
enum DashboardScope {
    /// 本机 `--dashboard` 采集给的原始一份。
    struct Base {
        var daily: [DailyCost] = []
        var models: [ModelCost] = []
        var providerModels: [ModelCost] = []
        var wrapped: WrappedData?

        init() {}

        init(_ payload: DashboardPayload) {
            daily = payload.daily
            models = payload.models
            providerModels = payload.provider_models ?? []
            wrapped = payload.wrapped
        }
    }

    /// 页面上实际画的一份。
    struct Shown {
        var daily: [DailyCost] = []
        var models: [ModelCost] = []
        var providerModels: [ModelCost] = []
        var wrapped: WrappedData?

        var isEmpty: Bool { daily.isEmpty && models.isEmpty && providerModels.isEmpty && wrapped == nil }
    }

    /// 打开了同步、选了「所有设备」、也真有别的设备时，按所有设备合起来的用量；否则 nil（只看本机）。
    static func allDevicesUsage(_ store: Store) -> UsageSnapshot? {
        guard store.syncEnabled, store.showAllDevices, !store.peers.isEmpty else { return nil }
        return store.allDevicesUsage ?? store.usage
    }

    /// 账号级数据（Grok Bot）从哪份用量里取：所有设备的，否则本机的，再否则当前的。
    static func providerUsage(_ store: Store) -> UsageSnapshot? {
        allDevicesUsage(store) ?? store.localUsage ?? store.usage
    }

    /// Grok Bot 的模型按账号算，以同步过来的额度明细为准；没有明细时用采集脚本给的。
    static func grokBotModels(_ range: TimeSpan, usage: UsageSnapshot?, base: [ModelCost]) -> [ModelCost] {
        guard let models = usage?.grokBotStat.quotaSnapshot.usageStats?.periods.get(range).modelRows else {
            return base.filter { $0.tool == "grok_bot" }
        }
        return models.map { model in
            let tokens = model.tokensReported ?? (model.inputTokens + model.outputTokens + model.cacheReadTokens + model.cacheWriteTokens + model.reasoningTokens)
            let outputK = Double(model.outputTokens) / 1_000
            return ModelCost(name: model.modelName, cost: model.costUSD, tool: "grok_bot",
                             input: model.inputTokens, out: model.outputTokens, cr: model.cacheReadTokens, cw: model.cacheWriteTokens, reason: model.reasoningTokens,
                             tokens: tokens,
                             cost_per_k: outputK > 0 ? model.costUSD / outputK : 0,
                             out_ratio: tokens > 0 ? Double(model.outputTokens) / Double(tokens) * 100 : 0)
        }
    }

    /// 换算成页面上的一份。`grokBot` 不给时按 `base` 自己算。
    static func resolve(store: Store, period: WrappedPeriod, base: Base, grokBot: [ModelCost]? = nil) -> Shown {
        let range = DashboardAggregator.rangeKey(for: period)
        let grokBot = grokBot ?? grokBotModels(range, usage: providerUsage(store), base: base.models)
        let providerModels = base.providerModels.filter { $0.tool != "grok_bot" }
        guard let usage = allDevicesUsage(store) else {
            return Shown(daily: base.daily,
                         models: base.models.filter { $0.tool != "grok_bot" } + grokBot,
                         providerModels: providerModels,
                         wrapped: base.wrapped)
        }
        let daily = mergedDaily(base.daily, peers: store.peers, period: period)
        return Shown(daily: daily,
                     models: DashboardAggregator.usageModels(from: usage, period: period).filter { $0.tool != "grok_bot" } + grokBot,
                     providerModels: providerModels,
                     wrapped: mergedWrapped(usage, period: period, daily: daily, base: base.wrapped, peers: store.peers))
    }

    // MARK: - 所有设备

    /// 本机和各设备的每日账本按日期加起来（设备的只取这个区间里的日子）。
    static func mergedDaily(_ local: [DailyCost], peers: [PeerDevice], period: WrappedPeriod) -> [DailyCost] {
        var byDate: [String: DailyCost] = [:]
        let peerDays = peers.compactMap(\.dashboard).flatMap(\.daily)
            .filter { DashboardAggregator.includes(dateString: $0.date, in: period) }
        for day in local + peerDays {
            byDate[day.date] = byDate[day.date].map { DashboardAggregator.mergeDaily($0, day) } ?? day
        }
        return byDate.values.sorted { $0.date < $1.date }
    }

    /// 设备的回顾数据只在它的区间边界和本机一致时才合（「全部」不看边界）。
    static func boundsMatch(_ peer: [String: RangeBoundary], period: WrappedPeriod) -> Bool {
        guard period != .all else { return true }
        let key = DashboardAggregator.rangeKey(for: period)
        guard let theirs = peer[key.rawValue], let ours = SyncManager.currentRangeBounds()[key] else { return false }
        return theirs == ours
    }

    /// 回顾卡片的头部数字：总 token、总花费、人民币部分、用得最多的模型，按这份用量重算。
    static func headline(_ usage: UsageSnapshot, period: WrappedPeriod, base: WrappedData?) -> WrappedData {
        let range = DashboardAggregator.rangeKey(for: period)
        let top = DashboardAggregator.usageModels(from: usage, period: period).max { ($0.tokens ?? 0) < ($1.tokens ?? 0) }
        var data = base ?? WrappedData()
        data.total_tokens = DashboardAggregator.usageTotalTokens(usage, range)
        data.total_cost = DashboardAggregator.usageTotalCost(usage, range)
        data.cost_cny = (usage.deepseekHarnessStat.periods.get(range).costYuan ?? 0) + (usage.opencodeStat.periods.get(range).costYuan ?? 0)
        data.top_model = WrappedModel(name: top?.name ?? "-", tokens: top?.tokens ?? 0)
        data.period = period.rawValue
        if data.first_day.isEmpty { data.first_day = DashboardAggregator.firstDay(for: period) }
        return data
    }

    /// 所有设备合起来的回顾：头部数字按合并用量算；时段、星期、项目、活跃天、连续天、巅峰日按各设备加起来。
    static func mergedWrapped(_ usage: UsageSnapshot, period: WrappedPeriod, daily: [DailyCost],
                              base: WrappedData?, peers: [PeerDevice]) -> WrappedData {
        let others = peers.compactMap { peer -> WrappedData? in
            guard let dashboard = peer.dashboard, boundsMatch(peer.rangeBounds, period: period) else { return nil }
            return dashboard.wrapped[period.rawValue]
        }
        let everyone: [WrappedData?] = [base] + others.map { $0 }
        var data = headline(usage, period: period, base: base)

        data.hours = DashboardAggregator.sumArrays(everyone.map { $0?.hours ?? [] }, count: 24)
        data.weekday = DashboardAggregator.sumArrays(everyone.map { $0?.weekday ?? [] }, count: 7)
        data.projects = DashboardAggregator.mergeProjects(everyone.flatMap { $0?.projects ?? [] })
        data.max_projs_day = everyone.map { $0?.max_projs_day ?? 0 }.max() ?? 0
        data.night_share = DashboardAggregator.nightShare(from: data.hours)

        let activeDays = daily.filter { $0.tokens > 0 || $0.total > 0 }.map(\.date).sorted()
        data.active_days = activeDays.count
        let streak = DashboardAggregator.streakInfo(activeDays)
        data.streak_max = streak.max
        data.streak_cur = streak.current
        if let busiest = daily.max(by: { $0.tokens < $1.tokens }) {
            data.busiest = WrappedBusiest(date: busiest.date, tokens: busiest.tokens)
        }

        // 巅峰日 Top 3 按合并后的账本重排；当天做了哪些项目从本机和各设备的原始数据里按日期找回来。
        var dayProjects: [String: [String]] = [:]
        for wrapped in everyone.compactMap({ $0 }) {
            for (date, names) in wrapped.day_projects ?? [:] where !names.isEmpty {
                dayProjects[date, default: []] += names
            }
            for peak in wrapped.peak_days ?? [] {
                if let names = peak.projects, !names.isEmpty { dayProjects[peak.date, default: []] += names }
            }
        }
        data.peak_days = daily.filter { $0.tokens > 0 }
            .sorted { $0.tokens == $1.tokens ? $0.date < $1.date : $0.tokens > $1.tokens }
            .prefix(3)
            .map { day in
                WrappedPeakDay(date: day.date, tokens: day.tokens,
                               projects: dayProjects[day.date].map { Array(Set($0).sorted().prefix(3)) })
            }

        let firsts = ([base?.first_day ?? ""] + others.map(\.first_day) + activeDays).filter { !$0.isEmpty }
        data.first_day = firsts.min() ?? data.first_day
        data.period = period.rawValue
        return data
    }
}
