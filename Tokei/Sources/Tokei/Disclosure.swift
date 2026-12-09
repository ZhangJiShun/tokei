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
        let proposedWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        // 收起且尚未搭建子视图时保留建议宽度、只把高度归 0：否则首次展开时宽度会从 0 居中撑开，
        // 导致 `.clipped()` 从中间往左右两边揭开并裁掉左侧圆环与右侧数字。
        guard let child = subviews.first else {
            return CGSize(width: proposedWidth ?? 0, height: 0)
        }
        let size = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        // 高度取整到整点：动画中每帧的高度若是小数，整页排版对齐像素时取整方向来回变，
        // 上面不该动的内容会跟着上下跳 1pt（2026-11-18 录屏逐帧量到的「抖动」）。
        let height = progress >= 1 ? size.height : (size.height * progress).rounded()
        return CGSize(width: proposedWidth ?? size.width, height: max(0, height))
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
///   内容里用 `RevealVStack` 排的每一块，在长开的边缘到达它时从下沉 6pt 淡入落位（不用模糊和遮罩，见 `EdgeRevealItem` 的性能说明）；块里的额度条、缓存环从 0 长出（见 `RevealGrow`）。
// 动画结束才拆内容；代号让已经被重新打开的旧收起失效。
// 调用方先问 shouldFinish 再写：收起后每次重绘都会回调，无变化时写 @State 会引发重复刷新。
struct PopoverMount {
    private(set) var mounted = false
    private(set) var generation = 0
    private(set) var isOpen = false

    func token(for open: Bool) -> Int { generation + (isOpen == open ? 0 : 1) }

    mutating func change(_ open: Bool) {
        guard open != isOpen else { return }
        isOpen = open
        generation += 1
        if open { mounted = true }
    }

    func shouldFinish(_ token: Int, open: Bool) -> Bool { mounted && !open && token == generation }

    mutating func finish(_ token: Int, open: Bool) {
        if shouldFinish(token, open: open) { mounted = false }
    }
}

struct AnimationCompletionObserver: AnimatableModifier {
    var target: CGFloat
    var completion: () -> Void
    var animatableData: CGFloat {
        didSet {
            guard animatableData == target else { return }
            let completion = completion
            DispatchQueue.main.async { completion() }
        }
    }

    init(value: CGFloat, target: CGFloat, completion: @escaping () -> Void) {
        self.animatableData = value
        self.target = target
        self.completion = completion
    }

    func body(content: Content) -> some View { content }
}

enum DisclosureRevealStyle { case standard, edge }

/// 可折叠的内容。收起时不占高度、不响应点击、读屏跳过；从没展开过的内容不会被搭建（省得收着的详情也在后台算）。
struct DisclosureReveal<Content: View>: View {
    var open: Bool
    var style: DisclosureRevealStyle
    /// 设了就把内容展开后的完整高度按这个名字报出去（`RevealHeightsKey`），外面据此提前算好滚动目标。
    var measureID: String? = nil
    @ViewBuilder var content: () -> Content
    @State private var built: Bool
    @State private var contentHeight: CGFloat = 0
    @State private var mount = PopoverMount()
    var unmountWhenClosed: Bool

    init(open: Bool, style: DisclosureRevealStyle = .standard, measureID: String? = nil,
         @ViewBuilder content: @escaping () -> Content) {
        self.open = open
        self.style = style
        self.measureID = measureID
        self.unmountWhenClosed = style == .edge && measureID != nil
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
            if open || (unmountWhenClosed ? mount.mounted : built) {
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
        .modifier(AnimationCompletionObserver(value: open ? 1 : 0, target: 0) { [token = mount.token(for: open)] in
            if unmountWhenClosed && !Motion.reduced && mount.shouldFinish(token, open: open) { mount.finish(token, open: open) }
        })
        .animation(Motion.disclose(opening: open), value: open)
        .clipped()
        .allowsHitTesting(open)
        .accessibilityHidden(!open)
        .onAppear { if open { mount.change(true) } }
        .onChange(of: open) { value in
            if value { built = true }
            mount.change(value)
            if !value && Motion.reduced {
                let token = mount.generation
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    // 用闭包参数：此处的 open 是旧快照；重新打开会让代号变化，旧的卸载自动作废。
                    if mount.shouldFinish(token, open: value) { mount.finish(token, open: value) }
                }
            }
        }
        .preference(key: RevealHeightsKey.self, value: measureID.map { [$0: contentHeight] } ?? [:])
    }
}

