import Foundation

// 额度轨迹的纯计算：从分钟快照里取出每条线、事件、悬停样本和每日消耗。口径见 docs/app-spec/stats.md 第 2 节。

/// Antigravity 的额度按模型组分开记，每组一条线。原始值是快照里存的模型组 id。
enum AntigravityHistoryWindow: String, CaseIterable, Identifiable {
    case geminiWeek = "antigravity-gemini-weekly"
    case thirdPartyWeek = "antigravity-3p-weekly"
    case argonWeek = "antigravity-gemini-argon-weekly"

    var id: String { rawValue }

    /// 窗口在数据里的标识（显示时再过 L()）。
    var title: String {
        switch self {
        case .geminiWeek: "Gemini 周" // l10n-ignore
        case .thirdPartyWeek: "Claude/GPT 周" // l10n-ignore
        case .argonWeek: "Gemini 4 Argon 周" // l10n-ignore
        }
    }

    init?(title: String) {
        guard let match = Self.allCases.first(where: { $0.title == title }) else { return nil }
        self = match
    }
}

/// 有额度轨迹的工具。原始值就是选项上显示的名字。
enum QuotaHistoryTool: String, CaseIterable, Identifiable {
    case claude = "Claude Code"
    case codex = "Codex"
    case grok = "Grok"
    case antigravity = "Antigravity"

    var id: String { rawValue }

    /// 这个工具的额度窗口：数据里的标识，历史记录按它存，显示时再过 L()。
    var windowNames: [String] {
        switch self {
        case .claude: ["5 小时", "周 · 全部", "周 · Fable"] // l10n-ignore
        case .codex: ["周"] // l10n-ignore
        // Grok 的周期有周有月，又没有逐模型 token 增量：只有一个叫「额度」的窗口，也没有活动标记。
        case .grok: ["额度"] // l10n-ignore
        case .antigravity: AntigravityHistoryWindow.allCases.map(\.title)
        }
    }

    /// 某个快照里这个窗口还剩多少（0~100）；没读到是 nil。
    func remaining(_ window: String, at point: QuotaHistoryPoint) -> Double? {
        switch self {
        case .claude:
            switch window {
            case windowNames[0]: return point.claudeFiveHourRemaining
            case windowNames[1]: return point.claudeWeekRemaining
            case windowNames[2]: return point.claudeFableWeekRemaining
            default: return nil
            }
        case .codex: return window == windowNames[0] ? point.codexWeekRemaining : nil
        case .grok: return window == windowNames[0] ? point.grokRemaining : nil
        case .antigravity:
            // 坏读数（非有限数、超出 0~100）当没读到。
            guard let pool = AntigravityHistoryWindow(title: window),
                  let value = point.antigravityRemaining?[pool.rawValue],
                  value.isFinite, value >= 0, value <= 100 else { return nil }
            return value
        }
    }

    /// 这一分钟里本机会话的模型 token 增量（只有 Claude、Codex 有）。
    func activity(at point: QuotaHistoryPoint) -> [QuotaModelActivity] {
        switch self {
        case .claude: point.claudeActivity
        case .codex: point.codexActivity
        case .grok, .antigravity: []
        }
    }

    /// 某个窗口相关的模型活动：Fable 周额度只看 Fable 模型，其余窗口看全部。
    func activity(_ window: String, at point: QuotaHistoryPoint) -> [QuotaModelActivity] {
        let all = activity(at: point)
        guard self == .claude, window == windowNames[2] else { return all }
        return all.filter { $0.model.localizedCaseInsensitiveContains("fable") }
    }
}

/// 曲线上的一个点。
struct QuotaChartDatum: Identifiable {
    var timestamp: Date
    var remaining: Double
    var window: String
    var activity: [QuotaModelActivity]

    var id: String { "\(Int(timestamp.timeIntervalSince1970)):\(window)" }
}

/// 同一窗口相邻两次读数之间的一次明显变化。
struct QuotaChangeEvent: Identifiable {
    var timestamp: Date
    var durationMinutes: Int
    var window: String
    var previousRemaining: Double
    var remaining: Double
    var activity: [QuotaModelActivity]

