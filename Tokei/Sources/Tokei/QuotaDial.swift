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
    static func windows(forToolID id: String, usage u: Usage) -> (windows: [QuotaDialWindow], plan: String?, updated: Int?)? {
        var w: [QuotaDialWindow] = []
        var plan: String?
        var updated: Int?
        // 「claude#2」= Claude 的第 2 个账号（桌面版登录了多个账号时才有）。
        if id.hasPrefix("claude#"), let number = Int(id.dropFirst(7)),
           let a = u.claude.accounts?.first(where: { $0.number == number }) {
            w = claudeWindows(q5: a.q5, q5Reset: a.q5_reset, q5Stale: a.q5_stale,
                              q7: a.q7, q7Reset: a.q7_reset, q7Stale: a.q7_stale,
                              qf: a.qf, qfReset: a.qf_reset, qfStale: a.qf_stale)
            return w.isEmpty ? nil : (w, nil, a.q_updated)
        }
        switch id {
        case "claude":
            let c = u.claude
            w = claudeWindows(q5: c.q5, q5Reset: c.q5_reset, q5Stale: c.q5_stale,
                              q7: c.q7, q7Reset: c.q7_reset, q7Stale: c.q7_stale,
                              qf: c.qf, qfReset: c.qf_reset, qfStale: c.qf_stale)
            updated = c.q_updated
        case "codex":
            let x = u.codex
            if let p = x.p5 {
                w.append(.init(id: "5h", title: "5h", remaining: 100 - p, reset: x.r5,
                               windowMinutes: 300, stale: x.p5_stale == true))
            }
            if let p = x.pw {
                w.append(.init(id: "week", title: L("周"), remaining: 100 - p, reset: x.rw,
                               windowMinutes: 10080, stale: x.pw_stale == true))
            }
            plan = x.plan
            updated = x.q_updated
        case "kimicode":
            let x = u.kimicode
            if let p = x.p5 {
                w.append(.init(id: "5h", title: "5h", remaining: 100 - p, reset: x.r5,
                               windowMinutes: 300, stale: x.p5_stale == true))
            }
            if let p = x.pw {
                // 接口没说订阅周期是周还是月，所以只有倒计时，没有刻度和配速。
                w.append(.init(id: "sub", title: L("订阅"), remaining: 100 - p, reset: x.rw,
                               windowMinutes: nil, stale: x.pw_stale == true))
            }
            plan = x.plan?.replacingOccurrences(of: "LEVEL_", with: "")
            updated = x.q_updated
        case "grok":
            let g = u.grok
            if let p = g.pct {
                let weekly = g.window == "week"
                w.append(.init(id: "cycle", title: weekly ? L("周") : L("月"), remaining: 100 - p, reset: g.reset,
                               windowMinutes: weekly ? 10080 : nil, stale: g.stale == true))
            }
            plan = g.plan
            updated = g.q_updated
        case "doubaowork":
            // 豆包额度要连接账号才有；读数过期或瞬断（仍保留旧窗口）时标成过期保留展示，不从菜单栏/悬停卡抹掉。
            guard let q = u.doubaoWork.quota,
                  q.status == "connected" || (q.status == "unavailable" && !q.windows.isEmpty) else { return nil }
            w = q.windows.sorted { $0.window_type < $1.window_type }.map { x in
                let spanMinutes: Double? = {
                    if x.start_time_ms > 0, x.end_time_ms > x.start_time_ms {
                        return max(1, Double(x.end_time_ms - x.start_time_ms) / 60_000)
                    }
                    return x.window_type == 1 ? 300 : nil
                }()
                return .init(id: x.windowID, title: x.label, remaining: x.remaining, reset: x.reset,
                             windowMinutes: spanMinutes, stale: !q.isFresh())
            }
            updated = q.updated
        case "gemini": return provider(u.antigravity)
        case "cursor": return provider(u.cursor)
        case "zed": return provider(u.zed)
        case "sub2api": return provider(u.sub2api)
        case "zai": return provider(u.zai)
        case "grok-bot": return provider(u.grokBot.quota)
        case "devin": return provider(u.devin.quota)
        case "minimax": return provider(u.minimax.quota)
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

    private static func provider(_ q: ProviderQuotaStat) -> (windows: [QuotaDialWindow], plan: String?, updated: Int?)? {
        let w: [QuotaDialWindow] = q.windows.compactMap { x in
            guard x.usage_known, let used = x.used_pct else { return nil }
            return QuotaDialWindow(id: x.id, title: L10n.data(x.title),
                                   remaining: max(0, min(100, 100 - used)), reset: x.reset,
                                   windowMinutes: x.window_minutes.map(Double.init), stale: q.stale,
                                   timeBased: x.id == "zed-cycle")
        }
        return w.isEmpty ? nil : (orderedForDial(w), q.plan, q.updated)
    }

    /// Antigravity 的采集顺序是「周在前」；表盘外环和中央倒计时要和别的工具一致（5h 在前，周在后），
    /// 同一组模型（Gemini，再 Claude/GPT）里 5h 排在周前面。其他工具保持原顺序。
    static func orderedForDial(_ windows: [QuotaDialWindow]) -> [QuotaDialWindow] {
        guard windows.contains(where: { $0.id.hasPrefix("antigravity-") }) else { return windows }
        func key(_ w: QuotaDialWindow) -> (Int, Int) {
            if w.id == "antigravity-gemini-argon-weekly" { return (2, 1) }
            let group = w.id.hasPrefix("antigravity-gemini-") ? 0 : (w.id.hasPrefix("antigravity-3p-") ? 1 : 2)
            return (group, w.id.hasSuffix("-5h") || w.id.hasSuffix("5h") ? 0 : 1)
        }
        return windows.enumerated().sorted { a, b in
            let ka = key(a.element), kb = key(b.element)
            return ka != kb ? ka < kb : a.offset < b.offset
        }.map(\.element)
    }
}

/// 窗口颜色：≤15% 红、15–30% 橙（与额度行同一套规则），否则窗口自带色或工具色。
private func dialColor(_ w: QuotaDialWindow, tool: Color) -> Color {
    if w.stale { return (w.tint ?? tool).opacity(0.45) }
    return Theme.quotaTint(remaining: w.remaining, base: w.tint ?? tool)
}

private func dialTone(_ remaining: Double) -> QuotaPace.Tone {
    remaining <= 15 ? .crit : remaining <= 30 ? .warn : .ok
}

private func toneColor(_ tone: QuotaPace.Tone) -> Color {
    switch tone {
    case .ok: return Theme.okGreen
    case .warn: return Theme.warnOrange
    case .crit: return Theme.warnRed
    }
}

// MARK: - 表盘本体

private struct TickShape: Shape {
    var indices: [Int]
    func path(in rect: CGRect) -> Path {
        let k = rect.width / 260
        let c = CGPoint(x: rect.midX, y: rect.midY)
        var p = Path()
        for i in indices {
            let long = i % 5 == 0
            let a = (Double(i) * 6 - 90) * .pi / 180
            let r1 = (long ? 112.0 : 115.0) * k, r2 = 123.0 * k
            p.move(to: CGPoint(x: c.x + r1 * cos(a), y: c.y + r1 * sin(a)))
            p.addLine(to: CGPoint(x: c.x + r2 * cos(a), y: c.y + r2 * sin(a)))
        }
        return p
    }
}

private struct PaceMarkShape: Shape {
    var fraction: Double      // 0…1，从 12 点钟方向顺时针
    var radius: Double        // 环半径（260 视口）
    var stroke: Double
    /// 配速竖线跟着环一起滑到新位置，而不是跳过去。
    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }
    func path(in rect: CGRect) -> Path {
        let k = rect.width / 260
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let a = (fraction * 360 - 90) * .pi / 180
        let r1 = (radius - stroke / 2 - 2) * k, r2 = (radius + stroke / 2 + 2) * k
        var p = Path()
        p.move(to: CGPoint(x: c.x + r1 * cos(a), y: c.y + r1 * sin(a)))
        p.addLine(to: CGPoint(x: c.x + r2 * cos(a), y: c.y + r2 * sin(a)))
        return p
    }
}

