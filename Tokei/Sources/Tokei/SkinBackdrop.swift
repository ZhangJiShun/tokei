import SwiftUI

// 七曜皮肤的面板背景：一层皮肤底色 + 一幅慢慢动的背景画（铺满整块面板）。
// 只画在内容后面；文字、数字本身不动。全部用天然柔边的渐变画，不用实时模糊（省电）。
// 动画由 TimelineView 驱动：大块背景每秒 15 帧，气泡 / 火星粒子层每秒 60 帧；面板关着、关了动效或系统「减少动态效果」时静止。
// 坐标按效果图的 380 × 640 设计稿写，画的时候按实际面板尺寸缩放。

struct SkinBackdrop: View {
    var skin: PanelSkin
    var animated: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        if let tone = skin.tone(dark: dark) {
            ZStack {
                // 皮肤底色盖在系统毛玻璃上：保留一点通透，主色调由皮肤决定。
                Rectangle().fill(tone.base.color(dark ? 0.92 : 0.86))
                if animated && !RenderMode.offscreen {
                    // 大块的柔光走得慢，每秒 15 帧就够顺；气泡、火星这类小粒子走得快，
                    // 单独一层按每秒 60 帧画（只画几十个小圆点，开销很小），否则看起来一顿一顿的。
                    TimelineView(.animation(minimumInterval: 1.0 / 15)) { context in
                        scene(t: context.date.timeIntervalSinceReferenceDate, dark: dark)
                    }
                    if SkinScene.hasParticles(skin) {
                        TimelineView(.animation(minimumInterval: 1.0 / 60)) { context in
                            particles(t: context.date.timeIntervalSinceReferenceDate, dark: dark)
                        }
                    }
                } else {
                    scene(t: 7, dark: dark)
                    particles(t: 7, dark: dark)
                }
            }
        }
    }

    private func particles(t: Double, dark: Bool) -> some View {
        Canvas { context, size in
            var p = SkinPainter(context: context, size: size)
            SkinScene.drawParticles(skin, painter: &p, t: t, dark: dark)
        }
    }

    private func scene(t: Double, dark: Bool) -> some View {
        Canvas { context, size in
            var p = SkinPainter(context: context, size: size)
            SkinScene.draw(skin, painter: &p, t: t, dark: dark)
        }
    }
}

/// 在设计稿坐标（380 × 640）里画柔光团、光带、光点、放射光。
struct SkinPainter {
    var context: GraphicsContext
    let size: CGSize
    var sx: CGFloat { size.width / 380 }
    var sy: CGFloat { size.height / 640 }

    init(context: GraphicsContext, size: CGSize) {
        self.context = context
        self.size = size
    }

    /// 柔光团（椭圆，可旋转）。stops：(位置 0…1, 透明度倍数)，默认中心最亮、向外淡出。
    func glow(_ x: Double, _ y: Double, rx: Double, ry: Double, _ c: SkinRGB, _ a: Double,
              angle: Double = 0, stops: [(Double, Double)] = [(0, 1), (0.45, 0.35), (1, 0)],
              blend: GraphicsContext.BlendMode = .normal) {
        guard a > 0.001 else { return }
        var g = context
        g.blendMode = blend
        g.translateBy(x: x * sx, y: y * sy)
        if angle != 0 { g.rotate(by: .degrees(angle)) }
        let r = rx * sx
        g.scaleBy(x: 1, y: ry / rx)
        let gradient = Gradient(stops: stops.map { .init(color: c.color(a * $0.1), location: $0.0) })
        g.fill(Path(ellipseIn: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r)),
               with: .radialGradient(gradient, center: .zero, startRadius: 0, endRadius: r))
    }

    /// 竖直方向的线性渐变（顶部 / 底部的一层色）。from / to 是设计稿的 y。
    func wash(from y0: Double, to y1: Double, _ c: SkinRGB, _ a: Double) {
        let rect = CGRect(origin: .zero, size: size)
        let gradient = Gradient(colors: [c.color(a), c.color(0)])
        context.fill(Path(rect), with: .linearGradient(gradient,
                                                       startPoint: CGPoint(x: 0, y: y0 * sy),
                                                       endPoint: CGPoint(x: 0, y: y1 * sy)))
    }

    /// 小气泡：实心小珠，左上角一点白色高光，向外淡出成水色。
    func bubble(_ x: Double, _ y: Double, r: Double, _ c: SkinRGB, _ a: Double) {
        guard a > 0.001 else { return }
        let rr = r * sx
        let cx = x * sx, cy = y * sy
        let gradient = Gradient(stops: [
            .init(color: Color.white.opacity(0.75 * a), location: 0),
            .init(color: c.color(0.45 * a), location: 0.5),
            .init(color: c.color(0), location: 0.72),
        ])
        context.fill(Path(ellipseIn: CGRect(x: cx - rr, y: cy - rr, width: 2 * rr, height: 2 * rr)),
                     with: .radialGradient(gradient, center: CGPoint(x: cx - 0.3 * rr, y: cy - 0.3 * rr),
                                           startRadius: 0, endRadius: 1.35 * rr))
    }

    /// 小光点（星点、火星、金粉）。
    func dot(_ x: Double, _ y: Double, r: Double, _ c: SkinRGB, _ a: Double) {
        guard a > 0.001 else { return }
        let rr = r * sx
        context.fill(Path(ellipseIn: CGRect(x: x * sx - rr, y: y * sy - rr, width: 2 * rr, height: 2 * rr)),
                     with: .color(c.color(a)))
    }
}

