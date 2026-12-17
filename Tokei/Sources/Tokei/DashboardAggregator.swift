import Foundation

/// Pure Foundation aggregation helpers for Dashboard daily costs, streaks, and per-model breakdowns.
enum DashboardAggregator {
    static func rangeKey(for period: WrappedPeriod) -> TimeSpan {
        switch period {
        case .day: return .today
        case .week: return .week
        case .month: return .month
        case .year: return .year
        case .all: return .all
        }
    }

    static func firstDay(for period: WrappedPeriod) -> String {
        let today = Date()
        let cal = Calendar.current
        let fmt = Fmt.ymdFormatter
        switch period {
        case .day:
            return fmt.string(from: today)
        case .week:
            let weekday = cal.component(.weekday, from: today)
            let daysFromMonday = (weekday + 5) % 7
            return fmt.string(from: cal.date(byAdding: .day, value: -daysFromMonday, to: today) ?? today)
        case .month:
            let start = cal.date(from: cal.dateComponents([.year, .month], from: today)) ?? today
            return fmt.string(from: start)
        case .year:
            let start = cal.date(from: cal.dateComponents([.year], from: today)) ?? today
            return fmt.string(from: start)
        case .all:
            return ""
        }
    }

    static func includes(dateString: String, in period: WrappedPeriod) -> Bool {
        guard let start = firstDayString(for: period) else { return true }
        if period == .day { return dateString == start }
        return dateString >= start
    }

    static func firstDayString(for period: WrappedPeriod) -> String? {
        period == .all ? nil : firstDay(for: period)
    }

