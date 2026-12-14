import SwiftUI
import AppKit

// 总览页的通用部件：头卡、工具列表、底部标签栏、面板背景。
// 都是纯展示视图，数据和动作由 PanelView 传进来，所以这里不依赖 Store。

// MARK: - 面板背景（系统毛玻璃之上：工具色渐变；皮肤底色与动效）

/// 毛玻璃之上的背景（毛玻璃本身在窗口层画，见 PanelContainerView；离屏截图时用 `OffscreenGlass` 近似）：
///   1. 皮肤底色和背景画：真实窗口里由 `SkinLayerView` 交给系统动画引擎播放（在这一层下面，不占 SwiftUI 逐帧）；
///      离屏截图、复制页面图画不出那一层，这里画同样的静态一帧；
///   2. 顶部的工具色渐变（工具色向下淡出；额度告急时由调用方换成橙 / 红）——**切换工具，面板背景色跟着变**。
///      它是静态的，只在换工具时淡入淡出一次。
struct PanelBackdrop: View {
    var tint: Color
    /// 复制页面图时：真实毛玻璃截不下来，改画一层不透明的近似底。
    var opaqueBase = false
    /// 当前皮肤（离屏 / 复制页面图时画它的静态一帧；真实窗口里由 SkinLayerView 画）。
    var skin: PanelSkin = .glass
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        // 画不出系统动画层的场合（离屏截图、复制页面图）：在这里补画皮肤和光斑的静态一帧。
        let stillFrame = opaqueBase || (RenderMode.offscreen && !RenderMode.transparentBackdrop)
        // 深色七曜皮肤上工具色减半：底色本身带主题色，再叠满强度的工具色会发脏（2026-11-05 深色 v6）。
        let skinDark = dark && skin != .glass
        let washTop = skinDark ? 0.18 : (dark ? 0.36 : 0.26)
        let washMid = skinDark ? 0.06 : (dark ? 0.11 : 0.08)
        ZStack {
            if opaqueBase { ShareGlassBase() } else if stillFrame { OffscreenGlass() }
            if stillFrame {
                if skin == .glass { glow(phase: 0.5, dark: dark) } else { SkinBackdrop(skin: skin) }
            }
            // 工具色渐变只覆盖顶部固定高度（约 300pt），不随面板变高铺满大半个面板。
            // macOS 13 的渐变不会自己在两种颜色之间插值：按颜色当作不同的层，新层淡入、旧层淡出，
            // 切换工具时背景色就是渐变过去而不是硬切。
            ZStack {
                ForEach([tint], id: \.self) { color in
                    GeometryReader { geo in
                        let h = max(geo.size.height, 1)
                        LinearGradient(
                            stops: [
                                .init(color: color.opacity(washTop), location: 0),
                                .init(color: color.opacity(washMid), location: min(1, 120 / h)),
                                .init(color: color.opacity(0), location: min(1, 300 / h)),
                            ],
                            startPoint: .top, endPoint: .bottom)
                    }
                    .transition(.opacity)
                }
            }
            .animation(Motion.tint, value: tint)
        }
        .clipped()
        .allowsHitTesting(false)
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
    /// 工具详情嵌在总览列表的行里：行头已经有名字和会话数，详情自己的卡头只留顶部右侧的复制按钮。
    var toolDetailEmbedded: Bool {
        get { self[ToolDetailEmbeddedKey.self] }
        set { self[ToolDetailEmbeddedKey.self] = newValue }
    }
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
    /// 嵌在「用量一体卡」里时不自带卡片底。
    var embedded = false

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
        .glassCard(enabled: !embedded)
    }
}

