import AppKit
import QuartzCore

// 七曜皮肤的主题场景（2026-11-04 定稿效果图 tokei-redesign-七曜场景-v4.html）：
// 月夜 · 篝火 · 海底 · 树林 · 银杏 · 驼队 · 日出，每天一幅剪影插画 + 一个慢慢移动的主角。
//
// 场景分三层，和面板滚动协调（见 SkinLayerView）：
//   · far    远景：天空、主角，固定在面板背后，滚动时只慢移一点（视差）；
//   · near   近景：贴着表盘（篝火、小猫），跟内容一起滚，始终和表盘对齐；只在总览页出现；
//   · ground 地面：放在内容最底部，滚到底时露出来（远山、海底、林地、沙丘、地平线）。
// 坐标按效果图的 380 × 640 设计稿写：远景从面板顶部量；近景以表盘中心（设计稿 190, 178）为原点对齐；
// 地面取设计稿 y 400…640 这一段，底边对齐内容底部。所有动画都交给 Core Animation 循环播放，Tokei 不逐帧干活。

// MARK: - SVG 路径

/// 效果图里的 SVG 路径字符串 → CGPath。支持 M L H V C S Q Z（大小写）。
enum SVGPath {
    static func path(_ d: String) -> CGPath {
        let path = CGMutablePath()
        var tokens: [String] = []
        var number = ""
        func flush() { if !number.isEmpty { tokens.append(number); number = "" } }
        for ch in d {
            if ch.isLetter && ch != "e" {
                flush(); tokens.append(String(ch))
            } else if ch == "-" && !(number.last == "e") {
                flush(); number = "-"
            } else if ch == "," || ch == " " || ch == "\n" {
                flush()
            } else if ch == "." && number.contains(".") {
                flush(); number = "."
            } else {
                number.append(ch)
            }
        }
        flush()

        var i = 0
        var cmd: Character = "M"
        var cur = CGPoint.zero, start = CGPoint.zero
        var lastCubic: CGPoint?
        func next() -> CGFloat { defer { i += 1 }; return CGFloat(Double(tokens[i]) ?? 0) }
        func isNumber(_ t: String) -> Bool { Double(t) != nil }
        while i < tokens.count {
            if !isNumber(tokens[i]) { cmd = Character(tokens[i]); i += 1 }
            let rel = cmd.isLowercase
            let o = rel ? cur : .zero
            switch cmd.uppercased() {
            case "M":
                cur = CGPoint(x: o.x + next(), y: o.y + next()); start = cur
                path.move(to: cur)
                cmd = rel ? "l" : "L"
                lastCubic = nil
            case "L":
                cur = CGPoint(x: o.x + next(), y: o.y + next()); path.addLine(to: cur); lastCubic = nil
            case "H":
                cur = CGPoint(x: (rel ? cur.x : 0) + next(), y: cur.y); path.addLine(to: cur); lastCubic = nil
            case "V":
                cur = CGPoint(x: cur.x, y: (rel ? cur.y : 0) + next()); path.addLine(to: cur); lastCubic = nil
            case "C":
                let c1 = CGPoint(x: o.x + next(), y: o.y + next())
                let c2 = CGPoint(x: o.x + next(), y: o.y + next())
                cur = CGPoint(x: o.x + next(), y: o.y + next())
                path.addCurve(to: cur, control1: c1, control2: c2); lastCubic = c2
            case "S":
                let c1 = lastCubic.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
                let c2 = CGPoint(x: o.x + next(), y: o.y + next())
                cur = CGPoint(x: o.x + next(), y: o.y + next())
                path.addCurve(to: cur, control1: c1, control2: c2); lastCubic = c2
            case "Q":
                let c = CGPoint(x: o.x + next(), y: o.y + next())
                cur = CGPoint(x: o.x + next(), y: o.y + next())
                path.addQuadCurve(to: cur, control: c); lastCubic = nil
            case "Z":
                path.closeSubpath(); cur = start; lastCubic = nil
            default:
                i += 1
            }
        }
        return path
    }
}

// MARK: - 配色

/// 场景配色：s1 / s2 = 近 / 远剪影，e1 / e2 = 元素，gl = 光。每个皮肤浅、深各一套（同效果图）。
struct ScenePalette {
    var s1, s2, e1, e2, gl: CGColor

    static func of(_ skin: PanelSkin, dark: Bool) -> ScenePalette {
        func c(_ r: Double, _ g: Double, _ b: Double, _ a: Double) -> CGColor {
            CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
        }
        switch (skin, dark) {
        case (.mon, false): return .init(s1: c(70, 90, 160, 0.22), s2: c(110, 130, 200, 0.15), e1: c(255, 255, 255, 0.95), e2: c(255, 255, 255, 0.75), gl: c(205, 215, 255, 0.55))
        case (.mon, true): return .init(s1: c(21, 23, 40, 0.55), s2: c(103, 116, 147, 0.34), e1: c(238, 242, 255, 0.95), e2: c(170, 185, 235, 0.18), gl: c(170, 190, 255, 0.32))
        case (.tue, false): return .init(s1: c(110, 50, 25, 0.28), s2: c(150, 70, 35, 0.16), e1: c(255, 118, 44, 0.5), e2: c(255, 196, 90, 0.6), gl: c(255, 130, 70, 0.35))
        case (.tue, true): return .init(s1: c(38, 18, 15, 0.55), s2: c(142, 107, 94, 0.34), e1: c(255, 112, 44, 0.62), e2: c(255, 206, 100, 0.7), gl: c(255, 110, 50, 0.42))
        case (.wed, false): return .init(s1: c(18, 110, 130, 0.24), s2: c(40, 150, 170, 0.15), e1: c(255, 255, 255, 0.55), e2: c(20, 120, 140, 0.28), gl: c(60, 190, 210, 0.32))
        case (.wed, true): return .init(s1: c(4, 27, 37, 0.55), s2: c(81, 125, 134, 0.34), e1: c(150, 235, 245, 0.32), e2: c(120, 220, 235, 0.28), gl: c(40, 170, 200, 0.32))
        case (.thu, false): return .init(s1: c(40, 100, 52, 0.3), s2: c(90, 150, 90, 0.18), e1: c(104, 168, 56, 0.6), e2: c(255, 250, 205, 0.55), gl: c(160, 210, 100, 0.3))
        case (.thu, true): return .init(s1: c(3, 29, 24, 0.55), s2: c(89, 126, 109, 0.34), e1: c(196, 240, 214, 0.35), e2: c(226, 248, 236, 0.08), gl: c(200, 244, 218, 0.55))
        case (.fri, false): return .init(s1: c(200, 150, 50, 0.22), s2: c(225, 180, 80, 0.16), e1: c(214, 160, 52, 0.34), e2: c(226, 172, 46, 0.75), gl: c(240, 200, 110, 0.42))
        case (.fri, true): return .init(s1: c(35, 21, 6, 0.55), s2: c(132, 114, 83, 0.34), e1: c(232, 186, 92, 0.3), e2: c(242, 198, 92, 0.75), gl: c(240, 190, 90, 0.32))
        case (.sat, false): return .init(s1: c(196, 112, 62, 0.36), s2: c(216, 150, 96, 0.26), e1: c(110, 60, 30, 0.42), e2: c(255, 222, 170, 0.75), gl: c(255, 200, 140, 0.4))
        case (.sat, true): return .init(s1: c(38, 18, 12, 0.55), s2: c(140, 109, 88, 0.34), e1: c(30, 18, 12, 0.75), e2: c(255, 190, 120, 0.35), gl: c(255, 170, 110, 0.3))
        case (.sun, false): return .init(s1: c(160, 86, 62, 0.26), s2: c(200, 120, 90, 0.16), e1: c(255, 186, 72, 0.92), e2: c(255, 200, 100, 0.09), gl: c(120, 70, 40, 0.45))
        case (.sun, true): return .init(s1: c(34, 18, 31, 0.55), s2: c(144, 105, 105, 0.34), e1: c(255, 168, 88, 0.88), e2: c(255, 160, 90, 0.07), gl: c(36, 20, 30, 0.62))
        case (.glass, _): return .init(s1: c(0, 0, 0, 0), s2: c(0, 0, 0, 0), e1: c(0, 0, 0, 0), e2: c(0, 0, 0, 0), gl: c(0, 0, 0, 0))
        }
    }
}

// MARK: - 场景

