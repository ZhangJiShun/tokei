import SwiftUI

// 总览页的「表盘」：把一个工具的几个额度窗口画成同心环。
//   · 外圈 60 格刻度 = 第一个窗口已经过去的时间（点亮的格子数）
//   · 每一环 = 一个窗口的剩余额度（5h / 周 / Fable 周…），越内越淡
//   · 环上的短竖线 = 匀速消耗时此刻应有的位置（配速）；环尾在竖线之前 = 用得偏快
//   · 中央 = 第一个窗口的重置倒计时

/// 一个额度窗口。`remaining` 是剩余 0…100（采集器给的是已用百分比，转换在 builder 里做）。
struct QuotaDialWindow: Identifiable, Equatable {
    var id: String
    var title: String
    var remaining: Double
    var reset: Int?
    /// 窗口总长（分钟）。周期长度未知的窗口（如 Kimi 订阅）为 nil：画不出刻度与配速。
    var windowMinutes: Double?
    var stale: Bool = false
    /// 进度条按时间走而不是按用量走（如 Zed 订阅周期）：不算配速。
    var timeBased: Bool = false
    /// 窗口自带的颜色（如 Fable 周沿用卡片上的橙色）；nil 用工具色。
    var tint: Color?
    var updated: Int? = nil

    func minutesToReset(now: Date = Date()) -> Double? {
        guard let reset else { return nil }
        return (Double(reset) - now.timeIntervalSince1970) / 60
    }

    /// 重置时刻已过：这个窗口的旧读数作废（采集器也会把它标成过期），要等下次读数。
    func resetPassed(now: Date = Date()) -> Bool {
        guard let m = minutesToReset(now: now) else { return false }
        return m <= 0
    }

    /// 总览里这个窗口的那一行；规则见 `QuotaPace.line`。
    func paceLine(now: Date = Date()) -> QuotaPace.Line? {
        QuotaPace.line(remainingPct: remaining, minutesToReset: minutesToReset(now: now),
                       windowMinutes: windowMinutes, stale: stale, timeBased: timeBased)
    }

    /// 配速：只有读数新鲜、窗口总长已知、还没过重置时刻时才有。
    func pace(now: Date = Date()) -> QuotaPace? {
        guard !stale, !timeBased, let total = windowMinutes, let rem = minutesToReset(now: now) else { return nil }
        return QuotaPace.evaluate(remainingPct: remaining, minutesToReset: rem, windowMinutes: total)
    }
}

struct QuotaDialTool: Identifiable, Equatable {
    var id: String
    /// 表盘标题（如 Claude Code）与切换按钮上的短名（如 Claude）。
    var name: String
    var shortName: String
    var tint: Color
    var windows: [QuotaDialWindow]
    var plan: String?
    var updated: Int?
    /// Claude 桌面版登录了多个账号时，这块表盘属于第几个账号（角标数字）；其余工具为 nil。
    var accountNumber: Int?
    /// 这个账号是否「当前登录」（读数最新）；非账号表盘为 nil。
    var accountLive: Bool?
}