    static func mergeDaily(_ lhs: DailyCost, _ rhs: DailyCost) -> DailyCost {
        DailyCost(date: lhs.date,
                  claude: lhs.claude + rhs.claude,
                  codex: lhs.codex + rhs.codex,
                  codex_reserve: (lhs.codex_reserve ?? 0) + (rhs.codex_reserve ?? 0),
                  grok: (lhs.grok ?? 0) + (rhs.grok ?? 0),
                  pi: lhs.pi + rhs.pi,
                  prime_agent: (lhs.prime_agent ?? 0) + (rhs.prime_agent ?? 0),
                  workbuddy: (lhs.workbuddy ?? 0) + (rhs.workbuddy ?? 0),
                  workbuddy_ai: (lhs.workbuddy_ai ?? 0) + (rhs.workbuddy_ai ?? 0),
                  codebuddy: (lhs.codebuddy ?? 0) + (rhs.codebuddy ?? 0),
                  deepseek_harness: (lhs.deepseek_harness ?? 0) + (rhs.deepseek_harness ?? 0),
                  qwencode: (lhs.qwencode ?? 0) + (rhs.qwencode ?? 0),
                  cny_by_tool: (lhs.cny_by_tool ?? [:]).merging(rhs.cny_by_tool ?? [:], uniquingKeysWith: +),
                  cost_cny: (lhs.cost_cny ?? 0) + (rhs.cost_cny ?? 0),
                  total: lhs.total + rhs.total,
                  c_in: lhs.c_in + rhs.c_in,
                  c_out: lhs.c_out + rhs.c_out,
                  c_cr: lhs.c_cr + rhs.c_cr,
                  c_cw: lhs.c_cw + rhs.c_cw,
                  x_in: lhs.x_in + rhs.x_in,
                  x_out: lhs.x_out + rhs.x_out,
                  x_cached: lhs.x_cached + rhs.x_cached,
                  x_reason: lhs.x_reason + rhs.x_reason,
                  xr_in: (lhs.xr_in ?? 0) + (rhs.xr_in ?? 0),
                  xr_out: (lhs.xr_out ?? 0) + (rhs.xr_out ?? 0),
                  xr_cached: (lhs.xr_cached ?? 0) + (rhs.xr_cached ?? 0),
                  xr_reason: (lhs.xr_reason ?? 0) + (rhs.xr_reason ?? 0),
                  p_in: lhs.p_in + rhs.p_in,
                  p_out: lhs.p_out + rhs.p_out,
                  p_cr: lhs.p_cr + rhs.p_cr,
                  p_cw: lhs.p_cw + rhs.p_cw,
                  p_reason: lhs.p_reason + rhs.p_reason,
                  pa_in: lhs.pa_in + rhs.pa_in,
                  pa_out: lhs.pa_out + rhs.pa_out,
                  pa_cr: lhs.pa_cr + rhs.pa_cr,
                  pa_cw: lhs.pa_cw + rhs.pa_cw,
                  pa_reason: lhs.pa_reason + rhs.pa_reason,
                  w_in: (lhs.w_in ?? 0) + (rhs.w_in ?? 0),
                  w_out: (lhs.w_out ?? 0) + (rhs.w_out ?? 0),
                  w_cr: (lhs.w_cr ?? 0) + (rhs.w_cr ?? 0),
                  w_cw: (lhs.w_cw ?? 0) + (rhs.w_cw ?? 0),
                  wa_in: (lhs.wa_in ?? 0) + (rhs.wa_in ?? 0),
                  wa_out: (lhs.wa_out ?? 0) + (rhs.wa_out ?? 0),
                  wa_cr: (lhs.wa_cr ?? 0) + (rhs.wa_cr ?? 0),
                  wa_cw: (lhs.wa_cw ?? 0) + (rhs.wa_cw ?? 0),
                  cb_in: (lhs.cb_in ?? 0) + (rhs.cb_in ?? 0),
                  cb_out: (lhs.cb_out ?? 0) + (rhs.cb_out ?? 0),
                  cb_cr: (lhs.cb_cr ?? 0) + (rhs.cb_cr ?? 0),
                  cb_cw: (lhs.cb_cw ?? 0) + (rhs.cb_cw ?? 0),
                  cb_credits: (lhs.cb_credits ?? 0) + (rhs.cb_credits ?? 0),
                  d_in: (lhs.d_in ?? 0) + (rhs.d_in ?? 0),
                  d_out: (lhs.d_out ?? 0) + (rhs.d_out ?? 0),
                  d_cr: (lhs.d_cr ?? 0) + (rhs.d_cr ?? 0),
                  d_cw: (lhs.d_cw ?? 0) + (rhs.d_cw ?? 0),
                  d_reason: (lhs.d_reason ?? 0) + (rhs.d_reason ?? 0),
                  q_in: (lhs.q_in ?? 0) + (rhs.q_in ?? 0),
                  q_out: (lhs.q_out ?? 0) + (rhs.q_out ?? 0),
                  q_cr: (lhs.q_cr ?? 0) + (rhs.q_cr ?? 0),
                  q_reason: (lhs.q_reason ?? 0) + (rhs.q_reason ?? 0),
                  g_in: (lhs.g_in ?? 0) + (rhs.g_in ?? 0),
                  g_out: (lhs.g_out ?? 0) + (rhs.g_out ?? 0),
                  g_cr: (lhs.g_cr ?? 0) + (rhs.g_cr ?? 0),
                  g_cw: (lhs.g_cw ?? 0) + (rhs.g_cw ?? 0),
                  g_reason: (lhs.g_reason ?? 0) + (rhs.g_reason ?? 0),
                  tokens: lhs.tokens + rhs.tokens)
    }

    static func sumArrays(_ arrays: [[Int]], count: Int) -> [Int] {
        var out = Array(repeating: 0, count: count)
        for array in arrays {
            for i in 0..<min(count, array.count) {
                out[i] += array[i]
            }
        }
        return out
    }

    static func mergeProjects(_ projects: [WrappedProject]) -> [WrappedProject] {
        var byName: [String: WrappedProject] = [:]
        for project in projects {
            if var existing = byName[project.name] {
                existing.tokens += project.tokens
                existing.cost += project.cost
                existing.cost_cny = (existing.cost_cny ?? 0) + (project.cost_cny ?? 0)
                byName[project.name] = existing
            } else {
                byName[project.name] = project
            }
        }
        return byName.values.sorted { $0.tokens > $1.tokens }.prefix(8).map { $0 }
    }

