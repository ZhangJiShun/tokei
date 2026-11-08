import AppKit
import QuartzCore

// 周一 · 月白、周二 · 炉火（孔明灯湖）—— 2026-11-08 效果图 v12 定稿。
// 本文件开头是各场景共用的小工具（天空、柔光、星空、山脊、薄雾、闪动、孔明灯的飞行路线）。

extension SceneBuilder {
    // MARK: - 共用：颜色、图层

    func hex(_ s: String, _ a: Double = 1) -> CGColor {
        var v = Substring(s)
        if v.hasPrefix("#") { v = v.dropFirst() }
        let n = UInt32(v, radix: 16) ?? 0
        return CGColor(srgbRed: CGFloat((n >> 16) & 255) / 255, green: CGFloat((n >> 8) & 255) / 255,
                       blue: CGFloat(n & 255) / 255, alpha: CGFloat(a))
    }

    func col(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
        CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
    }

    func imageLayer(_ img: CGImage?, _ rect: CGRect, opacity: Float = 1) -> CALayer {
        let l = CALayer()
        l.contents = img
        l.contentsGravity = .resize
        l.frame = rect
        l.opacity = opacity
        return l
    }

    /// 天空：设计稿 y 0…640 的竖向渐变，往上延伸成顶部颜色（面板比 640 高时不露底）。放在 sky 层，贴面板底边。
    func skyGradient(_ s: SceneLayers, _ stops: [(Double, String)], alpha: Double = 0.94) {
        let g = CAGradientLayer()
        let top = -1400.0, total = 2080.0
        g.frame = CGRect(x: -10, y: top, width: 400, height: total)
        var colors = [hex(stops[0].1, alpha)]
        var locs: [NSNumber] = [0]
        for (l, c) in stops {
            colors.append(hex(c, alpha))
            locs.append(NSNumber(value: (-top + l * 640) / total))
        }
        colors.append(hex(stops[stops.count - 1].1, alpha))
        locs.append(1)
        g.colors = colors
        g.locations = locs
        g.startPoint = CGPoint(x: 0.5, y: 0)
        g.endPoint = CGPoint(x: 0.5, y: 1)
        s.sky.addSublayer(g)
    }

    /// 柔光：中心 a，到 midAt 处 a×mid，边缘透明。
    @discardableResult
    func glowL(_ parent: CALayer, _ cx: CGFloat, _ cy: CGFloat, _ rx: CGFloat, _ ry: CGFloat, _ rgb: (Double, Double, Double), _ a: Double,
               mid: Double = 0.45, midAt: Double = 0.4) -> CAGradientLayer {
        let g = radial(cx, cy, rx, ry, col(rgb.0, rgb.1, rgb.2, a), stops: [(0, 1), (midAt, mid), (1, 0)])
        parent.addSublayer(g)
        return g
    }

    /// 两个值之间来回（同 CSS 的 alternate + ease-in-out）。period 是一个来回的总时长。
    func pulse(_ l: CALayer, _ key: String, period: Double, phase: Double = 0, from: Double, to: Double) {
        loop(l, key, period: period, phase: phase) { v in from + (to - from) * self.swing(v) }
    }

    /// 按关键帧表变化（不规则闪动）。
    func table(_ l: CALayer, _ key: String, period: Double, phase: Double = 0, _ t: (times: [Double], values: [Double]), scale: Double = 1) {
        let a = CAKeyframeAnimation(keyPath: key)
        a.values = t.values.map { $0 * scale }
        a.keyTimes = t.times.map { NSNumber(value: $0) }
        a.duration = period
        a.repeatCount = .infinity
        a.beginTime = -period * (1000 + phase)
        a.isRemovedOnCompletion = false
        l.add(a, forKey: key)
        l.setValue(a.values?.first, forKeyPath: key)
    }

    /// 直线漂移 + 两头淡入淡出（同效果图的 rise）：fadeIn 前从 0 淡入，fadeOut 后淡出。
    func drift(_ l: CALayer, x: Double, y: Double, dx: Double, dy: Double, period: Double, phase: Double,
               maxOpacity: Double = 1, fadeIn: Double = 0.1, fadeOut: Double = 0.82, still: Bool = true) {
        loop(l, "position", period: period, phase: phase, samples: 2, still: still) { v in self.pt(x + dx * v, y + dy * v) }
        table(l, "opacity", period: period, phase: phase, ([0, fadeIn, fadeOut, 1], [0, maxOpacity, maxOpacity, 0]))
        if still { l.opacity = Float(maxOpacity) }
    }

    /// 星空：一张静态图（几百颗星不各自做图层）。band 给出银河方向时，星星沿带状分布。
    mutating func starField(_ parent: CALayer, n: Int, rect: CGRect, r: (Double, Double), colors: [String], a: (Double, Double),
                            band: (Double, Double, Double, Double, Double)? = nil, fadeBelow: Bool = true) {
        var dots: [(CGFloat, CGFloat, CGFloat, CGColor)] = []
        for _ in 0..<n {
            var x: Double, y: Double
            if let b = band {
                let t = rnd(0, 1)
                x = b.0 + (b.2 - b.0) * t + gauss(b.4 * 0.4)
                y = b.1 + (b.3 - b.1) * t + gauss(b.4)
            } else {
                x = rnd(Double(rect.minX), Double(rect.maxX)); y = rnd(Double(rect.minY), Double(rect.maxY))
            }
            guard rect.contains(CGPoint(x: x, y: y)) else { continue }
            let fade = fadeBelow ? 1 - max(0, (y - Double(rect.minY)) / Double(rect.height)) * 0.55 : 1
            let c = colors[Int(rnd(0, Double(colors.count) - 0.001))]
            dots.append((CGFloat(x), CGFloat(y), CGFloat(rnd(r.0, r.1)), hex(c, rnd(a.0, a.1) * fade)))
        }
        let img = SkinTexture.draw(key: nil, size: rect.size, scale: 2) { ctx in
            for (x, y, rr, c) in dots {
                ctx.setFillColor(c)
                ctx.fillEllipse(in: CGRect(x: x - rect.minX - rr, y: y - rect.minY - rr, width: 2 * rr, height: 2 * rr))
            }
        }
        parent.addSublayer(imageLayer(img, rect))
    }