enum SkinScene {
    /// 往返相位 0…1（缓入缓出），一个来回 period 秒。
    static func swing(_ t: Double, _ period: Double, _ phase: Double = 0) -> Double {
        (1 - cos((t / period + phase) * 2 * .pi)) / 2
    }
    /// -1…1 的正弦。
    static func wave(_ t: Double, _ period: Double, _ phase: Double = 0) -> Double {
        sin((t / period + phase) * 2 * .pi)
    }
    /// 0…1 匀速循环。
    static func loop(_ t: Double, _ period: Double, _ phase: Double = 0) -> Double {
        let v = (t / period + phase).truncatingRemainder(dividingBy: 1)
        return v < 0 ? v + 1 : v
    }
    /// 两头淡入淡出的包络（edge 为淡入淡出占比）。
    static func envelope(_ u: Double, edge: Double) -> Double {
        max(0, min(1, u / edge)) * max(0, min(1, (1 - u) / edge))
    }
    /// 光点在 0…640 里往上漂、出顶后从底部回来。
    static func drift(_ y: Double, shift: Double) -> Double {
        let v = (y - shift).truncatingRemainder(dividingBy: 640)
        return v < 0 ? v + 640 : v
    }

    /// 哪些皮肤有快速移动的小粒子（单独一层、60 帧画）。
    static func hasParticles(_ skin: PanelSkin) -> Bool { skin == .wed || skin == .tue }

    static func drawParticles(_ skin: PanelSkin, painter p: inout SkinPainter, t: Double, dark: Bool) {
        switch skin {
        case .wed: waterBubbles(p, t, dark)
        case .tue: fireSparks(p, t)
        default: break
        }
    }

    static func draw(_ skin: PanelSkin, painter p: inout SkinPainter, t: Double, dark: Bool) {
        switch skin {
        case .glass: break
        case .mon: moon(p, t, dark)
        case .tue: fire(p, t, dark)
        case .wed: water(p, t, dark)
        case .thu: wood(p, t, dark)
        case .fri: gold(p, t, dark)
        case .sat: earth(p, t, dark)
        case .sun: sun(p, t, dark)
        }
    }

    /// 星点 / 光点的固定位置（设计稿比例）。
    private static let sparkles: [(Double, Double)] = [
        (0.20, 0.04), (0.70, 0.09), (0.88, 0.26), (0.08, 0.38), (0.93, 0.52), (0.04, 0.66), (0.96, 0.79), (0.50, 0.97),
    ]

