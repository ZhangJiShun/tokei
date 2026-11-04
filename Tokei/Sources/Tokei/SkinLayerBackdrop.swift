import AppKit
import QuartzCore

// 面板背景的动画层：交给 Core Animation（系统的动画引擎）播放。
//
// 为什么不用 SwiftUI 画：SwiftUI 的 TimelineView 每走一帧，会让同一个承载视图里的整块面板
// 跟着重新排版、重新比对一遍（2026-11-04 采样：面板开着时主线程约 28% 耗在这上面）。
// 这里事先把每团光怎么飘、每颗气泡怎么浮写成循环动画交给系统，之后每一帧由系统在 Tokei 进程外合成，
// Tokei 自己不再逐帧干活，面板里的文字和卡片也不会被反复重算。
//
// 图层放在窗口毛玻璃之上、SwiftUI 内容之下（见 PanelContainerView）；工具色渐变仍由 SwiftUI 画（静态，不逐帧）。
// 画面和 SkinBackdrop.swift（离屏截图、复制页面图用的静态版）同一套设计稿坐标（380 × 640）和参数。

final class SkinLayerView: NSView {
    /// 当前皮肤。换皮肤时新背景淡入（1.2 秒；「减少动态效果」时 0.12 秒）。
    var skin: PanelSkin = .glass {
        didSet { if skin != oldValue { rebuild(fade: true) } }
    }
    /// 面板 / 卡片可见、开着背景动效、系统没开「减少动态效果」时为真；否则整层暂停在当前画面。
    var animating = false {
        didSet { if animating != oldValue { applyAnimating() } }
    }

    private let root = CALayer()
    private var builtSize: CGSize = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        root.masksToBounds = true
        layer = root
        wantsLayer = true
        // 和设计稿一样 y 向下。AppKit 会按视图的 isFlipped 管理图层的翻转，所以视图本身也声明成翻转的。
        root.isGeometryFlipped = true
        root.speed = 0                     // 先暂停，等可见再动
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.frame = bounds
        CATransaction.commit()
        if bounds.size != builtSize { rebuild(fade: false) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        rebuild(fade: false)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        rebuild(fade: false)
    }

    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    private func rebuild(fade: Bool) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        builtSize = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if fade {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = Motion.reduced ? 0.12 : 1.2
            root.add(transition, forKey: "skinFade")
        }
        root.sublayers?.forEach { $0.removeFromSuperlayer() }
        var accent = NSColor.controlAccentColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { accent = NSColor.controlAccentColor.cgColor }
        let scene = SkinLayerScene(size: bounds.size, dark: isDark,
                                   scale: window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2,
                                   accent: accent)
        scene.build(skin, into: root)
        CATransaction.commit()
    }

    /// 暂停 / 继续整层动画（苹果文档的做法：speed 置 0 并记下 timeOffset）。暂停时不占 CPU。
    private func applyAnimating() {
        let moving = animating && !Motion.reduced
        if moving, root.speed == 0 {
            let paused = root.timeOffset
            root.speed = 1
            root.timeOffset = 0
            root.beginTime = 0
            root.beginTime = root.convertTime(CACurrentMediaTime(), from: nil) - paused
        } else if !moving, root.speed != 0 {
            let now = root.convertTime(CACurrentMediaTime(), from: nil)
            root.speed = 0
            root.timeOffset = now
        }
    }
}

/// 按设计稿坐标搭一套图层 + 循环动画。
struct SkinLayerScene {
    let size: CGSize
    let dark: Bool
    let scale: CGFloat
    let accent: CGColor
    var sx: CGFloat { size.width / 380 }
    var sy: CGFloat { size.height / 640 }