    static func nightShare(from hours: [Int]) -> Double {
        let total = hours.reduce(0, +)
        guard total > 0 else { return 0 }
        let night = hours.prefix(6).reduce(0, +)
        return Double(night) / Double(total) * 100
    }

    static func streakInfo(_ dates: [String]) -> (max: Int, current: Int) {
        let fmt = Fmt.ymdFormatter
        let days = dates.compactMap { fmt.date(from: $0) }.sorted()
        guard !days.isEmpty else { return (0, 0) }
        let cal = Calendar.current
        var maxRun = 1
        var run = 1
        for i in 1..<days.count {
            let gap = cal.dateComponents([.day], from: days[i - 1], to: days[i]).day ?? 0
            run = gap == 1 ? run + 1 : 1
            maxRun = max(maxRun, run)
        }
        let today = cal.startOfDay(for: Date())
        let last = cal.startOfDay(for: days.last ?? today)
        guard let gapToToday = cal.dateComponents([.day], from: last, to: today).day, gapToToday <= 1 else {
            return (maxRun, 0)
        }
        var current = 1
        if days.count > 1 {
            for i in stride(from: days.count - 1, through: 1, by: -1) {
                let gap = cal.dateComponents([.day], from: days[i - 1], to: days[i]).day ?? 0
                guard gap == 1 else { break }
                current += 1
            }
        }
        return (maxRun, current)
    }