/// 一幅场景的三层根图层（都用设计稿坐标，由 SkinLayerView 摆放和缩放）。
struct SceneLayers {
    let far = CALayer()
    let near = CALayer()
    let ground = CALayer()
    var hasNear: Bool { !(near.sublayers ?? []).isEmpty }
    var hasGround: Bool { !(ground.sublayers ?? []).isEmpty }
}

struct SceneBuilder {
    let skin: PanelSkin
    let dark: Bool
    let p: ScenePalette
    /// 固定种子的随机数：每次搭出来的星点、气泡位置都一样。
    private var seed: UInt64 = 0x7E1_5EED

    init(skin: PanelSkin, dark: Bool) {
        self.skin = skin
        self.dark = dark
        self.p = ScenePalette.of(skin, dark: dark)
    }

    mutating func rnd(_ lo: Double, _ hi: Double) -> Double {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return lo + (hi - lo) * Double(seed >> 11) / Double(1 << 53)
    }

    mutating func build() -> SceneLayers {
        let s = SceneLayers()
        switch skin {
        case .glass: break
        case .mon: moon(s)
        case .tue: fire(s)
        case .wed: water(s)
        case .thu: wood(s)
        case .fri: gold(s)
        case .sat: earth(s)
        case .sun: sunrise(s)
        }
        return s
    }

    // MARK: 图层小工具

    private func shape(_ path: CGPath, fill: CGColor?, stroke: CGColor? = nil, width: CGFloat = 0, at pos: CGPoint = .zero) -> CAShapeLayer {
        let l = CAShapeLayer()
        l.path = path
        l.fillColor = fill
        l.strokeColor = stroke
        l.lineWidth = width
        l.lineCap = .round
        l.position = pos
        return l
    }

    private func group(_ pos: CGPoint = .zero, scale: CGFloat = 1, _ parent: CALayer) -> CALayer {
        let g = CALayer()
        g.position = pos
        if scale != 1 { g.transform = CATransform3DMakeScale(scale, scale, 1) }
        parent.addSublayer(g)
        return g
    }