    private func pt(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * sx, y: y * sy) }

    // MARK: 图层

    /// 柔光团：椭圆径向渐变，stops 同 SkinPainter.glow（位置 0…1, 透明度倍数）。
    private func glow(_ x: Double, _ y: Double, rx: Double, ry: Double, _ c: SkinRGB, _ a: Double,
                      angle: Double = 0, stops: [(Double, Double)] = [(0, 1), (0.45, 0.35), (1, 0)]) -> CAGradientLayer {
        let g = CAGradientLayer()
        g.type = .radial
        g.startPoint = CGPoint(x: 0.5, y: 0.5)
        g.endPoint = CGPoint(x: 1, y: 1)
        g.colors = stops.map { c.cg(a * $0.1) }
        g.locations = stops.map { NSNumber(value: $0.0) }
        g.bounds = CGRect(x: 0, y: 0, width: 2 * rx * sx, height: 2 * ry * sx)
        g.position = pt(x, y)
        if angle != 0 { g.setAffineTransform(CGAffineTransform(rotationAngle: angle * .pi / 180)) }
        return g
    }

    private func dot(_ r: Double, _ c: SkinRGB, _ a: Double) -> CALayer {
        let l = CALayer()
        let rr = r * sx
        l.bounds = CGRect(x: 0, y: 0, width: 2 * rr, height: 2 * rr)
        l.cornerRadius = rr
        l.backgroundColor = c.cg(a)
        return l
    }

    /// 竖直方向的一层色（顶部 / 底部），y0 处是 a，y1 处淡到 0。
    private func wash(from y0: Double, to y1: Double, _ c: SkinRGB, _ a: Double) -> CAGradientLayer {
        let g = CAGradientLayer()
        g.frame = CGRect(origin: .zero, size: size)
        g.colors = [c.cg(a), c.cg(0)]
        g.startPoint = CGPoint(x: 0.5, y: y0 / 640)
        g.endPoint = CGPoint(x: 0.5, y: y1 / 640)
        return g
    }

    // MARK: 循环动画

    /// 把一个周期内的变化（v 从 0 到 1）采样成关键帧，无限循环。phase 和 SkinScene 的相位同义。
    private func loop(_ layer: CALayer, _ key: String, period: Double, phase: Double = 0, samples: Int = 48,
                      _ f: (Double) -> Any) {
        let anim = CAKeyframeAnimation(keyPath: key)
        anim.values = (0...samples).map { f(Double($0) / Double(samples)) }
        anim.duration = period
        anim.repeatCount = .infinity
        anim.calculationMode = .linear
        // 绝对时间里一个很早的起点：所有循环按同一条时间轴对齐相位（beginTime 不能写 0，0 表示「现在」）。
        anim.beginTime = -period * (1000 + phase)
        anim.isRemovedOnCompletion = false
        layer.add(anim, forKey: key)
        // 暂停或「减少动态效果」时看到的是动画当前那一帧；模型值给第一帧，静态渲染也有合理位置。
        layer.setValue(anim.values?.first, forKeyPath: key)
    }

    private func point(_ p: CGPoint) -> NSValue { NSValue(point: p) }

    private func swing(_ v: Double) -> Double { (1 - cos(v * 2 * .pi)) / 2 }

    // MARK: 搭场景

    func build(_ skin: PanelSkin, into root: CALayer) {
        guard let tone = skin.tone(dark: dark) else {
            glassGlow(into: root)
            return
        }
        let base = CALayer()
        base.frame = CGRect(origin: .zero, size: size)
        base.backgroundColor = tone.base.cg(dark ? 0.92 : 0.86)
        root.addSublayer(base)
        switch skin {
        case .glass: break
        case .mon: moon(root)
        case .tue: fire(root)
        case .wed: water(root)
        case .thu: wood(root)
        case .fri: gold(root)
        case .sat: earth(root)
        case .sun: sun(root)
        }
    }

    /// 玻璃：顶部一团系统强调色光斑左右缓移（一个来回 18 秒），和原来的 PanelBackdrop.glow 一样。
    private func glassGlow(into root: CALayer) {
        let w = Double(size.width), h = Double(size.height)
        let rx = 0.30 * w, ry = 0.24 * min(h, 900)
        let g = CAGradientLayer()
        g.type = .radial
        g.startPoint = CGPoint(x: 0.5, y: 0.5)
        g.endPoint = CGPoint(x: 1, y: 1)
        g.colors = [accent.copy(alpha: dark ? 0.44 : 0.34) ?? accent, accent.copy(alpha: 0) ?? accent, accent.copy(alpha: 0) ?? accent]
        g.locations = [0, 0.72, 1]
        g.bounds = CGRect(x: 0, y: 0, width: 2 * rx, height: 2 * ry)
        root.addSublayer(g)
        loop(g, "position", period: 18) { v in
            self.point(CGPoint(x: w * (0.75 - 0.5 * self.swing(v)), y: 0.08 * h))
        }
    }

    // 周一 · 月：月晕沿顶部缓慢划过，两层薄雾左右飘；深色下有很慢的星点。
    private func moon(_ root: CALayer) {
        let c = dark ? SkinRGB(210, 222, 255) : SkinRGB(120, 140, 210)
        let m = glow(0, 0, rx: 110, ry: 110, c, 0.7, stops: [(0, 1), (0.38, 0.32), (1, 0)])
        root.addSublayer(m)
        loop(m, "position", period: 96) { v in
            let u = self.swing(v)
            return self.point(self.pt(330 - 260 * u, 40 - 30 * sin(u * .pi)))
        }
        for (period, y, amp, phase) in [(60.0, 355.0, 130.0, 0.0), (52.0, 525.0, 120.0, 0.3)] {
            let mist = glow(190, y, rx: 320, ry: 55, c, 0.4)
            root.addSublayer(mist)
            loop(mist, "position", period: period, phase: phase) { v in self.point(self.pt(190 + amp * sin(v * 2 * .pi), y)) }
        }
        guard dark else { return }
        for (i, s) in SkinScene.sparkleSpots.enumerated() {
            let star = dot(0.6, SkinRGB(255, 255, 255), 1)
            star.position = pt(s.0 * 380, s.1 * 640)
            root.addSublayer(star)
            loop(star, "opacity", period: 12, phase: Double(i) * 0.17) { v in 0.375 + 0.225 * sin(v * 2 * .pi) }
        }
    }

    // 周二 · 火：底部余烬光轻轻跳动，热浪光带往上升，火星缓缓上飘。
    private func fire(_ root: CALayer) {
        root.addSublayer(wash(from: 0, to: 256, SkinRGB(255, 150, 90), 0.12))
        let ember = glow(190, 630, rx: 280, ry: 180, SkinRGB(255, 110, 50), 0.55)
        root.addSublayer(ember)
        loop(ember, "opacity", period: 15) { v in 0.85 + 0.15 * sin(v * 6 * .pi) * sin(v * 10 * .pi) }
        for k in 0..<2 {
            let band = glow(190, 720, rx: 260, ry: 85, SkinRGB(255, 110, 55), 0.32)
            root.addSublayer(band)
            loop(band, "position", period: 16, phase: Double(k) * 0.5) { u in self.point(self.pt(190 + 30 * u, 720 - 860 * u)) }
            loop(band, "opacity", period: 16, phase: Double(k) * 0.5) { u in SkinScene.envelope(u, edge: 0.15) }
        }
        for s in SkinScene.fireSparkSpots {
            rising(root, x: s.0 * 380, y: s.1 * 640, dx: 0, r: s.2, SkinRGB(255, 160, 85), 0.8, period: 14)
        }
    }

    /// 匀速往上漂、出顶后从底部回来的小光点：两份错开 640 的副本接力，看不出接缝。
    private func rising(_ root: CALayer, x: Double, y: Double, dx: Double, r: Double, _ c: SkinRGB, _ a: Double, period: Double) {
        for offset in [0.0, 640.0] {
            let d = dot(r, c, a)
            root.addSublayer(d)
            loop(d, "position", period: period, samples: 2) { v in
                self.point(self.pt(x + dx * v, y + offset - 640 * v))
            }
        }
    }

    // 周三 · 水：三股大而柔的水流光慢慢游动；22 颗小气泡快慢不一地往上浮、边浮边晃，越往上越大，到顶前淡出。
    private func water(_ root: CALayer) {
        let w = dark ? SkinRGB(120, 225, 235) : SkinRGB(30, 150, 175)
        let w2 = dark ? SkinRGB(90, 200, 230) : SkinRGB(60, 190, 200)
        let deep = dark ? SkinRGB(20, 150, 180) : SkinRGB(20, 120, 160)
        func current(_ u: Double) -> (Double, Double) {
            let a = u * 2 * .pi
            return (70 - 70 * cos(a), 45 * sin(a) + 20 * (1 - cos(2 * a)) / 2)
        }
        let flows: [(x: Double, y: Double, rx: Double, ry: Double, c: SkinRGB, a: Double, period: Double, phase: Double, reverse: Bool)] = [
            (70, 80, 190, 120, w, 0.5, 30, 0, false),
            (190, 390, 170, 130, w2, 0.36, 36, 0.33, true),
            (170, 620, 230, 150, deep, 0.42, 42, 0.48, false),
        ]
        for f in flows {
            let g = glow(f.x, f.y, rx: f.rx, ry: f.ry, f.c, f.a)
            root.addSublayer(g)
            loop(g, "position", period: f.period, phase: f.phase) { v in
                let c = current(f.reverse ? 1 - v : v)
                return self.point(self.pt(f.x + c.0, f.y + c.1))
            }
        }
        let boost = dark ? 1.0 : 1.3
        for b in SkinScene.bubbleSeeds {
            // 外层：往上浮 + 淡入淡出；中层：左右晃；内层：越往上越大。
            let outer = CALayer()
            root.addSublayer(outer)
            loop(outer, "position", period: b.duration, phase: b.phase, samples: 2) { u in self.point(self.pt(b.x, 670 - 730 * u)) }
            loop(outer, "opacity", period: b.duration, phase: b.phase, samples: 24) { u in
                min(1, u / 0.08) * (u < 0.8 ? 1 : max(0, (1 - u) / 0.2) * 0.85)
            }
            let middle = CALayer()
            outer.addSublayer(middle)
            loop(middle, "transform.translation.x", period: b.swayPeriod, phase: b.phase) { v in b.sway * Double(self.sx) * sin(v * 2 * .pi) }
            let inner = bubble(r: b.radius, w, boost)
            middle.addSublayer(inner)
            loop(inner, "transform.scale", period: b.duration, phase: b.phase, samples: 2) { u in 0.7 + 0.4 * u }
        }
    }

    /// 实心小珠：左上角一点白色高光，向外淡出成水色（同 SkinPainter.bubble）。
    private func bubble(r: Double, _ c: SkinRGB, _ a: Double) -> CALayer {
        let rr = r * sx
        let g = CAGradientLayer()
        g.type = .radial
        g.startPoint = CGPoint(x: 0.35, y: 0.35)
        g.endPoint = CGPoint(x: 0.35 + 0.675, y: 0.35 + 0.675)
        g.colors = [CGColor(gray: 1, alpha: min(1, 0.75 * a)), c.cg(min(1, 0.45 * a)), c.cg(0)]
        g.locations = [0, 0.5, 0.72]
        g.bounds = CGRect(x: 0, y: 0, width: 2 * rr, height: 2 * rr)
        g.cornerRadius = rr
        g.masksToBounds = true
        return g
    }

    // 周四 · 木：五团树影光斑被风吹得轻轻摇晃，一道斜光束忽明忽暗。
    private func wood(_ root: CALayer) {
        let leaf = dark ? SkinRGB(190, 240, 140) : SkinRGB(140, 200, 80)
        for s in SkinScene.leafSpots {
            let g = glow(s.x, s.y, rx: s.rx, ry: s.ry, leaf, 0.42)
            root.addSublayer(g)
            loop(g, "position", period: s.period, phase: s.phase) { v in
                let w = sin(v * 2 * .pi)
                return self.point(self.pt(s.x + 14 * w, s.y - 8 * w))
            }
            loop(g, "transform.scale", period: s.period, phase: s.phase) { v in 1 + 0.1 * sin(v * 2 * .pi) }
            loop(g, "opacity", period: s.period, phase: s.phase) { v in 0.6 + 0.4 * self.swing(v) }
        }
        let shaft = glow(180, 300, rx: 60, ry: 450, leaf, 0.22, angle: 24)
        root.addSublayer(shaft)
        loop(shaft, "position", period: 24) { v in self.point(self.pt(180 + 30 * sin(v * 2 * .pi), 300)) }
        loop(shaft, "opacity", period: 24) { v in 0.3 + 0.7 * self.swing(v) }
    }

    // 周五 · 金：极淡的拉丝纹；很宽很柔的金色光晕来回慢慢滑过（两头淡入淡出）；两团暖光缓慢明暗；金粉很慢地上飘。
    private func gold(_ root: CALayer) {
        let gold = dark ? SkinRGB(230, 190, 110) : SkinRGB(200, 150, 50)
        let lines = CALayer()
        lines.frame = CGRect(origin: .zero, size: size)
        lines.backgroundColor = SkinTexture.stripePattern(gold.nsColor.withAlphaComponent(0.03))
        root.addSublayer(lines)
        for (x, y, rx, ry, a, period, phase) in [(190.0, 70.0, 220.0, 170.0, 0.3, 28.0, 0.0), (230, 580, 190, 150, 0.16, 36, 0.4)] {
            let g = glow(x, y, rx: rx, ry: ry, gold, a)
            root.addSublayer(g)
            loop(g, "opacity", period: period, phase: phase) { v in 0.65 + 0.35 * self.swing(v) }
        }
        let sheen = glow(-210, 320, rx: 170, ry: 600, gold, 0.16, angle: 28, stops: [(0, 1), (0.6, 0.6), (1, 0)])
        root.addSublayer(sheen)
        loop(sheen, "position", period: 48) { v in self.point(self.pt(-210 + 820 * self.swing(v), 320)) }
        loop(sheen, "opacity", period: 48) { v in SkinScene.envelope(self.swing(v), edge: 0.18) }
        for (i, d) in SkinScene.goldDustSpots.enumerated() {
            rising(root, x: d.0 * 380, y: d.1 * 640, dx: i.isMultiple(of: 2) ? 80 : -80, r: 0.55, gold, 0.36, period: 60)
        }
    }

    // 周六 · 土：三层沙丘以不同速度左右平移（视差），顶部暖色日晕慢慢呼吸，沙粒纹静止。
    private func earth(_ root: CALayer) {
        let d1 = dark ? SkinRGB(190, 100, 55) : SkinRGB(200, 120, 70)
        let d2 = dark ? SkinRGB(150, 90, 50) : SkinRGB(226, 170, 110)
        let haze = glow(190, 50, rx: 220, ry: 170, SkinRGB(255, 180, 110), 0.38)
        root.addSublayer(haze)
        loop(haze, "opacity", period: 20) { v in 0.6 + 0.4 * self.swing(v) }
        let dune: [(Double, Double)] = [(0, 1), (0.72, 0), (1, 0)]
        for (y, c, a, period, phase, sign) in [(550.0, d1, 0.38, 60.0, 0.0, 1.0), (630, d2, 0.40, 48, 0.2, -1), (710, d1, 0.45, 40, 0.4, 1)] {
            let g = glow(190, y, rx: 450, ry: 160, c, a, stops: dune)
            root.addSublayer(g)
            loop(g, "position", period: period, phase: phase) { v in self.point(self.pt(190 + sign * 90 * sin(v * 2 * .pi), y)) }
        }
        if let sand = SkinTexture.sand {
            let grain = CALayer()
            grain.frame = CGRect(origin: .zero, size: size)
            grain.backgroundColor = NSColor(patternImage: NSImage(cgImage: sand, size: NSSize(width: sand.width, height: sand.height))).cgColor
            grain.compositingFilter = dark ? "screenBlendMode" : "multiplyBlendMode"
            grain.opacity = dark ? 0.2 : 0.45
            root.addSublayer(grain)
        }
    }

    // 周日 · 日：朝阳缓慢升起又回落，身后放射光芒极慢旋转，底部一层晚霞暖色。
    private func sun(_ root: CALayer) {
        let ray = dark ? SkinRGB(255, 150, 70) : SkinRGB(255, 180, 60)
        let dusk = dark ? SkinRGB(200, 80, 120) : SkinRGB(255, 140, 110)
        let radius = 380 * sx
        let rays = CALayer()
        rays.bounds = CGRect(x: 0, y: 0, width: 2 * radius, height: 2 * radius)
        rays.position = pt(190, -90)
        rays.contents = SkinTexture.rays(radius: radius, color: ray, scale: scale)
        rays.contentsScale = scale
        root.addSublayer(rays)
        loop(rays, "transform.rotation.z", period: 60, samples: 2) { v in v * 2 * .pi }
        let g = glow(190, 50, rx: 160, ry: 160, ray, 0.75, stops: [(0, 1), (0.35, 0.4), (0.68, 0), (1, 0)])
        root.addSublayer(g)
        loop(g, "position", period: 24) { v in self.point(self.pt(190, 10 + 40 * (1 - self.swing(v)))) }
        loop(g, "transform.scale", period: 24) { v in 0.92 + 0.13 * self.swing(v) }
        let bottom = CAGradientLayer()
        bottom.frame = CGRect(origin: .zero, size: size)
        bottom.colors = [dusk.cg(0), dusk.cg(0.28)]
        bottom.startPoint = CGPoint(x: 0.5, y: 320.0 / 640)
        bottom.endPoint = CGPoint(x: 0.5, y: 1)
        root.addSublayer(bottom)
    }
}