    static func usageModels(from usage: UsageSnapshot, period: WrappedPeriod) -> [ModelCost] {
        let key = rangeKey(for: period)
        var out: [ModelCost] = []

        let claude = usage.claudeStat.periods.get(key)
        for model in claude.modelRows where model.totalPoints > 0 || model.costUSD > 0 {
            out.append(modelCost(name: model.modelName, cost: model.costUSD, tool: "claude",
                                 input: model.inputTokens, out: model.outputTokens, cr: model.cacheReadTokens, cw: model.cacheWriteTokens,
                                 tokens: model.totalPoints))
        }

        let codex = usage.codexStat.periods.get(key)
        let codexTokens = codex.inputTokens + codex.cachedTokens + codex.outputTokens
        if !codex.modelRows.isEmpty {
            for model in codex.modelRows {
                let tokens = model.inputTokens + model.cacheReadTokens + model.cacheWriteTokens + model.outputTokens
                if tokens > 0 || model.costUSD > 0 {
                    out.append(modelCost(name: "\(model.modelName) (Codex)", cost: model.costUSD, tool: "codex",
                                         input: model.inputTokens, out: model.outputTokens, cr: model.cacheReadTokens, cw: model.cacheWriteTokens,
                                         reason: model.reasoningTokens, tokens: tokens))
                }
            }
        } else if codexTokens > 0 || codex.costUSD > 0 {
            out.append(modelCost(name: "GPT-5.5 (Codex)", cost: codex.costUSD, tool: "codex",
                                 input: codex.inputTokens + codex.cachedTokens, out: codex.outputTokens,
                                 reason: codex.reasoningTokens, tokens: codexTokens))
        }

        if let reserve = usage.codexStat.reservePeriods?.get(key) {
            let reserveTokens = reserve.inputTokens + reserve.cachedTokens + reserve.outputTokens
            if !reserve.modelRows.isEmpty {
                for model in reserve.modelRows {
                    let tokens = model.inputTokens + model.cacheReadTokens + model.cacheWriteTokens + model.outputTokens
                    if tokens > 0 || model.costUSD > 0 {
                        out.append(modelCost(name: "\(model.modelName) (Codex Reserve)", cost: model.costUSD, tool: "codex_reserve",
                                             input: model.inputTokens, out: model.outputTokens, cr: model.cacheReadTokens, cw: model.cacheWriteTokens,
                                             reason: model.reasoningTokens, tokens: tokens))
                    }
                }
            } else if reserveTokens > 0 || reserve.costUSD > 0 {
                out.append(modelCost(name: "Luna Reserve (Codex Reserve)", cost: reserve.costUSD, tool: "codex_reserve",
                                     input: reserve.inputTokens + reserve.cachedTokens, out: reserve.outputTokens,
                                     reason: reserve.reasoningTokens, tokens: reserveTokens))
            }
        }

        let gemini = usage.geminiStat.periods.get(key)
        for model in gemini.modelRows {
            let tokens = model.inputTokens + model.outputTokens + model.cachedTokens + model.thoughtTokens
            if tokens > 0 || model.costUSD > 0 {
                out.append(modelCost(name: model.modelName, cost: model.costUSD, tool: "gemini",
                                     input: model.inputTokens + model.cachedTokens, out: model.outputTokens,
                                     reason: model.thoughtTokens, tokens: tokens))
            }
        }

        let grok = usage.grokStat.periods.get(key)
        if !grok.modelRows.isEmpty {
            appendTokenModels(grok.modelRows, tool: "grok", suffix: "Grok Build", to: &out)
        } else if grok.hasUsageDetail && grok.tokensReported > 0 {
            out.append(modelCost(name: usage.grokStat.activeModel ?? "Grok Build", cost: 0,
                                 tool: "grok", tokens: grok.tokensReported))
        }

        let qoderwork = usage.qoderworkStat.periods.get(key)
        let qoderworkTokens = qoderwork.inputTokens + qoderwork.outputTokens
        if qoderworkTokens > 0 {
            let model = usage.qoderworkStat.activeModel ?? "QoderWork"
            out.append(modelCost(name: "\(model) (QoderWork)", cost: 0, tool: "qoderwork",
                                 input: qoderwork.inputTokens, out: qoderwork.outputTokens, tokens: qoderworkTokens))
        }

        let qoder = usage.qoderStat.periods.get(key)
        let qoderTokens = qoder.inputTokens + qoder.cachedTokens + qoder.outputTokens
        if qoderTokens > 0 {
            out.append(modelCost(name: usage.qoderStat.activeModel ?? "Qoder Desktop", cost: 0, tool: "qoder",
                                 input: qoder.inputTokens + qoder.cachedTokens, out: qoder.outputTokens, tokens: qoderTokens))
        }

        for (tool, name, stat) in [("qodercli", "Qoder CLI", usage.qodercliStat),
                                   ("qodercli_cn", "Qoder CN", usage.qodercliCNStat)] {
            let r = stat.periods.get(key)
            if !r.modelRows.isEmpty {
                appendTokenModels(r.modelRows, tool: tool, suffix: name, to: &out)
            } else if r.totalTokens > 0 {
                out.append(modelCost(name: stat.activeModel ?? name, cost: 0,
                                     tool: tool, input: r.inputTokens, out: r.outputTokens,
                                     cr: r.cacheReadTokens, cw: r.cacheWriteTokens,
                                     tokens: r.totalTokens))
            }
        }

        appendTokenModels(usage.hermesStat.periods.get(key).modelRows, tool: "hermes", suffix: "Hermes", to: &out)
        appendTokenModels(usage.zcodeStat.periods.get(key).modelRows, tool: "zcode", suffix: "ZCode", to: &out)
        appendTokenModels(usage.mimocodeStat.periods.get(key).modelRows, tool: "mimocode", suffix: "MiMoCode", to: &out)
        appendTokenModels(usage.openclawStat.periods.get(key).modelRows, tool: "openclaw", suffix: "OpenClaw", to: &out)
        appendTokenModels(usage.piStat.periods.get(key).modelRows, tool: "pi", suffix: "Pi", to: &out)
        appendTokenModels(usage.primeAgentStat.periods.get(key).modelRows, tool: "prime_agent", suffix: "Prime Agent", to: &out)
        appendTokenModels(usage.workbuddyStat.periods.get(key).modelRows, tool: "workbuddy", suffix: "WorkBuddy", to: &out)
        appendTokenModels(usage.workbuddyAIStat.periods.get(key).modelRows, tool: "workbuddy_ai",
                          suffix: "WorkBuddy Intl.", to: &out)
        appendTokenModels(usage.codebuddyStat.periods.get(key).modelRows, tool: "codebuddy",
                          suffix: "CodeBuddy", to: &out)
        appendTokenModels(usage.deepseekHarnessStat.periods.get(key).modelRows, tool: "deepseek_harness",
                          suffix: "DeepSeek Harness", to: &out)
        appendTokenModels(usage.opencodeStat.periods.get(key).modelRows, tool: "opencode", suffix: "OpenCode", to: &out)
        appendTokenModels(usage.qwencodeStat.periods.get(key).modelRows, tool: "qwencode", suffix: "Qwen Code", to: &out)
        appendTokenModels(usage.kimicodeStat.periods.get(key).modelRows, tool: "kimicode", suffix: "Kimi Code", to: &out)
        appendTokenModels(usage.musecodeStat.periods.get(key).modelRows, tool: "musecode", suffix: "Muse Code",
                          reasonIncludedInOutput: true, to: &out)
        appendTokenModels(usage.cmdcodeStat.periods.get(key).modelRows, tool: "cmdcode", suffix: "Command Code", to: &out)
        appendTokenModels(usage.copilotStat.periods.get(key).modelRows, tool: "copilot", suffix: "GitHub Copilot", to: &out)
        appendTokenModels(usage.devinStat.periods.get(key).modelRows, tool: "devin", suffix: "Devin", to: &out)
        appendTokenModels(usage.minimaxStat.periods.get(key).modelRows, tool: "minimax",
                          suffix: "MiniMax Code", to: &out)

        return out.sorted {
            if ($0.tokens ?? 0) != ($1.tokens ?? 0) { return ($0.tokens ?? 0) > ($1.tokens ?? 0) }
            return $0.cost > $1.cost
        }
    }