    private func ellipse(_ cx: CGFloat, _ cy: CGFloat, _ rx: CGFloat, _ ry: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: cx - rx, y: cy - ry, width: 2 * rx, height: 2 * ry), transform: nil)
    }

    /// 径向光：中心 color，往外淡到同色透明（不经过灰色）。
    private func radial(_ cx: CGFloat, _ cy: CGFloat, _ rx: CGFloat, _ ry: CGFloat, _ color: CGColor,
                        stops: [(Double, Double)] = [(0, 1), (1, 0)]) -> CAGradientLayer {
        let g = CAGradientLayer()
        g.type = .radial
        g.startPoint = CGPoint(x: 0.5, y: 0.5)
        g.endPoint = CGPoint(x: 1, y: 1)
        g.colors = stops.map { color.copy(alpha: color.alpha * $0.1) ?? color }
        g.locations = stops.map { NSNumber(value: $0.0) }
        g.bounds = CGRect(x: 0, y: 0, width: 2 * rx, height: 2 * ry)
        g.position = CGPoint(x: cx, y: cy)
        return g
    }

    /// 用路径裁出来的线性渐变（光柱、光束、地平线）。from / to 是设计稿里渐变的起止点。
    private func gradientFill(_ path: CGPath, _ color: CGColor, from: CGPoint, to: CGPoint, alpha: CGFloat = 1) -> CALayer {
        let box = path.boundingBoxOfPath
        let g = CAGradientLayer()
        g.frame = box
        g.colors = [color.copy(alpha: color.alpha * alpha) ?? color, color.copy(alpha: 0) ?? color]
        g.startPoint = CGPoint(x: (from.x - box.minX) / box.width, y: (from.y - box.minY) / box.height)
        g.endPoint = CGPoint(x: (to.x - box.minX) / box.width, y: (to.y - box.minY) / box.height)
        let mask = CAShapeLayer()
        var t = CGAffineTransform(translationX: -box.minX, y: -box.minY)
        mask.path = path.copy(using: &t)
        g.mask = mask
        return g
    }

    // MARK: 循环动画（同 SkinLayerScene：采样成关键帧、交给系统无限循环）

    /// still = true：静态快照（复制图、离屏截图）停在动画「此刻」的位置（相位处），而不是第一帧——
    /// 用于开头在画面外的主角（林荫的小鹿、蝴蝶、燕子、蜜蜂），让静态图里也看得到它们。
    private func loop(_ layer: CALayer, _ key: String, period: Double, phase: Double = 0, samples: Int = 48,
                      still: Bool = false, _ f: (Double) -> Any) {
        let anim = CAKeyframeAnimation(keyPath: key)
        anim.values = (0...samples).map { f(Double($0) / Double(samples)) }
        anim.duration = period
        anim.repeatCount = .infinity
        anim.calculationMode = .linear
        anim.beginTime = -period * (1000 + phase)
        anim.isRemovedOnCompletion = false
        layer.add(anim, forKey: key)
        layer.setValue(still ? f(phase) : anim.values?.first, forKeyPath: key)
    }

    private func pt(_ x: Double, _ y: Double) -> NSValue { NSValue(point: CGPoint(x: x, y: y)) }
    private func swing(_ v: Double) -> Double { (1 - cos(v * 2 * .pi)) / 2 }
    /// 效果图里 animation-delay 是负秒数：换成 0…1 的相位。
    private func phase(_ delay: Double, _ period: Double) -> Double { (-delay / period).truncatingRemainder(dividingBy: 1) }

    /// 呼吸：不透明度在 1 和 0.82 之间缓慢起伏（9 秒）。
    private func breathe(_ l: CALayer, period: Double = 9, phase: Double = 0) {
        loop(l, "opacity", period: period, phase: phase) { v in 1 - 0.18 * self.swing(v) }
    }

    /// 闪烁：0.25 ↔ 0.95。
    private func twinkle(_ l: CALayer, period: Double = 4.5, phase: Double) {
        loop(l, "opacity", period: period, phase: phase) { v in 0.25 + 0.7 * self.swing(v) }
    }

    /// 往上浮的小粒子（火星、气泡）：从 (x, y) 浮到 (x+dx, y-660)，两头淡入淡出。
    private func rise(_ l: CALayer, x: Double, y: Double, dx: Double, period: Double, phase: Double) {
        loop(l, "position", period: period, phase: phase, samples: 2) { v in self.pt(x + dx * v, y - 660 * v) }
        loop(l, "opacity", period: period, phase: phase, samples: 20) { v in v < 0.1 ? v / 0.1 : (v < 0.85 ? 1 - 0.2 * (v - 0.1) / 0.75 : 0.8 * (1 - v) / 0.15) }
    }

    /// 横向匀速穿过面板（云、鱼、驼队、风滚草…）：x 从 x0 走到 x1，y 不变。
    private func cross(_ l: CALayer, y: Double, from x0: Double, to x1: Double, period: Double, phase: Double = 0) {
        loop(l, "position", period: period, phase: phase, samples: 2) { v in self.pt(x0 + (x1 - x0) * v, y) }
    }

    /// 上下轻轻起伏（主角游泳、走路）。
    private func bob(_ l: CALayer, amount: Double = 6, period: Double = 6) {
        loop(l, "transform.translation.y", period: period) { v in -amount * self.swing(v) }
    }

    /// 往下飘落、边落边转（树叶、银杏叶）。
    private mutating func fallingLeaf(_ parent: CALayer, path: CGPath, fill: CGColor, stroke: CGColor? = nil, dxRange: (Double, Double)) {
        let x0 = rnd(20, 340), dx = rnd(dxRange.0, dxRange.1), period = rnd(14, 23), ph = rnd(0, 1)
        let mover = CALayer()
        parent.addSublayer(mover)
        loop(mover, "position", period: period, phase: ph, samples: 2) { v in self.pt(x0 + dx * v, -20 + 680 * v) }
        let leaf = shape(path, fill: fill, stroke: stroke, width: stroke == nil ? 0 : 1.2)
        mover.addSublayer(leaf)
        loop(leaf, "transform", period: 6, phase: ph) { v in
            let angle = v * 2 * .pi
            let squash = 1 - 0.6 * self.swing(v)
            return NSValue(caTransform3D: CATransform3DScale(CATransform3DMakeRotation(angle, 0, 0, 1), squash, 1, 1))
        }
    }

    // MARK: 周一 · 月夜：新月 + 月晕呼吸、流星、飘过的云、远山（地面）、深色下的星点
    private mutating func moon(_ s: SceneLayers) {
        if dark {
            for _ in 0..<26 {
                let star = shape(ellipse(0, 0, rnd(0.6, 1.4), 0), fill: CGColor(gray: 1, alpha: 1))
                star.path = ellipse(0, 0, 1, 1)
                let r = rnd(0.6, 1.4)
                star.transform = CATransform3DMakeScale(r, r, 1)
                star.position = CGPoint(x: rnd(10, 370), y: rnd(10, 300))
                s.far.addSublayer(star)
                twinkle(star, phase: rnd(0, 1))
            }
        }
        let halo = radial(300, 92, 96, 96, p.gl)
        s.far.addSublayer(halo)
        breathe(halo)
        for (dur, delay, angle, len, h) in [(13.0, 0.0, 25.0, 70.0, 2.0), (19.0, -7.0, 30.0, 50.0, 1.6)] {
            let meteor = CAGradientLayer()
            meteor.colors = [p.e1.copy(alpha: 0) ?? p.e1, p.e1]
            meteor.startPoint = CGPoint(x: 0, y: 0.5); meteor.endPoint = CGPoint(x: 1, y: 0.5)
            meteor.bounds = CGRect(x: 0, y: 0, width: len, height: h)
            meteor.anchorPoint = CGPoint(x: 1, y: 0.5)
            meteor.cornerRadius = h / 2
            meteor.setAffineTransform(CGAffineTransform(rotationAngle: angle * .pi / 180))
            s.far.addSublayer(meteor)
            let ph = phase(delay, dur)
            loop(meteor, "position", period: dur, phase: ph, samples: 50) { v in
                let u = min(1, v / 0.09)
                return self.pt(40 + 180 * u, 10 + 85 * u)
            }
            loop(meteor, "opacity", period: dur, phase: ph, samples: 50) { v in v < 0.02 ? v / 0.02 : (v < 0.09 ? 1 - (v - 0.02) / 0.07 : 0) }
        }
        let moonDisc = shape(ellipse(300, 92, 34, 34), fill: p.e1)
        let cut = CAShapeLayer()
        let m = CGMutablePath()
        m.addRect(CGRect(x: 0, y: 0, width: 380, height: 640))
        m.addPath(ellipse(321, 80, 30, 30))
        cut.path = m
        cut.fillRule = .evenOdd
        moonDisc.mask = cut
        s.far.addSublayer(moonDisc)
        for (y, d, ph, sc) in [(118.0, 80.0, 0.15, 1.1), (300.0, 110.0, 0.6, 0.8), (430.0, 95.0, 0.35, 1.3)] {
            let cloud = CALayer()
            s.far.addSublayer(cloud)
            let body = CGMutablePath()
            body.addPath(ellipse(0, 0, 46, 11)); body.addPath(ellipse(-18, -8, 22, 12)); body.addPath(ellipse(14, -11, 26, 14))
            let cl = shape(body, fill: p.e2)
            cl.transform = CATransform3DMakeScale(sc, sc, 1)
            cloud.addSublayer(cl)
            cross(cloud, y: y, from: -90, to: 470, period: d, phase: ph)
        }
        s.ground.addSublayer(shape(SVGPath.path("M0 560 C 80 520,140 540,200 515 S 320 520,380 540 L380 640 L0 640Z"), fill: p.s2))
        s.ground.addSublayer(shape(SVGPath.path("M0 602 C 70 576,150 592,222 570 S 330 586,380 576 L380 640 L0 640Z"), fill: p.s1))
    }

    // MARK: 周二 · 篝火（近景，贴着表盘下方）：火苗跳动、火星上飘、火边打盹的小猫、火光呼吸
    private mutating func fire(_ s: SceneLayers) {
        let fy = 284.0
        let glow = radial(190, 280, 250, 280, p.gl)
        s.near.addSublayer(glow)
        breathe(glow)
        let flamePath = SVGPath.path("M0 0 C -24 -8 -30 -40 -8 -74 C -9 -52 6 -46 3 -66 C 22 -42 28 -12 0 0Z")
        for (x, sc, dur, delay, inner) in [(160.0, 1.0, 1.6, 0.0, false), (190, 1.2, 1.3, -0.4, false), (220, 0.95, 1.8, -0.8, false),
                                           (174, 0.8, 1.1, -0.2, true), (204, 1.0, 1.4, -0.6, true)] {
            let g = group(CGPoint(x: x, y: fy), scale: sc, s.near)
            let f = shape(flamePath, fill: inner ? p.e2 : p.e1)
            g.addSublayer(f)
            loop(f, "transform", period: dur, phase: phase(delay, dur), samples: 24) { v in
                // 0 → 30% 拉高变窄 → 60% 压低变宽 → 回到原样（以火苗底部为原点）
                let sx: Double, sy: Double
                if v < 0.3 { let u = v / 0.3; sx = 1 - 0.06 * u; sy = 1 + 0.12 * u }
                else if v < 0.6 { let u = (v - 0.3) / 0.3; sx = 0.94 + 0.11 * u; sy = 1.12 - 0.22 * u }
                else { let u = (v - 0.6) / 0.4; sx = 1.05 - 0.05 * u; sy = 0.9 + 0.1 * u }
                return NSValue(caTransform3D: CATransform3DMakeScale(sx, sy, 1))
            }
        }
        let logs = CALayer()
        logs.opacity = 0.55
        for angle in [-8.0, 8.0] {
            let log = shape(CGPath(roundedRect: CGRect(x: -55, y: -6, width: 110, height: 12), cornerWidth: 6, cornerHeight: 6, transform: nil),
                            fill: p.s1, at: CGPoint(x: 190, y: fy - 4))
            log.setAffineTransform(CGAffineTransform(rotationAngle: angle * .pi / 180))
            logs.addSublayer(log)
        }
        s.near.addSublayer(logs)
        for _ in 0..<16 {
            let r = rnd(1, 2.2)
            let ember = shape(ellipse(0, 0, r, r), fill: p.e2)
            s.near.addSublayer(ember)
            rise(ember, x: rnd(140, 240), y: fy - 30, dx: rnd(-70, 70), period: rnd(6, 11), phase: rnd(0, 1))
        }
        // 小猫：蜷成一团，身子随呼吸微微起伏（以底部为原点）
        let cat = group(CGPoint(x: 70, y: fy + 6), s.near)
        cat.opacity = 0.8
        let catBody = CGMutablePath()
        catBody.addPath(ellipse(0, 0, 26, 13)); catBody.addPath(ellipse(-22, -6, 10, 10))
        catBody.addPath(SVGPath.path("M-30 -12 L-28 -22 L-22 -14Z M-18 -14 L-14 -22 L-12 -12Z"))
        let purr = CALayer()
        purr.anchorPoint = CGPoint(x: 0.5, y: 1)
        cat.addSublayer(purr)
        purr.addSublayer(shape(catBody, fill: p.s1))
        purr.addSublayer(shape(SVGPath.path("M22 4 C 34 2 36 -10 28 -14"), fill: nil, stroke: p.s1, width: 5))
        loop(purr, "transform", period: 3.2) { v in
            let u = self.swing(v)
            return NSValue(caTransform3D: CATransform3DMakeScale(1 + 0.03 * u, 1 + 0.08 * u, 1))
        }
    }

    // MARK: 周三 · 海底：鲸鱼慢慢游过、小鱼、气泡、淡淡的静止光柱；地面是三层波浪和海草
    private mutating func water(_ s: SceneLayers) {
        for (x, w) in [(40.0, 34.0), (150, 24), (250, 40)] {
            let ray = SVGPath.path("M\(x) -10 L\(x + w) -10 L\(x + w + 80) 470 L\(x + 40) 470Z")
            s.far.addSublayer(gradientFill(ray, p.e1, from: CGPoint(x: x, y: -10), to: CGPoint(x: x, y: 470), alpha: 0.45))
        }
        // 鲸鱼：一趟一趟从画面外游进、沿缓弯曲线斜穿面板、再游出（不在画面里绕圈或转身）。
        // 远处一头小而淡的鲸独自慢慢经过；近处母鲸带着小鲸（在身后侧下方，晚 1.6 秒跟着转弯）。
        // 母鲸 240 秒 3 趟、远处 300 秒 2 趟，错开后约 20 分钟才完全重复。第 0 秒（静态快照）母鲸和小鲸在面板中间。
        let mother = WhaleTrack.mother, far = WhaleTrack.far
        addWhale(s.far, far, size: 0.45, opacity: 0.5, beat: 4.0)
        addWhale(s.far, mother, size: 0.95, opacity: 0.88, beat: 3.0)
        addWhale(s.far, mother, size: 0.42, opacity: 0.88, beat: 1.9, lag: 1.6, offset: CGPoint(x: 14, y: 54))
        // 鱼群：8 条小鱼成队，约 9 秒沿一条缓 S 形快速游过整块面板，每 22 秒来一次；每条鱼各自摆尾。
        let fishBody = CGMutablePath()
        fishBody.addPath(ellipse(0, 0, 11, 5)); fishBody.addPath(SVGPath.path("M-9 0 L-17 -6 L-17 6Z"))
        let school = CALayer()
        s.far.addSublayer(school)
        loop(school, "position", period: 22, phase: phase(-3, 22), samples: 60) { v in
            guard v < 0.4 else { return self.pt(470, 190) }
            let u = self.swing(v / 0.4 / 2)          // 缓入缓出的 0…1
            let a = 1 - u
            return self.pt(a * a * -90 + 2 * u * a * 190 + u * u * 470, a * a * 300 + 2 * u * a * 255 + u * u * 190)
        }
        for (i, (dx, dy, sc)) in [(0.0, 0.0, 0.9), (-22, -12, 0.75), (-24, 14, 0.8), (-46, -2, 0.7), (-44, 24, 0.65),
                                  (-48, -24, 0.7), (-70, 10, 0.6), (-68, -14, 0.6)].enumerated() {
            let slot = group(CGPoint(x: dx, y: dy), scale: sc, school)
            let f = shape(fishBody, fill: p.e2)
            slot.addSublayer(f)
            loop(f, "transform.rotation.z", period: 0.8, phase: Double(i) * 0.13 / 0.8) { v in (-9 + 18 * self.swing(v)) * .pi / 180 }
        }
        // 一条小鱼反向快速窜过（约 6 秒），每 17 秒一次
        let dart = CALayer()
        s.far.addSublayer(dart)
        loop(dart, "position", period: 17, phase: phase(-2, 17), samples: 60) { v in
            if v < 0.55 { return self.pt(420, 420) }
            if v > 0.9 { return self.pt(-40, 380) }
            let u = (v - 0.55) / 0.35
            return self.pt(420 - 460 * u, 420 - 40 * u)
        }
        let dartFish = shape(fishBody, fill: p.e2)
        dartFish.transform = CATransform3DMakeScale(-1, 1, 1)
        dart.addSublayer(dartFish)
        loop(dart, "transform.rotation.z", period: 0.6) { v in (-8 + 16 * self.swing(v)) * .pi / 180 }
        for _ in 0..<20 {
            let r = rnd(1.4, 3.6)
            let b = shape(ellipse(0, 0, r, r), fill: nil, stroke: p.e1, width: 1)
            s.far.addSublayer(b)
            rise(b, x: rnd(10, 370), y: 640, dx: rnd(-14, 14), period: rnd(9, 17), phase: rnd(0, 1))
        }
        for (y, amp, d, near) in [(520.0, 9.0, 26.0, false), (560, 8, 18, false), (596, 7, 12, true)] {
            let wave = shape(Self.wavePath(y: y, amp: amp, lambda: 190), fill: near ? p.s1 : p.s2)
            s.ground.addSublayer(wave)
            loop(wave, "transform.translation.x", period: d, samples: 2) { v in -380 * v }
        }
        let weed = SVGPath.path("M0 0 C -9 -30 9 -60 0 -90 C -7 -112 5 -132 0 -152")
        for (x, sc, d, delay) in [(28.0, 1.0, 5.0, 0.0), (44, 0.75, 6, -2), (336, 0.9, 5.5, -1), (352, 0.65, 4.6, -3)] {
            let g = group(CGPoint(x: x, y: 640), scale: sc, s.ground)
            let w = shape(weed, fill: nil, stroke: p.s1, width: 6)
            g.addSublayer(w)
            loop(w, "transform.rotation.z", period: d, phase: phase(delay, d)) { v in (-6 + 12 * self.swing(v)) * .pi / 180 }
        }
    }

    /// 一头鲸（在原来的单色剪影上迭代：身体更长更顺、尾柄收细、小背鳍、长胸鳍、后掠的尾鳍、嘴线、喉部褶纹、眼睛），设计稿约 175×60、头朝左。
    /// 图层：位置（沿轨道）→ 身体角度（抬头低头 + 随摆尾轻微俯仰）→ 朝向（往右游时左右镜像）→ 画稿；尾鳍绕根部摆动。
    private func addWhale(_ parent: CALayer, _ track: WhaleTrack, size: Double, opacity: Double, beat: Double,
                          lag: Double = 0, offset: CGPoint = .zero) {
        let samples = Int(track.period * 4)          // 每 0.25 秒一帧：摆尾带来的冲滑也采得到
        let frames = (0...samples).map { track.frame(track.period * Double($0) / Double(samples), lag: lag, offset: offset) }
        let mover = CALayer()
        parent.addSublayer(mover)
        loop(mover, "position", period: track.period, samples: samples) { v in
            NSValue(point: frames[Int((v * Double(samples)).rounded())].point)
        }
        let pitch = CALayer()
        mover.addSublayer(pitch)
        loop(pitch, "transform.rotation.z", period: track.period, samples: samples) { v in
            frames[Int((v * Double(samples)).rounded())].angle
        }
        let face = CALayer()
        pitch.addSublayer(face)
        loop(face, "transform.scale.x", period: track.period, samples: samples) { v in
            frames[Int((v * Double(samples)).rounded())].facing
        }
        let body = group(.zero, scale: CGFloat(size), face)
        // 场景元素色 e2 不透明地画，整头再按 e2 的透明度统一降下去（叠在一起的地方不会透出接缝）
        body.opacity = Float(opacity * Double(p.e2.alpha) * 1.2)
        body.allowsGroupOpacity = true
        let fig = CALayer()
        fig.position = CGPoint(x: -75, y: -24)
        body.addSublayer(fig)
        let skin = p.e2.copy(alpha: 1) ?? p.e2
        // 浅色时 s1 和身体同色调太接近，细节看不见，换深一档
        let line = dark ? (p.s1.copy(alpha: 1) ?? p.s1) : CGColor(srgbRed: 8 / 255, green: 70 / 255, blue: 86 / 255, alpha: 1)
        fig.addSublayer(shape(SVGPath.path("M42 35 C 48 47 62 57 80 61 C 74 53 62 43 54 37Z"), fill: skin))       // 长胸鳍
        fig.addSublayer(shape(SVGPath.path(
            "M0 24 C 1 13 12 6 30 5 C 58 3 86 6 106 12 C 110 9 114 6 118 5 C 118 9 119 12 122 14 "    // 头背 + 小背鳍
            + "C 132 18 140 21 149 22 L 149 27 C 140 29 128 32 112 36 C 88 42 56 44 34 41 C 15 38 3 33 0 24Z"  // 收细的尾柄、腹部
        ), fill: skin))
        let tail = CALayer()
        tail.position = CGPoint(x: 148, y: 24.5)
        fig.addSublayer(tail)
        tail.addSublayer(shape(SVGPath.path("M-3 -3 C 5 -6 14 -11 24 -12 C 20 -7 16 -3 12 0 C 17 2 22 6 26 10 C 15 9 6 5 -3 3Z"), fill: skin))
        loop(tail, "transform.rotation.z", period: beat) { v in (-10 + 20 * self.swing(v)) * .pi / 180 }   // 尾鳍上下拍水
        fig.addSublayer(shape(SVGPath.path("M2 25 C 12 28 24 29 38 27"), fill: nil, stroke: line, width: 1.3))         // 嘴线
        fig.addSublayer(shape(SVGPath.path("M8 31 C 22 34 38 35 56 34 M14 35 C 28 38 42 38 58 37"), fill: nil, stroke: line, width: 0.9))  // 喉部褶纹
        fig.addSublayer(shape(ellipse(30, 20, 1.8, 1.8), fill: line))
    }

    static func wavePath(y: Double, amp: Double, lambda: Double, width: Double = 760, bottom: Double = 640) -> CGPath {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 0, y: bottom))
        var x = 0.0
        while x <= width {
            p.addLine(to: CGPoint(x: x, y: y + amp * sin(2 * .pi * x / lambda)))
            x += 8
        }
        p.addLine(to: CGPoint(x: width, y: bottom))
        p.closeSubpath()
        return p
    }

    // MARK: 周四 · 树林：静止的淡阳光、落叶、深色下的萤火虫；地面是两排松树、青草、走过的小鹿
    private mutating func wood(_ s: SceneLayers) {
        s.far.addSublayer(gradientFill(SVGPath.path("M-20 -10 L80 -10 L300 520 L200 520Z"), p.e2, from: CGPoint(x: -20, y: -10), to: CGPoint(x: 300, y: 520), alpha: 0.5))
        let leaf = SVGPath.path("M0 -7 C 7 -6 8 1 0 9 C -8 1 -7 -6 0 -7Z")
        for _ in 0..<4 { fallingLeaf(s.far, path: leaf, fill: p.e1, dxRange: (40, 90)) }
        // 2026-11-05 林荫 v2：蝴蝶在表盘一带绕飞、燕子群偶尔从高处飞过、小蜜蜂飞一段停一下（效果图 tokei-redesign-林荫飞虫-v2.html）
        woodButterflies(s.far)
        woodSwallows(s.far)
        woodBees(s.far)
        let pine = SVGPath.path("M0 -60 L16 -30 L8 -30 L20 -12 L10 -12 L24 4 L-24 4 L-10 -12 L-20 -12 L-8 -30 L-16 -30Z")
        let trunk = CGPath(rect: CGRect(x: -2, y: -4, width: 4, height: 10), transform: nil)
        var x = -10.0
        while x < 400 {
            let g = group(CGPoint(x: x, y: 590 + rnd(-8, 6)), scale: rnd(0.8, 1.1), s.ground)
            g.addSublayer(shape(trunk, fill: p.s2)); g.addSublayer(shape(pine, fill: p.s2))
            x += 34
        }
        walkingDeer(s.ground)
        for nx in [6.0, 58, 320, 370] {
            let g = group(CGPoint(x: nx, y: 624 + rnd(-4, 4)), scale: rnd(1.2, 1.7), s.ground)
            g.addSublayer(shape(trunk, fill: p.s1)); g.addSublayer(shape(pine, fill: p.s1))
        }
        for gi in 0..<3 {
            let blades = CGMutablePath()
            var bx = Double(gi * 2)
            while bx < 384 {
                let h = rnd(8, 20)
                blades.move(to: CGPoint(x: bx, y: 641)); blades.addLine(to: CGPoint(x: bx + 2.5, y: 641 - h)); blades.addLine(to: CGPoint(x: bx + 5, y: 641)); blades.closeSubpath()
                bx += 6
            }
            let g = shape(blades, fill: p.s1)
            g.bounds = CGRect(x: 0, y: 600, width: 384, height: 41)
            g.anchorPoint = CGPoint(x: 0.5, y: 1)
            g.position = CGPoint(x: 192, y: 641)
            s.ground.addSublayer(g)
            loop(g, "transform", period: 3.6 + Double(gi), phase: Double(gi) / (3.6 + Double(gi))) { v in
                var t = CATransform3DIdentity
                t.m21 = CGFloat(tan((-4 + 8 * self.swing(v)) * .pi / 180))
                return NSValue(caTransform3D: t)
            }
        }
    }

    /// 关键帧路线：pts 是 (时刻 0…1, x, y)，每段缓入缓出（同效果图 CSS ease-in-out 的分段）。
    private func waypoint(_ v: Double, _ pts: [(Double, Double, Double)]) -> NSValue {
        var i = 0
        while i < pts.count - 2 && v > pts[i + 1].0 { i += 1 }
        let a = pts[i], b = pts[i + 1]
        let u = max(0, min(1, (v - a.0) / max(b.0 - a.0, 1e-6)))
        let e = u * u * (3 - 2 * u)
        return pt(a.1 + (b.1 - a.1) * e, a.2 + (b.2 - a.2) * e)
    }

    private func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) -> CGColor {
        CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
    }

    /// 小鹿：头朝右、往右走（70 秒一趟）；四条腿绕髋部前后摆，对角腿同步，1.1 秒一步；身体随步子轻颠、头轻点。
    private func walkingDeer(_ parent: CALayer) {
        // 各部件分开画（腿、头要单独动）：用不透明的颜色、透明度放在整只鹿上，叠在一起的地方才不会发深
        let ink = p.s1.copy(alpha: 1) ?? p.s1
        let deer = CALayer()
        deer.opacity = Float(0.9 * p.s1.alpha)
        deer.allowsGroupOpacity = true
        parent.addSublayer(deer)
        loop(deer, "position", period: 70, phase: phase(-30, 70), samples: 2, still: true) { v in self.pt(-60 + 500 * v, 612) }
        let step = CALayer()
        deer.addSublayer(step)
        loop(step, "transform.translation.y", period: 1.1) { v in -1.5 * (1 - cos(4 * .pi * v)) / 2 }
        let legPath = CGPath(roundedRect: CGRect(x: -1.5, y: 0, width: 3, height: 22), cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
        for (lx, ph) in [(-16.0, 0.0), (-8, 0.5), (8, 0.5), (14, 0.0)] {
            let leg = shape(legPath, fill: ink, at: CGPoint(x: lx + 1.5, y: -22))
            step.addSublayer(leg)
            loop(leg, "transform.rotation.z", period: 1.1, phase: ph, still: true) { v in (18 - 36 * self.swing(v)) * .pi / 180 }
        }
        let body = CGMutablePath()
        body.addPath(ellipse(0, -26, 20, 9)); body.addPath(SVGPath.path("M-20 -30 L-26 -34 L-22 -27Z"))
        step.addSublayer(shape(body, fill: ink))
        // 头和脖子绕脖根（14, -28）轻点
        let head = CALayer()
        head.position = CGPoint(x: 14, y: -28)
        step.addSublayer(head)
        var toNeck = CGAffineTransform(translationX: -14, y: 28)
        let headPath = CGMutablePath()
        headPath.addPath(SVGPath.path("M14 -30 L22 -46 L27 -45 L22 -28Z")); headPath.addPath(ellipse(27, -48, 7, 4))
        head.addSublayer(shape(headPath.copy(using: &toNeck) ?? headPath, fill: ink))
        let antlers = SVGPath.path("M24 -52 L22 -62 M22 -58 L18 -62 M26 -52 L30 -62 M29 -58 L34 -61")
        head.addSublayer(shape(antlers.copy(using: &toNeck) ?? antlers, fill: nil, stroke: ink, width: 1.6))
        loop(head, "transform.rotation.z", period: 1.1) { v in 4 * self.swing(v) * .pi / 180 }
    }

    /// 蝴蝶：2 只沿各自路线慢慢绕飞（34 / 42 秒一圈），边飞边上下飘，翅膀 0.32 秒一开一合。
    private func woodButterflies(_ parent: CALayer) {
        let colors: [(CGColor, CGColor)] = dark
            ? [(rgba(214, 246, 226, 0.85), rgba(236, 252, 242, 0.85)), (rgba(236, 232, 255, 0.8), rgba(248, 246, 255, 0.8))]
            : [(rgba(250, 214, 96, 0.95), rgba(255, 236, 170, 0.95)), (rgba(255, 206, 220, 0.95), rgba(255, 236, 242, 0.95))]
        let bodyColor = dark ? rgba(20, 40, 32, 0.8) : rgba(60, 70, 50, 0.8)
        let routes: [(Double, Double, Double, [(Double, Double, Double)])] = [
            (34, -4, 1.6, [(0, -30, 330), (0.2, 80, 220), (0.4, 200, 280), (0.6, 300, 170), (0.8, 360, 300), (1, 420, 240)]),
            (42, -18, 1.3, [(0, 410, 420), (0.25, 290, 330), (0.5, 160, 400), (0.75, 60, 300), (1, -30, 360)]),
        ]
        let upper = SVGPath.path("M0 0 C -4 -12 -14 -14 -14 -6 C -14 0 -6 2 0 0Z")
        let lower = SVGPath.path("M0 0 C -3 6 -10 10 -11 5 C -11 2 -5 1 0 0Z")
        var mirror = CGAffineTransform(scaleX: -1, y: 1)
        for (i, (period, delay, size, pts)) in routes.enumerated() {
            let mover = CALayer()
            parent.addSublayer(mover)
            loop(mover, "position", period: period, phase: phase(delay, period), samples: 120, still: true) { v in self.waypoint(v, pts) }
            let flut = CALayer()
            mover.addSublayer(flut)
            loop(flut, "transform", period: 2.6, phase: Double(i) * 0.7 / 2.6) { v in
                let w = self.swing(v)
                let t = CATransform3DRotate(CATransform3DMakeTranslation(0, -10 * w, 0), (-6 + 12 * w) * .pi / 180, 0, 0, 1)
                return NSValue(caTransform3D: CATransform3DScale(t, size, size, 1))
            }
            for side in [false, true] {
                let wing = CALayer()
                flut.addSublayer(wing)
                let up = side ? (upper.copy(using: &mirror) ?? upper) : upper
                let lo = side ? (lower.copy(using: &mirror) ?? lower) : lower
                wing.addSublayer(shape(up, fill: colors[i].0))
                wing.addSublayer(shape(lo, fill: colors[i].1))
                loop(wing, "transform.scale.x", period: 0.32) { v in 1 - 0.82 * self.swing(v) }
            }
            flut.addSublayer(shape(ellipse(0, 0, 1.4, 5.5), fill: bodyColor))
            flut.addSublayer(shape(SVGPath.path("M0 -5 L-3 -10 M0 -5 L3 -10"), fill: nil, stroke: bodyColor, width: 0.7))
        }
    }

    /// 燕子群：4 只侧面燕子（头朝右）约 10 秒从左到右飞过高处，每 28 秒一次；翅膀绕肩膀扇，身体轻轻起伏。
    private func woodSwallows(_ parent: CALayer) {
        let color = dark ? rgba(220, 240, 228, 0.5) : rgba(40, 80, 56, 0.55)
        let flock = CALayer()
        parent.addSublayer(flock)
        loop(flock, "position", period: 28, phase: phase(-5, 28), samples: 80, still: true) { v in
            guard v < 0.36 else { return self.pt(470, 58) }
            let u = v / 0.36
            let e = u * u * (3 - 2 * u) * 0.35 + u * 0.65
            return self.pt(-90 + 560 * e, 96 - 38 * e)
        }
        // 翅膀路径以肩膀（2, -1）为原点，绕它转
        var toShoulder = CGAffineTransform(translationX: -2, y: 1)
        let wingRaw = SVGPath.path("M3 -2.5 C 0 -7 -5 -11 -14 -13.5 C -9 -8.5 -5.5 -4.5 -2 -0.5Z")
        let wing = wingRaw.copy(using: &toShoulder) ?? wingRaw
        let body = CGMutablePath()
        body.addPath(SVGPath.path("M-10 0 C -6 -4 4 -5 9 -3.5 C 12 -2.5 13 -0.5 12 1 C 8 3 -4 3 -10 0Z"))
        body.addPath(ellipse(10.5, -2.2, 3.1, 3.1))
        body.addPath(SVGPath.path("M13 -3 L17 -1.8 L13 -0.6Z"))
        body.addPath(SVGPath.path("M-9 -0.6 L-21 -5 L-15.5 0 L-21 5 L-9 1.2Z"))
        func flap(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
            let u = v < 0.45 ? v / 0.45 : (1 - v) / 0.55
            return (lo + (hi - lo) * (u * u * (3 - 2 * u))) * .pi / 180
        }
        for (i, (dx, dy, sc)) in [(0.0, 0.0, 1.0), (-34, -16, 0.85), (-30, 18, 0.9), (-66, 4, 0.75)].enumerated() {
            let slot = group(CGPoint(x: dx, y: dy), scale: sc, flock)
            let bound = CALayer()
            slot.addSublayer(bound)
            loop(bound, "transform.translation.y", period: 1.5, phase: Double(i) * 0.37 / 1.5) { v in -5 * self.swing(v) }
            let far = shape(wing, fill: color.copy(alpha: color.alpha * 0.55) ?? color, at: CGPoint(x: 2, y: -1))
            bound.addSublayer(far)
            loop(far, "transform.rotation.z", period: 0.36, phase: Double(i) * 0.11 / 0.36) { v in flap(v, -4, 48) }
            bound.addSublayer(shape(body, fill: color))
            let near = shape(wing, fill: color, at: CGPoint(x: 2, y: -1))
            bound.addSublayer(near)
            loop(near, "transform.rotation.z", period: 0.36, phase: Double(i) * 0.11 / 0.36) { v in flap(v, -12, 62) }
        }
    }

    /// 小蜜蜂：2 只飞一段、悬停一下、再换方向窜过去（18 / 22 秒一趟），翅膀快速振动。
    private func woodBees(_ parent: CALayer) {
        let bee = dark ? rgba(240, 206, 110, 0.95) : rgba(246, 196, 62, 1)
        let stripe = dark ? rgba(30, 36, 28, 0.9) : rgba(52, 44, 30, 0.9)
        let wingC = dark ? rgba(255, 255, 255, 0.55) : rgba(255, 255, 255, 0.75)
        let routes: [(Double, Double, Double, Bool, [(Double, Double, Double)])] = [
            (18, -3, 1.5, false, [(0, -20, 260), (0.14, 90, 230), (0.22, 96, 226), (0.36, 170, 300), (0.44, 174, 296),
                                  (0.6, 290, 240), (0.68, 294, 244), (0.84, 340, 330), (1, 420, 290)]),
            (22, -11, 1.25, true, [(0, 410, 440), (0.18, 300, 470), (0.26, 296, 466), (0.46, 180, 410), (0.54, 176, 414),
                                   (0.76, 70, 470), (1, -30, 430)]),
        ]
        for (i, (period, delay, size, flip, pts)) in routes.enumerated() {
            let mover = CALayer()
            parent.addSublayer(mover)
            loop(mover, "position", period: period, phase: phase(delay, period), samples: 120, still: true) { v in self.waypoint(v, pts) }
            let hover = CALayer()
            hover.transform = CATransform3DMakeScale(flip ? -size : size, size, 1)
            mover.addSublayer(hover)
            loop(hover, "sublayerTransform.translation.y", period: 0.7, phase: Double(i) * 0.4 / 0.7) { v in -3 * self.swing(v) }
            let wings = CALayer()
            wings.position = CGPoint(x: 0, y: -2.6)
            hover.addSublayer(wings)
            let wp = CGMutablePath()
            wp.addPath(ellipse(-1, -2.4, 4, 2.6)); wp.addPath(ellipse(2, -2.4, 3.6, 2.4))
            wings.addSublayer(shape(wp, fill: wingC))
            loop(wings, "transform.scale.y", period: 0.1) { v in 1 - 0.5 * self.swing(v) }
            loop(wings, "opacity", period: 0.1) { v in 1 - 0.6 * self.swing(v) }
            hover.addSublayer(shape(ellipse(0, 0, 6, 4), fill: bee))
            hover.addSublayer(shape(SVGPath.path("M-2 -3.6 L-2 3.6 M1 -3.9 L1 3.9"), fill: nil, stroke: stripe, width: 1.6))
            hover.addSublayer(shape(ellipse(5.5, -0.5, 2.2, 2.2), fill: stripe))
        }
    }

    // MARK: 周五 · 银杏：顶部暖金光、流动的金色缎带、金色锦鲤、飘落的银杏叶、金粉
    private mutating func gold(_ s: SceneLayers) {
        let top = radial(190, 0, 230, 230, p.gl)
        s.far.addSublayer(top)
        breathe(top)
        for (y, amp, d, w, o) in [(470.0, 22.0, 40.0, 26.0, 0.7), (520, 18, 30, 18, 1.0), (575, 14, 52, 34, 0.55)] {
            let path = CGMutablePath()
            var x = 0.0
            path.move(to: CGPoint(x: 0, y: y))
            while x <= 760 { path.addLine(to: CGPoint(x: x, y: y + amp * sin(2 * .pi * x / 380))); x += 8 }
            let r = shape(path, fill: nil, stroke: p.e1.copy(alpha: p.e1.alpha * o) ?? p.e1, width: w)
            s.far.addSublayer(r)
            loop(r, "transform.translation.x", period: d, samples: 2) { v in -380 * v }
        }
        for (big, period, delay) in [(true, 50.0, 0.0), (false, 64, -30)] {
            let koi = CALayer()
            koi.opacity = big ? 1 : 0.7
            s.far.addSublayer(koi)
            let dy = big ? 0.0 : 60
            loop(koi, "position", period: period, phase: phase(delay, period)) { v in
                let a = v < 0.5 ? v / 0.5 : (v - 0.5) / 0.5
                return v < 0.5 ? self.pt(-60 + 250 * a, 430 - 30 * a + dy) : self.pt(190 + 250 * a, 400 + 45 * a + dy)
            }
            loop(koi, "transform.rotation.z", period: period, phase: phase(delay, period)) { v in
                (v < 0.5 ? 4 - 9 * (v / 0.5) : -5 + 9 * ((v - 0.5) / 0.5)) * .pi / 180
            }
            let kb = CALayer()
            koi.addSublayer(kb)
            bob(kb)
            let body = CGMutablePath()
            if big {
                body.addPath(SVGPath.path("M0 0 C 10 -12 34 -12 46 -2 C 50 2 50 4 46 6 C 34 14 10 12 0 0Z"))
                body.addPath(SVGPath.path("M2 0 L-14 -12 L-10 0 L-14 12Z"))
                body.addPath(SVGPath.path("M24 -9 C 28 -18 36 -18 38 -12Z M24 9 C 28 16 34 16 36 11Z"))
            } else {
                body.addPath(SVGPath.path("M0 0 C 8 -9 26 -9 35 -2 C 38 1 38 3 35 5 C 26 11 8 9 0 0Z"))
                body.addPath(SVGPath.path("M2 0 L-11 -9 L-8 0 L-11 9Z"))
            }
            kb.addSublayer(shape(body, fill: p.e2))
        }
        let ginkgo = SVGPath.path("M0 6 L0 0 M0 0 C -12 -4 -14 -14 -9 -18 C -4 -14 4 -14 9 -18 C 14 -14 12 -4 0 0Z")
        for _ in 0..<7 { fallingLeaf(s.far, path: ginkgo, fill: p.e2, stroke: p.e2, dxRange: (-60, 60)) }
        for _ in 0..<22 {
            let r = rnd(0.7, 1.5)
            let d = shape(ellipse(0, 0, r, r), fill: p.e2, at: CGPoint(x: rnd(10, 370), y: rnd(30, 620)))
            s.far.addSublayer(d)
            twinkle(d, phase: rnd(0, 1))
        }
    }

    // MARK: 周六 · 驼队：右上沙漠太阳、远处沙丘和驼队、细沙；地面是前景沙丘和风滚草
    private mutating func earth(_ s: SceneLayers) {
        let sun = radial(296, 132, 100, 100, p.e2, stops: [(0, 1), (0.45, 0.5), (1, 0)])
        s.far.addSublayer(sun)
        breathe(sun)
        s.far.addSublayer(shape(SVGPath.path("M0 520 C 70 495,120 470,200 488 S 330 515,380 500 L380 640 L0 640Z"), fill: p.s2))
        let camel = SVGPath.path("M0 0 L1 -9 C 1 -14 5 -16 8 -14 C 10 -21 15 -21 17 -15 C 19 -19 23 -19 24 -13 L26 -12 L30 -20 L33 -21 L34 -18 L31 -16 L28 -7 L27 0 L25.5 0 L25.5 -6 L22 -6 L22 0 L20.5 0 L20.5 -6 L6 -6 L6 0 L4.5 0 L4.5 -6 L2.5 -6 L2.5 0Z")
        let caravan = CALayer()
        s.far.addSublayer(caravan)
        loop(caravan, "position", period: 90, phase: phase(-45, 90), samples: 2) { v in self.pt(420 - 560 * v, 486) }
        for (cx, cy) in [(0.0, 0.0), (40, 2), (78, 1)] {
            let c = shape(camel, fill: p.e1, at: CGPoint(x: cx, y: cy))
            c.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1))
            caravan.addSublayer(c)
        }
        for _ in 0..<14 {
            let streak = shape(CGPath(rect: CGRect(x: 0, y: 0, width: rnd(16, 40), height: 1), transform: nil), fill: p.e2)
            s.far.addSublayer(streak)
            let y = rnd(300, 600), period = rnd(5, 9), ph = rnd(0, 1)
            loop(streak, "position", period: period, phase: ph, samples: 2) { v in self.pt(-50 + 480 * v, y) }
            loop(streak, "opacity", period: period, phase: ph, samples: 20) { v in v < 0.2 ? v / 0.2 * 0.9 : 0.9 * (1 - v) / 0.8 }
        }
        let mid = shape(SVGPath.path("M0 575 C 90 545,170 560,240 548 S 340 540,380 556 L380 640 L0 640Z"), fill: p.s1)
        mid.opacity = 0.8
        s.ground.addSublayer(mid)
        s.ground.addSublayer(shape(SVGPath.path("M0 615 C 80 596,160 610,250 596 S 350 600,380 606 L380 640 L0 640Z"), fill: p.s1))
        let tumble = CALayer()
        s.ground.addSublayer(tumble)
        loop(tumble, "position", period: 26, phase: phase(-11, 26), samples: 2) { v in self.pt(-30 + 450 * v, 602) }
        let weed = CGMutablePath()
        weed.addPath(ellipse(0, 0, 11, 11))
        weed.addPath(SVGPath.path("M-10 -3 C -2 -10 6 -6 10 2 M-8 6 C -2 0 4 2 9 -5 M-4 -10 C 0 -2 -2 6 2 10"))
        let roll = shape(weed, fill: nil, stroke: p.e1, width: 1.3)
        tumble.addSublayer(roll)
        loop(roll, "transform.rotation.z", period: 3, samples: 2) { v in v * 2 * .pi }
    }

    // MARK: 周日 · 日出：面板顶部中间一轮朝阳（升起又回落、淡光芒慢转）、薄云、热气球、飞鸟；地面是地平线山丘
    private mutating func sunrise(_ s: SceneLayers) {
        let cx = 190.0, cy = 18.0
        let rays = CAShapeLayer()
        let rp = CGMutablePath()
        for a in stride(from: 0.0, to: 360, by: 18) {
            let a0 = (a - 3) * .pi / 180, a1 = (a + 3) * .pi / 180
            rp.move(to: .zero)
            rp.addLine(to: CGPoint(x: 200 * cos(a0), y: 200 * sin(a0)))
            rp.addLine(to: CGPoint(x: 200 * cos(a1), y: 200 * sin(a1)))
            rp.closeSubpath()
        }
        rays.path = rp
        rays.fillColor = p.e2
        rays.position = CGPoint(x: cx, y: cy)
        let fade = CAGradientLayer()
        fade.type = .radial
        fade.colors = [CGColor(gray: 0, alpha: 1), CGColor(gray: 0, alpha: 1), CGColor(gray: 0, alpha: 0)]
        fade.locations = [0, 0.3, 1]
        fade.startPoint = CGPoint(x: 0.5, y: 0.5); fade.endPoint = CGPoint(x: 1, y: 1)
        fade.frame = CGRect(x: -200, y: -200, width: 400, height: 400)
        rays.mask = fade
        s.far.addSublayer(rays)
        loop(rays, "transform.rotation.z", period: 160, samples: 2) { v in v * 2 * .pi }
        let core = radial(cx, cy, 92, 92, p.e1, stops: [(0, 0.45), (0.5, 0.45), (1, 0)])
        s.far.addSublayer(core)
        loop(core, "transform.translation.y", period: 24) { v in 24 - 36 * self.swing(v) }
        for (y, d, w, ph) in [(118.0, 90.0, 120.0, 0.2), (300, 120, 80, 0.7), (150, 100, 150, 0.45)] {
            let cloud = shape(CGPath(roundedRect: CGRect(x: -60, y: 0, width: w, height: 6), cornerWidth: 3, cornerHeight: 3, transform: nil), fill: p.e2)
            s.far.addSublayer(cloud)
            cross(cloud, y: y, from: -90, to: 470, period: d, phase: ph)
        }
        // 热气球：110 秒从右侧中部升到顶上
        let balloon = CALayer()
        s.far.addSublayer(balloon)
        loop(balloon, "position", period: 110, phase: phase(-40, 110), samples: 2) { v in self.pt(330 - 40 * v, 330 - 390 * v) }
        let bb = CALayer()
        balloon.addSublayer(bb)
        bob(bb)
        let envelope = shape(SVGPath.path("M0 -26 C 18 -26 24 -10 18 4 C 14 12 6 18 4 22 L-4 22 C -6 18 -14 12 -18 4 C -24 -10 -18 -26 0 -26Z"), fill: p.e1)
        envelope.opacity = 0.75
        bb.addSublayer(envelope)
        bb.addSublayer(shape(SVGPath.path("M-4 22 L-4 28 M4 22 L4 28"), fill: nil, stroke: p.s1, width: 0.8))
        bb.addSublayer(shape(CGPath(roundedRect: CGRect(x: -5, y: 28, width: 10, height: 6), cornerWidth: 1, cornerHeight: 1, transform: nil), fill: p.s1))
        // 一小群鸟：45 秒飞过，翅膀一扇一扇
        let flock = CALayer()
        s.far.addSublayer(flock)
        loop(flock, "position", period: 45, samples: 2) { v in self.pt(-60 + 500 * v, 110 - 40 * v) }
        for (i, (bx, by)) in [(0.0, 0.0), (18, 8), (-16, 10), (34, 16)].enumerated() {
            let bird = shape(SVGPath.path("M-8 0 Q -4 -5 0 0 Q 4 -5 8 0"), fill: nil, stroke: p.gl, width: 1.6, at: CGPoint(x: bx, y: by))
            flock.addSublayer(bird)
            loop(bird, "transform.scale.y", period: 0.9, phase: Double(i) * 0.3 / 0.9) { v in 1 - 1.6 * self.swing(v) }
        }
        let hill1 = SVGPath.path("M0 574 C 80 554,150 569,210 559 S 330 564,380 572 L380 640 L0 640Z")
        let hill2 = SVGPath.path("M0 600 C 100 584,200 602,300 588 S 360 592,380 596 L380 640 L0 640Z")
        s.ground.addSublayer(gradientFill(hill1, p.s2, from: CGPoint(x: 0, y: 556), to: CGPoint(x: 0, y: 700)))
        s.ground.addSublayer(gradientFill(hill2, p.s1, from: CGPoint(x: 0, y: 582), to: CGPoint(x: 0, y: 720)))
    }
}

