import AppKit
import SwiftUI

// 菜单栏项的悬停迷你面板：鼠标在 Tokei 的菜单栏项上停 0.3 秒，在图标正下方居中展开一块小玻璃面板，
// 顶边贴住菜单栏：每个额度窗口的剩余、倒计时、配速竖线和一句结论（写什么见 MiniPanel.swift）。
// 只看不点：鼠标穿过它；要操作就点图标打开完整面板。
//
// 怎么知道「鼠标在不在菜单栏项上」——这是个坑：在 macOS 26 / 27 上，菜单栏项的窗口**不会**把鼠标进出
// 事件交给应用，NSTrackingArea 和系统 toolTip 都收不到（实测：同样的真实鼠标移动，Dock 的悬停标签能弹，
// 菜单栏项上两者都没反应）。能收到的只有**全局鼠标移动监视**，所以这里用它：每次鼠标移动时看一眼
// 位置在不在菜单栏项的矩形里。处理函数第一行就按位置排除，鼠标不在屏幕顶部时几乎没有开销。

/// 卡片上写什么。`panel` 是迷你面板本体；`title` / `lines` / `footnotes` 是同样内容的文字版
/// （读屏、卡片确认能收到悬停之前的系统提示后备）。
struct StatusHoverContent: Equatable {
    var title: String
    /// 明细行：每个额度窗口一行，或空闲时每个额度来源一行。
    var lines: [String] = []
    /// 页脚行：「同时在用：Codex」「保持唤醒已开启」…
    var footnotes: [String] = []
    var panel: MiniPanelContent?

    /// 没有明细也没有页脚时，卡片只剩一个标题，没必要弹。
    var isEmpty: Bool { (panel?.isEmpty ?? true) && lines.isEmpty && footnotes.isEmpty }

    /// 辅助功能（读屏）用的一行文字版。
    var accessibilityText: String { ([title] + lines + footnotes).joined(separator: " · ") }

    /// 系统提示用的多行文字版（卡片还没确认能收到悬停事件时，临时顶替）。
    var plainText: String { ([title] + lines + footnotes).joined(separator: "\n") }
}

final class StatusHoverModel: ObservableObject {
    @Published var content = StatusHoverContent(title: "Tokei")
    /// 卡片正弹着（收起后视图树还在，靠它让小绿点停下）。
    @Published var visible = false
    /// 只有卡片已经弹着时的后台刷新才播条长变化 / 数字滚动；`show()` 换上待显示内容时一律直接到位。
    var animateUpdates = false
}

/// 离屏样本用：把一份内容放进迷你面板（带圆角底，近似玻璃）。
struct MiniPanelSampleCell: View {
    @StateObject private var model = StatusHoverModel()
    let content: MiniPanelContent

    var body: some View {
        MiniPanelView(model: model)
            .background(RoundedRectangle(cornerRadius: Theme.miniPanelCornerRadius, style: .continuous).fill(Color.primary.opacity(0.06)))
            .onAppear { model.content = StatusHoverContent(title: "Tokei", panel: content) }
    }
}

/// 呼吸的小绿点：核心不动，光圈向外扩散并淡出（声呐式），2.2 秒一轮。「减少动态效果」时只画静止的点。
/// 只在卡片弹着时呼吸，而且不用 repeatForever：卡片收起后视图树还在，循环的状态动画停不干净，
/// 会一直驱动显示刷新、空耗 CPU（2026-11-04 采样发现）。改用 TimelineView 按时间算，
/// 卡片一收起这个 TimelineView 就被移除，动画必然停下。
private struct LiveDot: View {
    var size: CGFloat = 6
    @Environment(\.hoverCardVisible) private var visible

    var body: some View {
        Group {
            if visible && !Motion.reduced {
                TimelineView(.animation(minimumInterval: 1.0 / 24)) { context in
                    dot(spread: Self.spread(at: context.date))
                }
            } else {
                dot(spread: 0)
            }
        }
        .frame(width: size, height: size)
    }

