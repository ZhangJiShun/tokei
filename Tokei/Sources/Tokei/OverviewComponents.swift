import SwiftUI

// 总览页的通用部件：头卡、工具列表、底部标签栏、面板背景。
// 都是纯展示视图，数据和动作由 PanelView 传进来，所以这里不依赖 Store。

// MARK: - 面板背景（系统毛玻璃之上：工具色渐变 + 缓缓横移的强调色光斑）

/// 毛玻璃之上叠两层（毛玻璃本身在窗口层画，见 PanelContainerView；离屏截图时用 `OffscreenGlass` 近似）：
///   1. 顶部的工具色渐变（工具色向下淡出；额度告急时由调用方换成橙 / 红）——**切换工具，面板背景色跟着变**；
///   2. 一团强调色光斑在顶部缓缓横移（动效开着、面板可见时才会动，否则静止）。
struct PanelBackdrop: View {
    var tint: Color
    /// 面板可见且用户没关动效、系统没开「减少动态效果」。
    var animated: Bool
    /// 复制页面图时：真实毛玻璃截不下来，改画一层不透明的近似底。
    var opaqueBase = false
    /// 当前皮肤：七曜皮肤在毛玻璃上先铺一层皮肤底色和背景画（SkinBackdrop），玻璃保持原样。
    var skin: PanelSkin = .glass
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        ZStack {
            if opaqueBase { ShareGlassBase() } else if RenderMode.offscreen { OffscreenGlass() }
            // 换皮肤时新背景淡入、旧背景淡出（同工具色渐变的做法）。
            ZStack {
                ForEach([skin], id: \.self) { s in
                    SkinBackdrop(skin: s, animated: animated).transition(.opacity)
                }
            }
            .animation(Motion.skin, value: skin)
            // 工具色渐变只覆盖顶部固定高度（约 300pt），不随面板变高铺满大半个面板。
            // macOS 13 的渐变不会自己在两种颜色之间插值：按颜色当作不同的层，新层淡入、旧层淡出，
            // 切换工具时背景色就是渐变过去而不是硬切。
            ZStack {
                ForEach([tint], id: \.self) { color in
                    GeometryReader { geo in
                        let h = max(geo.size.height, 1)
                        LinearGradient(
                            stops: [
                                .init(color: color.opacity(dark ? 0.36 : 0.26), location: 0),
                                .init(color: color.opacity(dark ? 0.11 : 0.08), location: min(1, 120 / h)),
                                .init(color: color.opacity(0), location: min(1, 300 / h)),
                            ],
                            startPoint: .top, endPoint: .bottom)
                    }
                    .transition(.opacity)
                }
            }
            .animation(Motion.tint, value: tint)
            // 顶部缓移的强调色光斑只属于玻璃；七曜皮肤有自己的背景动效。
            if skin != .glass {
                EmptyView()
            } else if animated && !RenderMode.offscreen {
                // 慢动作（一个来回 18 秒），15 帧足够顺滑。面板关着时 paused，不烧 CPU。
                TimelineView(.animation(minimumInterval: 1.0 / 15)) { context in
                    glow(phase: Self.phase(at: context.date), dark: dark)
                }
            } else {
                glow(phase: 0.5, dark: dark)
            }
        }
        .clipped()
        .allowsHitTesting(false)
    }

    /// 0…1 的往返相位（缓入缓出），周期 18 秒。
    static func phase(at date: Date) -> Double {
        let t = date.timeIntervalSinceReferenceDate / 18
        return (1 - cos(t * 2 * .pi)) / 2
    }

    private func glow(phase: Double, dark: Bool) -> some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let rx = 0.30 * w, ry = 0.24 * min(h, 900)
            let center = CGPoint(x: w * (0.75 - 0.5 * phase), y: 0.08 * h)
            RadialGradient(
                colors: [Theme.accent.opacity(dark ? 0.44 : 0.34), Theme.accent.opacity(0)],
                center: .center, startRadius: 0, endRadius: rx * 0.72)
                .frame(width: rx * 2, height: rx * 2)
                .scaleEffect(x: 1, y: ry / rx)
                .position(center)
        }
    }
}

// MARK: - 工具详情嵌在列表里时，卡头只保留复制按钮

private struct ToolDetailEmbeddedKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// 工具详情嵌在总览列表的行里：行头已经有名字和会话数，详情自己的卡头只留复制按钮。
    var toolDetailEmbedded: Bool {
        get { self[ToolDetailEmbeddedKey.self] }
        set { self[ToolDetailEmbeddedKey.self] = newValue }
    }
}

/// 嵌在列表里的工具详情把自己的复制按钮交给行头：展开时相机出现在行头右端、箭头左边，
/// 详情里不再为它单独占一行。
struct EmbeddedCopyButtonKey: PreferenceKey {
    static var defaultValue: AnyView? = nil
    static func reduce(value: inout AnyView?, nextValue: () -> AnyView?) { value = value ?? nextValue() }
}
struct HasEmbeddedCopyButtonKey: PreferenceKey {
    static var defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

// MARK: - 头卡：全部工具合计

struct OverviewHero: View {
    struct Segment: Identifiable, Equatable {
        var id: String
        var name: String
        var tint: Color
        var value: Double
    }
    var title: String
    var summary: String
    var total: String
    var cost: String?
    var segments: [Segment]

    /// 图例的一项。占比条按真实占比分段，图例里小于 5% 的合并成「其他」（悬停看明细）。
    struct LegendItem: Identifiable, Equatable {
        var id: String
        var name: String
        var tint: Color
        var percent: Int
        var detail: String?
    }

    static let mergeBelowPercent = 5.0

    /// 只在「小于 5% 的至少有两项」时合并；只有一项就保持原样，不为合并而合并。
    static func legend(_ segments: [Segment], sum: Double) -> [LegendItem] {
        legendItems(segments, sum: sum).filter { $0.percent > 0 }   // 四舍五入后是 0% 的不列出
    }

    private static func legendItems(_ segments: [Segment], sum: Double) -> [LegendItem] {
        func percent(_ v: Double) -> Double { v / sum * 100 }
        let small = segments.filter { percent($0.value) < mergeBelowPercent }
        guard small.count >= 2 else {
            return segments.map { LegendItem(id: $0.id, name: $0.name, tint: $0.tint,
                                             percent: Int(percent($0.value).rounded()), detail: nil) }
        }
        var items = segments.filter { percent($0.value) >= mergeBelowPercent }.map {
            LegendItem(id: $0.id, name: $0.name, tint: $0.tint,
                       percent: Int(percent($0.value).rounded()), detail: nil)
        }
        let rest = small.reduce(0) { $0 + $1.value }
        items.append(LegendItem(
            id: "_other", name: L("其他"), tint: Theme.tTertiary,
            percent: Int(percent(rest).rounded()),
            detail: small.map { "\($0.name) \(Int(percent($0.value).rounded()))%" }.joined(separator: " · ")))
        return items
    }

    var body: some View {
        let sum = max(1, segments.reduce(0) { $0 + $1.value })
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).foregroundStyle(Theme.tSecondary)
                Spacer(minLength: 8)
                Text(summary).foregroundStyle(Theme.tTertiary)
            }
            .font(.system(size: Theme.fontSize(11)))
            .lineLimit(1)