// MARK: - 周三鲸鱼的游动轨道

/// 鲸鱼「穿越式」游法：每趟从画面外游进、沿一条三次贝塞尔缓弯曲线穿过面板、游出；
/// 两趟之间在画面外先竖直上到顶上、横移到下一趟入口上方、再下来（关键帧插值不会横穿面板）。
/// 速度随摆尾一冲一滑；身体顺着前进方向抬头低头（最多 25°），并随摆尾轻微俯仰。
/// 和效果图 `~/Downloads/tokei-redesign-鲸鱼游法-v3.html` 的生成器是同一套算法。
struct WhaleTrack {
    struct Pass {
        let t0: Double, t1: Double
        let p: [CGPoint]            // 贝塞尔 4 个控制点（设计稿坐标）
        var facing: Double { p[3].x < p[0].x ? 1 : -1 }   // 画稿头朝左：往左游 = 1，往右游 = -1
    }
    struct Frame { let point: CGPoint; let angle: Double; let facing: Double }   // angle：弧度，画面上顺时针为正

    let period: Double, beat: Double, surge: Double
    let passes: [Pass]
    private let tables: [([CGPoint], [Double])]
    private static let parkY = -260.0

    init(period: Double, beat: Double, surge: Double, passes: [Pass]) {
        self.period = period; self.beat = beat; self.surge = surge; self.passes = passes
        tables = passes.map { q in
            let pts = (0...200).map { Self.bezier(q.p, Double($0) / 200) }
            var acc = [0.0]
            for i in 0..<200 { acc.append(acc[i] + hypot(pts[i + 1].x - pts[i].x, pts[i + 1].y - pts[i].y)) }
            return (pts, acc)
        }
    }