extension View {
    /// 玻璃卡片：中性半透明底 + 0.5pt 细边（上亮下淡）。设置卡、小工具卡、总览一体卡等共用。
    /// 液态皮肤下是「内容层」：深色用 `LiquidContentSurface`（暗底 + 发丝边），浅色仍是玻璃面。
    /// `radius` 默认是标准卡片圆角（`Theme.cardRadius`）；「用量一体卡」用 `Theme.hubCardRadius`。
    /// `enabled` 为 false 时什么都不加（嵌在别的卡里时用）。
    @ViewBuilder
    func glassCard(radius: CGFloat = Theme.cardRadius, enabled: Bool = true) -> some View {
        if enabled {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            self
                .background { if Theme.liquid { LiquidContentSurface(shape: shape) } else { shape.fill(Theme.cardFill) } }
                .overlay { if !Theme.liquid { shape.strokeBorder(
                    LinearGradient(colors: [Theme.cardHighlight, Theme.cardEdge], startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.5) } }
        } else {
            self
        }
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
    /// 名字后面挂「额外重置」角标的来源（没开这项提醒的工具为 nil）。
    var resetSource: ResetSource? = nil
    /// 面板开着：角标里的倒计时按分钟走。
    var live = false
    var detail: () -> AnyView
}

struct ToolListSection: View {
    var items: [ToolListItem]
    @Binding var expanded: Set<String>
    /// 嵌在「用量一体卡」里时不自带卡片底和裁切（由外面那张卡统一裁）。
    var embedded = false

    var body: some View {
        let maxTokens = Double(items.compactMap(\.tokens).max() ?? 1)
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 { Rectangle().fill(Theme.separator).frame(height: 0.5) }
                ToolListRow(item: item, maxTokens: maxTokens, open: expanded.contains(item.id)) {
                    Disclosure.toggle(item.id, in: $expanded)
                }
            }
        }
        .glassCard(enabled: !embedded)
        .clipShape(RoundedRectangle(cornerRadius: embedded ? 0 : Theme.cardRadius, style: .continuous))
    }
}

extension ToolListSection {
    /// 行头的滚动锚点 id。
    static func scrollID(_ id: String) -> String { "tool-row-\(id)" }
    /// 详情底部（再往下留 6pt）的滚动锚点 id：它在折叠内容里按完整高度摆放，长开的过程中位置就已经是最终位置。
    static func bottomID(_ id: String) -> String { "tool-row-bottom-\(id)" }
}

/// 展开 / 收起时跟随滚动用的尺寸记录：普通引用盒子，读写都不触发重绘。
/// 位置只在点击那一刻向 AppKit 现量（行头里放一个不画东西的 NSView），动画和滚动的每一帧都不做测量。
final class ToolScrollMetrics {
    private final class WeakView { weak var view: NSView? }
    private var headers: [String: WeakView] = [:]
    /// 各工具详情展开后的完整高度（`DisclosureReveal(measureID:)` 报上来，只在内容变了时更新）。
    var contents: [String: CGFloat] = [:]
    /// 每次展开 / 收起加一，过期的滚动任务看到序号变了就放弃。
    var token = 0

    func register(_ id: String, view: NSView) {
        let box = headers[id] ?? WeakView()
        box.view = view
        headers[id] = box
    }

    struct Snapshot {
        /// 行头在可见区域里的位置（y 向下）。
        var header: CGRect
        var viewport: CGFloat
        /// 已经往下滚了多少。
        var offset: CGFloat
        /// 下面还能滚多少（不算临时垫的空白）。
        var below: CGFloat
    }

    func snapshot(_ id: String, slack: CGFloat) -> Snapshot? {
        guard let view = headers[id]?.view, let scroll = view.enclosingScrollView,
              let doc = scroll.documentView else { return nil }
        let visible = scroll.contentView.documentVisibleRect
        let rect = doc.convert(view.bounds, from: view)
        let docHeight = doc.bounds.height
        guard visible.height > 0 else { return nil }
        if doc.isFlipped {
            return Snapshot(header: CGRect(x: rect.minX, y: rect.minY - visible.minY, width: rect.width, height: rect.height),
                            viewport: visible.height, offset: visible.minY,
                            below: docHeight - slack - visible.maxY)
        }
        return Snapshot(header: CGRect(x: rect.minX, y: visible.maxY - rect.maxY, width: rect.width, height: rect.height),
                        viewport: visible.height, offset: docHeight - visible.maxY,
                        below: visible.minY - slack)
    }
}