/// 从 `Usage` 里取各工具的额度窗口。哪些工具显示、叫什么、什么颜色，由总览的卡片列表决定。
enum QuotaDialBuilder {
    static func windows(forToolID id: String, usage u: UsageSnapshot) -> (windows: [QuotaDialWindow], plan: String?, updated: Int?)? {
        var w: [QuotaDialWindow] = []
        var plan: String?
        var updated: Int?
        // 「claude#2」= Claude 的第 2 个账号（桌面版登录了多个账号时才有）。
        if id.hasPrefix("claude#"), let number = Int(id.dropFirst(7)),
           let a = u.claudeStat.accountRows?.first(where: { $0.accountBadge == number }) {
            w = claudeWindows(q5: a.fiveHourPct, q5Reset: a.fiveHourResetAt, q5Stale: a.fiveHourStale,
                              q7: a.weekPct, q7Reset: a.weekResetAt, q7Stale: a.weekStale,
                              qf: a.fableWeekPct, qfReset: a.fableWeekResetAt, qfStale: a.fableWeekStale)
            return w.isEmpty ? nil : (w, nil, a.quotaUpdatedAt)
        }
        switch id {
        case "claude":
            let c = u.claudeStat
            w = claudeWindows(q5: c.fiveHourPct, q5Reset: c.fiveHourResetAt, q5Stale: c.fiveHourStale,
                              q7: c.weekPct, q7Reset: c.weekResetAt, q7Stale: c.weekStale,
                              qf: c.fableWeekPct, qfReset: c.fableWeekResetAt, qfStale: c.fableWeekStale)
            updated = c.quotaUpdatedAt
        case "codex":
            let x = u.codexStat
            if let p = x.fiveHourPercent {
                w.append(.init(id: "5h", title: "5h", remaining: 100 - p, reset: x.fiveHourResetTime,
                               windowMinutes: 300, stale: x.fiveHourIsStale == true))
            }
            if let p = x.weekPercent {
                w.append(.init(id: "week", title: L("周"), remaining: 100 - p, reset: x.weekResetTime,
                               windowMinutes: 10080, stale: x.weekIsStale == true))
            }
            plan = x.planName
            updated = x.quotaUpdatedAt
        case "kimicode":
            let x = u.kimicodeStat
            if let p = x.fiveHourPercent {
                w.append(.init(id: "5h", title: "5h", remaining: 100 - p, reset: x.fiveHourResetTime,
                               windowMinutes: 300, stale: x.fiveHourIsStale == true))
            }
            if let p = x.weekPercent {
                // 接口没说订阅周期是周还是月，所以只有倒计时，没有刻度和配速。
                w.append(.init(id: "sub", title: L("订阅"), remaining: 100 - p, reset: x.weekResetTime,
                               windowMinutes: nil, stale: x.weekIsStale == true))
            }
            plan = x.planName?.replacingOccurrences(of: "LEVEL_", with: "")
            updated = x.quotaUpdatedAt
        case "grok":
            let g = u.grokStat
            if let p = g.usedPctNow {
                let weekly = g.cycleKind == "week"
                w.append(.init(id: "cycle", title: weekly ? L("周") : L("月"), remaining: 100 - p, reset: g.resetEpoch,
                               windowMinutes: weekly ? 10080 : nil, stale: g.staleFlag == true))
            }
            plan = g.planName
            updated = g.quotaUpdatedAt
        case "doubaowork":
            // 豆包额度要连接账号才有；读数过期或瞬断（仍保留旧窗口）时标成过期保留展示，不从菜单栏/悬停卡抹掉。
            // 只有额度包（按点数计、没有窗口）时不进窗口路径：菜单栏和悬停卡片另走点数显示（MenuBarDynamic.packageResult）。
            guard let q = u.doubaoWorkStat.quotaSnapshot, !q.quotaWindows.isEmpty,
                  q.snapshotState == "connected" || q.snapshotState == "unavailable" else { return nil }
            w = q.quotaWindows.sorted { $0.windowCode < $1.windowCode }.map { x in
                let spanMinutes: Double? = {
                    if x.startMs > 0, x.endMs > x.startMs {
                        return max(1, Double(x.endMs - x.startMs) / 60_000)
                    }
                    return x.windowCode == 1 ? 300 : nil
                }()
                return .init(id: x.windowID, title: x.rowCaption, remaining: x.remainingPoints, reset: x.resetEpoch,
                             windowMinutes: spanMinutes, stale: !q.isRecent())
            }
            updated = q.updatedEpoch
        case "gemini": return provider(u.antigravityStat)
        case "cursor": return provider(u.cursorStat)
        case "zed": return provider(u.zedStat)
        case "sub2api": return provider(u.sub2apiStat)
        case "zai": return provider(u.zaiStat)
        case "grok-bot": return provider(u.grokBotStat.quotaSnapshot)
        case "devin": return provider(u.devinStat.quotaSnapshot)
        case "minimax": return provider(u.minimaxStat.quotaSnapshot)
        case "opencode":
            guard UserDefaults.standard.bool(forKey: "openCodeGoQuotaEnabled") || RenderMode.isOfflineShot,
                  let q = u.opencodeStat.quotaSnapshot, q.isAvailable else { return nil }
            return provider(q)
        default: return nil
        }
        w = w.map { var x = $0; x.remaining = max(0, min(100, x.remaining)); return x }
        return w.isEmpty ? nil : (w, plan, updated)
    }