    /// 几颗亮星：各自不规则地闪。
    mutating func brightStars(_ parent: CALayer, _ pts: [(CGFloat, CGFloat, CGFloat)], rgb: (Double, Double, Double) = (255, 255, 255)) {
        for (x, y, s) in pts {
            let g = glowL(parent, x, y, s * 3, s * 3, rgb, 0.55, mid: 0.3, midAt: 0.3)
            let core = shape(ellipse(x, y, s, s), fill: col(rgb.0, rgb.1, rgb.2))
            parent.addSublayer(core)
            let per = rnd(2.6, 5.5), ph = rnd(0, 1)
            table(core, "opacity", period: per, phase: ph, FlickerTable.scint)
            table(g, "opacity", period: per, phase: ph, FlickerTable.scint)
        }
    }

    mutating func gauss(_ sd: Double) -> Double {
        let u = max(1e-9, rnd(0, 1)), v = rnd(0, 1)
        return sd * sqrt(-2 * log(u)) * cos(2 * .pi * v)
    }

    /// 山脊：几层正弦叠出的起伏；sharp 时峰更尖（远山）。闭合到 bottom。
    mutating func ridgePath(y0: Double, amp: Double, base: Double, octaves: Int = 5, sharp: Bool = false, bottom: Double = 700) -> CGPath {
        let ph = (0..<octaves).map { i in (rnd(0, 6.28), base * pow(2.05, Double(i)), amp / pow(2.5, Double(i))) }
        let p = CGMutablePath()
        p.move(to: CGPoint(x: -6, y: bottom))
        var x = -6.0
        while x <= 392 {
            var y = y0
            for (phase, f, a) in ph {
                let v = sin(2 * .pi * f * x + phase)
                y -= a * (sharp ? pow(1 - abs(v), 1.6) * 1.4 - 0.5 : v)
            }
            p.addLine(to: CGPoint(x: x, y: y))
            x += 3
        }
        p.addLine(to: CGPoint(x: 392, y: bottom))
        p.closeSubpath()
        return p
    }

    /// 薄雾：一条横向的柔光带，左右缓慢漂。
    func mistBand(_ parent: CALayer, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, rgb: (Double, Double, Double), a: Double,
                  sway: Double, period: Double, phase: Double) {
        let g = radial(x + w / 2, y + h / 2, w / 2, h / 2, col(rgb.0, rgb.1, rgb.2, a), stops: [(0, 1), (0.55, 0.5), (1, 0)])
        parent.addSublayer(g)
        loop(g, "transform.translation.x", period: period, phase: phase) { v in -sway + 2 * sway * self.swing(v) }
    }

    /// 噪声纹理图层（云、波纹、焦散）。
    func noiseLayer(_ w: Int, _ h: Int, fx: Double, fy: Double, octaves: Int, seed: Int, rgb: (Double, Double, Double),
                    amul: Double, aadd: Double, turbulence: Bool = false, scale: Double = 1, blur: Double = 0, vignette: Double = 0,
                    at origin: CGPoint, opacity: Float = 1) -> CALayer {
        let img = SkinTexture.noise(width: w, height: h, fx: fx, fy: fy, octaves: octaves, seed: seed,
                                    color: SkinRGB(rgb.0, rgb.1, rgb.2), amul: amul, aadd: aadd, turbulence: turbulence, scale: scale, blur: blur,
                                    vignette: vignette)
        return imageLayer(img, CGRect(origin: origin, size: CGSize(width: w, height: h)), opacity: opacity)
    }

    /// 线性渐变遮罩（竖向）：stops 是 (位置, 不透明度)。
    func fadeMask(_ size: CGSize, _ stops: [(Double, Double)], horizontal: Bool = false) -> CAGradientLayer {
        let m = CAGradientLayer()
        m.frame = CGRect(origin: .zero, size: size)
        m.colors = stops.map { CGColor(gray: 0, alpha: $0.1) }
        m.locations = stops.map { NSNumber(value: $0.0) }
        m.startPoint = horizontal ? CGPoint(x: 0, y: 0.5) : CGPoint(x: 0.5, y: 0)
        m.endPoint = horizontal ? CGPoint(x: 1, y: 0.5) : CGPoint(x: 0.5, y: 1)
        return m
    }

    /// 径向遮罩（中心不透明、边缘透明）。
    func radialMask(_ size: CGSize, _ stops: [(Double, Double)]) -> CAGradientLayer {
        let m = CAGradientLayer()
        m.type = .radial
        m.frame = CGRect(origin: .zero, size: size)
        m.startPoint = CGPoint(x: 0.5, y: 0.5)
        m.endPoint = CGPoint(x: 1, y: 1)
        m.colors = stops.map { CGColor(gray: 0, alpha: $0.1) }
        m.locations = stops.map { NSNumber(value: $0.0) }
        return m
    }

