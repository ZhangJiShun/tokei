import SwiftUI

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

    /// 悬停：鼠标正指着第几圈（nil = 没指着）。
    @State private var hoverRing: Int?
    /// 标签显示哪一圈：移开淡出时保留最后那圈，内容不跳。
    @State private var shownRing = 0
    /// 鼠标的连续角度（度，12 点钟为 0，顺时针），见 `QuotaDialGeometry.unwrap`。
    @State private var hoverAngle: Double = 0

    var body: some View {
        let k = size / 260
        let wins = Array(tool.windows.prefix(QuotaDialGeometry.maxRings))
        let radii = QuotaDialGeometry.radii(count: wins.count)
        let strokes = QuotaDialGeometry.strokes(count: wins.count)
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
                let r = radii[i]
                // 悬停：被指的那圈加粗 30%、变亮，其余圈变淡（方案 B）。
                let focused = hoverRing == i
                let dimmed = hoverRing != nil && !focused
                let sw = strokes[i] * (focused ? 1.3 : 1)
                let tier: Double = w.tint == nil && dialTone(w.remaining) == .ok ? WindowTier.opacity(i) : 1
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
                             : focused ? tier + (1 - tier) * 0.6
                             : dimmed ? tier * 0.6 : tier)
                if let pace = w.pace(now: now) {
                    PaceMarkShape(fraction: pace.expectedRemaining, radius: r, stroke: sw)
                        .stroke(Theme.tPrimary, style: StrokeStyle(lineWidth: 2.2 * k, lineCap: .round))
                }
            }
            centre(first, k: k, now: now)
            if !wins.isEmpty {
                let i = min(shownRing, wins.count - 1)
                let w = wins[i]
                QuotaDialOrbitOverlay(ring: i,
                                      title: Self.centreTitle(w.title),
                                      remaining: Int(w.remaining.rounded()),
                                      color: dialColor(w, tool: tool.tint),
                                      count: wins.count,
                                      angle: hoverAngle,
                                      visible: hoverRing != nil && !w.resetPassed(now: now),
                                      size: size)
            }
        }
        .frame(width: size, height: size)
        .contentShape(Rectangle())
        .onContinuousHover(coordinateSpace: .local) { phase in
            hover(phase, count: wins.count)
        }
        // 换工具（圈数可能变）时收起悬停，等鼠标再动一下重新命中。
        .onChange(of: tool.id) { _ in hoverRing = nil }
    }

    /// 鼠标在表盘上移动：算出指着哪一圈和角度，圆点、标签跟着走（`Motion.ringHoverFollow`）。
    private func hover(_ phase: HoverPhase, count: Int) {
        switch phase {
        case .active(let p):
            let ring = QuotaDialGeometry.ring(x: p.x, y: p.y, size: size, count: count)
            let raw = QuotaDialGeometry.angle(x: p.x, y: p.y, size: size)
            guard let ring else {
                if hoverRing != nil { withAnimation(Motion.ringHoverFade) { hoverRing = nil } }
                return
            }
            if hoverRing == nil {
                // 刚移上来：标签直接出现在鼠标处淡入，不从上一次的位置飞过来。
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) {
                    hoverAngle = QuotaDialGeometry.unwrap(raw, from: hoverAngle)
                    shownRing = ring
                }
                withAnimation(Motion.ringHoverFade) { hoverRing = ring }
            } else {
                withAnimation(Motion.ringHoverFollow) {
                    hoverAngle = QuotaDialGeometry.unwrap(raw, from: hoverAngle)
                }
                if ring != hoverRing {
                    withAnimation(Motion.hover) { hoverRing = ring; shownRing = ring }
                }
            }
        case .ended:
            if hoverRing != nil { withAnimation(Motion.ringHoverFade) { hoverRing = nil } }
        }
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
                    // 悬停标签会伸到表盘两侧，压在下面的转盘之上。
                    .zIndex(1)
                    // 皮肤近景（篝火、小猫）对齐这个表盘。
                    .skinSceneAnchor(.dial)
                // 弧形转盘紧贴表盘：表盘大小固定，转盘位置就永远不变；会变高变矮的名字与额度行放在它下面。
                if tools.count > 1 {
                    ArcToolCarousel(tools: tools, selectedID: $selectedID)
                        .padding(.top, -16)
                        .padding(.bottom, -6)
                }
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
        let staleWindows = tool.windows.filter { $0.stale && !$0.resetPassed(now: now) }
        guard !staleWindows.isEmpty else { return nil }
        guard let updated = staleWindows.compactMap(\.updated).min() ?? tool.updated else { return L("读数偏旧") }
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
}
