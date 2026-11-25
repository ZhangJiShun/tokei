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

    static let height: CGFloat = 86
    /// 拖动多少点转过一格。
    private static let stepWidth: CGFloat = 62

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
            phi = Double(selectedIndex)
            intro()
        }
        .onChange(of: selectedID) { _ in follow() }
        .onChange(of: tools.map(\.id)) { _ in
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { phi = Double(selectedIndex) }
        }
    }

    private var n: Int { max(tools.count, 1) }

    private var selectedIndex: Int {
        let id = QuotaDialBuilder.resolve(selection: selectedID, in: tools)?.id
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
    private func follow() {
        let target = selectedIndex
        let current = Self.mod(Int(phi.rounded()), n)
        guard target != current else { return }
        var d = Self.mod(target - current, n)
        if d > n / 2 { d -= n }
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
    /// 中间那个环的圆心离顶边多高。
    static let topY: CGFloat = 38
    static let span: Double = 34
    static let ringBox: CGFloat = 54
    // 离中间 0 / 1 / 2 / 2.5 格时的角度（度）、缩放、不透明度
    static let angle: [Double] = [0, 14.7, 27.5, 34]
    static let scale: [Double] = [1, 0.66, 0.48, 0.34]
    static let alpha: [Double] = [1, 0.86, 0.52, 0]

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
                CarouselRing(tool: tool, badgeAlpha: min(1, max(0, (1.7 - a) / 0.7)))
                    .scaleEffect(appeared ? s : s * 0.6)
                    .opacity(appeared ? alpha : 0)
                    .animation(Motion.reduced ? nil : .easeOut(duration: 0.46).delay(0.14 + a * 0.085), value: appeared)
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
        .animation(Motion.reduced ? nil : .easeOut(duration: 0.5).delay(0.5), value: visible)
        .allowsHitTesting(false)
    }
}

// MARK: - 单个环（外圈第一个窗口、内圈第二个窗口，中间是工具图标）

private struct CarouselRing: View {
    var tool: QuotaDialTool
    var badgeAlpha: Double

    private static let discFill = Color(light: .white.opacity(0.78), dark: Color(red: 0.14, green: 0.14, blue: 0.17).opacity(0.72))

    var body: some View {
        let a = tool.windows.first, b = tool.windows.dropFirst().first
        let box = ArcGeometry.ringBox
        ZStack {
            Circle().fill(Self.discFill)
                .frame(width: box - 4, height: box - 4)
                .shadow(color: .black.opacity(0.16), radius: 5, y: 2)
            ring(a, radius: 24, width: 4.6)
            if let b { ring(b, radius: 17.2, width: 4) }
            icon.opacity(tool.windows.allSatisfy(\.stale) ? 0.5 : 1)
        }
        .frame(width: box, height: box)
        .overlay(alignment: .topTrailing) {
            if let number = tool.accountNumber {
                AccountBadge(number: number, tint: tool.tint).offset(x: 3, y: -3).opacity(badgeAlpha)
            }
        }
    }

    @ViewBuilder
    private var icon: some View {
        let base = tool.id.split(separator: "#").first.map(String.init) ?? tool.id
        if base == "grok-bot" {
            // Grok Bot 不在菜单栏动态显示的登记表里：直接用 LobeHub 的 Grok Bot 图形，按它的工具色上色。
            AccountToolIcon(mark: .mask("grokbot", tool.tint), size: 20)
        } else if let t = ActivityTool.all.first(where: { $0.id == base || $0.usageIDs.contains(base) }) {
            AccountToolIcon(mark: .tool(t), size: 20)
        } else {
            Text(String(tool.shortName.prefix(1)))
                .font(.system(size: Theme.fontSize(15), weight: .bold))
                .foregroundStyle(tool.tint)
        }
    }

    @ViewBuilder
    private func ring(_ w: QuotaDialWindow?, radius: CGFloat, width: CGFloat) -> some View {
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