    // MARK: - 共用：孔明灯

    /// 孔明灯的飞行路线（同效果图 @keyframes lanternPath）：同一阵风往右上漂，越高风越大；越飞越远越小；两头淡入淡出。
    /// reflection = true：湖面倒影，往下沉、越来越淡。
    func lanternFlight(_ l: CALayer, x0: Double, y0: Double, dx: Double, dy: Double, s1: Double, period: Double, phase: Double,
                       reflection: Bool = false) {
        let times = [0, 0.25, 0.5, 0.75, 1.0]
        let fx = [0, 0.07, 0.28, 0.6, 1.0], fy = [0, 0.27, 0.53, 0.78, 1.0], fs = [0, 0.3, 0.58, 0.82, 1.0]
        let pos = CAKeyframeAnimation(keyPath: "position")
        pos.values = (0..<5).map { NSValue(point: CGPoint(x: x0 + dx * fx[$0], y: y0 + dy * fy[$0])) }
        pos.keyTimes = times.map { NSNumber(value: $0) }
        let sc = CAKeyframeAnimation(keyPath: "transform.scale")
        sc.values = fs.map { 1 - (1 - s1) * $0 }
        sc.keyTimes = pos.keyTimes
        for a in [pos, sc] {
            a.calculationMode = .cubic
            a.duration = period
            a.repeatCount = .infinity
            a.beginTime = -period * (1000 + phase)
            a.isRemovedOnCompletion = false
        }
        l.add(pos, forKey: "position")
        l.add(sc, forKey: "transform.scale")
        // 静态快照：停在 phase 处
        let k = min(3, Int(phase * 4)), u = phase * 4 - Double(k)
        l.position = CGPoint(x: x0 + dx * (fx[k] + (fx[k + 1] - fx[k]) * u), y: y0 + dy * (fy[k] + (fy[k + 1] - fy[k]) * u))
        let s = 1 - (1 - s1) * (fs[k] + (fs[k + 1] - fs[k]) * u)
        l.transform = CATransform3DMakeScale(s, s, 1)
        if reflection {
            table(l, "opacity", period: period, phase: phase, ([0, 0.04, 0.25, 0.5, 0.75, 1], [0, 1, 0.8, 0.4, 0.1, 0]))
        } else {
            table(l, "opacity", period: period, phase: phase, ([0, 0.04, 0.88, 1], [0, 1, 1, 0]))
        }
        l.opacity = 1
    }

