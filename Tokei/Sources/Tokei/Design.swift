import SwiftUI

/// 面板背后的系统毛玻璃（`.popover` 材质，随系统深浅色和壁纸自动变化）。
/// 面板本身的毛玻璃在窗口层画（见 PanelWindow.swift 里的 PanelContainerView，按面板轮廓裁形）；
/// 这个视图给久坐提醒这类普通小窗用。
struct VisualEffect: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) { v.material = material }
}

private class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct Tip: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> NSView {
        let v = PassthroughView(); v.toolTip = text; return v
    }
    func updateNSView(_ v: NSView, context: Context) { v.toolTip = text }
}

extension View {
    func tip(_ text: String) -> some View { overlay { if !RenderMode.offscreen && !OffscreenRender.suppressTips { Tip(text: text) } } }
    /// 有内容才挂提示（nil 时什么都不加）。
    @ViewBuilder func optionalTip(_ text: String?) -> some View {
        if let text { tip(text) } else { self }
    }
    /// 只有图标的按钮：提示文字同时是 VoiceOver 读出的名字。
    func iconTip(_ text: String) -> some View { tip(text).accessibilityLabel(text) }
    /// 同时有美元和人民币时，悬停说明「+」的含义。
    func moneyTip(_ usd: Double, _ cny: Double?) -> some View {
        optionalTip(usd > 0 && (cny ?? 0) > 0 ? L("美元与人民币各自计价，不折算") : nil)
    }
}

/// 美元为主色、人民币降为次要色的金额文字；只有一种货币时和 Text(nativeMoney(...)) 外观一致。
func moneyText(_ usd: Double, _ cny: Double? = nil) -> Text {
    let p = nativeMoneyParts(usd, cny)
    guard let s = p.secondary else { return Text(p.primary) }
    return Text(p.primary) + Text(" " + s).foregroundColor(Theme.tSecondary).fontWeight(.regular)
}

/// 复制页面图的瞬间为 true：账号邮箱等个人信息要打码（见 `PageShareImage`）。
private struct MaskPersonalInfoKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var maskPersonalInfo: Bool {
        get { self[MaskPersonalInfoKey.self] }
        set { self[MaskPersonalInfoKey.self] = newValue }
    }
}

/// 设置页与账号卡共用的次级动作按钮（图标 + 文字 + 浅底圆角胶囊）。
struct SettingsActionButton: View {
    var icon: String
    var title: String
    var width: CGFloat? = nil
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: Theme.fontSize(9)))
                Text(title).font(.system(size: Theme.fontSize(10), weight: .medium))
            }
            .foregroundStyle(Theme.tPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(width: width)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Theme.controlFill))
        }
        .buttonStyle(.plain)
    }
}

/// 面板标题栏左边的品牌标识：Logo + 「Tokei / 知度 · AI 用量」。面板和复制出来的图共用这一份。
struct PanelBrandLabel: View {
    /// 节日皮肤：特定日期 logo 旁挂个小角标。
    static func festiveEmoji() -> String? {
        let c = Calendar.current.dateComponents([.month, .day], from: Date())
        switch (c.month ?? 0, c.day ?? 0) {
        case (12, 24), (12, 25): return "🎄"
        case (1, 1):             return "🎉"
        case (10, 31):           return "🎃"
        case (2, 14):            return "❤️"
        case (2, 16), (2, 17), (2, 18): return "🧧"   // 2026 春节
        default:                 return nil
        }
    }