    static func appendTokenModels(_ models: [TokenModelRow], tool: String, suffix: String,
                                  reasonIncludedInOutput: Bool = false,
                                  to out: inout [ModelCost]) {
        for model in models {
            let tokens = tokenModelTotal(model, reasonIncludedInOutput: reasonIncludedInOutput)
            if tokens > 0 || model.costUSD > 0 {
                out.append(modelCost(name: "\(model.modelName) (\(suffix))", cost: model.costUSD, tool: tool,
                                     input: model.inputTokens, out: model.outputTokens, cr: model.cacheReadTokens, cw: model.cacheWriteTokens,
                                     reason: model.reasoningTokens, tokens: tokens, cost_cny: model.costYuan))
            }
        }
    }

    static func modelCost(name: String, cost: Double, tool: String, input: Int? = nil, out: Int? = nil,
                          cr: Int? = nil, cw: Int? = nil, reason: Int? = nil, tokens: Int? = nil, cost_cny: Double? = nil) -> ModelCost {
        let inputTokens = input ?? 0
        let outputTokens = out ?? 0
        let cacheReadTokens = cr ?? 0
        let cacheWriteTokens = cw ?? 0
        let reasonTokens = reason ?? 0
        let total = tokens ?? (inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens + reasonTokens)
        let outK = Double(outputTokens) / 1000
        let costPerK = outK > 0 ? cost / outK : 0
        let outRatio = total > 0 ? Double(outputTokens) / Double(total) * 100 : 0
        return ModelCost(name: name, cost: cost, tool: tool, input: input, out: out,
                         cr: cr, cw: cw, reason: reason, tokens: total,
                         cost_per_k: costPerK, out_ratio: outRatio, cost_cny: cost_cny)
    }

    static func usageTotalTokens(_ usage: UsageSnapshot, _ key: TimeSpan) -> Int {
        UsageMetrics.totalTokens(in: usage, range: key)
    }

    static func usageTotalCost(_ usage: UsageSnapshot, _ key: TimeSpan) -> Double {
        UsageMetrics.totalCost(in: usage, range: key)
    }

    static func tokenModelTotal(
        _ m: TokenModelRow,
        reasonIncludedInOutput: Bool = false
    ) -> Int {
        m.inputTokens + m.outputTokens + m.cacheReadTokens + m.cacheWriteTokens + (reasonIncludedInOutput ? 0 : m.reasoningTokens)
    }

}
