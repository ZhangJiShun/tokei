import Foundation

// 额度轨迹的纯计算：从分钟快照里取出每条线、事件、悬停样本和每日消耗。口径见 docs/app-spec/stats.md 第 2 节。

/// Antigravity 的额度按模型组分开记，每组画一条线；原始值是快照里存的模型组 id。
enum AntigravityHistoryWindow: String, CaseIterable {
    case geminiWeek = "antigravity-gemini-weekly", thirdPartyWeek = "antigravity-3p-weekly", argonWeek = "antigravity-gemini-argon-weekly"

    /// 数据里用的窗口名（给人看时再过 L()）。
    var title: String { Self.windowTitles[self] ?? rawValue }

    private static let windowTitles: [AntigravityHistoryWindow: String] = [
        .geminiWeek: "Gemini 周", // l10n-ignore
        .thirdPartyWeek: "Claude/GPT 周", // l10n-ignore
        .argonWeek: "Gemini 4 Argon 周", // l10n-ignore
    ]

    init?(title: String) {
        guard let found = Self.allCases.first(where: { $0.title == title }) else { return nil }
        self = found
    }
}

/// 有额度轨迹的工具；原始值就是切换条上显示的名字。
enum QuotaHistoryTool: String, CaseIterable {
    case claude = "Claude Code", codex = "Codex"
    case grok = "Grok", antigravity = "Antigravity"

    /// 这个工具有哪几个额度窗口。这里是数据里的名字，历史按它存；显示时再过 L()。
    var windowNames: [String] { laneNames }

    private var laneNames: [String] {
        switch self {
        case .claude: ["5 小时", "周 · 全部", "周 · Fable"] // l10n-ignore
        case .codex: ["周"] // l10n-ignore
        // Grok 的周期有周有月，也没有逐模型 token 增量：只设一个叫「额度」的窗口，不带用量标记。
        case .grok: ["额度"] // l10n-ignore
        case .antigravity: AntigravityHistoryWindow.allCases.map(\.title)
        }
    }

    /// 某个快照里指定窗口还剩多少（0~100）；没读到、或读数不合法时为空。
    func left(_ window: String, at point: QuotaHistoryPoint) -> Double? {
        if self == .antigravity {
            guard let group = AntigravityHistoryWindow(title: window),
                  let reading = point.antigravityLeft?[group.rawValue],
                  reading >= 0, reading <= 100 else { return nil }
            return reading
        }
        guard let slot = windowNames.firstIndex(of: window) else { return nil }
        switch self {
        case .codex: return slot == 0 ? point.codexWeekLeft : nil
        case .grok: return slot == 0 ? point.grokLeft : nil
        default: return [point.claudeFiveHourLeft, point.claudeWeekLeft, point.claudeFableLeft][slot]
        }
    }

    /// 这一分钟本机各模型新增的 token（只有 Claude、Codex 记了）。
    func usage(at point: QuotaHistoryPoint) -> [QuotaModelActivity] {
        switch self {
        case .claude: return point.claudeUse
        case .codex: return point.codexUse
        case .grok, .antigravity: return []
        }
    }

    /// 与某个窗口有关的模型用量：Fable 周额度只看 Fable 系列模型，其余窗口看全部。
    func usage(_ window: String, at point: QuotaHistoryPoint) -> [QuotaModelActivity] {
        let everything = usage(at: point)
        if self == .claude, window == windowNames[2] {
            return everything.filter { $0.model.localizedCaseInsensitiveContains("fable") }
        }
        return everything
    }
}

/// 曲线上的一个点：某个窗口在某一分钟的剩余百分比。
struct QuotaChartDatum {
    let time: Date
    let left: Double
    let lane: String
    let usage: [QuotaModelActivity]
}

/// 同一窗口相邻两次读数之间一次明显的变化（用掉了一截，或回升）。
struct QuotaChangeEvent {
    let time: Date
    /// 与上一次读数相隔多少分钟（至少 1）。
    let minutes: Int
    let lane: String
    let before: Double
    let left: Double
    let usage: [QuotaModelActivity]

    var change: Double { left - before }
    var drop: Double { before - left }
    var isRecovery: Bool { left > before }
    var isFullRecovery: Bool { isRecovery && left == 100 }
}

/// 某一分钟里本机用过哪些模型（时间轴上的活动标记）。
struct QuotaActivityEvent {
    let stamp: Int
    let usage: [QuotaModelActivity]
}