    // MARK: 周一 · 月：月晕沿顶部缓慢划过，两层薄雾左右飘；深色下有很慢的星点。
    private static func moon(_ p: SkinPainter, _ t: Double, _ dark: Bool) {
        let c = dark ? SkinRGB(210, 222, 255) : SkinRGB(120, 140, 210)
        let u = swing(t, 96)
        p.glow(330 - 260 * u, 40 - 30 * sin(u * .pi), rx: 110, ry: 110, c, 0.7, stops: [(0, 1), (0.38, 0.32), (1, 0)])
        p.glow(190 + 130 * wave(t, 60), 355, rx: 320, ry: 55, c, 0.4)
        p.glow(190 + 120 * wave(t, 52, 0.3), 525, rx: 320, ry: 55, c, 0.4)
        if dark {
            for (i, s) in sparkles.enumerated() {
                p.dot(s.0 * 380, s.1 * 640, r: 0.6, SkinRGB(255, 255, 255), 0.375 + 0.225 * wave(t, 12, Double(i) * 0.17))
            }
        }
    }

    // MARK: 周二 · 火：底部余烬光轻轻跳动，热浪光带往上升，火星缓缓上飘。
    private static func fire(_ p: SkinPainter, _ t: Double, _ dark: Bool) {
        let ember = SkinRGB(255, 110, 50)
        p.wash(from: 0, to: 256, SkinRGB(255, 150, 90), 0.12)
        let flicker = 0.85 + 0.15 * wave(t, 5) * wave(t, 3.1)
        p.glow(190, 630, rx: 280, ry: 180, ember, 0.55 * flicker)
        for k in 0..<2 {
            let u = loop(t, 16, Double(k) * 0.5)
            p.glow(190 + 30 * u, 720 - 860 * u, rx: 260, ry: 85, SkinRGB(255, 110, 55), 0.32 * envelope(u, edge: 0.15))
        }
    }

    /// 火星（粒子层）：往上飘得比较快，单独按 60 帧画。
    private static func fireSparks(_ p: SkinPainter, _ t: Double) {
        let shift = 640 * loop(t, 14)
        let sparks: [(Double, Double, Double)] = [(0.12, 0.20, 0.7), (0.62, 0.48, 0.6), (0.84, 0.76, 0.8), (0.36, 0.88, 0.6), (0.92, 0.14, 0.5)]
        for s in sparks {
            p.dot(s.0 * 380, drift(s.1 * 640, shift: shift), r: s.2, SkinRGB(255, 160, 85), 0.8)
        }
    }

    // MARK: 周三 · 水（深海暗流 + 细密气泡）：三股大而柔的水流光在整块面板里慢慢游动，
    // 22 颗小气泡快慢不一地往上浮、边浮边轻晃，越往上越大，到顶前淡出。
    private static func water(_ p: SkinPainter, _ t: Double, _ dark: Bool) {
        let w = dark ? SkinRGB(120, 225, 235) : SkinRGB(30, 150, 175)
        let w2 = dark ? SkinRGB(90, 200, 230) : SkinRGB(60, 190, 200)
        let deep = dark ? SkinRGB(20, 150, 180) : SkinRGB(20, 120, 160)
        /// 暗流的游动路线：一个圆滑的闭合小圈（相位 0…1）。
        func current(_ u: Double) -> (Double, Double) {
            let a = u * 2 * .pi
            return (70 - 70 * cos(a), 45 * sin(a) + 20 * (1 - cos(2 * a)) / 2)
        }
        let c1 = current(loop(t, 30)), c2 = current(1 - loop(t, 36, 0.33)), c3 = current(loop(t, 42, 0.48))
        p.glow(70 + c1.0, 80 + c1.1, rx: 190, ry: 120, w, 0.5)
        p.glow(330 + c2.0 - 140, 390 + c2.1, rx: 170, ry: 130, w2, 0.36)
        p.glow(170 + c3.0, 620 + c3.1, rx: 230, ry: 150, deep, 0.42)
    }

    /// 气泡（粒子层）：上浮得快，单独按 60 帧画，不然一格一格地跳。
    private static func waterBubbles(_ p: SkinPainter, _ t: Double, _ dark: Bool) {
        let w = dark ? SkinRGB(120, 225, 235) : SkinRGB(30, 150, 175)
        for b in bubbleSeeds {
            let u = loop(t, b.duration, b.phase)
            let y = 670 - 730 * u
            let x = b.x + b.sway * sin((t / b.swayPeriod + b.phase) * 2 * .pi)
            let fade = min(1, u / 0.08) * (u < 0.8 ? 1 : max(0, (1 - u) / 0.2) * 0.85)
            // 浅色底上气泡偏淡，提一点不透明度。
            p.bubble(x, y, r: b.radius * (0.7 + 0.4 * u), w, fade * (dark ? 1 : 1.3))
        }
    }