    var id: String { "\(Int(timestamp.timeIntervalSince1970)):\(window)" }
    var change: Double { remaining - previousRemaining }
    var drop: Double { previousRemaining - remaining }
    var isRecovery: Bool { change > 0 }
    var isFullRecovery: Bool { isRecovery && remaining == 100 }
}

struct QuotaActivityEvent: Identifiable {
    var timestamp: Int
    var activity: [QuotaModelActivity]

    var id: Int { timestamp }
}

struct QuotaHoverRow: Identifiable {
    var window: String
    var remaining: Double

    var id: String { window }
}

/// 鼠标停在某一分钟时显示的内容。
struct QuotaHoverSample: Identifiable {
    var timestamp: Date
    var rows: [QuotaHoverRow]
    var activity: [QuotaModelActivity]

    var id: Int { Int(timestamp.timeIntervalSince1970) / 60 }
}

/// 某个本地自然日里，一个额度窗口被用掉了多少个百分点。
struct QuotaDailyConsumption: Identifiable {
    var dayStart: Date
    var window: String
    /// 当天所有下降之和；回升不抵扣。
    var consumed: Double
    /// 当天回升够多（默认 ≥10 个点）的次数。
    var refills: Int
    /// false = 说不准归属（界面标「约」）。
    var isComplete: Bool

    var id: String { "\(Int(dayStart.timeIntervalSince1970)):\(window)" }
}

/// 一次把图表要的东西都算好（每次刷新页面算一遍，随快照数线性增长）。
struct QuotaHistoryProjection {
    var points: [QuotaHistoryPoint]
    var windowNames: [String]
    /// 去掉平台中间点后的折线点，按窗口依次排。
    var lineData: [QuotaChartDatum]
    /// 要画圆点的位置：每条线的最新点、回升点、换了一批模型的活动点。
    var markerData: [QuotaChartDatum]
    var latestValues: [String: Double]
    var latestDatumIDs: Set<String>
    /// 新的在前。
    var changeEvents: [QuotaChangeEvent]
    var dropEvents: [QuotaChangeEvent]
    var recoveryEvents: [QuotaChangeEvent]
    /// 新的在前。
    var activityEvents: [QuotaActivityEvent]
    /// 旧的在前，每个有读数的分钟一条。
    var hoverSamples: [QuotaHoverSample]

    /// 回升：一次升够 10 个点，或者升到正好 100（哪怕只升一点点）。
    static func isRecovery(from previous: Double, to current: Double) -> Bool {
        let rise = current - previous
        return rise >= 10 || (current == 100 && rise >= 0.05)
    }

    /// 比 0.05 个点还小的下降当成读数抖动，不算变化。
    private static let dropNoise = 0.05