struct QuotaHoverRow {
    let lane: String
    let left: Double
}

/// 鼠标停在某一分钟上时要显示的内容。
struct QuotaHoverSample {
    let time: Date
    let rows: [QuotaHoverRow]
    let usage: [QuotaModelActivity]
}

/// 某个本地自然日里，一个窗口被用掉了多少个百分点。
struct QuotaDailyConsumption {
    let day: Date
    let lane: String
    /// 当天所有下降之和；回升不抵扣。
    let spent: Double
    /// 当天出现「大幅回升」的次数。
    let refills: Int
    /// 为 false 表示说不准归属，界面上标「约」。
    let isComplete: Bool
}

/// 图表需要的东西一次算好（页面每次刷新算一遍，耗时随快照数线性增长）。
struct QuotaHistoryProjection: Sendable {
    let points: [QuotaHistoryPoint]
    let windowNames: [String]
    /// 去掉平台中间点后的折线点，按窗口依次排。
    let lineData: [QuotaChartDatum]
    /// 要画圆点的位置：每条线的最新点、回升点、换了一批模型的点。
    let markerData: [QuotaChartDatum]
    let latestValues: [String: Double]
    let latestDatumIDs: Set<String>
    /// 以下三组都是新的在前。
    let changeEvents: [QuotaChangeEvent]
    let dropEvents: [QuotaChangeEvent]
    let recoveryEvents: [QuotaChangeEvent]
    let activityEvents: [QuotaActivityEvent]
    /// 旧的在前，每个有读数的分钟一条。
    let hoverSamples: [QuotaHoverSample]

    /// 回升：一次升够 10 个点，或升到正好 100（哪怕只升了一点点）。
    static func isRecovery(from previous: Double, to current: Double) -> Bool {
        let rise = current - previous
        return rise >= 10 || (current == 100 && rise >= 0.05)
    }

    /// 小于 0.05 个点的下降当成读数抖动，不算变化。
    private static let jitterFloor = 0.05

    /// 上一次读数（用来和这次比）。
    private struct LastReading {
        let stamp: Int
        let left: Double
    }

    /// `selectedWindows` 非空时只算这几个窗口（Antigravity 只画有读数的模型组）；nil 表示全部。
    init(points: [QuotaHistoryPoint], tool: QuotaHistoryTool, selectedWindows: [String]? = nil) {
        let lanes = tool.windowNames.filter { selectedWindows?.contains($0) ?? true }
        let laneOrder = Dictionary(uniqueKeysWithValues: lanes.enumerated().map { ($1, $0) })
        // Antigravity 的快照里别的模型组也会有读数，这里只留与所选模型组有关的点。
        let relevant = tool == .antigravity
            ? points.filter { point in lanes.contains { tool.left($0, at: point) != nil } }
            : points // 其余工具不做筛选

        var lines = Array(repeating: [QuotaChartDatum](), count: lanes.count)
        var lastSeen = Array<LastReading?>(repeating: nil, count: lanes.count)
        var changeLog: [QuotaChangeEvent] = []
        var recoveries: [QuotaChartDatum] = []
        var activity: [QuotaActivityEvent] = []
        var hovers: [QuotaHoverSample] = []
        hovers.reserveCapacity(relevant.count)

        for point in relevant {
            let used = tool.usage(at: point)
            if !used.isEmpty { activity.append(QuotaActivityEvent(stamp: point.stamp, usage: used)) }
            let moment = Date(timeIntervalSince1970: TimeInterval(point.stamp))
            var rows: [QuotaHoverRow] = []
            for (slot, lane) in lanes.enumerated() {
                guard let value = tool.left(lane, at: point) else { continue }
                let datum = QuotaChartDatum(time: moment, left: value, lane: lane,
                                            usage: tool.usage(lane, at: point))
                lines[slot].append(datum)
                rows.append(QuotaHoverRow(lane: lane, left: value))
                if let prior = lastSeen[slot] {
                    let rose = Self.isRecovery(from: prior.left, to: value)
                    if rose || value - prior.left <= -Self.jitterFloor {
                        let gap = (point.stamp - prior.stamp) / 60
                        changeLog.append(QuotaChangeEvent(time: moment, minutes: max(1, gap), lane: lane,
                                                         before: prior.left, left: value, usage: datum.usage))
                        if rose { recoveries.append(datum) }
                    }
                }
                lastSeen[slot] = LastReading(stamp: point.stamp, left: value)
            }
            if !rows.isEmpty { hovers.append(QuotaHoverSample(time: moment, rows: rows, usage: used)) }
        }

        let newest = lines.compactMap(\.last)
        var marked: [String: QuotaChartDatum] = [:]
        for datum in newest + recoveries + lines.flatMap(Self.modelSwitches) { marked[datum.id] = datum }
        let sortedChanges = Self.newestFirst(changeLog, order: laneOrder)

        self.points = relevant
        self.windowNames = lanes
        self.lineData = lines.flatMap(Self.droppingPlateaus)
        self.markerData = marked.values.sorted { a, b in
            a.time == b.time ? (laneOrder[a.lane] ?? .max) < (laneOrder[b.lane] ?? .max) : a.time < b.time
        }
        self.latestValues = Dictionary(uniqueKeysWithValues: newest.map { ($0.lane, $0.left) })
        self.latestDatumIDs = Set(newest.map(\.id))
        self.changeEvents = sortedChanges
        self.dropEvents = sortedChanges.filter { !$0.isRecovery }
        self.recoveryEvents = sortedChanges.filter(\.isRecovery)
        self.activityEvents = Array(activity.reversed())
        self.hoverSamples = hovers
    }