    static let mother = WhaleTrack(period: 240, beat: 3, surge: 0.22, passes: [
        Pass(t0: -27, t1: 33, p: [CGPoint(x: 470, y: 170), CGPoint(x: 330, y: 120), CGPoint(x: 120, y: 330), CGPoint(x: -190, y: 300)]),
        Pass(t0: 75, t1: 140, p: [CGPoint(x: -190, y: 440), CGPoint(x: 60, y: 470), CGPoint(x: 250, y: 220), CGPoint(x: 470, y: 150)]),
        Pass(t0: 160, t1: 205, p: [CGPoint(x: 470, y: 330), CGPoint(x: 300, y: 420), CGPoint(x: 100, y: 380), CGPoint(x: -190, y: 250)]),
    ])
    static let far = WhaleTrack(period: 300, beat: 4, surge: 0.18, passes: [
        Pass(t0: 20, t1: 115, p: [CGPoint(x: -120, y: 380), CGPoint(x: 100, y: 330), CGPoint(x: 260, y: 400), CGPoint(x: 500, y: 340)]),
        Pass(t0: 170, t1: 270, p: [CGPoint(x: 500, y: 200), CGPoint(x: 300, y: 150), CGPoint(x: 100, y: 260), CGPoint(x: -120, y: 210)]),
    ])

