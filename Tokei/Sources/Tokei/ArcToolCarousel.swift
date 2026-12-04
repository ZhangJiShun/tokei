import AppKit
import SwiftUI

// 总览表盘下方的「弧形转盘」（2026-11-25 效果图 v9 定稿）：
//   · 选中的工具永远在正中、最大；两边沿一段圆弧依次缩小变淡；首尾循环。
//   · 点两边的环 → 整盘沿弧转过去（无回弹的弹簧，速度连续）；按住左右拖，环跟着手走，松手按甩的速度落格。
//   · 弧线：打开时从中间往两边画出；中段染当前工具色，转动时在两个工具色之间连续混色。
//   · 表盘在点击 / 松手那一刻切换（拖动途中不切，避免整页反复重排）。

struct ArcToolCarousel: View {
    var tools: [QuotaDialTool]
    @Binding var selectedID: String

    /// 连续转角：「转到第几个」。可以超出 0..<n，取模才是工具下标；动画直接插值这个数，环就沿弧走。
    @State private var phi: Double = 0
    @State private var dragStart: Double?
    @State private var drawn = false
    @State private var appeared = false

    static let height: CGFloat = 76
    /// 拖动多少点转过一格。
    private static let stepWidth: CGFloat = 62

    private struct CarouselSelection: Equatable {
        var selectedID: String
        var tools: [QuotaDialTool]
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.selectedID == rhs.selectedID && lhs.tools.map(\.id) == rhs.tools.map(\.id)
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                ArcTrack(width: geo.size.width, drawn: drawn)
                Color.clear
                    .modifier(ArcCarouselLayout(phi: phi, tools: tools, width: geo.size.width,
                                                appeared: appeared, onTap: tap))
            }
        }
        .frame(height: Self.height)
        .contentShape(Rectangle())
        .gesture(drag)
        .onAppear {
            phi = Double(Self.selectedIndex(for: selectedID, in: tools))
            intro()
        }
        .onChange(of: CarouselSelection(selectedID: selectedID, tools: tools)) { next in
            if next.tools.map(\.id) != tools.map(\.id) {
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { phi = Double(Self.selectedIndex(for: next.selectedID, in: next.tools)) }
            } else {
                follow(selection: next.selectedID, in: next.tools)
            }
        }
    }

    private var n: Int { max(tools.count, 1) }

    private static func selectedIndex(for selection: String, in tools: [QuotaDialTool]) -> Int {
        let id = QuotaDialBuilder.resolve(selection: selection, in: tools)?.id
        return tools.firstIndex(where: { $0.id == id }) ?? 0
    }

    private static func mod(_ a: Int, _ n: Int) -> Int { ((a % n) + n) % n }

    /// 第 j 个离中间几格（循环取最近的那一侧）。
    static func offset(_ j: Int, phi: Double, n: Int) -> Double {
        let half = Double(n) / 2
        var o = (Double(j) - phi + half).truncatingRemainder(dividingBy: Double(n))
        if o < 0 { o += Double(n) }
        return o - half
    }

    private func tap(_ j: Int) {
        let o = Self.offset(j, phi: phi, n: n)
        guard abs(o) > 0.5 else { return }
        withAnimation(Motion.carousel) { phi = phi.rounded() + o.rounded() }
        selectedID = tools[j].id
    }

    /// 选中项在别处变了（如工具列表变化、恢复上次选择）：转到它那里，走最近的一侧。
    private func follow(selection: String, in list: [QuotaDialTool]) {
        let count = max(list.count, 1)
        let target = Self.selectedIndex(for: selection, in: list)
        let current = Self.mod(Int(phi.rounded()), count)
        guard target != current else { return }
        var d = Self.mod(target - current, count)
        if d > count / 2 { d -= count }
        withAnimation(Motion.carousel) { phi = phi.rounded() + Double(d) }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                let start = dragStart ?? phi
                if dragStart == nil { dragStart = start }
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { phi = start - Double(value.translation.width / Self.stepWidth) }
            }
            .onEnded { value in
                let start = dragStart ?? phi
                dragStart = nil
                // 按「甩出去会停在哪」落格，一次最多跨两格。
                let projected = start - Double(value.predictedEndTranslation.width / Self.stepWidth)
                let target = min(phi + 2, max(phi - 2, projected)).rounded()
                withAnimation(Motion.carousel) { phi = target }
                let j = Self.mod(Int(target), n)
                if tools.indices.contains(j) { selectedID = tools[j].id }
            }
    }

    private func intro() {
        guard !Motion.reduced else { drawn = true; appeared = true; return }
        drawn = false; appeared = false
        withAnimation(Motion.arcDraw) { drawn = true }
        appeared = true
    }
}

// MARK: - 位置（一个连续转角驱动全部环：动画插值的是转角，所以环沿圆弧走，跨过两端的那个在看不见的位置换边）