    /// 新的在前；同一分钟里按窗口顺序。
    private static func newestFirst(_ events: [QuotaChangeEvent], order: [String: Int]) -> [QuotaChangeEvent] {
        events.sorted { a, b in
            a.time == b.time ? (order[a.lane] ?? .max) < (order[b.lane] ?? .max) : a.time > b.time
        }
    }

    /// 本机留着的全部快照里最近的一次回升（不跟图表的时间范围走），只描述读数、不推断原因。
    static func latestRecovery(from points: [QuotaHistoryPoint], tool: QuotaHistoryTool,
                               selectedWindows: [String]? = nil) -> QuotaChangeEvent? {
        let lanes = tool.windowNames.filter { selectedWindows?.contains($0) ?? true }
        var seen: [String: LastReading] = [:]
        var result: QuotaChangeEvent?
        for snapshot in points {
            for lane in lanes {
                guard let value = tool.left(lane, at: snapshot) else { continue }
                let prior = seen[lane]
                seen[lane] = LastReading(stamp: snapshot.stamp, left: value)
                guard let prior, isRecovery(from: prior.left, to: value) else { continue }
                result = QuotaChangeEvent(
                    time: Date(timeIntervalSince1970: TimeInterval(snapshot.stamp)),
                    minutes: max(1, (snapshot.stamp - prior.stamp) / 60), lane: lane,
                    before: prior.left, left: value, usage: tool.usage(lane, at: snapshot))
            }
        }
        return result
    }

