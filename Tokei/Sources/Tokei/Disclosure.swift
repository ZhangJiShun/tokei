import SwiftUI

// 全面板唯一的折叠 / 展开组件（2026-11-18 效果图 v8 定稿「A 平滑」）。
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

/// 可折叠的内容。收起时不占高度、不响应点击、读屏跳过；从没展开过的内容不会被搭建（省得收着的详情也在后台算）。
struct DisclosureReveal<Content: View>: View {
    var open: Bool
    @ViewBuilder var content: () -> Content
    @State private var built: Bool

    init(open: Bool, @ViewBuilder content: @escaping () -> Content) {
        self.open = open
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

    private var revealed: some View {
        RevealLayout(progress: open ? 1 : 0) {
            if built || open {
                VStack(alignment: .leading, spacing: 0) { content() }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .opacity(open ? 1 : 0)
                    .animation(Motion.discloseFade(opening: open), value: open)
                    .transition(.opacity.animation(Motion.discloseFade(opening: true)))
            }
        }
        .animation(Motion.disclose(opening: open), value: open)
        .clipped()
        .allowsHitTesting(open)
        .accessibilityHidden(!open)
        .onChange(of: open) { if $0 { built = true } }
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

/// 标题行 + 折叠内容，整行可点。标题行里放图标、标题、右侧摘要；箭头由组件画在最右。
struct DisclosureSection<Label: View, Content: View>: View {
    @Binding var isExpanded: Bool
    var spacing: CGFloat = 0
    var minHeight: CGFloat = 30
    var chevronSize: CGFloat = 9.5
    @ViewBuilder var label: () -> Label
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { Disclosure.toggle($isExpanded) } label: {
                HStack(spacing: 8) {
                    label()
                    DisclosureChevron(open: isExpanded, size: chevronSize)
                }
                .frame(minHeight: minHeight)
            }
            .buttonStyle(DisclosureHeaderStyle())
            DisclosureReveal(open: isExpanded) {
                content().padding(.top, spacing)
            }
        }
    }
}