private struct ToolScrollMetricsKey: EnvironmentKey { static let defaultValue: ToolScrollMetrics? = nil }

extension EnvironmentValues {
    var toolScrollMetrics: ToolScrollMetrics? {
        get { self[ToolScrollMetricsKey.self] }
        set { self[ToolScrollMetricsKey.self] = newValue }
    }
}

/// 行头背景里不画东西的 NSView：点击时用它向 AppKit 现量行头在滚动区里的位置。
private struct ToolHeaderProbe: NSViewRepresentable {
    var id: String
    var metrics: ToolScrollMetrics

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        metrics.register(id, view: view)
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) { metrics.register(id, view: view) }

    final class ProbeView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

private struct ToolListRow: View {
    var item: ToolListItem
    var maxTokens: Double
    var open: Bool
    var toggle: () -> Void
    @Environment(\.toolScrollMetrics) private var scrollMetrics

    /// 金额的一行：不缩、不截断，放不下由外面的 ViewThatFits 换成两行。
    private func costLine(_ text: String, size: CGFloat = 11.5) -> some View {
        Text(text)
            .font(.num(Theme.fontSize(size)))
            .foregroundStyle(Theme.tSecondary)
            .lineLimit(1)
            .fixedSize()
            .numberTransition(text)
    }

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
                            .layoutPriority(1)
                        if item.sessions > 0 {
                            Text("\(item.sessions)")
                                .font(.num(Theme.fontSize(10.5), .medium))
                                .foregroundStyle(item.tint)
                                .padding(.horizontal, 6).padding(.vertical, 1.5)
                                .background(Capsule().fill(item.tint.opacity(0.16)))
                                .fixedSize()
                        }
                        if let source = item.resetSource {
                            // 角标最先让位：放不下时缩成只有图标（ResetRowBadge 里的 ViewThatFits）。
                            ResetRowBadge(source: source, live: item.live)
                                .layoutPriority(-1)
                        }
                        Spacer(minLength: 6)
                        if let tokens = item.tokens {
                            // 数字永远一行、按本来宽度摆（2026-12-01 角标曾把「252.5万」挤成两行）。
                            Text(Fmt.human(tokens))
                                .font(.num(Theme.fontSize(15), .semibold))
                                .foregroundStyle(Theme.tPrimary)
                                .lineLimit(1)
                                .fixedSize()
                                .numberTransition(Fmt.human(tokens))
                            if let cost = item.cost {
                                // 美元 + 人民币一行放不下时（大字号、名字长），人民币叠到第二行，和总卡片一样；
                                // 先前金额被当成可缩到 48 宽，溢出后盖住左边的用量数字（「1.3亿」压在「$10.43」上）。
                                let parts = cost.components(separatedBy: " + ")
                                ViewThatFits(in: .horizontal) {
                                    costLine(cost)
                                    if parts.count > 1 {
                                        VStack(alignment: .trailing, spacing: 0) {
                                            costLine(parts[0])
                                            costLine("+ " + parts.dropFirst().joined(separator: " + "), size: 10)
                                        }
                                    }
                                }
                                .frame(minWidth: 48, alignment: .trailing)
                                // 先于中间的 Spacer 取空间：不然两者平分剩余，一行明明放得下也被拆成两行。
                                .layoutPriority(0.5)
                            }
                        } else if let note = item.note {
                            Text(note)
                                .font(.system(size: Theme.fontSize(11)))
                                .foregroundStyle(Theme.tSecondary)
                        }
                        DisclosureChevron(open: open, size: 9)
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
                .contentShape(Rectangle())
            }
            // 行贴着卡片左右边：悬停底色往里缩 6pt、上下离分隔线 3pt 的圆角块（和设置页的行一种做法），不再是整条直角长方形。
            .buttonStyle(DisclosureHeaderStyle(bleed: -6, inset: 3))
            .id(ToolListSection.scrollID(item.id))
            .background {
                // 离屏截图画不了 AppKit 视图，那时不放。
                if !RenderMode.offscreen, let scrollMetrics {
                    ToolHeaderProbe(id: item.id, metrics: scrollMetrics)
                }
            }

            // 统一折叠组件：详情区高度从 0 长开并裁切，下面的工具行按同一条曲线让位。
            // 出场用「边缘显影」（2026-12-01 效果图 v3 定稿）：边缘长到哪、哪一块就清晰落位，条和环从 0 长出。
            DisclosureReveal(open: open, style: .edge, measureID: item.id) {
                // 相机按钮由 CardHeadRow 直接在详情顶部右侧占位（24pt 高），不动行头，也不靠 preference 二次下推。
                item.detail()
                    .environment(\.toolDetailEmbedded, true)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.horizontal, 12)
                    .padding(.top, 2)
                    .padding(.bottom, 12)
                    // 滚动锚点：贴在详情底下 6pt 高（上沿对齐详情底边），滚到它就是「整张卡片露出、底下留 6pt」。
                    .background(alignment: .bottom) {
                        Color.clear.frame(height: 6)
                            .alignmentGuide(.bottom) { $0[.top] }
                            .id(ToolListSection.bottomID(item.id))
                    }
            }
        }
        // 聚光卡片底：行头的悬停高亮直接长成卡片（四周离分隔线 3pt、离卡片边 5pt），和高度同一条曲线。
        // 仍可同时展开多个工具，其余行不变暗（2026-12-01 用户定「聚光卡片底 + C1 边缘显影」）。
        .background(ToolSpotlightCard(on: open))
        // 卡片里的小相机按这张卡的范围截图（见 `PageShareImage.copyCard`）；离屏截图画不了 AppKit 视图，那时不放。
        .background {
            if !RenderMode.offscreen || RenderMode.realWindowShot { ToolCardMarker(id: item.id) }
        }
    }
}