    /// Claude 的 5h / 周 / Fable 周三个窗口；整体视图与按账号视图共用。
    static func claudeWindows(q5: Double?, q5Reset: Int?, q5Stale: Bool?,
                              q7: Double?, q7Reset: Int?, q7Stale: Bool?,
                              qf: Double?, qfReset: Int?, qfStale: Bool?) -> [QuotaDialWindow] {
        var w: [QuotaDialWindow] = []
        if let q = q5 {
            w.append(.init(id: "5h", title: "5h", remaining: 100 - q, reset: q5Reset,
                           windowMinutes: 300, stale: q5Stale == true))
        }
        if let q = q7 {
            w.append(.init(id: "week", title: L("周"), remaining: 100 - q, reset: q7Reset,
                           windowMinutes: 10080, stale: q7Stale == true))
        }
        if let q = qf {
            w.append(.init(id: "fable", title: L("周 · Fable"), remaining: 100 - q, reset: qfReset,
                           windowMinutes: 10080, stale: qfStale == true, tint: Theme.warnOrange))
        }
        return w
    }

    /// 表盘当前选中的工具。「claude」这个旧选择在多账号时落到「当前登录」的账号上。
    static func resolve(selection id: String, in tools: [QuotaDialTool]) -> QuotaDialTool? {
        if let hit = tools.first(where: { $0.id == id }) { return hit }
        let accounts = tools.filter { $0.accountNumber != nil }
        let preferred = accounts.first(where: { $0.accountLive == true }) ?? accounts.first
        // 旧的「claude」选择、或还没选过时，多账号落在当前登录的账号上，而不是排在最前的那个。
        if id == "claude" || id.hasPrefix("claude#"), let preferred { return preferred }
        if let first = tools.first, first.accountNumber != nil, let preferred { return preferred }
        return tools.first
    }

    private static func provider(_ q: ProviderQuotaReport) -> (windows: [QuotaDialWindow], plan: String?, updated: Int?)? {
        let w: [QuotaDialWindow] = q.quotaWindows.compactMap { x in
            guard x.usageKnown, let used = x.usedShare else { return nil }
            return QuotaDialWindow(id: x.id, title: Lingo.data(x.windowHeading),
                                   remaining: max(0, min(100, 100 - used)), reset: x.resetEpoch,
                                   windowMinutes: x.windowLengthMin.map(Double.init), stale: q.windowIsStale(x),
                                   timeBased: x.id == "zed-cycle", updated: q.windowUpdated(x))
        }
        return w.isEmpty ? nil : (orderedForDial(w), q.planName, q.updatedEpoch)
    }

    /// Antigravity 的采集顺序是「周在前」；表盘外环和中央倒计时要和别的工具一致（5h 在前，周在后），
    /// 同一组模型（Gemini，再 Claude/GPT）里 5h 排在周前面。其他工具保持原顺序。
    static func orderedForDial(_ windows: [QuotaDialWindow]) -> [QuotaDialWindow] {
        guard windows.contains(where: { $0.id.hasPrefix("antigravity-") }) else { return windows }
        return windows.enumerated().sorted { a, b in
            let ka = QuotaPolicy.antigravityWindowOrderKey(a.element.id)
            let kb = QuotaPolicy.antigravityWindowOrderKey(b.element.id)
            return ka != kb ? ka < kb : a.offset < b.offset
        }.map(\.element)
    }
}

/// 窗口颜色：≤15% 红、15–30% 橙（与额度行同一套规则），否则窗口自带色或工具色。
func dialColor(_ w: QuotaDialWindow, tool: Color) -> Color {
    if w.stale { return (w.tint ?? tool).opacity(0.45) }
    return Theme.quotaTint(remaining: w.remaining, base: w.tint ?? tool)
}

