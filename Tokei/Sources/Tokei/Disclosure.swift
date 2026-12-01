import SwiftUI

// 全面板唯一的折叠 / 展开组件（2026-11-18 效果图 v8 定稿「A 平滑」；总览工具行另有「边缘显影」出场，见 `DisclosureRevealStyle`）。
//
// 以前 14 处折叠各写各的：内容 `if open { … }` 一下子插到最终位置，下面的东西还在慢慢让开，
// 动画那一下内容会叠在别的行上；箭头有 4 种画法，收起和展开一样慢。现在统一成：
//   · 内容区高度从 0 长到实际高度，并且裁掉超出的部分——内容永远不会画到别的行上，下面的东西按同一条曲线让位；
//   · 箭头只有一种：右箭头，展开时转到朝下（苹果 HIG「展开控件」）；
//   · 曲线是 `Motion.disclose(opening:)`：平滑弹簧，展开 0.42 秒、收起 0.30 秒，中途再点立刻反向；
//   · 内容跟着淡入淡出（`Motion.discloseFade`）；「减少动态效果」时高度直接到位、只淡入淡出。
//
// 用法：
//   · 有标题行的：`DisclosureSection(isExpanded: $open) { 标题行 } content: { 内容 }`；
//   · 标题行长得特别（如总览工具行）：自己画行，箭头用 `DisclosureChevron(open:)`，
//     点击时 `Disclosure.toggle($open)`，内容包在 `DisclosureReveal(open:) { … }` 里；
//   · 「展开全部」这类文字链接：箭头用 `DisclosureChevron(open:)`，多出来的内容同样包进 `DisclosureReveal`。

enum Disclosure {
    /// 切换展开状态，带上统一的曲线（展开、收起各自的时长）。
    static func toggle(_ open: Binding<Bool>) {
        set(open, !open.wrappedValue)
    }

    static func set(_ open: Binding<Bool>, _ value: Bool) {
        withAnimation(Motion.disclose(opening: value)) { open.wrappedValue = value }
    }

    /// 集合版（总览工具行、按模型行这类「哪几个展开着」）。
    static func toggle<ID: Hashable>(_ id: ID, in set: Binding<Set<ID>>) {
        let opening = !set.wrappedValue.contains(id)
        withAnimation(Motion.disclose(opening: opening)) {
            if opening { set.wrappedValue.insert(id) } else { set.wrappedValue.remove(id) }
        }
    }
}

/// 展开箭头：收起朝右，展开转到朝下，和高度用同一条曲线。
struct DisclosureChevron: View {
    var open: Bool
    var size: CGFloat = 9.5
    var color: Color = Theme.tTertiary

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: Theme.fontSize(size), weight: .semibold))
            .foregroundStyle(color)
            .rotationEffect(.degrees(open ? 90 : 0))
            .animation(Motion.disclose(opening: open), value: open)
            .accessibilityHidden(true)
    }
}

/// 折叠内容区：高度按 `progress`（0…1）× 内容的实际高度，裁切超出部分。
/// 用 `Layout` 写，`progress` 是可动画的值：动画的每一帧都按内容当下的真实高度重算，
/// 所以里面再套一层折叠（如工具详情里的按模型行）时，外层也跟着同一帧长高，不会跳。
private struct RevealLayout: Layout {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let size = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        // 高度取整到整点：动画中每帧的高度若是小数，整页排版对齐像素时取整方向来回变，
        // 上面不该动的内容会跟着上下跳 1pt（2026-11-18 录屏逐帧量到的「抖动」）。
        let height = progress >= 1 ? size.height : (size.height * progress).rounded()
        return CGSize(width: proposal.width ?? size.width, height: max(0, height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let size = child.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        child.place(at: bounds.origin, anchor: .topLeading,
                    proposal: ProposedViewSize(width: bounds.width, height: size.height))
    }
}

/// 折叠内容的出场方式。
/// · `.standard`：整块淡入（全面板通用，2026-11-18 定稿「A 平滑」）；
/// · `.edge`：「边缘显影」（2026-12-01 效果图 v3 定稿「聚光卡片底 + C1 边缘显影」，目前只用在总览工具行）：
///   动画期间底边是一道 28pt 的柔和渐隐、没有一刀切的裁切线；内容里用 `RevealVStack` 排的每一块，
///   在长开的边缘到达它时，从微模糊、下沉 8pt 清晰落位；块里的额度条、缓存环从 0 长出（见 `RevealGrow`）。
enum DisclosureRevealStyle { case standard, edge }

/// 可折叠的内容。收起时不占高度、不响应点击、读屏跳过；从没展开过的内容不会被搭建（省得收着的详情也在后台算）。
struct DisclosureReveal<Content: View>: View {
    var open: Bool
    var style: DisclosureRevealStyle
    @ViewBuilder var content: () -> Content
    @State private var built: Bool
    @State private var contentHeight: CGFloat = 0