struct QuotaDialView: View {
    var tool: QuotaDialTool
    var size: CGFloat

    private let threeRadii: [Double] = [100, 84, 68]
    private let threeStrokes: [Double] = [9, 8, 7]
    private let fourRadii: [Double] = [103, 90, 77, 64]
    private let fourStrokes: [Double] = [7.5, 7, 6.5, 6]

    var body: some View {
        let k = size / 260
        let wins = Array(tool.windows.prefix(4))
        let radii = wins.count >= 4 ? fourRadii : threeRadii
        let strokes = wins.count >= 4 ? fourStrokes : threeStrokes
        let now = Date()
        let first = wins.first
        // 第一个窗口已过去的比例决定点亮多少格刻度。
        let lit: Int = {
            guard let w = first, !w.resetPassed(now: now), let total = w.windowMinutes, let rem = w.minutesToReset(now: now), total > 0 else { return 0 }
            return max(0, min(60, Int(((1 - min(rem, total) / total) * 60).rounded())))
        }()
        let all = Array(0..<60)
        ZStack {
            TickShape(indices: all.filter { $0 % 5 != 0 && $0 >= lit })
                .stroke(Theme.tTertiary.opacity(0.5), style: StrokeStyle(lineWidth: 1 * k, lineCap: .round))
            TickShape(indices: all.filter { $0 % 5 == 0 && $0 >= lit })
                .stroke(Theme.tTertiary.opacity(0.85), style: StrokeStyle(lineWidth: 1.8 * k, lineCap: .round))
            TickShape(indices: all.filter { $0 < lit && $0 % 5 != 0 })
                .stroke(Theme.accent, style: StrokeStyle(lineWidth: 1 * k, lineCap: .round))
            TickShape(indices: all.filter { $0 < lit && $0 % 5 == 0 })
                .stroke(Theme.accent, style: StrokeStyle(lineWidth: 1.8 * k, lineCap: .round))

            ForEach(Array(wins.enumerated()), id: \.offset) { i, w in
                let r = radii[i], sw = strokes[i]
                Circle()
                    .stroke(Theme.trackFill, lineWidth: sw * k)
                    .frame(width: 2 * r * k, height: 2 * r * k)
                Circle()
                    .trim(from: 0, to: max(0.0001, min(1, w.resetPassed(now: now) ? 0 : w.remaining / 100)))
                    .stroke(dialColor(w, tool: tool.tint),
                            style: StrokeStyle(lineWidth: sw * k, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 2 * r * k, height: 2 * r * k)
                    // 窗口自带色、告急色保持满色；同色的几环才用透明度分层。
                    .opacity(w.resetPassed(now: now) ? 0
                             : w.tint == nil && dialTone(w.remaining) == .ok ? WindowTier.opacity(i) : 1)
                if let pace = w.pace(now: now) {
                    PaceMarkShape(fraction: pace.expectedRemaining, radius: r, stroke: sw)
                        .stroke(Theme.tPrimary, style: StrokeStyle(lineWidth: 2.2 * k, lineCap: .round))
                }
            }
            centre(first, k: k, now: now)
        }
        .frame(width: size, height: size)
    }

    /// 表盘中央用的窗口名：去掉「Gemini 」这类工具前缀。
    static func centreTitle(_ title: String) -> String {
        for prefix in ["Gemini "] where title.hasPrefix(prefix) && title.count > prefix.count {
            return String(title.dropFirst(prefix.count))
        }
        return title
    }

    /// 中央：第一个窗口的重置倒计时（不足一天 h:mm，超过一天 XdYh），没有重置时间时直接写剩余 %。
    @ViewBuilder
    private func centre(_ w: QuotaDialWindow?, k: CGFloat, now: Date) -> some View {
        if let w {
            let rem = w.minutesToReset(now: now)
            let reset = w.resetPassed(now: now)
            let days = (rem ?? 0) >= 1440
            let big: String = {
                guard let rem else { return "\(Int(w.remaining.rounded()))%" }
                if rem <= 0 { return "—" }
                if days {
                    let h = Int((rem / 60).rounded())
                    return "\(h / 24)d\(h % 24)h"
                }
                let m = Int(rem.rounded())
                return "\(m / 60):" + String(format: "%02d", m % 60)
            }()
            let bigSize = Theme.fontSize(days ? 34 : 46) * k
            let smallSize = Theme.fontSize(11) * k
            // 偏旧的读数整体压暗；倒计时用的是绝对重置时刻，数字保留。
            VStack(spacing: 2 * k) {
                Text(big)
                    .font(.system(size: bigSize, weight: .light).monospacedDigit())
                    .tracking(-0.02 * bigSize)
                    .foregroundStyle(w.stale ? Theme.tTertiary : Theme.tPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .numberTransition(big)
                if reset {
                    // 窗口已重置：旧百分比作废，不再显示。
                    Text(L("%@ 已重置", w.title))
                        .font(.system(size: smallSize))
                        .foregroundStyle(Theme.tSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Text(L("等下次读数"))
                        .font(.system(size: smallSize * 0.95))
                        .foregroundStyle(Theme.tTertiary)
                } else {
                    if rem != nil {
                        Text(L("后重置"))
                            .font(.system(size: smallSize))
                            .foregroundStyle(w.stale ? Theme.tTertiary : Theme.tSecondary)
                    }
                    // 中央空间只有环内一小块：窗口名去掉工具前缀（「Gemini 周」→「周」，下方已写明是哪个工具），
                    // 仍然过长时整体缩小，不让文字顶到环上。
                    Text(L("%@ 剩余 %@%%", Self.centreTitle(w.title), "\(Int(w.remaining.rounded()))"))
                        .font(.num(smallSize * 0.95))
                        .foregroundStyle(Theme.tTertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .numberTransition(w.remaining.rounded())
                }
            }
            .frame(width: 130 * k)
        }
    }
}

// MARK: - 表盘页（表盘 + 右侧说明 + 工具切换）

struct QuotaDialSection: View {
    var tools: [QuotaDialTool]
    @Binding var selectedID: String

    var body: some View {
        if let tool = QuotaDialBuilder.resolve(selection: selectedID, in: tools) {
            VStack(spacing: 10) {
                // 切换工具、或后台刷新带来新读数：环从旧值长到新值、颜色渐变、数字滚动；
                // 右边的说明文字跟着淡换。
                QuotaDialView(tool: tool, size: 224)
                    .animation(Motion.ring, value: tool)
                    // 皮肤近景（篝火、小猫）对齐这个表盘。
                    .skinSceneAnchor(.dial)
                side(tool)
                    .animation(Motion.value, value: tool)
            }
        }
    }

    private func side(_ tool: QuotaDialTool) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                // 名字、角标、登录状态、说明图标放进同一个「垂直居中」的小组：
                // 基线对齐会让圆形角标、带圆点的状态、图标各自偏上或偏下；右边的时间戳仍按这一组的基线对齐。
                HStack(alignment: .center, spacing: 8) {
                    Text(tool.name)
                        .font(.system(size: Theme.fontSize(17), weight: .semibold))
                        .foregroundStyle(Theme.tPrimary)
                        .lineLimit(1)
                    if let number = tool.accountNumber {
                        AccountBadge(number: number, tint: tool.tint)
                        accountStatus(live: tool.accountLive == true)
                    }
                    // 表盘图例放在这里：悬停才出，不再整块表盘都挂着提示。
                    Image(systemName: "info.circle")
                        .font(.system(size: Theme.fontSize(11)))
                        .foregroundStyle(Theme.tTertiary)
                        .iconTip(L("表盘：\n外圈刻度 = 窗口已过去的时间\n环 = 剩余额度\n竖线 = 匀速消耗时应有的位置"))
                }
                Spacer(minLength: 4)
                if let badge = staleBadge(tool) {
                    // 偏旧：借用时间戳的位置，变成橙色的「N 小时前读到」，不多占一行。
                    HStack(spacing: 4) {
                        Image(systemName: "clock")
                            .font(.system(size: Theme.fontSize(9.5), weight: .semibold))
                        Text(badge)
                            .font(.num(Theme.fontSize(10.5)))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Theme.warnOrange)
                    .tip(L("读数之后用掉的部分没算进来，实际剩余只会更少。下次用到这个工具时会自动刷新。"))
                } else if let updated = tool.updated {
                    // 窗口已重置时不是「更新」而是「读于」：这是最后一次读到的时间。
                    let stamp = tool.windows.contains(where: { $0.stale || $0.resetPassed(now: Date()) })
                        ? L("读于 %@", Fmt.reset(updated))
                        : L("更新 %@", Fmt.reset(updated))
                    Text(stamp + (tool.plan.map { " · \($0)" } ?? ""))
                        .font(.num(Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.tSecondary)
                        .lineLimit(1)
                } else if let plan = tool.plan {
                    Text(plan).font(.num(Theme.fontSize(10.5))).foregroundStyle(Theme.tSecondary)
                }
            }
            windowRows(tool)
            // 工具切换条：上下各留 14pt，和别的区块一致。
            complications
                .padding(.top, 5)
                .padding(.bottom, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 账号状态：当前登录（绿点）/ 未登录（橙字，读数是它最后一次读到的）。
    private func accountStatus(live: Bool) -> some View {
        HStack(spacing: 4) {
            if live { Circle().fill(Theme.okGreen).frame(width: 6, height: 6) }
            Text(live ? L("当前登录") : L("未登录"))
                .font(.system(size: Theme.fontSize(10.5), weight: .medium))
                .foregroundStyle(live ? Theme.okGreen : Theme.warnOrange)
                .lineLimit(1)
        }
        .tip(live ? L("读数最新的账号，也就是桌面版现在登录的这个。")
                  : L("桌面版现在没登录这个账号，下面是它最后一次读到的额度，重置倒计时照常走。"))
    }

    /// 偏旧提示：有读数过期但重置时刻还没到（读数只会偏高）。窗口都已重置时不显示，表盘中央已经说了。
    private func staleBadge(_ tool: QuotaDialTool, now: Date = Date()) -> String? {
        guard tool.windows.contains(where: { $0.stale && !$0.resetPassed(now: now) }) else { return nil }
        guard let updated = tool.updated else { return L("读数偏旧") }
        return Self.ageText(seconds: now.timeIntervalSince1970 - Double(updated))
    }

    static func ageText(seconds: Double) -> String {
        let minutes = max(1, Int((seconds / 60).rounded(.down)))
        if minutes < 60 { return L("%@ 分钟前读到", "\(minutes)") }
        let hours = minutes / 60
        if hours < 48 { return L("%@ 小时前读到", "\(hours)") }
        return L("%@ 天前读到", "\(hours / 24)")
    }

    /// 每个窗口一行：圆点（窗口色，告急变橙 / 红，偏旧变淡）+ 窗口名，右边「剩余 xx% · 结论」。
    /// 不依赖具体工具，规则见 `QuotaPace.line`；没有结论的窗口（读数偏旧、已重置、总长和重置时间都不知道）
    /// 也要留一行，不然它的数字就看不到了。
    private func windowRows(_ tool: QuotaDialTool) -> some View {
        let now = Date()
        return VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(tool.windows.enumerated()), id: \.offset) { i, w in
                HStack(alignment: .center, spacing: 8) {
                    Circle()
                        .fill(dialColor(w, tool: tool.tint))
                        .opacity(w.tint == nil && dialTone(w.remaining) == .ok && !w.stale ? WindowTier.opacity(i) : 1)
                        .frame(width: 8, height: 8)
                    Text(w.title)
                        .font(.system(size: Theme.fontSize(11)))
                        .foregroundStyle(Theme.tSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    windowStatus(w, now: now)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func windowStatus(_ w: QuotaDialWindow, now: Date) -> some View {
        if let line = w.paceLine(now: now) {
            paceText(line)
        } else if SubscriptionQuotaPresentation.hasResetSinceReading(stale: w.stale, reset: w.reset, now: now)
                    || w.resetPassed(now: now) {
            Text(L("已重置"))
                .font(.system(size: Theme.fontSize(11.5), weight: .semibold))
                .foregroundStyle(Theme.tTertiary)
        } else {
            let tone = dialTone(w.remaining)
            Text(L("剩余 %@", "\(Int(w.remaining.rounded()))%"))
                .font(.system(size: Theme.fontSize(11.5), weight: .semibold))
                .foregroundStyle(w.stale ? Theme.tTertiary : tone == .ok ? Theme.tPrimary : toneColor(tone))
        }
    }

    private func paceText(_ line: QuotaPace.Line) -> some View {
        let head: String, tail: String
        var headColor = Theme.tPrimary, tailColor = Theme.tSecondary
        switch line {
        case let .exhausted(minutes):
            head = L("已用尽")
            tail = minutes.map { L("%@ 后重置", QuotaPace.duration(minutes: $0)) } ?? ""
            headColor = Theme.warnRed; tailColor = Theme.warnRed
        case let .runsOut(remaining, minutes, tone):
            head = L("剩余 %@", "\(remaining)%")
            tail = L("预计 %@ 后用尽", QuotaPace.duration(minutes: minutes))
            headColor = toneColor(tone); tailColor = toneColor(tone)
        case let .plenty(remaining):
            head = L("剩余 %@", "\(remaining)%")
            tail = L("额度充足")
        case let .lasts(remaining, tone):
            head = L("剩余 %@", "\(remaining)%")
            tail = L("预计可撑到重置")
            headColor = toneColor(tone)
        case let .notStarted(remaining):
            head = L("剩余 %@", "\(remaining)%")
            tail = L("窗口未开始计时")
            headColor = Theme.tTertiary; tailColor = Theme.tTertiary
        case let .resetIn(remaining, minutes, tone):
            head = L("剩余 %@", "\(remaining)%")
            tail = L("%@ 后重置", QuotaPace.duration(minutes: minutes))
            if tone != .ok { headColor = toneColor(tone) }
        }
        // Text 拼接上的颜色在 macOS 13 只能用 foregroundColor。
        return (Text(head).fontWeight(.semibold).foregroundColor(headColor)
                + Text(tail.isEmpty ? "" : " · " + tail).foregroundColor(tailColor))
            .font(.system(size: Theme.fontSize(11.5)))
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 工具切换：每个有额度的工具一个小双环，点一下换表盘。
    /// 5 个以内居中排成一行（每格宽度固定，和 5 个时一样大），更多的换行。
    private var complications: some View {
        let cell = (Theme.panelWidth - Theme.outerPad * 2 - 4 * 5) / 5
        let selected = QuotaDialBuilder.resolve(selection: selectedID, in: tools)?.id
        let rows = stride(from: 0, to: tools.count, by: 5).map { Array(tools[$0..<min($0 + 5, tools.count)]) }
        return VStack(spacing: 6) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 5) {
                    ForEach(row) { t in
                        DialComplication(tool: t, selected: t.id == selected) { selectedID = t.id }
                            .frame(width: cell)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}

private struct DialComplication: View {
    var tool: QuotaDialTool
    var selected: Bool
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        // 液态玻璃：被选中的那一下拉伸、发光、闪彩虹边（和底部标签栏同一套，幅度小一些）。
        LiquidFXTimeline(trigger: selected, enabled: Theme.liquid) { fx in
            chip(fx: selected ? fx : .rest)
        }
    }

    private func chip(fx: LiquidFXValues) -> some View {
        let a = tool.windows.first, b = tool.windows.dropFirst().first
        return Button(action: action) {
            VStack(spacing: 4) {
                ZStack {
                    mini(a, radius: 18, width: 4)
                    if let b { mini(b, radius: 11, width: 3.5) }
                }
                .frame(width: 44, height: 44)
                Text(tool.shortName)
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .padding(.top, 8).padding(.bottom, 6)
            .frame(maxWidth: .infinity)
            .background {
                let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
                if Theme.liquid {
                    LiquidGlassSurface(shape: shape, lift: selected || hover ? 1.25 : 1)
                } else {
                    shape.fill(selected || hover ? Theme.cardFillHover : Theme.cardFill)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(selected ? Theme.accent : (Theme.liquid ? Color.clear : Theme.cardEdge), lineWidth: selected ? 1.5 : 0.5))
            .overlay {
                if Theme.liquid {
                    LiquidSelectionLens(shape: RoundedRectangle(cornerRadius: 14, style: .continuous), fx: fx.scaled(0.12), filled: false)
                        .allowsHitTesting(false)
                }
            }
            .scaleEffect(Theme.liquid ? 1 + (fx.lensScale.height - 1) * 0.5 : 1)
            .overlay(alignment: .topTrailing) {
                if let number = tool.accountNumber {
                    AccountBadge(number: number, tint: tool.tint).padding(.top, 6).padding(.trailing, 8)
                }
            }
            .animation(Motion.spring, value: selected)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }

    @ViewBuilder
    private func mini(_ w: QuotaDialWindow?, radius: CGFloat, width: CGFloat) -> some View {
        if let w {
            let reset = w.resetPassed(now: Date())
            Circle().stroke(Theme.trackFill, lineWidth: width).frame(width: radius * 2, height: radius * 2)
            Circle()
                .trim(from: 0, to: reset ? 0.0001 : max(0.0001, min(1, w.remaining / 100)))
                .stroke(dialColor(w, tool: tool.tint), style: StrokeStyle(lineWidth: width, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: radius * 2, height: radius * 2)
                .opacity(reset ? 0 : 1)
                .animation(Motion.ring, value: w.remaining)
        }
    }
}