    /// 按本地自然日算每个窗口用掉多少（只用本机已有的快照）。新的日子在前，同一天按窗口顺序。
    // 相邻两次读数下降就记为消耗，记在后一次所在的那天；上升不抵扣（周额度是滚动窗口，旧用量过期会慢慢回升），
    /// 升幅够 `refillThreshold` 则记一次回满。只有真说不清归属才标「约」：下降跨过零点、并且落点离那天的
    /// 开头 / 结尾超过 `edgeTolerance`；以及最早那天开头就缺采样（更早没有记录）。
    static func dailyConsumption(
        from snaps: [QuotaHistoryPoint],
        tool kind: QuotaHistoryTool,
        calendar cal: Calendar = .current,
        refillThreshold minRefill: Double = 10,
        edgeTolerance edgeSlack: TimeInterval = 2 * 3600
    ) -> Array<QuotaDailyConsumption> {
        /// 一个窗口在一天里的累计。
        struct DayTally {
            var spent = 0.0
            var refills: Int = 0
            var firstStamp = Int.max
            var uncertain = false
        }
        func dayStart(of stamp: Int) -> Date {
            cal.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(stamp)))
        }
        let lanes = kind.windowNames
        var perLane = Array(repeating: [Date: DayTally](), count: lanes.count)
        var lastSeen = Array<LastReading?>(repeating: nil, count: lanes.count)

        for point in snaps.sorted(by: { $0.stamp < $1.stamp }) {
            let today = dayStart(of: point.stamp)
            for (slot, lane) in lanes.enumerated() {
                guard let value = kind.left(lane, at: point) else { continue }
                var tally = perLane[slot][today] ?? DayTally()
                tally.firstStamp = min(tally.firstStamp, point.stamp)
                if let prior = lastSeen[slot] {
                    if value < prior.left {
                        tally.spent += prior.left - value
                        let priorDay = dayStart(of: prior.stamp)
                        if priorDay != today {
                            // 下降跨了零点：两头离边界太远就说不清算哪天的。
                            if TimeInterval(point.stamp) - today.timeIntervalSince1970 > edgeSlack {
                                tally.uncertain = true
                            }
                            let priorDayEnd = cal.date(byAdding: .day, value: 1, to: priorDay) ?? priorDay
                            if priorDayEnd.timeIntervalSince1970 - TimeInterval(prior.stamp) > edgeSlack {
                                perLane[slot][priorDay]?.uncertain = true
                            }
                        }
                    } else if value - prior.left >= minRefill {
                        tally.refills += 1
                    }
                }
                perLane[slot][today] = tally
                lastSeen[slot] = LastReading(stamp: point.stamp, left: value)
            }
        }

        var collected: [(slot: Int, entry: QuotaDailyConsumption)] = []
        for (slot, days) in perLane.enumerated() {
            let earliest = days.keys.min()
            for (day, tally) in days {
                // 最早那天开头就缺采样，当天的数也不完整。
                let missesStart = day == earliest
                    && TimeInterval(tally.firstStamp) - day.timeIntervalSince1970 > edgeSlack
                collected.append((slot, QuotaDailyConsumption(
                    day: day, lane: lanes[slot], spent: tally.spent, refills: tally.refills,
                    isComplete: !tally.uncertain && !missesStart)))
            }
        }
        collected.sort { a, b in
            a.entry.day == b.entry.day ? a.slot < b.slot : a.entry.day > b.entry.day
        }
        return collected.map(\.entry)
    }

    /// 离 `moment` 最近的那一分钟；左右一样近取早的。
    func nearestHoverSample(to moment: Date) -> QuotaHoverSample? {
        guard let earliest = hoverSamples.first, let latest = hoverSamples.last else { return nil }
        // 二分查找：第一个不早于 moment 的样本
        var low = 0, high = hoverSamples.count
        while low < high {
            let middle = (low + high) / 2
            if hoverSamples[middle].time < moment { low = middle + 1 } else { high = middle }
        }
        if low == 0 { return earliest }
        if low == hoverSamples.count { return latest }
        let earlier = hoverSamples[low - 1], later = hoverSamples[low]
        let toEarlier = moment.timeIntervalSince(earlier.time)
        let toLater = later.time.timeIntervalSince(moment)
        return toEarlier <= toLater ? earlier : later
    }

    /// 阶梯线只要每次变值的两侧：平台中间的点去掉，首尾保留，画出来完全一样。
    private static func droppingPlateaus(_ line: [QuotaChartDatum]) -> [QuotaChartDatum] {
        guard line.count > 2 else { return line }
        var kept = [line[0]]
        for index in 1..<(line.count - 1) {
            let value = line[index].left
            if value != line[index - 1].left || value != line[index + 1].left { kept.append(line[index]) }
        }
        kept.append(line[line.count - 1])
        return kept
    }

    /// 一条线上「这一分钟用的模型和上一分钟不一样」的点；没有用量的分钟不算切换，但会清空「上一分钟」。
    private static func modelSwitches(_ line: [QuotaChartDatum]) -> [QuotaChartDatum] {
        var previousSignature: String?
        return line.filter { datum in
            let models = datum.usage
                .map { $0.model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
            let signature: String? = models.isEmpty ? nil : models.sorted().joined(separator: "\u{1F}")
            defer { previousSignature = signature }
            return signature != nil && signature != previousSignature
        }
    }
}

extension AntigravityHistoryWindow: Identifiable {
    var id: String { rawValue }
}

extension QuotaHistoryTool: Identifiable {
    var id: String { rawValue }
}

extension QuotaChartDatum: Identifiable {
    var id: String { "\(Int(time.timeIntervalSince1970)):\(lane)" }
}

extension QuotaChangeEvent: Identifiable {
    var id: String { "\(Int(time.timeIntervalSince1970)):\(lane)" }
}

extension QuotaActivityEvent: Identifiable {
    var id: Int { stamp }
}

extension QuotaHoverRow: Identifiable {
    var id: String { lane }
}

extension QuotaHoverSample: Identifiable {
    var id: Int { Int(time.timeIntervalSince1970) / 60 }
}

extension QuotaDailyConsumption: Identifiable {
    var id: String { "\(Int(day.timeIntervalSince1970)):\(lane)" }
}