/// 工具行展开时的浮起卡片底：「高亮变卡片」（2026-12-01 效果图 v4 定稿 K1）。
/// 收着时它和行头的悬停高亮完全重合（圆角 8、左右缩进 6、上下缩进 3、正文色 5% 底，见 `DisclosureHeaderStyle`），
/// 点下去那一刻高亮不消失，而是直接长成卡片：圆角 8→`Theme.cardRadius`、缩进 6→5、底色加深一档并出现 0.5pt 细边，
/// 高度本来就跟着整行一起长，和内容的逐块浮现是同一个动作。收起时反过来缩回高亮的样子，最后才淡掉。
/// 只动圆角、内边距、颜色和透明度，没有投影和缩放（真机卡顿的教训）。
private struct ToolSpotlightCard: View {
    var on: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let radius: CGFloat = on ? Theme.cardRadius : 8
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let cardFill = dark ? Color.white.opacity(0.065) : Color.white.opacity(0.55)
        let edge = dark ? Color.white.opacity(0.13) : Color.black.opacity(0.07)
        shape
            .fill(on ? cardFill : Theme.tPrimary.opacity(0.05))
            .overlay(shape.strokeBorder(edge.opacity(on ? 1 : 0), lineWidth: 0.5))
            .padding(.horizontal, on ? 5 : 6)
            .padding(.vertical, 3)
            .animation(Motion.disclose(opening: on) ?? Motion.hover, value: on)
            .opacity(on ? 1 : 0)
            .animation(Motion.spotlightFade(opening: on), value: on)
            .allowsHitTesting(false)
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
    /// 这一格的页面是不是已经搭好留着（见 `PanelView.pageIsReady`）：是就镜片 / 高亮块按下当帧起步，不是就等新页搭好再滑。
    var ready: (String) -> Bool = { _ in false }
    var onSelect: (String) -> Void
    @Namespace private var pill
    /// 经典样式按下、还没换过去的那一格：图标和字先变选中色（见 `Motion.switchInOrder`；高亮块什么时候滑见 `leading`）。
    @State private var pending: String?
    @State private var pressSerial = 0
    /// 经典样式：目标页已经搭好（`ready`）时，高亮块按下当帧就滑到这一格（和液态玻璃 `LiquidTrack` 同一条规则，2026-12-04 方案 4）；
    /// 没搭好时为 nil，高亮块跟着 `selected`，等新页换上来再滑。
    @State private var leading: String?
    private var pillAt: String { leading ?? selected }
    /// 经典贴底标签栏的底部避让：面板四角为大连续圆角时，首尾两格需向内避让避免裁切。
    static let classicBottomInset: CGFloat = 12
    /// 经典贴底样式选中块圆角：受限于格子高度并和面板底角保持协调，不因大圆角过度变圆。
    static let pillRadius: CGFloat = min(Theme.panelCornerRadius - classicBottomInset, 18)
    /// 标签栏外缘离面板左右边的距离：七曜悬浮胶囊 14pt、经典贴底 16pt，均安全避开面板大底角。
    static var edgeInset: CGFloat { Theme.tabBarWash != nil ? 14 : 16 }