    /// 0…1：光圈扩散到哪儿（缓出），2.2 秒一轮。
    static func spread(at date: Date) -> Double {
        let x = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.2) / 2.2
        return 1 - (1 - x) * (1 - x)
    }

    private func dot(spread p: Double) -> some View {
        ZStack {
            Circle().fill(Theme.okGreen.opacity(0.55))
                .scaleEffect(1 + 2 * p)
                .opacity(1 - p)
            Circle().fill(Theme.okGreen)
        }
    }
}

private struct HoverCardVisibleKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// 悬停卡片此刻是否弹着（只有弹着时小绿点才呼吸）。
    var hoverCardVisible: Bool {
        get { self[HoverCardVisibleKey.self] }
        set { self[HoverCardVisibleKey.self] = newValue }
    }
}

/// 各窗口标题的自然宽度（取最宽的那个），用来让百分比上下对齐成一列。
private struct TitleWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// 标题行右边的状态胶囊。四种：正在使用（绿，点呼吸）、空闲（灰）、
/// 多个工具同时在用（和正在使用同一枚胶囊，只换成「N 个在用」；是哪几个看下面「同时在用」）、读数过期（琥珀）。
private struct StatusPill: View {
    enum Kind {
        case inUse
        case idle
        case multi(count: Int)
        case stale(minutes: Int)
    }

    var kind: Kind

    var body: some View {
        let font = Font.system(size: Theme.fontSize(10), weight: .medium)
        let (fg, bg): (Color, Color) = {
            switch kind {
            case .inUse, .multi: return (Theme.okGreen, Theme.okGreen.opacity(0.15))
            case .idle: return (Theme.Glass.tTertiary, Theme.Glass.trackFill)
            case .stale: return (Theme.staleAmber, Theme.staleAmber.opacity(0.14))
            }
        }()
        HStack(spacing: 5) {
            switch kind {
            case .inUse:
                LiveDot()
                Text(L("正在使用")).font(font)
            case .idle:
                Circle().stroke(Theme.Glass.tTertiary, lineWidth: 1.3).frame(width: 6, height: 6)
                Text(L("空闲")).font(font)
            case .multi(let count):
                LiveDot()
                Text(L("%@ 个在用", "\(count)")).font(font)
            case .stale(let minutes):
                Image(systemName: "clock").font(.system(size: Theme.fontSize(9), weight: .semibold))
                Text(L("%@ 分钟前", "\(minutes)")).font(font)
            }
        }
        .foregroundStyle(fg)
        .lineLimit(1)
        .padding(.leading, 6)
        .padding(.trailing, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(bg))
        .fixedSize()
    }
}

/// 迷你面板。宽 232，独立连续圆角（`Theme.miniPanelCornerRadius`，与主面板同比例收敛）的液态玻璃（`PanelContainerView(liquid: true)`）。
/// 不跟主面板的皮肤：文字层级、轨道、分隔线固定用玻璃那一套（`Theme.Glass`），2026-11-04 用户要求。
struct MiniPanelView: View {
    @ObservedObject var model: StatusHoverModel
    static let width: CGFloat = 232
    @State private var titleWidth: CGFloat = 0