    /// 一盏孔明灯（s = 高）：半透明纸罩——底部最亮、往上渐暗偏红；竹骨淡淡透出；底口火苗跳；外面一圈不大的暖光。
    func skyLantern(_ s: CGFloat) -> CALayer {
        let c = CALayer()
        let halo = radial(0, s * 0.15, s * 1.15, s * 1.25, col(255, 176, 90, dark ? 0.42 : 0.2), stops: [(0, 1), (0.4, 0.45), (1, 0)])
        c.addSublayer(halo)
        table(halo, "opacity", period: 1.4 + Double(Int(s) % 7) / 5, phase: Double(Int(s) % 5) / 5, FlickerTable.lamp)
        let stops: [(CGFloat, CGColor)] = dark
            ? [(0, hex("#b8461f")), (0.3, hex("#ec8a3c")), (0.72, hex("#ffd486")), (1, hex("#fff6d6"))]
            : [(0, hex("#c8653a")), (0.35, hex("#f0a05a")), (0.75, hex("#ffd9a0")), (1, hex("#fff2d2"))]
        let pad: CGFloat = 2
        let img = SkinTexture.draw(key: "lantern|\(Int(s * 10))|\(dark)", size: CGSize(width: s * 0.8, height: s * 1.1), scale: 2, pad: pad) { ctx in
            ctx.translateBy(x: s * 0.4, y: s * 0.55)
            ctx.scaleBy(x: s, y: s)
            let body = SVGPath.path("M-0.36 -0.42 C -0.37 -0.53 0.37 -0.53 0.36 -0.42 L 0.29 0.44 C 0.2 0.49 -0.2 0.49 -0.29 0.44Z")
            ctx.fillGradient(body, stops: stops, from: CGPoint(x: 0, y: -0.5), to: CGPoint(x: 0, y: 0.48))
            let lw = 0.5 / s
            ctx.setLineCap(.round)
            ctx.addPath(SVGPath.path("M-0.19 -0.49 C -0.2 -0.1 -0.17 0.2 -0.15 0.47 M0 -0.5 L0 0.48 M0.19 -0.49 C 0.2 -0.1 0.17 0.2 0.15 0.47"))
            ctx.setStrokeColor(self.col(140, 60, 20, 0.22)); ctx.setLineWidth(lw); ctx.strokePath()
            ctx.addPath(SVGPath.path("M-0.37 -0.43 C -0.2 -0.47 0.2 -0.47 0.37 -0.43"))
            ctx.setStrokeColor(self.col(120, 40, 10, 0.35)); ctx.setLineWidth(lw * 1.6); ctx.strokePath()
            ctx.addPath(SVGPath.path("M-0.29 0.44 C -0.2 0.49 0.2 0.49 0.29 0.44"))
            ctx.setStrokeColor(self.col(110, 50, 20, 0.6)); ctx.strokePath()
            if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [self.col(255, 255, 255, 0.85), self.col(255, 243, 200, 0)] as CFArray, locations: [0, 1]) {
                ctx.saveGState()
                ctx.translateBy(x: 0, y: 0.28); ctx.scaleBy(x: 1, y: 0.22 / 0.26)
                ctx.drawRadialGradient(g, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 0.26, options: [])
                ctx.restoreGState()
            }
        }
        let body = imageLayer(img, CGRect(x: -s * 0.4 - pad, y: -s * 0.55 - pad, width: s * 0.8 + 2 * pad, height: s * 1.1 + 2 * pad))
        c.addSublayer(body)
        table(body, "opacity", period: 1.1 + Double(Int(s) % 3) / 4, phase: Double(Int(s) % 4) / 4, FlickerTable.lamp)
        let flame = shape(SVGPath.path("M0 0.52 C -0.05 0.47 -0.04 0.42 0 0.35 C 0.04 0.42 0.05 0.47 0 0.52Z"), fill: hex("#fffbe6"))
        flame.transform = CATransform3DMakeScale(s, s, 1)
        let fl = CALayer()
        fl.position = CGPoint(x: 0, y: s * 0.52)
        flame.position = CGPoint(x: 0, y: -s * 0.52)
        fl.addSublayer(flame)
        c.addSublayer(fl)
        loop(fl, "transform.scale.y", period: 0.26) { v in 0.86 + 0.26 * self.swing(v) }
        return c
    }

    /// 远处的灯：只剩一个暖色光点，在空气里微微闪。
    func farLantern(_ s: CGFloat) -> CALayer {
        let c = CALayer()
        c.addSublayer(radial(0, 0, s * 2.2, s * 2.2, col(255, 170, 90, dark ? 0.45 : 0.22), stops: [(0, 1), (0.4, 0.45), (1, 0)]))
        let dot = CAGradientLayer()
        dot.type = .radial
        dot.frame = CGRect(x: -s / 2, y: -s / 2, width: s, height: s * 1.15)
        dot.cornerRadius = s * 0.42
        dot.startPoint = CGPoint(x: 0.5, y: 0.7); dot.endPoint = CGPoint(x: 1.2, y: 1.2)
        dot.colors = [hex("#fff4d0"), hex("#ffb862"), hex("#e07a3a")]
        dot.locations = [0, 0.7, 1]
        c.addSublayer(dot)
        table(dot, "opacity", period: 2.6 + Double(s), phase: Double(s) / 10, FlickerTable.scint)
        return c
    }

    /// 河灯：纸灯漂在水面，四面被烛光照亮；下面是晃动的倒影和一道碎光。
    mutating func waterLantern() -> CALayer {
        let c = CALayer()
        let (p1, p2, b) = dark ? ("#ffd48a", "#f2a65a", "#5a3020") : ("#ffe0a0", "#ffc878", "#b8784e")
        let lampImg = SkinTexture.draw(key: "wlamp|\(dark)", size: CGSize(width: 22, height: 14), scale: 3) { ctx in
            ctx.translateBy(x: 11, y: 11)
            ctx.fill("M-8 0 L-6.5 -9 L0 -10 L0 0Z", self.hex(p2))
            ctx.fill("M0 -10 L6.5 -9 L8 0 L0 0Z", self.hex(p1))
            ctx.fill("M-10 0 L10 0 L8.5 2.6 L-8.5 2.6Z", self.hex(b))
            ctx.setFillColor(self.hex("#fffbe6", 0.9)); ctx.fillEllipse(in: CGRect(x: -2.4, y: -8.4, width: 4.8, height: 6.8))
        }
        let halo = radial(0, -4, 20, 14, col(255, 180, 90, dark ? 0.5 : 0.24), stops: [(0, 1), (0.4, 0.45), (1, 0)])
        c.addSublayer(halo)
        table(halo, "opacity", period: 1.7, phase: 0.35, FlickerTable.lamp)
        for k in 0..<7 {
            let kk = Double(k)
            let d = CALayer()
            d.frame = CGRect(x: -6 + 3 * sin(kk * 1.7), y: 6 + kk * 5, width: 12 - kk, height: 1.6)
            d.backgroundColor = col(255, 196, 120, (dark ? 0.5 : 0.3) * (1 - kk / 8))
            d.cornerRadius = 0.8
            c.addSublayer(d)
            table(d, "opacity", period: 1.6 + kk * 0.3, phase: kk * 0.15, FlickerTable.scint)
        }
        let refl = imageLayer(lampImg, CGRect(x: -11, y: -11, width: 22, height: 14), opacity: 0.45)
        let rh = CALayer()
        rh.position = CGPoint(x: 0, y: 4)
        rh.transform = CATransform3DMakeScale(1, -1.4, 1)
        rh.addSublayer(refl)
        c.addSublayer(rh)
        loop(refl, "transform.scale.x", period: 3.2) { v in 0.9 + 0.2 * self.swing(v) }
        let lamp = imageLayer(lampImg, CGRect(x: -11, y: -11, width: 22, height: 14))
        let bobber = CALayer()
        bobber.addSublayer(lamp)
        c.addSublayer(bobber)
        loop(bobber, "transform.translation.y", period: 2.2) { v in -0.8 + 1.6 * self.swing(v) }
        return c
    }

    // MARK: - 周一 · 月白：原版底色与云的位置；浅色右上是会动的太阳，深色是星星、月晕、流星、新月；远山分 4 层 + 谷中薄雾

    mutating func moonV2(_ s: SceneLayers) {
        if dark {
            skyGradient(s, [(0, "#445271"), (0.7, "#262940"), (1, "#24273c")])
            for _ in 0..<26 {
                let star = shape(ellipse(0, 0, 1, 1), fill: CGColor(gray: 1, alpha: 1))
                let r = rnd(0.6, 1.4)
                star.transform = CATransform3DMakeScale(r, r, 1)
                star.position = CGPoint(x: rnd(10, 370), y: rnd(10, 300))
                s.far.addSublayer(star)
                twinkle(star, phase: rnd(0, 1))
            }
            let halo = glowL(s.far, 300, 92, 96, 96, (170, 190, 255), 0.32, mid: 0.5, midAt: 0.5)
            breathe(halo)
            for (dur, delay, angle, len, h) in [(13.0, 0.0, 25.0, 70.0, 2.0), (19.0, -7.0, 30.0, 50.0, 1.6)] {
                let meteor = CAGradientLayer()
                meteor.colors = [col(238, 242, 255, 0), col(238, 242, 255, 0.95)]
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
            let disc = shape(ellipse(300, 92, 34, 34), fill: col(238, 242, 255, 0.95))
            let cut = CAShapeLayer()
            let m = CGMutablePath()
            m.addRect(CGRect(x: 0, y: 0, width: 380, height: 640))
            m.addPath(ellipse(321, 80, 30, 30))
            cut.path = m
            cut.fillRule = .evenOdd
            disc.mask = cut
            s.far.addSublayer(disc)
        } else {
            skyGradient(s, [(0, "#e2e8fa"), (0.7, "#f0f2fa"), (1, "#f0f2fa")])
            daySun(s.far, cx: 300, cy: 96)
        }
        // 柔和的积云：顶亮、下半部偏冷；两三分钟飘过一次
        let (top, shade, op): ((Double, Double, Double), (Double, Double, Double), Float) =
            dark ? ((150, 162, 210), (66, 74, 112), 0.6) : ((255, 255, 255), (172, 182, 220), 1)
        for (y, w, h, d, ph, seed) in [(132.0, 220, 80, 150.0, 0.2, 6), (262, 170, 60, 190, 0.62, 11), (392, 260, 90, 170, 0.4, 17)] {
            let cloud = softCloud(w: w, h: h, seed: seed, top: top, shade: shade)
            cloud.opacity = op
            let mover = CALayer()
            mover.addSublayer(cloud)
            cloud.frame = CGRect(x: -Double(w) / 2, y: -Double(h) / 2, width: Double(w), height: Double(h))
            s.far.addSublayer(mover)
            let (x0, x1) = (-Double(w) / 2 - 10, 380 + Double(w) / 2 + 10)
            loop(mover, "position", period: d, phase: ph, samples: 2, still: true) { v in self.pt(x0 + (x1 - x0) * v, y) }
        }
        // 远山 4 层：越远越淡越偏天空色；前三层的山谷里有雾流动
        let cols = dark ? ["#3a4370", "#2e365e", "#242a4c", "#1a1f39"] : ["#c8cde9", "#adb4db", "#8e97c6", "#6b74a6"]
        for (k, (y0, amp)) in [(468.0, 30.0), (500, 26), (532, 20), (568, 14)].enumerated() {
            s.floor.addSublayer(shape(ridgePath(y0: y0, amp: amp, base: 0.0035 + Double(k) * 0.0008, sharp: k < 2), fill: hex(cols[k])))
            if k < 3 {
                mistBand(s.floor, x: -60, y: CGFloat(y0) + 4, w: 520, h: 46, rgb: dark ? (120, 135, 195) : (255, 255, 255), a: dark ? 0.16 : 0.55,
                         sway: 26, period: 2 * (34 + 9 * Double(k)), phase: Double(k) * 0.1)
            }
        }
    }

    /// 柔和的积云：两层噪声——亮的顶 + 往下错开几个点、只露下半部的冷色阴影；整体径向淡出。
    func softCloud(w: Int, h: Int, seed: Int, top: (Double, Double, Double), shade: (Double, Double, Double)) -> CALayer {
        let c = CALayer()
        let size = CGSize(width: w, height: h)
        c.bounds = CGRect(origin: .zero, size: size)
        let a = noiseLayer(w, h, fx: 0.014, fy: 0.03, octaves: 5, seed: seed, rgb: top, amul: 3.4, aadd: -1.45, vignette: 0.3, at: .zero)
        let b = noiseLayer(w, h, fx: 0.014, fy: 0.03, octaves: 5, seed: seed, rgb: shade, amul: 3.4, aadd: -1.45, vignette: 0.3, at: CGPoint(x: 0, y: 4))
        b.mask = fadeMask(size, [(0, 0), (0.4, 0), (0.8, 1), (1, 1)])
        c.addSublayer(a)
        c.addSublayer(b)
        return c
    }

    /// 白天的太阳：小而亮的日面 + 两层柔光错开呼吸 + 一圈噪声日冕慢慢流动（不是一根根光芒）。
    func daySun(_ parent: CALayer, cx: CGFloat, cy: CGFloat, scale: CGFloat = 1) {
        let g1 = glowL(parent, cx, cy, 110 * scale, 110 * scale, (255, 206, 140), 0.5)
        pulse(g1, "opacity", period: 14, from: 0.78, to: 1)
        let g2 = glowL(parent, cx, cy, 50 * scale, 50 * scale, (255, 240, 200), 0.75, mid: 0.55, midAt: 0.45)
        pulse(g2, "opacity", period: 9.2, phase: 0.23, from: 0.82, to: 1)
        for (seed, period, rev, a) in [(3, 150.0, false, Float(0.55)), (8, 210, true, 0.4)] {
            let size = 120 * scale
            let n = noiseLayer(120, 120, fx: 0.07, fy: 0.07, octaves: 3, seed: seed, rgb: (255, 226, 160), amul: 2.6, aadd: -1.0, blur: 3,
                               at: .zero, opacity: a)
            n.frame = CGRect(x: cx - size / 2, y: cy - size / 2, width: size, height: size)
            n.mask = radialMask(CGSize(width: size, height: size), [(0, 0), (0.22, 0), (0.34, 1), (0.62, 0.5), (1, 0)])
            parent.addSublayer(n)
            loop(n, "transform.rotation.z", period: period, samples: 2) { v in (rev ? -1 : 1) * v * 2 * .pi }
        }
        let r = 13 * scale
        let halo2 = glowL(parent, cx, cy, r * 2.6, r * 2.6, (255, 240, 200), 0.95, mid: 0.4, midAt: 0.35)
        halo2.opacity = 1
        let disc = CAGradientLayer()
        disc.type = .radial
        disc.frame = CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r)
        disc.cornerRadius = r
        disc.startPoint = CGPoint(x: 0.46, y: 0.44); disc.endPoint = CGPoint(x: 1, y: 1)
        disc.colors = [hex("#fffef8"), hex("#fff3cc"), hex("#ffd889")]
        disc.locations = [0, 0.45, 1]
        parent.addSublayer(disc)
        pulse(disc, "transform.scale", period: 12, from: 1, to: 1.04)
    }

    // MARK: - 周二 · 炉火：孔明灯湖（浅色黄昏；深色夜里 + 远岸树影、灯的倒影、薄雾、小船、芦苇）

    mutating func lanternLake(_ s: SceneLayers) {
        let HZ: CGFloat = 482   // 对岸地平线
        if dark {
            skyGradient(s, [(0, "#0f1026"), (0.34, "#191832"), (0.58, "#281d3a"), (0.74, "#432540"), (0.753, "#4a2a3e"), (0.754, "#1c1424"), (1, "#0c0914")])
            starField(s.floor, n: 120, rect: CGRect(x: 0, y: 0, width: 380, height: 430), r: (0.25, 0.75), colors: ["#ffffff", "#ffe9d6", "#dfe6ff"], a: (0.2, 0.75))
        } else {
            skyGradient(s, [(0, "#dcd0e2"), (0.28, "#e8d2d6"), (0.52, "#f3d0bd"), (0.7, "#f8c69f"), (0.753, "#f6bf98"), (0.754, "#e6b6a2"), (1, "#d8aa98")])
            glowL(s.floor, 292, HZ - 6, 230, 90, (255, 196, 140), 0.6)
            glowL(s.floor, 292, HZ - 4, 40, 18, (255, 236, 200), 0.9)
        }
        // 地平线附近的薄雾
        let haze = CAGradientLayer()
        haze.frame = CGRect(x: 0, y: HZ - 60, width: 380, height: 70)
        let hz: (Double, Double, Double) = dark ? (120, 70, 90) : (255, 226, 206)
        haze.colors = [col(hz.0, hz.1, hz.2, 0), col(hz.0, hz.1, hz.2, dark ? 0.3 : 0.45), col(hz.0, hz.1, hz.2, 0)]
        haze.locations = [0, 0.85, 1]
        haze.startPoint = CGPoint(x: 0.5, y: 0); haze.endPoint = CGPoint(x: 0.5, y: 1)
        s.floor.addSublayer(haze)
        // 对岸远山
        s.floor.addSublayer(shape(ridgePath(y0: Double(HZ) - 2, amp: 9, base: 0.006, octaves: 4, bottom: Double(HZ) + 4), fill: hex(dark ? "#130e1c" : "#b28b93")))
        if dark {
            // 一排圆圆的树影 + 零星很远的人家灯火
            let trees = CGMutablePath()
            var x = -6.0
            while x < 390 {
                let rr = rnd(2.5, 6.5)
                trees.addPath(ellipse(x, Double(HZ) - 1 - rr * 0.4, rr, rr))
                x += rr * rnd(0.9, 1.5)
            }
            trees.addRect(CGRect(x: 0, y: HZ - 2, width: 380, height: 6))
            s.floor.addSublayer(shape(trees, fill: hex("#0c0912")))
            let lights = CGMutablePath()
            for _ in 0..<14 {
                let r = rnd(0.5, 0.9)
                lights.addPath(ellipse(rnd(0, 380), rnd(Double(HZ) - 4, Double(HZ) + 1), r, r))
            }
            let l = shape(lights, fill: hex("#ffcf8a", 0.7))
            s.floor.addSublayer(l)
        }
        // 湖面：细碎的横向波纹慢慢漂，靠近岸边更亮
        let rip = noiseLayer(560, 160, fx: 0.004, fy: 0.16, octaves: 3, seed: 21, rgb: dark ? (190, 150, 170) : (255, 236, 220),
                             amul: 3.0, aadd: -1.35, at: CGPoint(x: -90, y: HZ + 4), opacity: dark ? 0.35 : 0.4)
        rip.mask = fadeMask(rip.bounds.size, [(0, 1), (1, 0.35)])
        s.floor.addSublayer(rip)
        loop(rip, "transform.translation.x", period: 52) { v in -60 * self.swing(v) }
        // 水面上一截截闪动的碎光（浅色：落日光带；深色 / 浅色：灯河的倒影）
        func column(_ cx: Double, _ w0: Double, _ rgb: (Double, Double, Double), _ a: Double, _ n: Int) {
            for k in 0..<n {
                let t = Double(k) / Double(n)
                let w = w0 * (1 + 1.6 * t) * rnd(0.4, 1.1)
                let d = CALayer()
                d.frame = CGRect(x: cx - w / 2 + gauss(4 + 10 * t), y: Double(HZ) + 6 + t * 140, width: w, height: 1.6)
                d.backgroundColor = col(rgb.0, rgb.1, rgb.2, a * (1 - t * 0.7) * rnd(0.5, 1))
                d.cornerRadius = 0.8
                s.floor.addSublayer(d)
                table(d, "opacity", period: rnd(1.6, 3.4), phase: rnd(0, 1), FlickerTable.scint)
            }
        }
        if !dark { column(292, 30, (255, 240, 210), 0.9, 26) }
        column(130, 18, (255, 190, 110), dark ? 0.55 : 0.35, 18)
        if dark {
            for (k, (y, a, d)) in [(HZ + 4, 0.22, 40.0), (HZ + 22, 0.16, 56), (HZ + 44, 0.1, 70)].enumerated() {
                mistBand(s.floor, x: -80 + CGFloat(k) * 30, y: y, w: 520, h: 34, rgb: (150, 110, 140), a: a, sway: 40, period: 2 * d, phase: Double(k) * 0.2)
            }
            // 远岸升起的几盏灯：湖面是镜子——灯往上升，倒影就往下沉、慢慢变淡
            let clip = CALayer()
            clip.frame = CGRect(x: 0, y: HZ + 4, width: 380, height: 640 - HZ - 4 + 60)
            clip.masksToBounds = true
            for (sz, x0, dur, dx) in [(11.0, 70.0, 84.0, 100.0), (9, 230, 96, 80), (12, 300, 78, 70)] {
                let ph = rnd(0, 1)
                let up = CALayer()
                up.addSublayer(skyLantern(CGFloat(sz)))
                s.floor.addSublayer(up)
                lanternFlight(up, x0: x0, y0: Double(HZ) - 6, dx: dx, dy: -480, s1: 0.55, period: dur, phase: ph)
                let down = CALayer()
                let inner = skyLantern(CGFloat(sz))
                inner.transform = CATransform3DMakeScale(1, -1.5, 1)
                inner.opacity = 0.5
                down.addSublayer(inner)
                clip.addSublayer(down)
                lanternFlight(down, x0: x0, y0: 12, dx: dx, dy: 480, s1: 0.55, period: dur, phase: ph, reflection: true)
            }
            s.floor.addSublayer(clip)
        }
        // 天上的孔明灯：数量少、个头大（参照朝阳的热气球）；近处 2 盏从画面下方升起，中、小几盏从水面升起，远处几个光点
        let specs: [(String, CGFloat, Double, Double)] = [("far", 5, 130, 100), ("far", 4.4, 80, 110), ("far", 4, 200, 120),
                                                          ("small", 22, 160, 90), ("small", 20, 60, 96),
                                                          ("mid", 38, 100, 66), ("mid", 34, 210, 72), ("mid", 30, 20, 78),
                                                          ("near", 60, 40, 46), ("near", 52, 150, 58)]
        for (kind, sz, x0, dur) in specs {
            let inner: CALayer
            let y0: Double, dx: Double, dy: Double, s1: Double
            if kind == "far" {
                y0 = Double(HZ) - 4; dx = 90; dy = -440; s1 = 0.7
                inner = farLantern(sz)
            } else {
                y0 = kind == "near" ? 700 : (kind == "mid" ? 640 : 560)
                dx = (kind == "near" ? 230 : (kind == "mid" ? 190 : 150)) + rnd(-40, 40)
                dy = -(y0 + 80)
                s1 = kind == "near" ? 0.3 : (kind == "mid" ? 0.38 : 0.5)
                inner = skyLantern(sz)
            }
            let sway = CALayer()
            sway.addSublayer(inner)
            let amp = 1.5 + Double(sz) / 18
            loop(sway, "transform.translation.x", period: 2 * rnd(4.5, 7), phase: rnd(0, 1)) { v in -amp + 2 * amp * self.swing(v) }
            let mover = CALayer()
            mover.addSublayer(sway)
            s.floor.addSublayer(mover)
            lanternFlight(mover, x0: x0, y0: y0, dx: dx, dy: dy, s1: s1, period: dur, phase: rnd(0, 1))
        }
        // 水上的河灯：顺着水流慢慢往右漂
        for (x, y, d, sc) in [(46.0, 532.0, 80.0, 0.8), (150, 566, 96, 0.95), (238, 524, 88, 0.75), (300, 604, 120, 1.1), (96, 616, 104, 1.05)] {
            let wl = waterLantern()
            wl.transform = CATransform3DMakeScale(sc, sc, 1)
            let mover = CALayer()
            mover.addSublayer(wl)
            mover.position = pt(x, y).pointValue
            s.floor.addSublayer(mover)
            loop(mover, "transform.translation.x", period: 2 * d, phase: rnd(0, 1)) { v in -12 + 40 * self.swing(v) }
        }
        if dark {
            boat(s.floor, HZ: HZ)
            reeds(s.floor)
        }
    }

    /// 乌篷船剪影：船尾一人撑篙，船头挂一盏灯；水里有船灯的倒影，船后拖两道细水纹；约 2 分半划过湖面。
    func boat(_ parent: CALayer, HZ: CGFloat) {
        let ink = hex("#07050b")
        let hull = CGMutablePath()
        hull.addPath(SVGPath.path("M-26 -1 Q -22 6 0 6 Q 20 6 28 -3 L 24 -3 Q 0 1 -24 -2Z"))
        hull.addPath(SVGPath.path("M-10 -1 C -10 -12 8 -12 8 -1Z"))
        hull.addPath(ellipse(-19, -15, 2, 2))
        hull.addPath(SVGPath.path("M-21 -13 L-17 -13 L-16.5 -3 L-21.5 -3Z"))
        let mover = CALayer()
        parent.addSublayer(mover)
        let wake = shape(SVGPath.path("M-28 4 Q -60 8 -96 12 M-28 2 Q -58 -1 -90 -3"), fill: nil, stroke: col(200, 170, 200, 0.25), width: 0.7)
        mover.addSublayer(wake)
        let streak = CAGradientLayer()
        streak.frame = CGRect(x: 25, y: 6, width: 12, height: 26)
        streak.colors = [col(255, 180, 100, 0.5), col(255, 180, 100, 0)]
        streak.startPoint = CGPoint(x: 0.5, y: 0); streak.endPoint = CGPoint(x: 0.5, y: 1)
        mover.addSublayer(streak)
        loop(streak, "transform.scale.x", period: 2.4) { v in 0.9 + 0.2 * self.swing(v) }
        let refl = shape(hull, fill: ink)
        refl.transform = CATransform3DMakeScale(1, -1, 1)
        refl.position = CGPoint(x: 0, y: 10)
        refl.opacity = 0.35
        mover.addSublayer(refl)
        let bobber = CALayer()
        mover.addSublayer(bobber)
        loop(bobber, "transform.translation.y", period: 4.4) { v in -1 + 2 * self.swing(v) }
        bobber.addSublayer(shape(hull, fill: ink))
        bobber.addSublayer(shape(SVGPath.path("M-24 -20 L-12 8 M24 -3 L27 -13 L31 -13"), fill: nil, stroke: ink, width: 0.9))
        let lampGlow = glowL(bobber, 31, -9, 9, 9, (255, 170, 90), 0.7)
        table(lampGlow, "opacity", period: 1.6, FlickerTable.lamp)
        let lamp = CALayer()
        lamp.frame = CGRect(x: 29.6, y: -11.5, width: 3, height: 4)
        lamp.cornerRadius = 1.5
        lamp.backgroundColor = hex("#ffd28a")
        bobber.addSublayer(lamp)
        loop(mover, "position", period: 150, phase: 0.4, samples: 2, still: true) { v in self.pt(-70 + 520 * v, Double(HZ) + 58) }
    }

    /// 前景芦苇和蒲棒：画面最下面左右两角的剪影，随风轻轻摆。
    mutating func reeds(_ parent: CALayer) {
        for (x0, x1) in [(-14.0, 70.0), (306, 394)] {
            let stems = CGMutablePath(), heads = CGMutablePath()
            var widths: [CGFloat] = []
            for k in 0..<16 {
                let x = rnd(x0, x1), h = rnd(50, 110), lean = rnd(-14, 14)
                let p = CGMutablePath()
                p.move(to: CGPoint(x: x, y: 660))
                p.addQuadCurve(to: CGPoint(x: x + lean, y: 650 - h), control: CGPoint(x: x + lean * 0.3, y: 650 - h * 0.5))
                stems.addPath(p)
                widths.append(CGFloat(rnd(1.2, 2.4)))
                if k % 5 == 0 {
                    var t = CGAffineTransform(translationX: x + lean, y: 650 - h + 6).rotated(by: lean * 0.8 * .pi / 180)
                    heads.addPath(CGPath(ellipseIn: CGRect(x: -1.8, y: -6, width: 3.6, height: 12), transform: &t))
                }
            }
            let g = CALayer()
            g.frame = CGRect(x: 0, y: 0, width: 380, height: 640)
            g.anchorPoint = CGPoint(x: ((x0 + x1) / 2) / 380, y: 1)
            g.position = CGPoint(x: (x0 + x1) / 2, y: 640)
            let ink = hex("#05030a")
            g.addSublayer(shape(stems, fill: nil, stroke: ink, width: widths.reduce(0, +) / CGFloat(widths.count)))
            g.addSublayer(shape(heads, fill: ink))
            parent.addSublayer(g)
            let amp = rnd(2, 3.5)
            loop(g, "transform", period: 2 * rnd(4.5, 6.5), phase: rnd(0, 1)) { v in
                var t = CATransform3DIdentity
                t.m21 = CGFloat(tan((-amp + 2 * amp * self.swing(v)) * .pi / 180))
                return NSValue(caTransform3D: t)
            }
        }
    }
}