    var body: some View {
        if Theme.liquid { liquidBar } else { classicBar }
    }

    /// 液态玻璃（2026-11-09 用户定：不悬浮，恢复原版玻璃那样贴齐面板底部边缘）：
    /// 选中块外形是原版的圆角矩形；材质和其他样式保留液态玻璃这一套——灰色半透明、选中图标变实心、文字加粗、文字用正文色；
    /// 切换手感也保留——选中泡用弹簧滑过去、拉伸、彩虹边、由内发光、新图标放大带棱镜错位；按住能拖（`LiquidTrack`）。
    private var liquidBar: some View {
        LiquidTrack(count: tabs.count, selected: tabs.firstIndex { $0.id == selected } ?? -1,
                           padding: 0, intensity: 0.8,
                           ready: { i in ready(tabs[i].id) },
                           // 组件自己会等新格子高亮那一帧画出来再通知换页（见 `LiquidTrack`「顺序」），这里不再多推一轮。
                           onSelect: { i in onSelect(tabs[i].id) },
                           surface: { Color.clear },
                           // 选中块的外形恢复原版：圆角矩形（和面板四角同心），不是胶囊。
                           lens: { fx in LiquidSelectionLens(shape: RoundedRectangle(cornerRadius: Self.pillRadius, style: .continuous), fx: fx) },
                           cell: { i, on, fx in LiquidDockCell(tab: tabs[i], on: on, badged: badged.contains(tabs[i].id), fx: fx) })
            .modifier(TabBarSurface())
    }

    private var classicBar: some View {
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                TabBarItem(tab: tab, on: tab.id == pillAt, lit: tab.id == (pending ?? selected),
                           badged: badged.contains(tab.id), pill: pill) { press(tab.id) }
            }
        }
        // 高亮块用弹簧滑到新标签；切页本身的淡入淡出由 PanelView 负责。
        .animation(Motion.spring, value: pillAt)
        .modifier(TabBarSurface())
    }

    /// 和液态玻璃同一套顺序：这一帧先变选中色（目标页已搭好时高亮块同一帧滑过去），画出来后才通知换页。
    /// 没在切换时点当前这一格（比如设置子页里再点「设置」回目录）照旧直接通知；
    /// 正在换过去的那一格再点一次（双击）不重复通知，免得搭页的重活落回按下那一帧。
    private func press(_ id: String) {
        guard id != pending else { return }
        guard pending != nil || id != selected else { onSelect(id); return }
        pending = id
        leading = ready(id) ? id : nil
        pressSerial &+= 1
        let serial = pressSerial
        Motion.switchInOrder(select: { onSelect(id) }, settle: {
            // 收尾时外面已经换过来：高亮块本来就在这一格，不会再动；没换过来（被取消）就滑回去。
            if serial == pressSerial { pending = nil; leading = nil }
        })
    }
}

/// 液态玻璃标签栏的一格：选中（或拖动时镜片压在上面）变实心图标 + 加粗；切换时图标放大带棱镜错位、文字轻轻下沉。
/// 液态玻璃贴底标签栏的一格：选中变实心图标 + 加粗；没选中的也是正文色（不发灰）；切换时新图标放大带棱镜错位、文字轻轻下沉。
private struct LiquidDockCell: View {
    var tab: PanelTab
    var on: Bool
    var badged: Bool
    var fx: LiquidFXValues
    @State private var hover = false