    var body: some View {
        HStack(spacing: 9) {
            // 品牌 Logo：香槟金。
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Theme.brand)
                Image(systemName: "timer")
                    .font(.system(size: Theme.fontSize(14), weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 28, height: 28)
            .shadow(color: .black.opacity(0.18), radius: 1, y: 0.5)
            .overlay(alignment: .topTrailing) {
                if let e = Self.festiveEmoji() {
                    Text(e).font(.system(size: Theme.fontSize(11))).offset(x: 6, y: -6)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                Text("Tokei")
                    .font(.system(size: Theme.fontSize(14), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                    .lineLimit(1)
                Text(L("知度 · AI 用量"))
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }
}

/// 头部右上角的小标签（复制出来的图里写时间范围 / 页面名）。
struct SharePill: View {
    var text: String
    var body: some View {
        Text(text)
            .font(.system(size: Theme.fontSize(11), weight: .semibold))
            .foregroundStyle(Theme.tSecondary)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Capsule().fill(Theme.tSecondary.opacity(0.14)))
    }
}

enum Privacy {
    /// `someone@example.com` → `som•••@example.com`；不是邮箱的账号名只留前两个字符。
    static func mask(_ identity: String) -> String {
        if let at = identity.firstIndex(of: "@"), at != identity.startIndex {
            let local = identity[..<at]
            return String(local.prefix(local.count > 3 ? 3 : 1)) + "•••" + identity[at...]
        }
        return String(identity.prefix(2)) + "•••"
    }
}

extension View {
    /// 复制出来的图的轮廓：和面板展开后一样的圆角（所有分享图通用）。
    func shareImageShape() -> some View {
        clipShape(RoundedRectangle(cornerRadius: Theme.panelCornerRadius, style: .continuous))
    }
}

/// 复制出来的图的底。真实面板的底是系统毛玻璃（`NSVisualEffectView` 的 `.popover`，颜色由系统按桌面壁纸
/// 实时算出来，代码里没有固定值），截不下来；这里用系统自己的窗口背景色近似，跟着深 / 浅色走。
/// 顶部的工具色渐变由 `PanelBackdrop` 叠上去。
struct ShareGlassBase: View {
    var body: some View {
        Color(nsColor: .windowBackgroundColor)
    }
}

/// 截图模式下的"壁纸 + 玻璃着色"，近似真实面板在彩色壁纸上的观感。
struct OffscreenGlass: View {
    var body: some View {
        ZStack {
            Color(light: Color(red: 0.94, green: 0.91, blue: 0.98), dark: Color(red: 0.06, green: 0.06, blue: 0.15))
            RadialGradient(colors: [Color(light: Color(red: 1.0, green: 0.81, blue: 0.64), dark: Color(red: 0.42, green: 0.25, blue: 0.82)), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 520)
            RadialGradient(colors: [Color(light: Color(red: 0.66, green: 0.83, blue: 1.0), dark: Color(red: 0.11, green: 0.44, blue: 0.88)), .clear],
                           center: .topTrailing, startRadius: 0, endRadius: 520)
            RadialGradient(colors: [Color(light: Color(red: 1.0, green: 0.70, blue: 0.84), dark: Color(red: 0.76, green: 0.19, blue: 0.54)), .clear],
                           center: .bottomTrailing, startRadius: 0, endRadius: 620)
            RadialGradient(colors: [Color(light: Color(red: 0.72, green: 0.94, blue: 0.85), dark: Color(red: 0.05, green: 0.56, blue: 0.49)), .clear],
                           center: .bottomLeading, startRadius: 0, endRadius: 520)
            Color(light: Color(red: 0.96, green: 0.96, blue: 0.98).opacity(0.62),
                  dark: Color(red: 0.15, green: 0.15, blue: 0.16).opacity(0.58))
        }
    }
}


// 毛玻璃之上的卡片:中性半透明 + 0.5pt 细边 + 顶部高光。工具色不参与卡片外观，
// 只出现在圆点、进度条和命中环上；`tint` 参数保留，避免改动全部调用点。
// 悬停只提亮，不缩放、不加投影——开着的时候不能做布局动画。
struct Card<Content: View>: View {
    var tint: Color
    @ViewBuilder var content: () -> Content
    @State private var hover = false
    /// 面板开着、这一页（这一半）正显示着。藏在后面的常驻页、面板收起时不挂跟踪区域：跟踪区域不认透明和不接点击。
    @Environment(\.tokeiPanelVisible) private var panelVisible
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
        content()
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(Theme.outerPad)
            .background {
                if Theme.liquid {
                    LiquidContentSurface(shape: shape, lift: hover ? 1.25 : 1)
                } else {
                    shape.fill(hover ? Theme.cardFillHover : Theme.cardFill)
                }
            }
            .overlay {
                if !Theme.liquid {
                    shape.strokeBorder(
                        LinearGradient(colors: [Theme.cardHighlight, Theme.cardEdge],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.5)
                }
            }
            // 卡片的悬停高亮用 AppKit 的跟踪区域（放在背景里、不包住内容），不用 SwiftUI 的 onHover。
            // 2026-12-04 Mac 二分：onHover 包着额度曲线时，滚动每帧都要连带重算里面的图表，额度页约一半的帧超时；
            // 去掉卡片悬停后降到四分之一，只改判定形状（contentShape）无效。跟踪区域只在进出时回调，不随滚动牵动内容。
            // 离屏截图（ImageRenderer）画不了 AppKit 视图，会画成禁止图标，截图时不挂。
            // 已知差异：跟踪区域按几何位置判断，光标停在悬浮底栏上时，底栏下面那张卡片也会亮（透过玻璃看得到）。
            .background {
                if panelVisible && !RenderMode.offscreen && !PerfVariant.noCardHover { HoverTracker(hover: $hover) }
            }
            // 面板收起（窗口只是藏起来，收不到「光标出去」）、页面切走时清掉，下次打开不会还亮着。
            .onChange(of: panelVisible) { visible in if !visible { hover = false } }
            .animation(Motion.hover, value: hover)
    }
}

/// 只报「光标进来 / 出去」的 AppKit 跟踪区域，铺满所在视图、不接点击（见 `Card`）。
/// 跟踪区域按几何位置判断，前面盖着的按钮、图表不影响。
///
/// 滚动期间不改悬停：光标停在面板上滚动时，卡片一张张从光标底下滑过，每张都会「进来 / 出去」一次，
/// 每次都触发卡片高亮动画、连带重算卡片里的内容（2026-12-04 Mac 实测：额度曲线卡因此让额度页约一半的帧超时）。
/// 网页和系统列表也是这样：滚动中不跟悬停，停下 `settle` 秒后按光标此刻的位置补一次。
struct HoverTracker: NSViewRepresentable {
    @Binding var hover: Bool

    func makeNSView(context: Context) -> TrackerView {
        let view = TrackerView()
        view.onChange = { inside in if hover != inside { hover = inside } }
        return view
    }

    func updateNSView(_ view: TrackerView, context: Context) {
        view.onChange = { inside in if hover != inside { hover = inside } }
    }

    final class TrackerView: NSView {
        static let settle: TimeInterval = 0.15
        var onChange: ((Bool) -> Void)?
        private var area: NSTrackingArea?
        private var scrollObserver: NSObjectProtocol?
        private weak var observedClip: NSClipView?
        private var lastScroll: CFTimeInterval = 0
        private var recheck: DispatchWorkItem?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if area == nil {
                let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil)
                addTrackingArea(a)
                area = a
            }
        }

        override func mouseEntered(with event: NSEvent) { report(true) }
        override func mouseExited(with event: NSEvent) { report(false) }

        private func report(_ inside: Bool) {
            if CACurrentMediaTime() - lastScroll < Self.settle {
                scheduleRecheck()
            } else {
                onChange?(inside)
            }
        }

        /// 滚动停下后按光标此刻的位置补一次（滚动中只记下、不改）。
        private func scheduleRecheck() {
            recheck?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if CACurrentMediaTime() - self.lastScroll < Self.settle {
                    self.scheduleRecheck()
                    return
                }
                guard let window = self.window else { return }
                let point = self.convert(window.mouseLocationOutsideOfEventStream, from: nil)
                self.onChange?(self.visibleRect.contains(point))
            }
            recheck = item
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.settle, execute: item)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observeScroll()
            if window == nil {
                recheck?.cancel()
                // 拆树发生在 SwiftUI 提交更新途中：推到下一轮再改状态。
                let report = onChange
                DispatchQueue.main.async { report?(false) }
            }
        }

        /// 先进窗口、后挪进滚动区时，在这里补上滚动监听（`observeScroll` 按滚动区去重，重复调不叠加）。
        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            observeScroll()
        }

        private func observeScroll() {
            let clip = window == nil ? nil : enclosingScrollView?.contentView
            guard clip !== observedClip else { return }
            if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
            scrollObserver = nil
            observedClip = clip
            guard let clip else { return }
            clip.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: nil
            ) { [weak self] _ in self?.lastScroll = CACurrentMediaTime() }
        }