            HStack(alignment: .bottom, spacing: 10) {
                HStack(alignment: .lastTextBaseline, spacing: 6) {
                    Text(total)
                        .font(.system(size: Theme.fontSize(36), weight: .semibold).monospacedDigit())
                        .tracking(-0.035 * Theme.fontSize(36))
                        .foregroundStyle(Theme.tPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .numberTransition(total)
                    Text("tokens")
                        .font(.system(size: Theme.fontSize(11), weight: .medium))
                        .foregroundStyle(Theme.tSecondary)
                }
                Spacer(minLength: 0)
                if let cost {
                    // 美元和人民币同时有时（「$9481.57 + ¥2.28」），人民币放到第二行：
                    // 一行写完会把左边的总量数字挤成「212…」。
                    let parts = cost.components(separatedBy: " + ")
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(L("≈成本"))
                            .font(.system(size: Theme.fontSize(11)))
                            .foregroundStyle(Theme.tSecondary)
                        Text(parts[0])
                            .font(.num(Theme.fontSize(19), .semibold))
                            .foregroundStyle(Theme.tPrimary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .numberTransition(parts[0])
                        if parts.count > 1 {
                            Text("+ " + parts.dropFirst().joined(separator: " + "))
                                .font(.num(Theme.fontSize(11)))
                                .foregroundStyle(Theme.tSecondary)
                                .lineLimit(1)
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.top, 4)

            if segments.count > 0 {
                GeometryReader { geo in
                    let gaps = CGFloat(max(0, segments.count - 1)) * 2
                    let usable = geo.size.width - gaps
                    HStack(spacing: 2) {
                        ForEach(segments) { s in
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(s.tint)
                                .frame(width: max(4, usable * CGFloat(s.value / sum)))
                        }
                    }
                    // 占比条各段从旧宽度长到新宽度。
                    .animation(Motion.ring, value: segments)
                }
                .frame(height: 8)
                .padding(.top, 12)

                FlowRow(spacing: 14) {
                    ForEach(Self.legend(segments, sum: sum)) { item in
                        HStack(spacing: 5) {
                            Circle().fill(item.tint).frame(width: 8, height: 8)
                            Text(item.name).foregroundStyle(Theme.tSecondary)
                            Text("\(item.percent)%")
                                .fontWeight(.semibold).foregroundStyle(Theme.tPrimary)
                                .numberTransition(item.percent)
                        }
                        .font(.num(Theme.fontSize(11)))
                        .lineLimit(1)
                        .optionalTip(item.detail)
                    }
                }
                .padding(.top, 9)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard()
    }
}

extension View {
    /// 玻璃卡片：中性半透明底 + 0.5pt 细边（上亮下淡）。总览的头卡、工具列表共用。
    func glassCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
        return self
            .background(shape.fill(Theme.cardFill))
            .overlay(shape.strokeBorder(
                LinearGradient(colors: [Theme.cardHighlight, Theme.cardEdge], startPoint: .top, endPoint: .bottom),
                lineWidth: 0.5))
    }
}

// MARK: - 区块标题 / 分组标签

struct OverviewSectionTitle: View {
    var title: String
    var trailing: String? = nil
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: Theme.fontSize(13), weight: .semibold))
                .foregroundStyle(Theme.tPrimary)
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .font(.system(size: Theme.fontSize(10.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
        }
        .padding(.horizontal, 4)
    }
}

// MARK: - 工具列表

struct ToolListItem: Identifiable {
    var id: String
    var name: String
    var tint: Color
    var sessions: Int = 0
    /// 总量（tokens）。nil 表示这行没有可比的总量（仅额度 / 账号级 / 暂无用量）。
    var tokens: Int? = nil
    var cost: String? = nil
    /// 没有总量时右侧显示的说明，如「仅额度」「暂无活动」「账号级」。
    var note: String? = nil
    var detail: AnyView
}

struct ToolListSection: View {
    var items: [ToolListItem]
    @Binding var expanded: Set<String>

    var body: some View {
        let maxTokens = Double(items.compactMap(\.tokens).max() ?? 1)
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 { Rectangle().fill(Theme.separator).frame(height: 0.5) }
                ToolListRow(item: item, maxTokens: maxTokens, open: expanded.contains(item.id)) {
                    withAnimation(Motion.expand) {
                        if expanded.contains(item.id) { expanded.remove(item.id) } else { expanded.insert(item.id) }
                    }
                }
            }
        }
        .glassCard()
        .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
    }
}

private struct ToolListRow: View {
    var item: ToolListItem
    var maxTokens: Double
    var open: Bool
    var toggle: () -> Void
    @State private var hover = false
    @State private var hasCopy = false