private enum ArcGeometry {
    static let radius: CGFloat = 260
    /// 中间那枚图标的圆心离顶边多高。
    static let topY: CGFloat = 30
    static let span: Double = 34
    static let discBox: CGFloat = 44
    // 离中间 0 / 1 / 2 / 2.5 格时的角度（度）、缩放、不透明度（v10 效果图 B 定稿）
    static let angle: [Double] = [0, 15.5, 28.5, 34]
    static let scale: [Double] = [1, 0.72, 0.56, 0.4]
    static let alpha: [Double] = [1, 0.78, 0.46, 0]

    /// 分段三次插值（每段两端斜率连续），大小和透明度变化没有「拐点」。
    static func smooth(_ tab: [Double], _ a: Double) -> Double {
        let a = min(a, 2.5)
        let lo: Int, hi: Int, f: Double
        if a <= 2 { lo = min(Int(a), 1); hi = lo + 1; f = a - Double(lo) } else { lo = 2; hi = 3; f = (a - 2) / 0.5 }
        let t0 = tab[lo], t1 = tab[hi]
        let m0 = lo > 0 ? (tab[lo + 1] - tab[lo - 1]) / 2 : 0
        let m1 = hi < 3 ? (tab[hi + 1] - tab[hi - 1]) / 2 : (tab[3] - tab[2])
        let f2 = f * f, f3 = f2 * f
        return (2 * f3 - 3 * f2 + 1) * t0 + (f3 - 2 * f2 + f) * m0 + (-2 * f3 + 3 * f2) * t1 + (f3 - f2) * m1
    }

    static func point(_ deg: Double, width: CGFloat) -> CGPoint {
        let t = deg * .pi / 180
        return CGPoint(x: width / 2 + radius * CGFloat(sin(t)), y: topY + radius - radius * CGFloat(cos(t)))
    }
}

private struct ArcCarouselLayout: ViewModifier, Animatable {
    var phi: Double
    var tools: [QuotaDialTool]
    var width: CGFloat
    var appeared: Bool
    var onTap: (Int) -> Void

    var animatableData: Double {
        get { phi }
        set { phi = newValue }
    }

    func body(content: Content) -> some View {
        let n = max(tools.count, 1)
        ZStack(alignment: .top) {
            ArcTint(width: width, tint: tint(n: n), visible: appeared)
            ForEach(Array(tools.enumerated()), id: \.element.id) { j, tool in
                let o = ArcToolCarousel.offset(j, phi: phi, n: n)
                let a = abs(o)
                let deg = ArcGeometry.smooth(ArcGeometry.angle, a) * (o < 0 ? -1 : 1)
                let p = ArcGeometry.point(deg, width: width)
                let s = ArcGeometry.smooth(ArcGeometry.scale, a)
                let alpha = min(1, max(0, ArcGeometry.smooth(ArcGeometry.alpha, a)))
                CarouselIcon(tool: tool, badgeAlpha: min(1, max(0, (1.7 - a) / 0.7)), glow: max(0, 1 - a))
                    .scaleEffect(appeared ? s : s * 0.6)
                    .opacity(appeared ? alpha : 0)
                    .animation(Motion.carouselAppear(distance: a), value: appeared)
                    .position(x: p.x, y: p.y)
                    .zIndex(10 - a * 2)
                    .allowsHitTesting(alpha > 0.2)
                    .onTapGesture { onTap(j) }
                    .tip(tool.shortName)
            }
        }
        .frame(width: width, height: ArcToolCarousel.height, alignment: .top)
    }

    /// 弧线中段的颜色：按转到一半的比例，在相邻两个工具色之间混色。
    private func tint(n: Int) -> Color {
        guard !tools.isEmpty else { return Theme.tTertiary }
        let i0 = Int(floor(phi)), f = phi - floor(phi)
        let a = tools[((i0 % n) + n) % n].tint, b = tools[(((i0 + 1) % n) + n) % n].tint
        return ArcColor.mix(a, b, f)
    }
}

enum ArcColor {
    static func mix(_ a: Color, _ b: Color, _ t: Double) -> Color {
        guard t > 0.001 else { return a }
        guard t < 0.999 else { return b }
        guard let ca = NSColor(a).usingColorSpace(.sRGB), let cb = NSColor(b).usingColorSpace(.sRGB) else { return t < 0.5 ? a : b }
        let k = CGFloat(t)
        return Color(.sRGB,
                     red: Double(ca.redComponent + (cb.redComponent - ca.redComponent) * k),
                     green: Double(ca.greenComponent + (cb.greenComponent - ca.greenComponent) * k),
                     blue: Double(ca.blueComponent + (cb.blueComponent - ca.blueComponent) * k),
                     opacity: 1)
    }
}

// MARK: - 弧线

/// 从中间出发、向一侧画到弧端的半段（打开时用 trim 从中间往外画）。
private struct ArcHalf: Shape {
    var width: CGFloat
    var toLeft: Bool

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let steps = 48
        for k in 0...steps {
            let deg = ArcGeometry.span * Double(k) / Double(steps) * (toLeft ? -1 : 1)
            let pt = ArcGeometry.point(deg, width: width)
            if k == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        return p
    }
}