extension SkinRGB {
    func cg(_ alpha: Double) -> CGColor {
        CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: alpha)
    }
}

extension SkinTexture {
    /// 拉丝纹：每 4pt 一条 1pt 的竖线，做成平铺图案色。
    static func stripePattern(_ color: NSColor) -> CGColor {
        let image = NSImage(size: NSSize(width: 4, height: 1), flipped: false) { _ in
            color.setFill()
            NSRect(x: 0, y: 0, width: 1, height: 1).fill()
            return true
        }
        return NSColor(patternImage: image).cgColor
    }

    /// 朝阳的放射光芒：24 道细扇形从中心向外淡出，画成一张图，交给图层整体旋转。
    static func rays(radius: CGFloat, color: SkinRGB, scale: CGFloat) -> CGImage? {
        let side = Int((2 * radius * scale).rounded())
        guard side > 0, let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let r = CGFloat(side) / 2
        let center = CGPoint(x: r, y: r)
        let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                  colors: [color.cg(0.2), color.cg(0.2), color.cg(0)] as CFArray,
                                  locations: [0, 0.08, 0.62])
        for i in 0..<24 {
            let a0 = CGFloat(i) * 15 * .pi / 180, a1 = a0 + 5 * .pi / 180
            ctx.saveGState()
            ctx.move(to: center)
            ctx.addArc(center: center, radius: r, startAngle: a0, endAngle: a1, clockwise: false)
            ctx.closePath()
            ctx.clip()
            if let gradient {
                ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: r, options: [])
            }
            ctx.restoreGState()
        }
        return ctx.makeImage()
    }
}