    init(open: Bool, style: DisclosureRevealStyle = .standard, @ViewBuilder content: @escaping () -> Content) {
        self.open = open
        self.style = style
        self.content = content
        _built = State(initialValue: open)
    }

    var body: some View {
        // 离屏截图（ImageRenderer）画不了自定义 Layout，会画成禁止图标；截图只要最终状态，直接按开 / 关画。
        // 真实窗口（NSHostingView，含「复制本页图」）走下面的 Layout，已用 --page-shot 核对过。
        if RenderMode.offscreen {
            if open { VStack(alignment: .leading, spacing: 0) { content() } }
        } else {
            revealed
        }
    }

    private var edge: Bool { style == .edge }

    private var revealed: some View {
        RevealLayout(progress: open ? 1 : 0) {
            if built || open {
                VStack(alignment: .leading, spacing: 0) { content() }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    // 里面再套的普通折叠（如按模型）把显影上下文清掉，只让这一层的块参与显影。
                    .environment(\.edgeReveal, edge ? EdgeRevealContext(open: open, height: contentHeight) : nil)
                    .coordinateSpace(name: EdgeRevealItem.space)
                    .background(GeometryReader { geo in
                        Color.clear.preference(key: RevealContentHeightKey.self, value: geo.size.height)
                    })
                    .onPreferenceChange(RevealContentHeightKey.self) { contentHeight = $0 }
                    .opacity(open ? 1 : 0)
                    // 边缘显影：展开时整块不再淡入，交给每一块自己出场；收起时照旧整块快速淡掉。
                    .animation(edge && open ? nil : Motion.discloseFade(opening: open), value: open)
                    .transition(edge ? AnyTransition.identity : AnyTransition.opacity.animation(Motion.discloseFade(opening: true)))
            }
        }
        .modifier(EdgeFadeMask(progress: open ? 1 : 0, enabled: edge))
        .animation(Motion.disclose(opening: open), value: open)
        .clipped()
        .allowsHitTesting(open)
        .accessibilityHidden(!open)
        .onChange(of: open) { if $0 { built = true } }
    }
}

// MARK: - 边缘显影（DisclosureRevealStyle.edge）

/// 显影上下文：由 `DisclosureReveal(style: .edge)` 传给里面的 `RevealVStack` 各块。
struct EdgeRevealContext: Equatable {
    var open: Bool
    /// 内容的完整高度，用来算「长开的边缘什么时候到达某一块」。
    var height: CGFloat
}

/// 每一块传给自己里面的条和环：现在该不该显示、晚多少秒（和这块的出场对齐）。
struct RevealGrow: Equatable {
    var shown: Bool
    var delay: Double
}

private struct EdgeRevealKey: EnvironmentKey { static let defaultValue: EdgeRevealContext? = nil }
private struct RevealGrowKey: EnvironmentKey { static let defaultValue: RevealGrow? = nil }

extension EnvironmentValues {
    var edgeReveal: EdgeRevealContext? {
        get { self[EdgeRevealKey.self] }
        set { self[EdgeRevealKey.self] = newValue }
    }
    /// 不在边缘显影里时为 nil：条和环照常直接画到当前值。
    var revealGrow: RevealGrow? {
        get { self[RevealGrowKey.self] }
        set { self[RevealGrowKey.self] = newValue }
    }
}

private struct RevealContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct RevealItemYKey: PreferenceKey {
    static let defaultValue: CGFloat = .infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = min(value, nextValue()) }
}

/// 动画期间折叠区底边的柔和渐隐：随高度动画一起插值，长到位时渐隐高度归零（静止时和普通裁切完全一样）。
private struct EdgeFadeMask: ViewModifier, Animatable {
    var progress: CGFloat
    var enabled: Bool

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            let fade = 28 * min(1, max(0, (1 - progress) * 10))
            content.mask(
                GeometryReader { geo in
                    VStack(spacing: 0) {
                        Rectangle().fill(Color.black)
                        LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                            .frame(height: min(fade, geo.size.height))
                    }
                }
            )
        } else {
            content
        }
    }
}