    /// selectedWindows：只算这几个窗口（Antigravity 只画有读数的模型组）；nil = 全部窗口。
    init(points: [QuotaHistoryPoint], tool: QuotaHistoryTool, selectedWindows: [String]? = nil) {
        let windows = tool.windowNames.filter { selectedWindows?.contains($0) ?? true }
        let order = Dictionary(uniqueKeysWithValues: windows.enumerated().map { ($1, $0) })
        // Antigravity 的快照里别的模型组也会有读数：只留和所选模型组有关的。
        let kept = tool == .antigravity
            ? points.filter { point in windows.contains { tool.remaining($0, at: point) != nil } }
            : points

        var series = [[QuotaChartDatum]](repeating: [], count: windows.count)
        var previous = [(timestamp: Int, remaining: Double)?](repeating: nil, count: windows.count)
        var changes: [QuotaChangeEvent] = []
        var recoveryMarks: [QuotaChartDatum] = []
        var activityEvents: [QuotaActivityEvent] = []
        var hover: [QuotaHoverSample] = []
        hover.reserveCapacity(kept.count)

        for point in kept {
            let minuteActivity = tool.activity(at: point)
            if !minuteActivity.isEmpty {
                activityEvents.append(QuotaActivityEvent(timestamp: point.timestamp, activity: minuteActivity))
            }
            let when = Date(timeIntervalSince1970: TimeInterval(point.timestamp))
            var rows: [QuotaHoverRow] = []
            for (slot, window) in windows.enumerated() {
                guard let value = tool.remaining(window, at: point) else { continue }
                let datum = QuotaChartDatum(timestamp: when, remaining: value, window: window,
                                            activity: tool.activity(window, at: point))
                series[slot].append(datum)
                rows.append(QuotaHoverRow(window: window, remaining: value))
                if let last = previous[slot] {
                    let recovered = Self.isRecovery(from: last.remaining, to: value)
                    if recovered || value - last.remaining <= -Self.dropNoise {
                        changes.append(QuotaChangeEvent(
                            timestamp: when, durationMinutes: max(1, (point.timestamp - last.timestamp) / 60),
                            window: window, previousRemaining: last.remaining, remaining: value,
                            activity: datum.activity))
                        if recovered { recoveryMarks.append(datum) }
                    }
                }
                previous[slot] = (point.timestamp, value)
            }
            if !rows.isEmpty {
                hover.append(QuotaHoverSample(timestamp: when, rows: rows, activity: minuteActivity))
            }
        }

        let latest = series.compactMap(\.last)
        var marks: [String: QuotaChartDatum] = [:]
        for datum in latest + recoveryMarks + series.flatMap(Self.modelSwitches) { marks[datum.id] = datum }

        self.points = kept
        windowNames = windows
        lineData = series.flatMap(Self.droppingPlateaus)
        markerData = marks.values.sorted {
            $0.timestamp != $1.timestamp ? $0.timestamp < $1.timestamp
                : (order[$0.window] ?? .max) < (order[$1.window] ?? .max)
        }
        latestValues = Dictionary(uniqueKeysWithValues: latest.map { ($0.window, $0.remaining) })
        latestDatumIDs = Set(latest.map(\.id))
        changeEvents = Self.newestFirst(changes, order: order)
        dropEvents = changeEvents.filter { !$0.isRecovery }
        recoveryEvents = changeEvents.filter(\.isRecovery)
        self.activityEvents = activityEvents.reversed()
        hoverSamples = hover
    }

    /// 新的在前；同一分钟里按窗口顺序。
    private static func newestFirst(_ events: [QuotaChangeEvent], order: [String: Int]) -> [QuotaChangeEvent] {
        events.sorted {
            $0.timestamp != $1.timestamp ? $0.timestamp > $1.timestamp
                : (order[$0.window] ?? .max) < (order[$1.window] ?? .max)
        }
    }

    /// 本机留着的全部快照里最后一次回升（不跟着图表的时间范围走），只描述读数，不推断原因。
    static func latestRecovery(from points: [QuotaHistoryPoint], tool: QuotaHistoryTool,
                               selectedWindows: [String]? = nil) -> QuotaChangeEvent? {
        let windows = tool.windowNames.filter { selectedWindows?.contains($0) ?? true }
        var last: [String: (timestamp: Int, remaining: Double)] = [:]
        var found: QuotaChangeEvent?
        for point in points {
            for window in windows {
                guard let value = tool.remaining(window, at: point) else { continue }
                if let before = last[window], isRecovery(from: before.remaining, to: value) {
                    found = QuotaChangeEvent(
                        timestamp: Date(timeIntervalSince1970: TimeInterval(point.timestamp)),
                        durationMinutes: max(1, (point.timestamp - before.timestamp) / 60),
                        window: window, previousRemaining: before.remaining, remaining: value,
                        activity: tool.activity(window, at: point))
                }
                last[window] = (point.timestamp, value)
            }
        }
        return found
    }