    var body: some View {
        VStack(spacing: 3) {
            Image(systemName: tab.icon)
                .font(.system(size: Theme.fontSize(15), weight: .regular))
                .symbolVariant(on ? .fill : .none)
                .frame(height: 20)
                .modifier(LiquidIconPop(fx: fx))
            Text(tab.label)
                .font(.system(size: Theme.fontSize(10), weight: on ? .semibold : .medium))
                .lineLimit(1)
                .offset(y: fx.labelDrop)
        }
        .foregroundStyle(Theme.tPrimary.opacity(on || hover ? 1 : 0.86))
        .frame(maxWidth: .infinity)
        .padding(.top, 5).padding(.bottom, 4)
        .overlay(alignment: .topTrailing) {
            if badged {
                Circle().fill(Color.orange).frame(width: 7, height: 7)
                    .offset(x: -12, y: 4)
            }
        }
        .onHover { hover = $0 }
    }
}

/// 标签栏的底。玻璃皮肤：贴底的细分隔线。七曜皮肤（2026-11-08 效果图方案 B）：悬浮的圆角胶囊，
/// 底色取皮肤底色 90% + 细描边 + 轻阴影，文字永远落在干净的底上，不被场景（灯、珊瑚、落叶…）压住。
private struct TabBarSurface: ViewModifier {
    /// 七曜悬浮胶囊：用连续胶囊与面板底角同心，里面选中块同为胶囊、内缩 `inset`。
    static let inset: CGFloat = 4

    func body(content: Content) -> some View {
        if let wash = Theme.tabBarWash {
            let shape = Capsule(style: .continuous)
            content
                .padding(.horizontal, TabBarSurface.inset).padding(.vertical, TabBarSurface.inset)
                .background(
                    shape.fill(wash.opacity(0.9))
                        .overlay(shape.strokeBorder(Theme.separator, lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
                )
                .padding(.horizontal, PanelTabBar.edgeInset).padding(.top, 4).padding(.bottom, PanelTabBar.classicBottomInset)
        } else {
            content
                .padding(.horizontal, PanelTabBar.edgeInset).padding(.top, 4).padding(.bottom, PanelTabBar.classicBottomInset)
                .overlay(alignment: .top) { Rectangle().fill(Theme.separator).frame(height: 0.5) }
        }
    }
}

private struct TabBarItem: View {
    var tab: PanelTab
    /// 高亮块画在这一格（跟着 `PanelTabBar.pillAt`：目标页已搭好时按下就到，否则跟着真正的选中）。
    var on: Bool
    /// 图标和字用选中色（按下就变，见 `PanelTabBar.press`）。
    var lit: Bool
    var badged: Bool
    var pill: Namespace.ID
    var action: () -> Void
    @State private var hover = false
    private static let pillRadius = PanelTabBar.pillRadius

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
            .foregroundStyle(lit ? Theme.accent : (hover ? Theme.tPrimary : Theme.tSecondary))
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
                    // 七曜皮肤的标签栏是悬浮胶囊：选中块也是胶囊，与外壳同心（2026-11-08 效果图方案 A）；玻璃皮肤沿用原来的圆角块。
                    Group {
                        if Theme.tabBarWash != nil {
                            Capsule(style: .continuous).fill(Theme.accent.opacity(0.16))
                        } else {
                            RoundedRectangle(cornerRadius: Self.pillRadius, style: .continuous)
                                .fill(Theme.accent.opacity(0.14))
                        }
                    }
                    .matchedGeometryEffect(id: "pill", in: pill)
                } else {
                    // 悬停块与选中块同形：悬浮胶囊皮肤下是胶囊，玻璃皮肤沿用圆角块。
                    let fill = hover ? Theme.controlFill.opacity(0.7) : Color.clear
                    if Theme.tabBarWash != nil {
                        Capsule(style: .continuous).fill(fill)
                    } else {
                        RoundedRectangle(cornerRadius: Self.pillRadius, style: .continuous).fill(fill)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}