/// 设了 `measureID` 的折叠内容展开后的完整高度（收起后也一直量着：内容搭过就不拆）。
struct RevealHeightsKey: PreferenceKey {
    static let defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue()) { $1 }
    }
}

// MARK: - 边缘显影（DisclosureRevealStyle.edge）

/// 显影上下文：由 `DisclosureReveal(style: .edge)` 传给里面的 `RevealVStack` 各块。
struct EdgeRevealContext: Equatable {
    var open: Bool
    /// 内容的完整高度，用来算「长开的边缘什么时候到达某一块」。
    var height: CGFloat
}

private struct EdgeRevealKey: EnvironmentKey { static let defaultValue: EdgeRevealContext? = nil }

extension EnvironmentValues {
    var edgeReveal: EdgeRevealContext? {
        get { self[EdgeRevealKey.self] }
        set { self[EdgeRevealKey.self] = newValue }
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
        RevealVStackBody(children: children, alignment: alignment, spacing: spacing)
    }
}

private struct RevealVStackBody: View {
    var children: _VariadicView.Children
    var alignment: HorizontalAlignment
    var spacing: CGFloat?
    @Environment(\.cardShareCapture) private var cardShareCapture

    var body: some View {
        if let spacing {
            // 复制单张卡片图的那一瞬间，标了 `cardShareExcluded()` 的项压成 0 高、透明，它前面的间距也不算
            // （见 `PageShareImage.captureCard`）。子项一直留在树里，不删不加：删了再加回来，出场动画和额度条
            // 都会从头再播一遍。间距因此由每一项自己在上面补（前面已有露出来的项才补）。
            let firstShown = children.firstIndex { !hides($0) }
            VStack(alignment: alignment, spacing: 0) {
                ForEach(Array(children.enumerated()), id: \.element.id) { index, child in
                    let hidden = hides(child)
                    child.modifier(EdgeRevealItem())
                        .padding(.top, !hidden && firstShown.map { index > $0 } == true ? spacing : 0)
                        .frame(height: hidden ? 0 : nil, alignment: .top)
                        .opacity(hidden ? 0 : 1)
                        .accessibilityHidden(hidden)
                }
            }
        } else {
            VStack(alignment: alignment, spacing: nil) {
                ForEach(children) { child in
                    child.modifier(EdgeRevealItem())
                }
            }
        }
    }

    private func hides(_ child: _VariadicView.Children.Element) -> Bool {
        cardShareCapture && child[CardShareExcludedTrait.self]
    }
}

private struct CardShareExcludedTrait: _ViewTraitKey { static let defaultValue = false }

private struct CardShareCaptureKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// 正在复制单张工具卡成图（只在截图的那一瞬间为 true）。
    var cardShareCapture: Bool {
        get { self[CardShareCaptureKey.self] }
        set { self[CardShareCaptureKey.self] = newValue }
    }
}

extension View {
    /// 工具卡里不进「复制单张卡片图」的部分：额度、额度提示、套餐、额外重置预告等。
    /// 只对卡片竖排（`RevealVStack`）的直接子项生效；包在 `Group` 上时里面每一项都算。
    func cardShareExcluded() -> some View {
        _trait(CardShareExcludedTrait.self, true)
    }
}

/// 一块内容的显影：长开的边缘到达它时（按它在内容里的 y 算延迟），从下沉 6pt、透明平滑落位；
/// 收起时原地快速淡掉（不往下掉），淡完再悄悄挪回下沉位，下次展开仍从下面升上来。
///
/// 性能（2026-12-01 真机反馈卡顿后重写）：动画期间只动 opacity 和 offset 这两样合成层就能做的属性，
/// 不用 blur（每块每帧都要离屏重绘高斯模糊）、不给整块加渐隐遮罩（整块详情每帧离屏一次）；
/// 位置只在收着的时候量（量的是加偏移之前的排版位置），动画中不回写 @State，避免每帧重算整块。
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
                // 先量排版位置（在偏移之前），只在收着、或第一次出场前更新；展开动画中不回写。
                .background(GeometryReader { geo in
                    Color.clear.preference(key: RevealItemYKey.self, value: geo.frame(in: .named(Self.space)).minY)
                })
                .onPreferenceChange(RevealItemYKey.self) { value in
                    guard value.isFinite, !shown, abs(value - y) > 0.5 else { return }
                    y = value
                }
                .environment(\.revealGrow, RevealGrow(shown: shown, delay: delay))
                .offset(y: shown || !parked ? 0 : 6)
                .opacity(shown ? 1 : 0)
                .animation(Motion.revealItem(opening: shown, delay: delay), value: shown)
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