        deinit {
            if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        }
    }
}

/// 显影时传给进度条和圆环的出场状态。
struct RevealGrow: Equatable {
    var shown: Bool
    var delay: Double
}

private struct RevealGrowKey: EnvironmentKey { static let defaultValue: RevealGrow? = nil }

extension EnvironmentValues {
    var revealGrow: RevealGrow? {
        get { self[RevealGrowKey.self] }
        set { self[RevealGrowKey.self] = newValue }
    }
}

// 细进度条(配额用)。
struct MiniBar: View {
    var value: Double            // 0...100
    var tint: Color
    /// 在总览工具行的「边缘显影」里：跟着所在那块出场，从 0 长到当前值（见 Disclosure.swift）。
    @Environment(\.revealGrow) private var grow

    /// 只在独立事务里驱动进度条宽度，不把 `.animation(..., value: grow?.shown)` 挂在视图上，
    /// 避免覆盖外层 `EdgeRevealItem` 的位移 / 淡入曲线。
    private struct Fill: View {
        var target: Double
        var shown: Bool
        var delay: Double
        var tint: Color
        @State private var displayed: Double

        private struct GrowState: Equatable {
            var target: Double
            var shown: Bool
            var delay: Double
        }

        init(target: Double, shown: Bool, delay: Double, tint: Color) {
            self.target = target
            self.shown = shown
            self.delay = delay
            self.tint = tint
            _displayed = State(initialValue: shown ? target : 0)
        }

        var body: some View {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.trackFill)
                    Capsule()
                        .fill(tint)
                        .frame(width: max(3, geo.size.width * min(1, displayed / 100)))
                }
            }
            .frame(height: 5)
            .onChange(of: GrowState(target: target, shown: shown, delay: delay)) { next in
                if next.shown != shown {
                    withAnimation(Motion.revealGrow(opening: next.shown, delay: next.delay)) {
                        displayed = next.shown ? next.target : 0
                    }
                } else if next.shown, next.target != target {
                    withAnimation(Motion.ring) { displayed = next.target }
                }
            }
        }
    }

    var body: some View {
        Fill(target: value, shown: grow?.shown ?? true, delay: grow?.delay ?? 0, tint: tint)
    }
}