    var body: some View {
        let content = model.content
        VStack(alignment: .leading, spacing: 0) {
            if let panel = content.panel {
                ForEach(Array(panel.groups.enumerated()), id: \.offset) { index, group in
                    if index > 0 {
                        Rectangle().fill(Theme.Glass.separator).frame(height: 1).padding(.vertical, 10)
                    }
                    groupView(group, also: index == 0 ? panel.also : [])
                }
                if let verdict = panel.verdict {
                    verdictView(verdict).padding(.top, 11)
                }
                if !panel.also.isEmpty {
                    alsoSection(panel.also)
                }
                if !panel.footnotes.isEmpty {
                    footer(panel.footnotes)
                }
            } else {
                Text(content.title)
                    .font(.system(size: Theme.fontSize(12), weight: .semibold))
                    .foregroundStyle(Theme.Glass.tPrimary)
                ForEach(Array((content.lines + content.footnotes).enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: Theme.fontSize(10.5)).monospacedDigit())
                        .foregroundStyle(Theme.Glass.tSecondary)
                        .padding(.top, 3)
                }
            }
        }
        .environment(\.hoverCardVisible, model.visible)
        .onPreferenceChange(TitleWidthKey.self) { titleWidth = $0 }
        .padding(EdgeInsets(top: 11, leading: 13, bottom: 10, trailing: 13))
        .frame(width: Self.width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: 一个工具

    private func groupView(_ group: MiniPanelContent.Group, also: [MiniPanelContent.Also]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                if let tool = ActivityTool(rawValue: group.toolID) {
                    Image(nsImage: ToolIcons.appIcon(tool))
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 17, height: 17)
                }
                Text(group.name)
                    .font(.system(size: Theme.fontSize(12), weight: .semibold))
                    .foregroundStyle(Theme.Glass.tPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if let number = group.account {
                    AccountBadge(number: number, tint: Theme.Glass.tPrimary, ink: Theme.badgeInk)
                }
                Spacer(minLength: 6)
                statusView(group.status, also: also)
            }
            if let big = group.big {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(big.value)
                        .font(.num(Theme.fontSize(20), .semibold))
                        .foregroundStyle(big.warning ? Theme.Glass.tTertiary : Theme.Glass.tPrimary)
                        .hoverNumberTransition(big.value, active: model.animateUpdates)
                    Text(big.label)
                        .font(.system(size: Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.Glass.tSecondary)
                }
                .padding(.top, 8)
                if let note = big.note {
                    Text(note)
                        .font(.system(size: Theme.fontSize(10.5)))
                        .foregroundStyle(big.warning ? Theme.staleAmber : Theme.Glass.tSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
                if let parts = big.parts {
                    tokenParts(parts, base: ActivityTool(rawValue: group.toolID).map(Self.baseColor) ?? Theme.Glass.tPrimary)
                        .padding(.top, 8)
                }
                if let footnote = big.footnote {
                    Text(footnote)
                        .font(.num(Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.Glass.tSecondary)
                        .lineLimit(1)
                        .padding(.top, parts(big) ? 6 : 3)
                }
                if group.rows.isEmpty, let after = group.after {
                    Text(after)
                        .font(.num(Theme.fontSize(10)))
                        .foregroundStyle(Theme.Glass.tTertiary)
                        .lineLimit(1)
                        .padding(.top, 6)
                }
            }
            ForEach(Array(group.rows.enumerated()), id: \.offset) { index, row in
                let previous = index > 0 ? group.rows[index - 1] : nil
                let startsSection = row.section != nil && row.section != previous?.section
                if startsSection, let section = row.section {
                    Text(section)
                        .font(.system(size: Theme.fontSize(10.5), weight: .semibold))
                        .foregroundStyle(Theme.Glass.tSecondary)
                        .padding(.top, index == 0 ? 6 : 12)
                }
                // 有小组时组内重新数深浅（5 小时满色，周 0.68）。
                let tier = row.section == nil ? index
                    : group.rows[..<index].reversed().prefix { $0.section == row.section }.count
                rowView(row, tier: tier, base: ActivityTool(rawValue: group.toolID).map(Self.baseColor) ?? Theme.Glass.tPrimary)
                    .padding(.top, startsSection ? 4 : 8)
            }
            if !group.rows.isEmpty, let after = group.after {
                Text(after)
                    .font(.num(Theme.fontSize(10)))
                    .foregroundStyle(Theme.Glass.tTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.top, 9)
            }
            if !group.otherAccounts.isEmpty {
                Rectangle().fill(Theme.Glass.separator).frame(height: 1).padding(.top, 10)
                ForEach(Array(group.otherAccounts.enumerated()), id: \.offset) { _, other in
                    HStack(spacing: 6) {
                        AccountBadge(number: other.number, tint: Theme.Glass.tSecondary, ink: Theme.badgeInk)
                        Text(other.text)
                            .font(.num(Theme.fontSize(10.5)))
                            .foregroundStyle(Theme.Glass.tSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.9)
                    }
                    .padding(.top, 9)
                }
            }
        }
    }

    /// 右上角状态胶囊：正在使用 / 空闲 / 多个工具同时在用 / 读数过期。
    @ViewBuilder
    private func statusView(_ status: MiniPanelContent.Status, also: [MiniPanelContent.Also]) -> some View {
        switch status {
        case .inUse:
            StatusPill(kind: also.isEmpty ? .inUse : .multi(count: 1 + also.count))
        case .idle:
            StatusPill(kind: .idle)
        case .staleReading(let minutes):
            StatusPill(kind: .stale(minutes: minutes))
        case .none:
            EmptyView()
        }
    }

    private func parts(_ big: MiniPanelContent.Big) -> Bool { big.parts != nil }

    /// token 构成：一条四段细条 + 2×2 图例。四段用工具色的深浅区分（1 / 0.7 / 0.42 / 0.22），和多窗口额度同一个思路。
    private func tokenParts(_ parts: MiniPanelContent.TokenParts, base: Color) -> some View {
        let items: [(label: String, value: Int, opacity: Double)] = [
            (L("输入"), parts.input, 1), (L("输出"), parts.output, 0.7),
            (L("缓存读"), parts.cacheRead, 0.42), (L("缓存写"), parts.cacheWrite, 0.22),
        ]
        let total = Double(max(1, parts.total))
        return VStack(alignment: .leading, spacing: 7) {
            GeometryReader { proxy in
                let gaps = CGFloat(items.count - 1) * 1.5
                HStack(spacing: 1.5) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        Capsule().fill(base.opacity(item.opacity))
                            .frame(width: max(item.value > 0 ? 2 : 0, (proxy.size.width - gaps) * CGFloat(Double(item.value) / total)))
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(height: 6)
            .clipShape(Capsule())
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10, alignment: .leading),
                                GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 3) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(spacing: 5) {
                        Circle().fill(base.opacity(item.opacity)).frame(width: 6, height: 6)
                        Text(item.label).foregroundStyle(Theme.Glass.tSecondary)
                        Spacer(minLength: 2)
                        Text(Fmt.compactCount(item.value)).font(.num(Theme.fontSize(10))).foregroundStyle(Theme.Glass.tPrimary)
                    }
                    .font(.system(size: Theme.fontSize(10)))
                    .lineLimit(1)
                }
            }
        }
    }

    // MARK: 一个窗口

    /// 这个工具的品牌色（单一来源来自 ToolRegistry / Theme）。
    static func baseColor(_ tool: ActivityTool) -> Color {
        Theme.toolColor(for: tool.id, fallback: Color(nsColor: tool.nsColor))
    }

    private func toneColor(_ tone: MiniPanelContent.Tone) -> Color {
        switch tone {
        case .ok: return Theme.Glass.tPrimary
        case .warn: return Theme.warnOrange
        case .crit: return Theme.warnRed
        }
    }

    /// 一个额度窗口。颜色规则和表盘、额度页一致（`Theme.quotaBarColor`）：同一工具按窗口从短到长，
    /// 工具色一档比一档浅；告急（≤30%）一律满色的橙、红；过期读数整体变淡。
    /// - Parameter tier: 这个窗口在本工具里排第几（0 = 最短的窗口）。
    private func rowView(_ row: MiniPanelContent.Row, tier: Int, base: Color) -> some View {
        let stale = row.state == .stale
        let color = Theme.quotaBarColor(remaining: row.remaining ?? 100, base: base, tier: tier,
                                        stale: stale || row.remaining == nil)
        // 数字用工具色满色（只有条分深浅）：浅档的不透明度写成字会看不清。
        let textColor = row.tone == .ok && !stale && row.remaining != nil ? base : color
        let pct = row.valueText ?? row.remaining.map { "\(MenuBarPercent.int($0))%" } ?? "—"
        var trailing: String
        switch row.state {
        case .reset: trailing = L("已重置，等下一次读数")
        case .stale: trailing = L("读数已过期")
        case .notStarted: trailing = L("窗口未开始计时")
        case .fresh: trailing = row.resetIn.map { L("%@ 后重置", $0) } ?? ""
        }
        // 额度包：「7,200 · 12-24 到期」整段靠右，数字在前。
        let amountRow = row.valueText != nil
        if amountRow, row.state == .fresh || row.state == .stale {
            trailing = [row.state == .stale ? L("读数已过期") : nil, row.trailingText]
                .compactMap { $0 }.joined(separator: " · ")
        }
        return VStack(alignment: .leading, spacing: 5) {
            // 按文字基线对齐；小圆点放在叠加层里，不参与对齐（否则会把百分比顶高）。
            // 每个窗口一个同样大的 6pt 圆点，和条同色同浅（菜单栏正在显示哪个窗口，卡片上不再单独标记）。
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(row.title)
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.Glass.tPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .layoutPriority(1)
                    .padding(.leading, 12)
                    .overlay(alignment: .leading) {
                        Circle().fill(color).frame(width: 6, height: 6)
                    }
                    .background(GeometryReader { Color.clear.preference(key: TitleWidthKey.self, value: $0.size.width) })
                    .frame(minWidth: titleWidth, alignment: .leading)
                if !amountRow {
                    Text(pct)
                        .font(.num(Theme.fontSize(11), .semibold))
                        .foregroundStyle(textColor)
                        .hoverNumberTransition(pct, active: model.animateUpdates)
                }
                Spacer(minLength: 6)
                if amountRow {
                    Text(pct)
                        .font(.num(Theme.fontSize(10.5), .semibold))
                        .foregroundStyle(textColor)
                        .hoverNumberTransition(pct, active: model.animateUpdates)
                    if !trailing.isEmpty {
                        Text("· " + trailing)
                            .font(.num(Theme.fontSize(10)))
                            .foregroundStyle(Theme.Glass.tSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                } else {
                    Text(trailing)
                        .font(.num(Theme.fontSize(10)))
                        .foregroundStyle(Theme.Glass.tSecondary)
                        .lineLimit(1)
                }
            }
            // 条的高度由轨道自己定死（3pt）。填充条和配速刻度各画在轨道的一层叠加里：
            // 刻度比条高，如果和填充条放在同一个 ZStack，会把容器撑高，弹性高度的填充条跟着变粗。
            let fraction = min(1, max(0, (row.remaining ?? 0) / 100))
            HoverQuotaBar(fraction: fraction, color: color, pace: row.pace, animate: model.animateUpdates)
        }
    }

    // MARK: 结论、页脚

    /// 一句结论：行首是对勾（充足）或感叹号（快用完、用得太快），颜色跟着语气走。
    private func verdictView(_ verdict: MiniPanelContent.Verdict) -> some View {
        let color: Color = verdict.tone == .ok ? Theme.Glass.tSecondary : toneColor(verdict.tone)
        let icon: Color = verdict.tone == .ok ? Theme.okGreen : toneColor(verdict.tone)
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: verdict.tone == .ok ? "checkmark.circle" : "exclamationmark.circle")
                .font(.system(size: Theme.fontSize(10.5), weight: .medium))
                .foregroundStyle(icon)
            Text(verdict.text)
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 「同时在用」：每个配角工具一行（图标 · 名字 · 细条 · 百分比）。条比主角的更细、没有配速刻度和倒计时，
    /// 颜色规则和主角一致（工具色、告急橙红、过期变淡）；没有额度的工具写一小段文字代替条。
    private func alsoSection(_ rows: [MiniPanelContent.Also]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L("同时在用"))
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.Glass.tTertiary)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                alsoRow(row)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 8)
        .overlay(alignment: .top) { Rectangle().fill(Theme.Glass.separator).frame(height: 1).padding(.horizontal, -13) }
        .padding(.top, 10)
    }

    private func alsoRow(_ row: MiniPanelContent.Also) -> some View {
        let tool = ActivityTool(rawValue: row.toolID)
        let base = tool.map(Self.baseColor) ?? Theme.Glass.tPrimary
        return HStack(spacing: 6) {
            if let tool {
                Image(nsImage: ToolIcons.appIcon(tool)).resizable().interpolation(.high)
                    .frame(width: 12, height: 12)
            }
            Text(row.name)
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.Glass.tSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: 56, alignment: .leading)
            if let remaining = row.remaining {
                let fraction = min(1, max(0, remaining / 100))
                let color = Theme.quotaBarColor(remaining: remaining, base: base, tier: 0, stale: row.stale)
                HoverQuotaBar(fraction: fraction, color: color, animate: model.animateUpdates)
                Text("\(MenuBarPercent.int(remaining))%")
                    .font(.num(Theme.fontSize(10.5), .semibold))
                    .foregroundStyle(row.stale ? color : (remaining <= 30 ? color : base))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 34, alignment: .trailing)
            } else {
                Spacer(minLength: 4)
                Text(row.text ?? "—")
                    .font(.num(Theme.fontSize(10.5)))
                    .foregroundStyle(Theme.Glass.tSecondary)
                    .lineLimit(1)
            }
        }
    }

    private func footer(_ notes: [MiniPanelContent.Footnote]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                HStack(spacing: 4) {
                    if let id = note.toolID, let tool = ActivityTool(rawValue: id) {
                        Image(nsImage: ToolIcons.appIcon(tool)).resizable().interpolation(.high)
                            .frame(width: 12, height: 12)
                    }
                    Text(note.text)
                        .font(.num(Theme.fontSize(10)))
                        .foregroundStyle(note.warning ? Theme.warnOrange : Theme.Glass.tTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.top, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { Rectangle().fill(Theme.Glass.separator).frame(height: 1).padding(.horizontal, -13) }
        .padding(.top, 10)
    }
}

/// 悬停面板的细进度条：只在独立事务里驱动填充宽度，不把 `Motion.ring` 作为视图修饰器直接挂上，
/// 避免打开时窗口调整高度或 `pending` 切换顺带把进度条位置动画成从上往下飘。
private struct HoverQuotaBar: View {
    private struct UpdateKey: Equatable {
        var fraction: Double
        var animate: Bool
    }

    var fraction: Double
    var color: Color
    var pace: Double? = nil
    var animate: Bool
    @State private var displayed: Double

    init(fraction: Double, color: Color, pace: Double? = nil, animate: Bool) {
        self.fraction = fraction
        self.color = color
        self.pace = pace
        self.animate = animate
        _displayed = State(initialValue: fraction)
    }

    var body: some View {
        Capsule().fill(Theme.Glass.trackFill)
            .frame(height: 3)
            .overlay {
                GeometryReader { proxy in
                    Capsule().fill(color)
                        .frame(width: proxy.size.width * displayed, height: proxy.size.height)
                }
            }
            .overlay {
                if let pace {
                    // 匀速消耗此刻应剩的位置：刻度在条的右边 = 用得比匀速快。
                    GeometryReader { proxy in
                        RoundedRectangle(cornerRadius: 0.75)
                            .fill(Theme.Glass.tPrimary.opacity(0.5))
                            .frame(width: 1.5, height: 7)
                            .position(x: proxy.size.width * pace, y: proxy.size.height / 2)
                    }
                }
            }
            .onChange(of: UpdateKey(fraction: fraction, animate: animate)) { next in
                if next.animate {
                    withAnimation(Motion.ring) { displayed = next.fraction }
                } else {
                    displayed = next.fraction
                }
            }
    }
}

private extension View {
    func hoverNumberTransition<V: Equatable>(_ value: V, active: Bool) -> some View {
        contentTransition(active ? .numericText() : .identity)
            .animation(active ? Motion.value : nil, value: value)
    }
}

/// 管理悬停卡片的出现、消失和摆放。
final class StatusHoverCardController: NSObject {
    /// 鼠标停多久才弹：0.3 秒，路过不弹。
    static let showDelay: TimeInterval = 0.3
    /// 鼠标离开按钮和卡片之后，多久才收起：给「从按钮斜着移进卡片」留一点余地，免得闪一下。
    static let hideGrace: TimeInterval = 0.2

    /// 面板已经打开时不弹（面板本身就是详情）。
    var isSuppressed: () -> Bool = { false }
    /// 锁屏、屏幕睡眠、系统睡眠时暂停鼠标监听命中计算，并卸下全局/本地鼠标监视。
    var isPaused = false {
        didSet {
            guard isPaused != oldValue else { return }
            if isPaused {
                isHovering = false
                hide()
                detachMonitors()
            } else if let button {
                attach(to: button)
            }
        }
    }

    private let model = StatusHoverModel()
    private let window: NSPanel
    private let host: NSHostingView<MiniPanelView>
    /// 隐藏期间或打开期间换工具的内容：先存着，下次 `show()` 再写给 `model.content`，
    /// 避免卡片关着时每次后台刷新都在离屏做 SwiftUI + RenderBox 字形光栅化。
    private var pending: StatusHoverContent?
    private weak var button: NSStatusBarButton?
    private var isHovering = false
    private var showTimer: Timer?
    private var hideTimer: Timer?
    private var moveMonitor: Any?
    private var localMoveMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private var menuBarBands: [NSRect] = []

    var isShown: Bool { window.isVisible }

    /// 真的检测到过一次鼠标悬停。检测到之前，调用方保留系统自带的提示作后备（有的系统版本上它能用）；
    /// 检测到之后卡片接管，系统提示撤掉（免得两个同时出现）。
    private(set) var hasReceivedHover = false

    override init() {
        // 卡片的大小由内容决定（要用 fittingSize 量），所以这里不能像面板那样关掉 sizingOptions。
        host = NSHostingView(rootView: MiniPanelView(model: model))
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 100),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        // 和完整面板同一个玻璃容器：窗口级毛玻璃 + 独立连续圆角（按 232 宽收敛，不切角）。
        window.contentView = PanelContainerView(content: host, liquid: true, cornerRadius: Theme.miniPanelCornerRadius)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .statusBar
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.animationBehavior = .none
        // 卡片要吃掉点击：鼠标停在卡片上时，点下去不能落到后面别的应用的按钮上（2026-11-03 用户要求）。
        // 顶边贴着菜单栏下沿，盖不到菜单栏里别的项；nonactivatingPanel + 不能成为 key，点它不会抢焦点。
        window.ignoresMouseEvents = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
    }

    /// 挂到菜单栏按钮上，开始监视鼠标。
    func attach(to button: NSStatusBarButton) {
        self.button = button
        refreshMenuBarBands()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.refreshMenuBarBands()
        }
        detachMonitors()
        guard !isPaused else { return }
        moveMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            guard let self, !self.isPaused else { return }
            if !self.window.isVisible && !self.isHovering {
                if self.isSuppressed() || !self.isInMenuBarBand(event.locationInWindow) { return }
            }
            self.pointerMoved()
        }
        // 全局监视收不到发给 Tokei 自己窗口的事件（鼠标正好停在 Tokei 别的窗口上方时），补一个本地的。
        localMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            guard let self, !self.isPaused else { return event }
            if !self.window.isVisible && !self.isHovering && self.isSuppressed() { return event }
            self.pointerMoved()
            return event
        }
    }

    deinit {
        if let moveMonitor { NSEvent.removeMonitor(moveMonitor) }
        if let localMoveMonitor { NSEvent.removeMonitor(localMoveMonitor) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }

    private func refreshMenuBarBands() {
        menuBarBands = NSScreen.screens.map { screen in
            let menuThickness = max(44, screen.frame.maxY - screen.visibleFrame.maxY + 10)
            return NSRect(x: screen.frame.minX,
                          y: screen.frame.maxY - menuThickness,
                          width: screen.frame.width,
                          height: menuThickness + 4)
        }
    }

    private func detachMonitors() {
        if let moveMonitor { NSEvent.removeMonitor(moveMonitor); self.moveMonitor = nil }
        if let localMoveMonitor { NSEvent.removeMonitor(localMoveMonitor); self.localMoveMonitor = nil }
    }

    private func isInMenuBarBand(_ point: NSPoint) -> Bool {
        if menuBarBands.isEmpty { refreshMenuBarBands() }
        return menuBarBands.contains { $0.contains(point) }
    }

    /// 鼠标动了。「在里面」= 在菜单栏项的矩形里，或在已经弹出的卡片上：
    /// 从按钮移进卡片不算离开，卡片会一直留着；两处都不在了才开始收起。
    /// 没弹出时先用菜单栏屏幕带宽一刀排除——绝大多数鼠标移动不到 `buttonWindow.frame` 就返回了。
    private func pointerMoved() {
        guard !isPaused else { return }
        if !window.isVisible && isSuppressed() { return }
        let point = NSEvent.mouseLocation
        let inCard = window.isVisible && window.frame.insetBy(dx: -2, dy: -2).contains(point)
        if !window.isVisible && !isHovering && !isInMenuBarBand(point) { return }
        guard let buttonWindow = button?.window else { return }
        let frame = buttonWindow.frame
        let inButton = point.y >= frame.minY - 2 && point.y <= frame.maxY + 2
            && frame.insetBy(dx: -1, dy: 0).contains(point)
        if inButton || inCard {
            if !isHovering { pointerEntered() } else { cancelHide() }
        } else if isHovering {
            pointerExited()
        }
    }

    /// 内容变了。卡片隐藏时不写进 `model.content`，先缓存在 `pending`，等 `show()` 真正显示前再一次换上；
    /// 已经弹着时只接受「同一块」的更新（同一个工具、同样的行，数字可以变），换工具、行数变了的也先存着，收起后再换上。
    func update(_ content: StatusHoverContent) {
        if !window.isVisible {
            if (pending ?? model.content) == content { return }
            pending = content
            return
        }
        if content.panel?.identity != model.content.panel?.identity {
            pending = content
            return
        }
        pending = nil
        guard model.content != content else { return }
        model.animateUpdates = true
        model.content = content
        if content.isEmpty { hide(); return }
        host.layoutSubtreeIfNeeded()
        place()
    }

    private func cancelHide() {
        hideTimer?.invalidate()
        hideTimer = nil
    }

    func hide() {
        showTimer?.invalidate()
        showTimer = nil
        cancelHide()
        window.orderOut(nil)
        model.visible = false
        model.animateUpdates = false
    }

    func pointerEntered() {
        if !hasReceivedHover {
            hasReceivedHover = true
            // 马上撤掉系统提示（它要停一秒才弹，来得及）。
            button?.toolTip = nil
        }
        isHovering = true
        cancelHide()
        // 卡片已经弹着（鼠标是从卡片回到按钮）：保持原样，不重新计时、不重播淡入。
        if window.isVisible { return }
        showTimer?.invalidate()
        let timer = Timer(timeInterval: Self.showDelay, repeats: false) { [weak self] _ in self?.show() }
        timer.tolerance = 0.03
        RunLoop.main.add(timer, forMode: .common)
        showTimer = timer
    }

    func pointerExited() {
        isHovering = false
        showTimer?.invalidate()
        showTimer = nil
        guard window.isVisible else { return }
        cancelHide()
        let timer = Timer(timeInterval: Self.hideGrace, repeats: false) { [weak self] _ in
            guard let self, !self.isHovering else { return }
            self.hide()
        }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        hideTimer = timer
    }

    private func show() {
        showTimer = nil
        guard isHovering, !isPaused, !isSuppressed() else { return }
        model.animateUpdates = false
        if let pending {
            self.pending = nil
            model.content = pending
        }
        guard !model.content.isEmpty else { return }
        host.layoutSubtreeIfNeeded()
        place()
        model.visible = true
        host.layoutSubtreeIfNeeded()
        window.alphaValue = 0
        window.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            window.animator().alphaValue = 1
        }
    }

    /// 面板顶边贴住菜单栏、水平居中于按钮，靠近屏幕边缘时被推进来（和完整面板同一套定位）。
    private func place() {
        guard let button, let buttonWindow = button.window else { return }
        let visible = buttonWindow.screen?.visibleFrame ?? NSScreen.screens.first?.visibleFrame ?? .zero
        let anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let size = host.fittingSize
        let x = min(max(anchor.midX - size.width / 2, visible.minX + 6), visible.maxX - size.width - 6)
        window.setFrame(NSRect(x: x.rounded(), y: (visible.maxY - size.height).rounded(),
                               width: size.width, height: size.height), display: true, animate: false)
    }
}