/// 两端渐隐：弧线不在面板里硬切。
private struct ArcEdgeFade: View {
    var body: some View {
        LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.22),
                               .init(color: .black, location: 0.78), .init(color: .clear, location: 1)],
                       startPoint: .leading, endPoint: .trailing)
    }
}

private struct ArcTrack: View {
    var width: CGFloat
    var drawn: Bool

    var body: some View {
        ZStack {
            ArcHalf(width: width, toLeft: true).trim(from: 0, to: drawn ? 1 : 0)
                .stroke(Self.trackColor, style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
            ArcHalf(width: width, toLeft: false).trim(from: 0, to: drawn ? 1 : 0)
                .stroke(Self.trackColor, style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
        }
        .frame(width: width, height: ArcToolCarousel.height)
        .mask(ArcEdgeFade())
        .allowsHitTesting(false)
    }

    static let trackColor = Color(light: Color(red: 60 / 255, green: 60 / 255, blue: 67 / 255).opacity(0.27),
                                  dark: Color(red: 235 / 255, green: 235 / 255, blue: 245 / 255).opacity(0.29))
}

/// 弧线中段那一抹工具色（中间最浓，往两边淡掉）。打开时等弧线画出一半再浮现。
private struct ArcTint: View {
    var width: CGFloat
    var tint: Color
    var visible: Bool

    var body: some View {
        let lo = 40 / max(width, 1), hi = 1 - lo
        let g = LinearGradient(stops: [.init(color: tint.opacity(0), location: lo), .init(color: tint.opacity(0.9), location: 0.5),
                                       .init(color: tint.opacity(0), location: hi)],
                               startPoint: .leading, endPoint: .trailing)
        ZStack {
            ArcHalf(width: width, toLeft: true).stroke(g, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
            ArcHalf(width: width, toLeft: false).stroke(g, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
        }
        .frame(width: width, height: ArcToolCarousel.height)
        .opacity(visible ? 1 : 0)
        .animation(Motion.carouselTint, value: visible)
        .allowsHitTesting(false)
    }
}

// MARK: - 单个工具（只放品牌图标：剩多少由上面的大表盘负责，这里不再画环）

private struct CarouselIcon: View {
    var tool: QuotaDialTool
    var badgeAlpha: Double
    /// 转到正中时为 1：背后的工具色柔光。
    var glow: Double

    private static let discFill = Color(light: .white.opacity(0.86), dark: Color(red: 0.16, green: 0.16, blue: 0.19).opacity(0.72))
    private static let discRim = Color(light: .black.opacity(0.06), dark: .white.opacity(0.16))
    private static let dotRim = Color(light: .white.opacity(0.95), dark: Color(red: 0.12, green: 0.12, blue: 0.14).opacity(0.9))

    var body: some View {
        let box = ArcGeometry.discBox
        let stale = !tool.windows.isEmpty && tool.windows.allSatisfy(\.stale)
        ZStack {
            RadialGradient(colors: [tool.tint.opacity(0.55), tool.tint.opacity(0)], center: .center, startRadius: 0, endRadius: box / 2 + 6)
                .frame(width: box + 12, height: box + 12)
                .opacity(glow)
            Circle().fill(Self.discFill)
                .overlay(Circle().strokeBorder(Self.discRim, lineWidth: 0.5))
                .frame(width: box, height: box)
                .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
            icon
                .opacity(stale ? 0.45 : 1)
                .saturation(stale ? 0.4 : 1)
                .overlay(alignment: .bottomTrailing) {
                    if let c = alertColor {
                        Circle().fill(c).frame(width: 7, height: 7)
                            .overlay(Circle().strokeBorder(Self.dotRim, lineWidth: 1.5))
                            .offset(x: 2, y: 1)
                    }
                }
        }
        .frame(width: box, height: box)
        .overlay(alignment: .topTrailing) {
            if let number = tool.accountNumber {
                AccountBadge(number: number, tint: tool.tint).offset(x: 2, y: -2).opacity(badgeAlpha)
            }
        }
    }

    /// 告急角点：和菜单栏空闲环同一规则，任一未过期、未重置的窗口 ≤30% 橙、≤15% 红。
    private var alertColor: Color? {
        let now = Date()
        let live = tool.windows.filter { !$0.stale && !$0.resetPassed(now: now) }
        guard let low = live.map(\.remaining).min() else { return nil }
        return low <= 15 ? Theme.warnRed : low <= 30 ? Theme.warnOrange : nil
    }

    @ViewBuilder
    private var icon: some View {
        let base = tool.id.split(separator: "#").first.map(String.init) ?? tool.id
        if base == "grok-bot" {
            // Grok Bot 不在菜单栏动态显示的登记表里：直接用 LobeHub 的 Grok Bot 图形，按它的工具色上色。
            AccountToolIcon(mark: .mask("grokbot", tool.tint), size: 24)
        } else if let t = ActivityTool.all.first(where: { $0.id == base || $0.usageIDs.contains(base) }) {
            AccountToolIcon(mark: .tool(t), size: 24)
        } else {
            Text(String(tool.shortName.prefix(1)))
                .font(.system(size: Theme.fontSize(17), weight: .bold))
                .foregroundStyle(tool.tint)
        }
    }
}