// 排行条:细 Capsule + 中性轨道,对数刻度。模型/项目共用。
struct StatBar: View {
    var name: String
    var tokens: Int
    var cost_cny: Double? = nil
    var cost: Double
    var maxTokens: Double
    var tint: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(name).font(.system(size: Theme.fontSize(11.5), weight: .medium))
                    .foregroundStyle(Theme.tPrimary).lineLimit(1)
                Spacer(minLength: 8)
                Text(Fmt.human(tokens)).font(.num(Theme.fontSize(10.5)))
                    .foregroundStyle(Theme.tSecondary)
                    .numberTransition(Fmt.human(tokens))
                moneyText(cost, cost_cny).font(.num(Theme.fontSize(11), .semibold))
                    .foregroundStyle(Theme.tPrimary)
                    .numberTransition(nativeMoney(cost, cost_cny))
            }
            GeometryReader { geo in
                let ratio = maxTokens > 0 ? (Double(tokens) / maxTokens).squareRoot() : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.trackFill)
                    Capsule().fill(tint)
                        .frame(width: max(5, geo.size.width * CGFloat(ratio)))
                        .animation(Motion.ring, value: ratio)
                }
            }
            .frame(height: 5)
        }
    }
}

// 指标格子:小标签 + 数值。不再给每个指标配彩色图标——一张卡里 6 个图标只会分散注意力。
// `icon` 参数保留，避免改动全部工具卡的调用点。
struct MetricCell: View {
    var icon: String
    var label: String
    var value: String
    var tint: Color
    /// 有说明时标签后面带个提示图标，悬停整格显示说明。
    var help: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.tSecondary)
                .lineLimit(1)
            Text(value)
                .font(.num(Theme.fontSize(14), .semibold))
                .foregroundStyle(Theme.tPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .numberTransition(value)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(help ?? "")
    }
}

struct RingMetricCell: View {
    var value: Double
    var label: String
    var tint: Color
    @Environment(\.revealGrow) private var grow

    /// 只在独立事务里驱动弧线进度，不把 `.animation(..., value: grow?.shown)` 挂在容器上，
    /// 避免接管外层 `EdgeRevealItem` 的位移 / 淡入曲线（圆环脱离文字单独慢漂），也不触发旁边文字逐帧重绘。
    private struct Arc: View {
        var target: Double
        var shown: Bool
        var delay: Double
        var tint: Color
        @State private var drawn: Double

        private struct GrowState: Equatable {
            var target: Double
            var shown: Bool
            var delay: Double
        }

        init(target: Double, shown: Bool, delay: Double, tint: Color) {
            self.target = target
            self.shown = shown
            self.delay = delay
            self.tint = tint
            _drawn = State(initialValue: shown ? target : 0)
        }