    /// 22 颗气泡的固定参数（固定随机种子，每次启动一样）：横向位置、半径、浮到顶要几秒、相位、晃动幅度和周期。
    private static let bubbleSeeds: [(x: Double, radius: Double, duration: Double, phase: Double, sway: Double, swayPeriod: Double)] = {
        var seed: UInt64 = 0x5EED_0B0B
        func next() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / Double(1 << 53)
        }
        return (0..<22).map { _ in
            (x: 8 + 362 * next(), radius: 1.4 + 1.8 * next(), duration: 9 + 9 * next(), phase: next(),
             sway: 3 + 5 * next(), swayPeriod: 3.2 + 2.8 * next())
        }
    }()

    // MARK: 周四 · 木：五团树影光斑被风吹得轻轻摇晃，一道斜光束忽明忽暗。
    private static func wood(_ p: SkinPainter, _ t: Double, _ dark: Bool) {
        let leaf = dark ? SkinRGB(190, 240, 140) : SkinRGB(140, 200, 80)
        let spots: [(x: Double, y: Double, rx: Double, ry: Double, period: Double, phase: Double)] = [
            (70, 105, 100, 85, 16, 0), (325, 220, 75, 70, 20, 0.3), (110, 405, 90, 75, 14, 0.7),
            (310, 525, 80, 75, 22, 0.2), (175, 620, 65, 60, 18, 0.65),
        ]
        for s in spots {
            let w = wave(t, s.period, s.phase)
            let scale = 1 + 0.1 * w
            p.glow(s.x + 14 * w, s.y - 8 * w, rx: s.rx * scale, ry: s.ry * scale, leaf,
                   0.42 * (0.6 + 0.4 * swing(t, s.period, s.phase)))
        }
        p.glow(180 + 30 * wave(t, 24), 300, rx: 60, ry: 450, leaf, 0.22 * (0.3 + 0.7 * swing(t, 24)), angle: 24)
    }

    // MARK: 周五 · 金：极淡的拉丝纹；一层很宽很柔的金色光晕来回慢慢滑过（两头淡入淡出）；两团暖光缓慢明暗；金粉很慢地上飘。
    private static func gold(_ p: SkinPainter, _ t: Double, _ dark: Bool) {
        let gold = dark ? SkinRGB(230, 190, 110) : SkinRGB(200, 150, 50)
        var lines = Path()
        var x = 0.0
        while x < Double(p.size.width) {
            lines.addRect(CGRect(x: x, y: 0, width: 1, height: p.size.height))
            x += 4
        }
        p.context.fill(lines, with: .color(gold.color(0.03)))
        p.glow(190, 70, rx: 220, ry: 170, gold, 0.3 * (0.65 + 0.35 * swing(t, 28)))
        p.glow(230, 580, rx: 190, ry: 150, gold, 0.16 * (0.65 + 0.35 * swing(t, 36, 0.4)))
        let u = swing(t, 48)
        p.glow(-210 + 820 * u, 320, rx: 170, ry: 600, gold, 0.16 * envelope(u, edge: 0.18), angle: 28,
               stops: [(0, 1), (0.6, 0.6), (1, 0)])
        let shift = 640 * loop(t, 60)
        let dust: [(Double, Double)] = [(0.15, 0.30), (0.55, 0.62), (0.80, 0.20), (0.35, 0.85), (0.90, 0.70)]
        for (i, d) in dust.enumerated() {
            let sway = 80 * loop(t, 60) * (i.isMultiple(of: 2) ? 1 : -1)
            p.dot(d.0 * 380 + sway, drift(d.1 * 640, shift: shift), r: 0.55, gold, 0.36)
        }
    }

    // MARK: 周六 · 土：三层沙丘以不同速度左右平移（视差），顶部暖色日晕慢慢呼吸，沙粒纹静止。
    private static func earth(_ p: SkinPainter, _ t: Double, _ dark: Bool) {
        let d1 = dark ? SkinRGB(190, 100, 55) : SkinRGB(200, 120, 70)
        let d2 = dark ? SkinRGB(150, 90, 50) : SkinRGB(226, 170, 110)
        p.glow(190, 50, rx: 220, ry: 170, SkinRGB(255, 180, 110), 0.38 * (0.6 + 0.4 * swing(t, 20)))
        let dune: [(Double, Double)] = [(0, 1), (0.72, 0), (1, 0)]
        p.glow(190 + 90 * wave(t, 60), 550, rx: 450, ry: 160, d1, 0.38, stops: dune)
        p.glow(190 - 90 * wave(t, 48, 0.2), 630, rx: 450, ry: 160, d2, 0.40, stops: dune)
        p.glow(190 + 90 * wave(t, 40, 0.4), 710, rx: 450, ry: 160, d1, 0.45, stops: dune)
        if let grain = SkinTexture.sand {
            var g = p.context
            g.blendMode = dark ? .screen : .multiply
            g.opacity = dark ? 0.2 : 0.45
            let tile = CGFloat(grain.width)
            var y: CGFloat = 0
            while y < p.size.height {
                var x: CGFloat = 0
                while x < p.size.width {
                    g.draw(Image(decorative: grain, scale: 1), in: CGRect(x: x, y: y, width: tile, height: tile))
                    x += tile
                }
                y += tile
            }
        }
    }

    // MARK: 周日 · 日：朝阳缓慢升起又回落，身后放射光芒极慢旋转，底部一层晚霞暖色。
    private static func sun(_ p: SkinPainter, _ t: Double, _ dark: Bool) {
        let ray = dark ? SkinRGB(255, 150, 70) : SkinRGB(255, 180, 60)
        let dusk = dark ? SkinRGB(200, 80, 120) : SkinRGB(255, 140, 110)
        // 放射光：24 道细扇形，从中心向外淡出，60 秒转一圈。
        let center = CGPoint(x: 190 * p.sx, y: -90 * p.sy)
        let radius = 380 * p.sx
        let rot = loop(t, 60) * 360
        let gradient = Gradient(stops: [
            .init(color: ray.color(0.2), location: 0.08), .init(color: ray.color(0), location: 0.62),
        ])
        for i in 0..<24 {
            let a0 = Angle.degrees(Double(i) * 15 + rot), a1 = Angle.degrees(Double(i) * 15 + 5 + rot)
            var wedge = Path()
            wedge.move(to: center)
            wedge.addArc(center: center, radius: radius, startAngle: a0, endAngle: a1, clockwise: false)
            wedge.closeSubpath()
            p.context.fill(wedge, with: .radialGradient(gradient, center: center, startRadius: 0, endRadius: radius))
        }
        let u = swing(t, 24)
        let scale = 0.92 + 0.13 * u
        p.glow(190, 10 + 40 * (1 - u), rx: 160 * scale, ry: 160 * scale, ray, 0.75, stops: [(0, 1), (0.35, 0.4), (0.68, 0), (1, 0)])
        let bottom = SkinRGB(dusk.r, dusk.g, dusk.b)
        let rect = CGRect(origin: .zero, size: p.size)
        p.context.fill(Path(rect), with: .linearGradient(
            Gradient(colors: [bottom.color(0), bottom.color(0.28)]),
            startPoint: CGPoint(x: 0, y: (640 - 320) * p.sy), endPoint: CGPoint(x: 0, y: 640 * p.sy)))
    }
}

/// 沙丘的沙粒纹：启动后第一次用到时生成一次（固定随机种子，每次一样），不放图片资源。
enum SkinTexture {
    static let sand: CGImage? = {
        let n = 128
        var pixels = [UInt8](repeating: 0, count: n * n * 4)
        var seed: UInt64 = 0x9E3779B97F4A7C15
        for i in 0..<(n * n) {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let v = UInt8(truncatingIfNeeded: seed >> 56)
            let alpha = UInt8(Double(v) * 0.22)
            // 预乘 alpha 的暖棕色颗粒。
            pixels[i * 4 + 0] = UInt8(Double(alpha) * 0.55)
            pixels[i * 4 + 1] = UInt8(Double(alpha) * 0.38)
            pixels[i * 4 + 2] = UInt8(Double(alpha) * 0.22)
            pixels[i * 4 + 3] = alpha
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }()
}