    private static func bezier(_ p: [CGPoint], _ u: Double) -> CGPoint {
        let m = 1 - u
        let a = m * m * m, b = 3 * m * m * u, c = 3 * m * u * u, d = u * u * u
        return CGPoint(x: a * p[0].x + b * p[1].x + c * p[2].x + d * p[3].x,
                       y: a * p[0].y + b * p[1].y + c * p[2].y + d * p[3].y)
    }

    /// 按弧长取点：沿曲线匀速（再叠摆尾的冲滑），弯处不会忽快忽慢。
    private func along(_ i: Int, _ s: Double) -> CGPoint {
        let (pts, acc) = tables[i]
        let target = min(max(s, 0), 1) * acc[200]
        for k in 0..<200 where acc[k + 1] >= target {
            let f = (target - acc[k]) / max(1e-9, acc[k + 1] - acc[k])
            return CGPoint(x: pts[k].x + (pts[k + 1].x - pts[k].x) * f, y: pts[k].y + (pts[k + 1].y - pts[k].y) * f)
        }
        return pts[200]
    }

    private func wrap(_ t: Double) -> Double { t - period * (t / period).rounded(.down) }

    /// 轨道时间 t 时的位置和朝向。
    func position(_ t: Double) -> (CGPoint, Double) {
        let t = wrap(t)
        for (i, q) in passes.enumerated() {
            for tt in [t, t - period, t + period] where tt >= q.t0 && tt <= q.t1 {
                let u = (tt - q.t0) / (q.t1 - q.t0)
                let k = 2 * Double.pi / beat
                return (along(i, u + surge / (k * (q.t1 - q.t0)) * sin(k * tt)), q.facing)
            }
        }
        // 两趟之间：画面外绕到下一趟入口
        let prev = passes.min { wrap(t - $0.t1) < wrap(t - $1.t1) }!
        let next = passes.min { wrap($0.t0 - t) < wrap($1.t0 - t) }!
        let a = wrap(t - prev.t1), b = wrap(next.t0 - t)
        let g = a / max(1e-9, a + b)
        let e = prev.p[3], n = next.p[0], y = Self.parkY
        if g < 0.3 { return (CGPoint(x: e.x, y: e.y + (y - e.y) * g / 0.3), next.facing) }
        if g < 0.7 { return (CGPoint(x: e.x + (n.x - e.x) * (g - 0.3) / 0.4, y: y), next.facing) }
        return (CGPoint(x: n.x, y: y + (n.y - y) * (g - 0.7) / 0.3), next.facing)
    }

    /// 一帧：lag / offset 给小鲸用——取母鲸 lag 秒前的位置，再按母鲸身体角度把偏移转过去（母鲸朝左时「身后」是 +x）。
    func frame(_ t: Double, lag: Double = 0, offset: CGPoint = .zero) -> Frame {
        func at(_ tt: Double) -> (CGPoint, Double) {
            var (p, f) = position(tt)
            if offset != .zero {
                let (p2, _) = position(tt + 0.4)
                let th = -f * atan2(p2.y - p.y, abs(p2.x - p.x) + 1e-9)
                let ox = offset.x * f, oy = offset.y
                p.x += ox * cos(th) - oy * sin(th)
                p.y += ox * sin(th) + oy * cos(th)
            }
            return (p, f)
        }
        let (p, f) = at(t - lag)
        let (a, _) = at(t - lag - 0.4), (b, _) = at(t - lag + 0.4)
        var angle = -f * atan2(b.y - a.y, abs(b.x - a.x) + 1e-9)
        angle = min(max(angle, -25 * .pi / 180), 25 * .pi / 180)
        angle += 1.5 * .pi / 180 * sin(2 * .pi * t / beat + .pi / 2)
        return Frame(point: p, angle: angle, facing: f)
    }
}
