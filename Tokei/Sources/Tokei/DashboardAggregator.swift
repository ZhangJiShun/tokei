import Foundation

/// Pure Foundation aggregation helpers for Dashboard daily costs, streaks, and per-model breakdowns.
enum DashboardAggregator {
    static func rangeKey(for period: WrappedPeriod) -> RangeKey {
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

    static func usageModels(from usage: Usage, period: WrappedPeriod) -> [ModelCost] {
        let key = rangeKey(for: period)
        var out: [ModelCost] = []

        let claude = usage.claude.ranges.get(key)
        for model in claude.models where model.total > 0 || model.cost > 0 {
            out.append(modelCost(name: model.name, cost: model.cost, tool: "claude",
                                 input: model.in, out: model.out, cr: model.cr, cw: model.cw,
                                 tokens: model.total))
        }

        let codex = usage.codex.ranges.get(key)
        let codexTokens = codex.in + codex.cached + codex.out
        if !codex.models.isEmpty {
            for model in codex.models {
                let tokens = model.in + model.cr + model.cw + model.out
                if tokens > 0 || model.cost > 0 {
                    out.append(modelCost(name: "\(model.name) (Codex)", cost: model.cost, tool: "codex",
                                         input: model.in, out: model.out, cr: model.cr, cw: model.cw,
                                         reason: model.reason, tokens: tokens))
                }
            }
        } else if codexTokens > 0 || codex.cost > 0 {
            out.append(modelCost(name: "GPT-5.5 (Codex)", cost: codex.cost, tool: "codex",
                                 input: codex.in + codex.cached, out: codex.out,
                                 reason: codex.reason, tokens: codexTokens))
        }

        if let reserve = usage.codex.reserveRanges?.get(key) {
            let reserveTokens = reserve.in + reserve.cached + reserve.out
            if !reserve.models.isEmpty {
                for model in reserve.models {
                    let tokens = model.in + model.cr + model.cw + model.out
                    if tokens > 0 || model.cost > 0 {
                        out.append(modelCost(name: "\(model.name) (Codex Reserve)", cost: model.cost, tool: "codex_reserve",
                                             input: model.in, out: model.out, cr: model.cr, cw: model.cw,
                                             reason: model.reason, tokens: tokens))
                    }
                }
            } else if reserveTokens > 0 || reserve.cost > 0 {
                out.append(modelCost(name: "Luna Reserve (Codex Reserve)", cost: reserve.cost, tool: "codex_reserve",
                                     input: reserve.in + reserve.cached, out: reserve.out,
                                     reason: reserve.reason, tokens: reserveTokens))
            }
        }

        let gemini = usage.gemini.ranges.get(key)
        for model in gemini.models {
            let tokens = model.in + model.out + model.cached + model.thoughts
            if tokens > 0 || model.cost > 0 {
                out.append(modelCost(name: model.name, cost: model.cost, tool: "gemini",
                                     input: model.in + model.cached, out: model.out,
                                     reason: model.thoughts, tokens: tokens))
            }
        }

        let grok = usage.grok.ranges.get(key)
        if !grok.models.isEmpty {
            appendTokenModels(grok.models, tool: "grok", suffix: "Grok Build", to: &out)
        } else if grok.usage_available && grok.tokens > 0 {
            out.append(modelCost(name: usage.grok.model ?? "Grok Build", cost: 0,
                                 tool: "grok", tokens: grok.tokens))
        }

        let qoderwork = usage.qoderwork.ranges.get(key)
        let qoderworkTokens = qoderwork.in + qoderwork.out
        if qoderworkTokens > 0 {
            let model = usage.qoderwork.model ?? "QoderWork"
            out.append(modelCost(name: "\(model) (QoderWork)", cost: 0, tool: "qoderwork",
                                 input: qoderwork.in, out: qoderwork.out, tokens: qoderworkTokens))
        }

        let qoder = usage.qoder.ranges.get(key)
        let qoderTokens = qoder.in + qoder.cached + qoder.out
        if qoderTokens > 0 {
            out.append(modelCost(name: usage.qoder.model ?? "Qoder Desktop", cost: 0, tool: "qoder",
                                 input: qoder.in + qoder.cached, out: qoder.out, tokens: qoderTokens))
        }

        for (tool, name, stat) in [("qodercli", "Qoder CLI", usage.qodercli),
                                   ("qodercli_cn", "Qoder CN", usage.qodercliCN)] {
            let r = stat.ranges.get(key)
            if !r.models.isEmpty {
                appendTokenModels(r.models, tool: tool, suffix: name, to: &out)
            } else if r.totalTokens > 0 {
                out.append(modelCost(name: stat.model ?? name, cost: 0,
                                     tool: tool, input: r.in, out: r.out,
                                     cr: r.cr, cw: r.cw,
                                     tokens: r.totalTokens))
            }
        }

        appendTokenModels(usage.hermes.ranges.get(key).models, tool: "hermes", suffix: "Hermes", to: &out)
        appendTokenModels(usage.zcode.ranges.get(key).models, tool: "zcode", suffix: "ZCode", to: &out)
        appendTokenModels(usage.mimocode.ranges.get(key).models, tool: "mimocode", suffix: "MiMoCode", to: &out)
        appendTokenModels(usage.openclaw.ranges.get(key).models, tool: "openclaw", suffix: "OpenClaw", to: &out)
        appendTokenModels(usage.pi.ranges.get(key).models, tool: "pi", suffix: "Pi", to: &out)
        appendTokenModels(usage.prime_agent.ranges.get(key).models, tool: "prime_agent", suffix: "Prime Agent", to: &out)
        appendTokenModels(usage.workbuddy.ranges.get(key).models, tool: "workbuddy", suffix: "WorkBuddy", to: &out)
        appendTokenModels(usage.workbuddyAI.ranges.get(key).models, tool: "workbuddy_ai",
                          suffix: "WorkBuddy Intl.", to: &out)
        appendTokenModels(usage.codebuddy.ranges.get(key).models, tool: "codebuddy",
                          suffix: "CodeBuddy", to: &out)
        appendTokenModels(usage.deepseekHarness.ranges.get(key).models, tool: "deepseek_harness",
                          suffix: "DeepSeek Harness", to: &out)
        appendTokenModels(usage.opencode.ranges.get(key).models, tool: "opencode", suffix: "OpenCode", to: &out)
        appendTokenModels(usage.qwencode.ranges.get(key).models, tool: "qwencode", suffix: "Qwen Code", to: &out)
        appendTokenModels(usage.kimicode.ranges.get(key).models, tool: "kimicode", suffix: "Kimi Code", to: &out)
        appendTokenModels(usage.musecode.ranges.get(key).models, tool: "musecode", suffix: "Muse Code",
                          reasonIncludedInOutput: true, to: &out)
        appendTokenModels(usage.cmdcode.ranges.get(key).models, tool: "cmdcode", suffix: "Command Code", to: &out)
        appendTokenModels(usage.copilot.ranges.get(key).models, tool: "copilot", suffix: "GitHub Copilot", to: &out)
        appendTokenModels(usage.devin.ranges.get(key).models, tool: "devin", suffix: "Devin", to: &out)
        appendTokenModels(usage.minimax.ranges.get(key).models, tool: "minimax",
                          suffix: "MiniMax Code", to: &out)

        return out.sorted {
            if ($0.tokens ?? 0) != ($1.tokens ?? 0) { return ($0.tokens ?? 0) > ($1.tokens ?? 0) }
            return $0.cost > $1.cost
        }
    }

    static func appendTokenModels(_ models: [TokenModelStat], tool: String, suffix: String,
                                  reasonIncludedInOutput: Bool = false,
                                  to out: inout [ModelCost]) {
        for model in models {
            let tokens = tokenModelTotal(model, reasonIncludedInOutput: reasonIncludedInOutput)
            if tokens > 0 || model.cost > 0 {
                out.append(modelCost(name: "\(model.name) (\(suffix))", cost: model.cost, tool: tool,
                                     input: model.in, out: model.out, cr: model.cr, cw: model.cw,
                                     reason: model.reason, tokens: tokens, cost_cny: model.cost_cny))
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

    static func usageTotalTokens(_ usage: Usage, _ key: RangeKey) -> Int {
        UsageMetrics.totalTokens(in: usage, range: key)
    }

    static func usageTotalCost(_ usage: Usage, _ key: RangeKey) -> Double {
        UsageMetrics.totalCost(in: usage, range: key)
    }

    static func tokenUsageTotal(
        _ r: TokenUsageRange,
        reasonIncludedInOutput: Bool = false
    ) -> Int {
        r.in + r.out + r.cr + r.cw + (reasonIncludedInOutput ? 0 : r.reason)
    }

    static func hermesTotal(_ r: HermesRange) -> Int {
        r.in + r.out + r.cr + r.cw + r.reason
    }

    static func openClawTotal(_ r: OpenClawRange) -> Int {
        r.in + r.out + r.cr + r.cw + r.reason
    }

    static func tokenModelTotal(
        _ m: TokenModelStat,
        reasonIncludedInOutput: Bool = false
    ) -> Int {
        m.in + m.out + m.cr + m.cw + (reasonIncludedInOutput ? 0 : m.reason)
    }

}