/// 和 `VStack` 一样排版；放在 `DisclosureReveal(style: .edge)` 里时，每个子视图各自按位置显影。
/// 不在边缘显影里（工具卡片单独出现在别处）时就是普通 VStack。
struct RevealVStack<Content: View>: View {
    var alignment: HorizontalAlignment
    var spacing: CGFloat?
    var content: Content

    init(alignment: HorizontalAlignment = .leading, spacing: CGFloat? = nil, @ViewBuilder content: () -> Content) {
        self.alignment = alignment
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        _VariadicView.Tree(RevealVStackRoot(alignment: alignment, spacing: spacing)) { content }
    }
}

private struct RevealVStackRoot: _VariadicView_UnaryViewRoot {
    var alignment: HorizontalAlignment
    var spacing: CGFloat?

    func body(children: _VariadicView.Children) -> some View {
        VStack(alignment: alignment, spacing: spacing) {
            ForEach(children) { child in
                child.modifier(EdgeRevealItem())
            }
        }
    }
}

/// 一块内容的显影：长开的边缘到达它时（按它在内容里的 y 算延迟），从微模糊、下沉 8pt、透明，平滑落位；
/// 收起时原地快速变虚淡掉（不往下掉），淡完再悄悄挪回下沉位，下次展开仍从下面升上来。
struct EdgeRevealItem: ViewModifier {
    static let space = "disclosureReveal"
    @Environment(\.edgeReveal) private var context
    @State private var y: CGFloat = 0
    @State private var appeared = false
    @State private var parked = true

    @ViewBuilder
    func body(content: Content) -> some View {
        if let context = context, !Motion.reduced {
            let shown = context.open && appeared
            let delay = Motion.revealDelay(y: y, height: context.height)
            content
                .environment(\.revealGrow, RevealGrow(shown: shown, delay: delay))
                .blur(radius: shown ? 0 : (context.open ? 4 : 3))
                .offset(y: shown || !parked ? 0 : 8)
                .opacity(shown ? 1 : 0)
                .animation(Motion.revealItem(opening: shown, delay: delay), value: shown)
                .background(GeometryReader { geo in
                    Color.clear.preference(key: RevealItemYKey.self, value: geo.frame(in: .named(Self.space)).minY)
                })
                .onPreferenceChange(RevealItemYKey.self) { if $0.isFinite { y = $0 } }
                .onAppear {
                    // 第一次展开时内容刚搭好：等这一帧量完位置再出场。
                    DispatchQueue.main.async { appeared = true }
                }
                .onChange(of: context.open) { open in
                    if open { return }
                    parked = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + Motion.revealParkDelay) {
                        var quiet = Transaction()
                        quiet.disablesAnimations = true
                        withTransaction(quiet) { parked = true }
                    }
                }
        } else {
            content
        }
    }
}

/// 标题行的按下 / 悬停底色（和系统列表行一样：悬停浅灰、按下更深）。
struct DisclosureHeaderStyle: ButtonStyle {
    var radius: CGFloat = 8
    /// 底色往左右各伸出多少，让高亮块比文字宽一点、文字仍和卡片内容对齐；负数 = 往里缩（整行贴边的列表用）。
    var bleed: CGFloat = 6
    /// 底色上下各往里缩多少：行自带上下内边距时，高亮块别贴到上下的分隔线和卡片边。
    var inset: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        if RenderMode.offscreen {
            configuration.label.contentShape(Rectangle())
        } else {
            DisclosureHeaderBody(configuration: configuration, radius: radius, bleed: bleed, inset: inset)
        }
    }
}

private struct DisclosureHeaderBody: View {
    var configuration: ButtonStyle.Configuration
    var radius: CGFloat
    var bleed: CGFloat
    var inset: CGFloat
    @State private var hover = false

    var body: some View {
        configuration.label
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Theme.tPrimary.opacity(configuration.isPressed ? 0.09 : (hover ? 0.05 : 0)))
                    .padding(.horizontal, -bleed)
                    .padding(.vertical, inset)
                    .animation(Motion.hover, value: hover)
            )
            .onHover { hover = $0 }
    }
}

extension View {
    /// 标题行不是 Button 时（行里还有开关等控件），只加悬停底色。
    func disclosureRowHover(enabled: Bool = true) -> some View { modifier(DisclosureRowHover(enabled: enabled)) }
}

private struct DisclosureRowHover: ViewModifier {
    var enabled: Bool
    @State private var hover = false

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Theme.tPrimary.opacity(enabled && hover ? 0.05 : 0))
                    .padding(.horizontal, -6).padding(.vertical, -4)
                    .animation(Motion.hover, value: hover)
            )
            .onHover { hover = $0 }
    }
}