        var body: some View {
            ZStack {
                Circle().stroke(Theme.trackFill, lineWidth: 3.2)
                Circle()
                    .trim(from: 0, to: max(0.001, min(1, drawn / 100)))
                    .stroke(tint, style: StrokeStyle(lineWidth: 3.2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 24, height: 24)
            .onChange(of: GrowState(target: target, shown: shown, delay: delay)) { next in
                if next.shown != shown {
                    withAnimation(Motion.revealGrow(opening: next.shown, delay: next.delay)) {
                        drawn = next.shown ? next.target : 0
                    }
                } else if next.shown, next.target != target {
                    withAnimation(Motion.ring) { drawn = next.target }
                }
            }
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Arc(target: value, shown: grow?.shown ?? true, delay: grow?.delay ?? 0, tint: tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .font(.system(size: Theme.fontSize(10.5)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text("\(Int(value.rounded()))%")
                    .font(.num(Theme.fontSize(14), .semibold))
                    .foregroundStyle(Theme.tPrimary)
                    .numberTransition(Int(value.rounded()))
            }
            Spacer(minLength: 0)
        }
    }
}

// 大号总量 + 右侧成本。成本是仅次于总量的第二关注点，抬到和总量同一行。
struct CostHeadline: View {
    var value: String
    var caption: String
    var tint: Color
    var cost: String? = nil
    var costLabel: String = L("≈成本")
    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            HStack(alignment: .lastTextBaseline, spacing: 7) {
                Text(value)
                    .font(.num(Theme.fontSize(30), .semibold))
                    .tracking(-0.7)
                    .foregroundStyle(Theme.tPrimary)
                    .numberTransition(value)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(caption)
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(1)
                    .layoutPriority(-1)
            }
            Spacer(minLength: 0)
            if let cost {
                VStack(alignment: .trailing, spacing: 0) {
                    Text(costLabel)
                        .font(.system(size: Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.tSecondary)
                        .lineLimit(1)
                    Text(cost)
                        .font(.num(Theme.fontSize(17), .semibold))
                        .foregroundStyle(Theme.tPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
    }
}

// 自定义滑动分段控件(替代原生 segmented),选中态滑动高亮。曜石外观：
// 透明槽 + 金色发丝边，选中项是淡金滑块 + 金色文字。
struct SegmentedTabs: View {
    @Binding var sel: RangeKey
    // 高亮跟着 sel 走会等数据重载完才动,点下去像没反应。本地状态先动,再回同步。
    @State private var highlighted: RangeKey
    /// 经典样式按下、外面还没换过来的那一项：字先加粗（高亮块同一帧滑过去，见下面 onTapGesture）。
    @State private var pressed: RangeKey?
    @State private var pressSerial = 0
    @Namespace private var ns

    init(sel: Binding<RangeKey>) {
        _sel = sel
        _highlighted = State(initialValue: sel.wrappedValue)
    }

    var body: some View {
        if Theme.liquid { liquidBody } else { classicBody }
    }

    /// 液态玻璃：可点、可拖的镜片（`LiquidTrack`）。
    private var liquidBody: some View {
        let keys = RangeKey.displayCases
        return LiquidTrack(count: keys.count, selected: keys.firstIndex(of: highlighted) ?? 0, intensity: 0.5, cellUsesFX: false,
                           onSelect: { i in
                               let k = keys[i]
                               highlighted = k
                               withAnimation(Motion.value) { sel = k }
                           },
                           surface: { LiquidTrackSurface(shape: Capsule(style: .continuous)) },
                           lens: { fx in LiquidSelectionLens(shape: Capsule(style: .continuous), fx: fx) },
                           cell: { i, on, _ in
                               Text(keys[i].label)
                                   .font(.system(size: Theme.fontSize(12), weight: on ? .semibold : .regular))
                                   .foregroundStyle(Theme.tPrimary)
                                   .padding(.vertical, 5)
                           })
        .onChange(of: sel) { value in
            guard highlighted != value else { return }
            highlighted = value
        }
    }

    private var classicBody: some View {
        HStack(spacing: 2) {
            ForEach(RangeKey.displayCases) { k in
                let on = k == highlighted
                Text(k.label)
                    .font(.system(size: Theme.fontSize(12), weight: k == (pressed ?? highlighted) ? .semibold : .regular))
                    .foregroundStyle(Theme.tPrimary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background {
                        if on {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Theme.segmentThumb)
                                .shadow(color: .black.opacity(0.14), radius: 1, y: 0.5)
                                .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
                                .matchedGeometryEffect(id: "seg", in: ns)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard k != (pressed ?? sel) else { return }
                        // 统一顺序（见 `Motion.switchInOrder`）：时间范围的数据采集时已按 6 档算好，换档只是换个数，
                        // 所以这一帧字加粗、高亮块同时用弹簧滑过去；画出来后换数据（数字滚动、环和条生长走统一的数值动画）。
                        // 窗口是固定画布，内容怎么动都不会改变窗口的大小和位置（见 Motion.swift）。
                        pressed = k
                        pressSerial &+= 1
                        let serial = pressSerial
                        withAnimation(Motion.spring) { highlighted = k }
                        Motion.switchInOrder(select: { withAnimation(Motion.value) { sel = k } }, settle: {
                            guard serial == pressSerial else { return }
                            pressed = nil
                        })
                    }
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.controlFill))
        .onChange(of: sel) { value in
            // 自己按出来的：高亮块按下时已经滑过去（连点时中间那次的换数据也不算外部改动）；外面改的（比如别处同步了范围）直接跟上。
            guard pressed == nil, highlighted != value else { return }
            highlighted = value
        }
    }
}

// 标题栏图标按钮：无底，悬停出圆角块，当前页用系统强调色。
// `spinning` 为真时只转图标本身（底色方块不动）；用 TimelineView 按时间算角度，
// 不靠状态动画，所以一变回 false 就立刻停在原位，不会残留、也不会倒转。
struct ToolbarIconButton: View {
    var icon: String
    var active: Bool
    var size: CGFloat = 28
    var iconSize: CGFloat = 12
    var color: Color? = nil
    var spinning = false
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            glyph
                .frame(width: size, height: size)
                .background {
                    if Theme.liquid {
                        if active {
                            Circle().fill(Theme.accent.opacity(0.16))
                        } else if hover {
                            LiquidControlSurface(shape: Circle(), hover: true)
                        }
                    } else {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(active ? Theme.accent.opacity(0.15)
                                         : (hover ? Theme.controlFill : Color.clear))
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }

    private var tint: Color {
        active ? Theme.accent : (color ?? (hover ? Theme.tPrimary : Theme.tSecondary))
    }

    @ViewBuilder
    private var glyph: some View {
        let image = Image(systemName: icon)
            .font(.system(size: Theme.fontSize(iconSize), weight: .medium))
            .foregroundStyle(tint)
        if spinning && !Motion.reduced {
            // 一秒一圈。减少动态效果时不转（刷新仍在进行，图标保持静止）。
            TimelineView(.animation(minimumInterval: 1.0 / 24)) { context in
                image.rotationEffect(.degrees(context.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: 1) * 360))
            }
        } else {
            image
        }
    }
}

// 通用的单选控件，替代原生 `.pickerStyle(.segmented)`：系统分段控件的样子——
// 灰色半透明槽 + 白色（深色下白 18%）滑块，选中项文字不变色、加粗。
// `capsule` 为 true 时是一排胶囊按钮（选中是实心强调色），用于「按工具筛选」这类选项较多的场合。
struct ChoiceSegmented<ID: Hashable>: View {
    var options: [(id: ID, label: String)]
    @Binding var selection: ID
    var capsule = false
    /// 大号：字号 12、上下留白 5，和总览顶部的时间范围切换（`SegmentedTabs`）同尺寸，用于页面顶部的主切换。
    var prominent = false
    /// 某个选项名字后面带的账号角标数字（Claude 多账号）；返回 nil 不带。
    var badge: ((ID) -> Int?)? = nil
    /// 这一项的新内容是不是已经搭好（见 `Motion.switchInOrder`）：nil 或返回 true 时高亮块 / 镜片按下当帧就走；
    /// 返回 false（统计「额度 | 用量」、资讯「热点 | 日报」第一次切过去）时等内容搭好再滑。
    var ready: ((ID) -> Bool)? = nil
    @State private var hover: Int?
    /// 不走 `LiquidTrack` 的两种排法（会换行的胶囊、经典皮肤的分段条）也用同一套顺序（2026-12-04 方案 4）：
    /// 按下那一帧新选项先变选中样式（字加粗）；内容已搭好时高亮块同一帧就滑过去，没搭好时留在原处；
    /// 画出来后才改外面的选中；提交完收尾（没搭好的那条路这时高亮块才滑）。
    @State private var pending: ID?
    /// 换内容期间高亮块留在哪一格（不跟着选中走）；nil 表示跟着选中。
    @State private var held: ID?
    /// 第几次按下：连点两格时只认最后一次。
    @State private var pressSerial = 0
    @Namespace private var thumb
    /// 字加粗跟着它：按下就变。
    private var shown: ID { pending ?? selection }
    /// 高亮块画在这一格：等内容换好才挪。
    private var thumbAt: ID { held ?? selection }

    var body: some View {
        // 选中块用弹簧滑到新选项；只动这个控件自己，不牵连页面别处。
        if Theme.liquid && !capsule {
            // 液态玻璃：可点、可拖的镜片（`LiquidTrack`）。
            LiquidTrack(count: options.count, selected: options.firstIndex { $0.id == selection } ?? 0, intensity: 0.5, cellUsesFX: false,
                        ready: { i in ready?(options[i].id) ?? true },
                        onSelect: { i in selection = options[i].id },
                        surface: { LiquidTrackSurface(shape: Capsule(style: .continuous)) },
                        lens: { fx in LiquidSelectionLens(shape: Capsule(style: .continuous), fx: fx) },
                        cell: { i, on, _ in label(options[i], on: on).padding(.horizontal, 4).padding(.vertical, prominent ? 5 : 4) })
        } else if capsule {
            // 胶囊：选项多时自动换行。液态玻璃下选中块也是镜片（换行排布不能拖，只能点）。
            LiquidFXTimeline(trigger: thumbAt, enabled: Theme.liquid) { fx in
                FlowRow(spacing: 6) { ForEach(Array(options.enumerated()), id: \.offset) { index, option in cell(index, option, fx: fx) } }
            }
            .animation(Theme.liquid ? Motion.liquidSlide : Motion.spring, value: thumbAt)
        } else {
            HStack(spacing: 2) { ForEach(Array(options.enumerated()), id: \.offset) { index, option in cell(index, option, fx: .rest) } }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.controlFill))
                .animation(Motion.spring, value: thumbAt)
        }
    }

    private func label(_ option: (id: ID, label: String), on: Bool) -> some View {
        let liquidCapsule = capsule && Theme.liquid
        return HStack(spacing: 4) {
            Text(option.label)
            if let number = badge?(option.id) {
                AccountBadge(number: number, tint: capsule && on ? Theme.accent : Theme.claude,
                             size: 13, inverted: capsule && on && !liquidCapsule)
            }
        }
        .font(.system(size: Theme.fontSize(capsule ? 11.5 : (prominent ? 12 : 11)), weight: on ? .semibold : .regular))
        .foregroundStyle(capsule ? (on ? (liquidCapsule ? Theme.tPrimary : Theme.onAccent) : Theme.tSecondary) : Theme.tPrimary)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    private func cell(_ index: Int, _ option: (id: ID, label: String), fx: LiquidFXValues) -> some View {
        let liquidCapsule = capsule && Theme.liquid
        // 经典胶囊选中是实心强调色 + 反白字：字要和高亮块一起换，不然白字先落在没底色的胶囊上看不见。
        let on = option.id == (capsule && !liquidCapsule ? thumbAt : shown)
        let thumbHere = option.id == thumbAt
        let radius: CGFloat = capsule ? 99 : 7
        return label(option, on: on)
            .padding(.horizontal, capsule ? 12 : 4)
            .padding(.vertical, capsule || prominent ? 5 : 4)
            .frame(maxWidth: capsule ? nil : .infinity)
            .background {
                if thumbHere {
                    if liquidCapsule {
                        LiquidSelectionLens(shape: Capsule(style: .continuous), fx: fx.scaled(0.35))
                            .matchedGeometryEffect(id: "thumb", in: thumb)
                    } else if capsule {
                        RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Theme.accent)
                            .matchedGeometryEffect(id: "thumb", in: thumb)
                    } else {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(Theme.segmentThumb)
                            .shadow(color: .black.opacity(0.14), radius: 1, y: 0.5)
                            .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
                            .matchedGeometryEffect(id: "thumb", in: thumb)
                    }
                } else if liquidCapsule {
                    LiquidControlSurface(shape: Capsule(style: .continuous), lift: hover == index ? 0.95 : 0.7, hover: hover == index)
                } else if hover == index {
                    RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Theme.controlFill)
                }
            }
            .contentShape(Rectangle())
            .onHover { hover = $0 ? index : (hover == index ? nil : hover) }
            .gesture(DragGesture(minimumDistance: 0).onChanged { _ in press(option.id) })
    }

    /// 按下就选中（不等松开），顺序见 `pending`：这一帧先加粗新选项（内容已搭好时高亮块也同一帧滑过去）；
    /// 画出来后改选中；再提交完收尾（没搭好时高亮块这时才滑）。
    private func press(_ id: ID) {
        guard id != shown else { return }
        held = (ready?(id) ?? true) ? id : thumbAt
        pending = id
        pressSerial &+= 1
        let serial = pressSerial
        Motion.switchInOrder(select: { selection = id }, settle: {
            guard serial == pressSerial else { return }
            pending = nil
            held = nil
        })
    }
}

/// 账号角标：品牌色实心小圆里一个数字，跟在工具名后面或贴在图标右上角。
struct AccountBadge: View {
    var number: Int
    var tint: Color
    var size: CGFloat = 14
    /// 放在已选中的实心胶囊上时反白：白底、彩色数字。
    var inverted = false
    /// 数字颜色；底色是浅色（深色模式下的白灰）时要换成深色，否则看不清。
    var ink: Color = .white
    var body: some View {
        Text("\(number)")
            .font(.system(size: Theme.fontSize(size * 0.62), weight: .bold).monospacedDigit())
            .foregroundStyle(inverted ? tint : ink)
            .frame(width: size, height: size)
            .background(Circle().fill(inverted ? Color.white.opacity(0.92) : tint))
            .fixedSize()
            .accessibilityLabel(L("账号 %@", "\(number)"))
    }
}

/// 下拉选择：灰色半透明按钮 + 系统菜单（替代原生菜单 Picker）。
struct ChoiceMenu<ID: Hashable>: View {
    var options: [(id: ID, label: String)]
    @Binding var selection: ID
    var minWidth: CGFloat = 112

    var body: some View {
        let current = options.first { $0.id == selection }?.label ?? ""
        Menu {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    selection = option.id
                } label: {
                    if option.id == selection {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(current)
                    .font(.system(size: Theme.fontSize(11.5)))
                    .foregroundStyle(Theme.tPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: Theme.fontSize(8.5), weight: .semibold))
                    .foregroundStyle(Theme.tSecondary)
            }
            .padding(.horizontal, 10)
            .frame(minWidth: minWidth, minHeight: 26)
            .background {
                if Theme.liquid {
                    LiquidControlSurface(shape: Capsule(style: .continuous))
                } else {
                    RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.controlFill)
                }
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

/// 开关：照本机系统开关（NSSwitch，macOS 26 起）的样子自己画——轨道约 2.3 : 1，胶囊形滑块占轨道宽的六成，
/// 四周留 1.5pt；「开」用系统强调色（系统设置里换了强调色就跟着变），「关」是系统填充灰。
/// 自己画是因为面板不是焦点窗口，原生开关在这里会把「开」画成灰色。小号 42×19、常规 52×23（2026-11-18 定稿）。
struct PanelSwitchStyle: ToggleStyle {
    /// regular：设置行；compact：列表行（如 AI 工具的「显示在总览」）；mini：列表行展开后的二级设置，比上一级小一号。
    enum Size { case regular, compact, mini }
    var size: Size = .regular
    init(compact: Bool = false) { size = compact ? .compact : .regular }
    init(size: Size) { self.size = size }
    func makeBody(configuration: Configuration) -> some View {
        let (w, h): (CGFloat, CGFloat) = switch size {
        case .regular: (52, 23)
        case .compact: (42, 19)
        case .mini: (34, 16)
        }
        return Button { configuration.isOn.toggle() } label: { EmptyView() }
            .buttonStyle(PanelSwitchButtonStyle(isOn: configuration.isOn, width: w, height: h))
            .animation(Motion.spring, value: configuration.isOn)
    }
}

/// 筛选胶囊（放不下就折行）：全面板的筛选胶囊都用它（2026-12-04 日报分类筛选）。
/// 样子两种皮肤一样：灰底胶囊 + 白色选中块。点了哪格，白块就在那一格**原地淡入**（旧的那格同时淡出），不滑动。
/// 不用液态玻璃镜片：胶囊一个个分开、还会换行，镜片跨格滑就是斜着飞过去，不像在一条轨道里走；一排玻璃面也比选中的还亮，
/// 主次反了（Jason 装机后反馈，2026-12-04）。液态玻璃的滑动只留给连成一条的切换条（`ChoiceSegmented` / `LiquidTrack`）。
/// 顺序同 `Motion.switchInOrder` 的「搭好了」那条路：点下（松开）那一帧白块开始换格，画出来后才把选中交给外面（`select`）。
/// 外面换列表时要关掉动画（行多了少了不做排版动画），列表本身用 `CrossfadeSwitch` 原地淡换。
struct FilterChipRow<ID: Hashable>: View {
    struct Option {
        var id: ID
        var title: String
        var dot: Color? = nil
        var count: Int? = nil
    }

    var options: [Option]
    var selection: ID
    var select: (ID) -> Void
    /// 白块正停在哪一格（点下就变）；nil 表示跟着外面的选中走。
    @State private var thumbAt: ID?
    /// 第几次点：连点两格时只认最后一次。
    @State private var pressSerial = 0

    var body: some View {
        let at = thumbAt ?? selection
        FlowRow(spacing: 6) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                chip(option, on: option.id == at)
            }
        }
    }

    private func chip(_ option: Option, on: Bool) -> some View {
        Button { press(option.id) } label: {
            HStack(spacing: 4) {
                if let dot = option.dot {
                    Circle().fill(dot).frame(width: 6, height: 6)
                }
                Text(option.title)
                if let count = option.count { Text("\(count)").fontWeight(.semibold).monospacedDigit() }
            }
            .font(.system(size: Theme.fontSize(10.5), weight: on ? .semibold : .regular))
            .foregroundStyle(on ? Theme.tPrimary : Theme.tSecondary)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background {
                ZStack {
                    Capsule().fill(Theme.controlFill)
                    Capsule().fill(Theme.segmentThumb)
                        .shadow(color: .black.opacity(0.08), radius: 1, y: 1)
                        .opacity(on ? 1 : 0)
                        // 白块只在原地淡入淡出（不滑动、不缩放）。
                        .animation(Motion.swap, value: on)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func press(_ id: ID) {
        guard id != (thumbAt ?? selection) else { return }
        pressSerial &+= 1
        let serial = pressSerial
        thumbAt = id
        Motion.switchInOrder(select: {
            guard serial == pressSerial else { return }
            select(id)
        }, settle: {
            // 外面已经换成这一格：白块改回跟着外面走（还是同一格，不会再动）。
            guard serial == pressSerial else { return }
            thumbAt = nil
        })
    }
}

/// 一行放不下就折行的横排（图例胶囊用）。
struct FlowRow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        return layout(width: width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = layout(width: bounds.width, subviews: subviews)
        for (i, f) in result.frames.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY),
                              anchor: .topLeading, proposal: .init(f.size))
        }
    }

    private func layout(width: CGFloat, subviews: Subviews) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxW: CGFloat = 0
        for sv in subviews {
            let s = sv.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width { x = 0; y += rowH + spacing; rowH = 0 }
            frames.append(CGRect(x: x, y: y, width: s.width, height: s.height))
            x += s.width + spacing
            rowH = max(rowH, s.height)
            maxW = max(maxW, x - spacing)
        }
        return (frames, CGSize(width: maxW, height: y + rowH))
    }
}

// MARK: - 测量对照开关

/// 测量用的对照开关（`TOKEI_PERF_VARIANT`，逗号分隔，见 ScrollPerfHarness.swift；正常启动时为空、全部不生效）。
enum PerfVariant {
    static let all: Set<String> = Set(
        (ProcessInfo.processInfo.environment["TOKEI_PERF_VARIANT"] ?? "")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    )
    /// 页面内容整段不参与命中检测（只用来量命中检测区域的开销上限，正常使用绝不打开）。
    static let noHit = all.contains("nohit")
    /// 卡片（Card）不挂悬停区域。
    static let noCardHover = all.contains("nocardhover")
}