    /// 按本地自然日算每个窗口用掉了多少（只用本机已有的快照）。新的日子在前，同一天按窗口顺序。
    ///
    /// 相邻两次读数下降了就记为消耗，记在后一次那天；上升不抵扣（周额度是滚动窗口，旧用量过期会慢慢回升），
    /// 一次升够 `refillThreshold` 记一次回满。只有真说不清归属才标「约」：下降跨过零点、并且落点离那天的
    /// 开头 / 结尾超过 `edgeTolerance`；以及最早那天开头就缺采样（更早没有记录）。
    static func dailyConsumption(
        from points: [QuotaHistoryPoint],
        tool: QuotaHistoryTool,
        calendar: Calendar = .current,
        refillThreshold: Double = 10,
        edgeTolerance: TimeInterval = 2 * 3600
    ) -> [QuotaDailyConsumption] {
        struct Tally {
            var consumed = 0.0
            var refills = 0
            var firstSeen = Int.max
            var unsure = false
        }
        func midnight(_ timestamp: Int) -> Date {
            calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(timestamp)))
        }
        let windows = tool.windowNames
        var tallies = [[Date: Tally]](repeating: [:], count: windows.count)
        var last = [(timestamp: Int, remaining: Double)?](repeating: nil, count: windows.count)

        for point in points.sorted(by: { $0.timestamp < $1.timestamp }) {
            let day = midnight(point.timestamp)
            for (slot, window) in windows.enumerated() {
                guard let value = tool.remaining(window, at: point) else { continue }
                var tally = tallies[slot][day] ?? Tally()
                tally.firstSeen = min(tally.firstSeen, point.timestamp)
                if let before = last[slot] {
                    if value < before.remaining {
                        tally.consumed += before.remaining - value
                        let beforeDay = midnight(before.timestamp)
                        if beforeDay != day {
                            if TimeInterval(point.timestamp) - day.timeIntervalSince1970 > edgeTolerance {
                                tally.unsure = true
                            }
                            let beforeDayEnd = calendar.date(byAdding: .day, value: 1, to: beforeDay) ?? beforeDay
                            if beforeDayEnd.timeIntervalSince1970 - TimeInterval(before.timestamp) > edgeTolerance {
                                tallies[slot][beforeDay]?.unsure = true
                            }
                        }
                    } else if value - before.remaining >= refillThreshold {
                        tally.refills += 1
                    }
                }
                tallies[slot][day] = tally
                last[slot] = (point.timestamp, value)
            }
        }

        var rows: [(slot: Int, row: QuotaDailyConsumption)] = []
        for (slot, byDay) in tallies.enumerated() {
            let oldest = byDay.keys.min()
            for (day, tally) in byDay {
                let startsLate = day == oldest
                    && TimeInterval(tally.firstSeen) - day.timeIntervalSince1970 > edgeTolerance
                rows.append((slot, QuotaDailyConsumption(dayStart: day, window: windows[slot],
                                                         consumed: tally.consumed, refills: tally.refills,
                                                         isComplete: !tally.unsure && !startsLate)))
            }
        }
        return rows.sorted { $0.row.dayStart != $1.row.dayStart ? $0.row.dayStart > $1.row.dayStart : $0.slot < $1.slot }
            .map(\.row)
    }

    /// 离 `date` 最近的那一分钟；两边一样近取早的。
    func nearestHoverSample(to date: Date) -> QuotaHoverSample? {
        guard let first = hoverSamples.first, let final = hoverSamples.last else { return nil }
        // 第一个不早于 date 的样本。
        var low = 0, high = hoverSamples.count
        while low < high {
            let mid = (low + high) / 2
            if hoverSamples[mid].timestamp < date { low = mid + 1 } else { high = mid }
        }
        if low == 0 { return first }
        if low == hoverSamples.count { return final }
        let earlier = hoverSamples[low - 1], later = hoverSamples[low]
        return date.timeIntervalSince(earlier.timestamp) <= later.timestamp.timeIntervalSince(date) ? earlier : later
    }

    /// 阶梯线只需要每次变值的两侧：平台中间的点去掉，首尾保留，图上看起来一模一样。
    private static func droppingPlateaus(_ series: [QuotaChartDatum]) -> [QuotaChartDatum] {
        guard series.count > 2 else { return series }
        let inner = series.indices.dropFirst().dropLast().filter { index in
            series[index].remaining != series[index - 1].remaining
                || series[index].remaining != series[index + 1].remaining
        }
        return [series[0]] + inner.map { series[$0] } + [series[series.count - 1]]
    }

    /// 一条线上「这一分钟在用的模型和上一分钟不一样」的点（没有活动的分钟不算）。
    private static func modelSwitches(_ series: [QuotaChartDatum]) -> [QuotaChartDatum] {
        var previous: String?
        var hits: [QuotaChartDatum] = []
        for datum in series {
            let models = datum.activity
                .map { $0.model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
                .sorted()
            let key = models.isEmpty ? nil : models.joined(separator: "\u{1F}")
            if let key, key != previous { hits.append(datum) }
            previous = key
        }
        return hits
    }
}