    var body: some View {
        VStack(spacing: 0) {
            Button(action: toggle) {
                VStack(spacing: 8) {
                    HStack(spacing: 7) {
                        Circle().fill(item.tint).frame(width: 8, height: 8)
                            .background(Circle().fill(item.tint.opacity(0.22)).frame(width: 13, height: 13))
                            .frame(width: 13, height: 13)
                        Text(item.name)
                            .font(.system(size: Theme.fontSize(13), weight: .semibold))
                            .foregroundStyle(Theme.tPrimary)
                            .lineLimit(1)
                        if item.sessions > 0 {
                            Text("\(item.sessions)")
                                .font(.num(Theme.fontSize(10.5), .medium))
                                .foregroundStyle(item.tint)
                                .padding(.horizontal, 6).padding(.vertical, 1.5)
                                .background(Capsule().fill(item.tint.opacity(0.16)))
                        }
                        Spacer(minLength: 6)
                        if let tokens = item.tokens {
                            Text(Fmt.human(tokens))
                                .font(.num(Theme.fontSize(15), .semibold))
                                .foregroundStyle(Theme.tPrimary)
                                .numberTransition(Fmt.human(tokens))
                            if let cost = item.cost {
                                Text(cost)
                                    .font(.num(Theme.fontSize(11.5)))
                                    .foregroundStyle(Theme.tSecondary)
                                    .frame(minWidth: 48, alignment: .trailing)
                                    .numberTransition(cost)
                            }
                        } else if let note = item.note {
                            Text(note)
                                .font(.system(size: Theme.fontSize(11)))
                                .foregroundStyle(Theme.tSecondary)
                        }
                        // 给相机按钮留位置（按钮本身由下面的 overlay 画在这里，免得被整行的点击吃掉）。
                        if open && hasCopy { Color.clear.frame(width: 22, height: 1) }
                        Image(systemName: "chevron.right")
                            .font(.system(size: Theme.fontSize(9), weight: .semibold))
                            .foregroundStyle(Theme.tTertiary)
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                    if let tokens = item.tokens {
                        GeometryReader { geo in
                            let ratio = maxTokens > 0 ? (Double(tokens) / maxTokens).squareRoot() : 0
                            ZStack(alignment: .leading) {
                                Capsule().fill(Theme.controlFill)
                                Capsule().fill(item.tint)
                                    .frame(width: max(4, geo.size.width * CGFloat(ratio)))
                                    .animation(Motion.ring, value: ratio)
                            }
                        }
                        .frame(height: 3)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(hover ? Theme.controlFill.opacity(0.6) : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }

            if open {
                item.detail
                    .environment(\.toolDetailEmbedded, true)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.horizontal, 12)
                    .padding(.top, 2)
                    .padding(.bottom, 12)
                    .transition(.opacity)
            }
        }
        .onPreferenceChange(HasEmbeddedCopyButtonKey.self) { hasCopy = $0 }
        .overlayPreferenceValue(EmbeddedCopyButtonKey.self) { button in
            if open, let button {
                button
                    .padding(.top, 8)
                    .padding(.trailing, 12 + 6 + 7)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
        .animation(Motion.expand, value: open)
    }
}

// MARK: - 底部标签栏

struct PanelTab: Identifiable, Equatable {
    var id: String
    var icon: String
    var label: String
}

struct PanelTabBar: View {
    var tabs: [PanelTab]
    var selected: String
    /// 需要提示圆点的标签 id（例如上游有新版本时的「设置」）。
    var badged: Set<String> = []
    var onSelect: (String) -> Void
    @Namespace private var pill

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                TabBarItem(tab: tab, on: tab.id == selected, badged: badged.contains(tab.id), pill: pill) { onSelect(tab.id) }
            }
        }
        // 高亮块用弹簧滑到新标签；切页本身的淡入淡出由 PanelView 负责。
        .animation(Motion.spring, value: selected)
        .padding(.horizontal, 6).padding(.top, 4).padding(.bottom, 6)
        .overlay(alignment: .top) { Rectangle().fill(Theme.separator).frame(height: 0.5) }
    }
}

private struct TabBarItem: View {
    var tab: PanelTab
    var on: Bool
    var badged: Bool
    var pill: Namespace.ID
    var action: () -> Void
    @State private var hover = false
    /// 同心圆角：高亮块离面板左右、底边都是 6pt，所以半径 = 面板圆角 − 6，贴着面板角时弧线平行。
    private static let pillRadius = Theme.panelCornerRadius - 6

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: tab.icon)
                    .font(.system(size: Theme.fontSize(15), weight: .regular))
                    .frame(height: 20)
                Text(tab.label)
                    .font(.system(size: Theme.fontSize(10), weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(on ? Theme.accent : (hover ? Theme.tPrimary : Theme.tSecondary))
            .frame(maxWidth: .infinity)
            .padding(.top, 5).padding(.bottom, 4)
            .overlay(alignment: .topTrailing) {
                if badged {
                    Circle().fill(Color.orange).frame(width: 7, height: 7)
                        .offset(x: -12, y: 4)
                }
            }
            .background {
                if on {
                    RoundedRectangle(cornerRadius: Self.pillRadius, style: .continuous)
                        .fill(Theme.accent.opacity(0.14))
                        .matchedGeometryEffect(id: "pill", in: pill)
                } else {
                    RoundedRectangle(cornerRadius: Self.pillRadius, style: .continuous)
                        .fill(hover ? Theme.controlFill.opacity(0.7) : Color.clear)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}
