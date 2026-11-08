import AppKit
import QuartzCore

// 周三 · 潮汐（海底）、周四 · 林荫深色（夜里的花草与萤火虫）—— 2026-11-08 效果图 v12 定稿。

extension SceneBuilder {
    // MARK: - 周三 · 潮汐

    mutating func tideV2(_ s: SceneLayers) {
        if dark {
            skyGradient(s, [(0, "#123a49"), (0.3, "#0d2e3b"), (0.64, "#09222d"), (1, "#061a23")])
        } else {
            skyGradient(s, [(0, "#d2f0f4"), (0.26, "#b4e2ea"), (0.58, "#97d1dc"), (1, "#86c5d2")])
            let top = CAGradientLayer()
            top.frame = CGRect(x: 0, y: 0, width: 380, height: 60)
            top.colors = [col(255, 255, 255, 0.65), col(255, 255, 255, 0)]
            top.startPoint = CGPoint(x: 0.5, y: 0); top.endPoint = CGPoint(x: 0.5, y: 1)
            s.far.addSublayer(top)
        }
        // 水面焦散：两层光网反向缓移，叠出闪动；越往下越淡
        var layers: [(Int, Double, Double, Double, Double, Double, Double, String)] = [
            (4, 0.020, 0.032, 38, 9, 0, -300, ""), (9, 0.026, 0.040, 51, 30, -300, 0, "")]
        let ca = dark ? 0.10 : 0.42
        for (k, l) in layers.enumerated() {
            let (seed, fx, fy, d, delay, x0, x1, _) = l
            let n = noiseLayer(680, 330, fx: fx, fy: fy, octaves: 1, seed: seed, rgb: (255, 255, 255), amul: -5.5, aadd: 1.08,
                               turbulence: true, scale: 1.5, blur: 0.5, at: CGPoint(x: 0, y: -10), opacity: Float(ca * (k == 0 ? 1 : 0.75)))
            n.compositingFilter = dark ? "screenBlendMode" : "softLightBlendMode"
            n.mask = fadeMask(n.bounds.size, [(0, 1), (0.18, 1), (0.62, 0), (1, 0)])
            s.far.addSublayer(n)
            loop(n, "transform.translation.x", period: 2 * d, phase: delay / (2 * d)) { v in x0 + (x1 - x0) * self.swing(v) }
        }
        if !dark {
            let n = noiseLayer(680, 330, fx: 0.020, fy: 0.032, octaves: 1, seed: 4, rgb: (255, 255, 255), amul: -5.5, aadd: 1.08,
                               turbulence: true, scale: 1.5, blur: 0.5, at: CGPoint(x: 0, y: -10), opacity: 0.28)
            n.mask = fadeMask(n.bounds.size, [(0, 1), (0.18, 1), (0.62, 0), (1, 0)])
            s.far.addSublayer(n)
            loop(n, "transform.translation.x", period: 76, phase: 9.0 / 76) { v in -300 * self.swing(v) }
        }
        layers.removeAll()
        // 光柱：从水面斜射下来，缓慢摆动、明暗起伏（先画好再模糊成图）
        let rayRGB: (Double, Double, Double) = dark ? (170, 220, 240) : (255, 255, 255)
        let rayA = dark ? 0.13 : 0.55
        for (x, w) in [(30.0, 30.0), (96, 46), (168, 24), (232, 52), (318, 30)] {
            let img = SkinTexture.draw(key: "ray|\(x)|\(dark)", size: CGSize(width: 380, height: 560), scale: 1, blur: 7, pad: 20) { ctx in
                let p = CGMutablePath()
                p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x + w, y: 0))
                p.addLine(to: CGPoint(x: x + w + 70, y: 520)); p.addLine(to: CGPoint(x: x + 30, y: 520)); p.closeSubpath()
                ctx.fillGradient(p, stops: [(0, self.col(rayRGB.0, rayRGB.1, rayRGB.2, rayA)), (0.45, self.col(rayRGB.0, rayRGB.1, rayRGB.2, rayA * 0.35)),
                                            (0.9, self.col(rayRGB.0, rayRGB.1, rayRGB.2, 0))],
                                 from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: 560))
            }
            let l = imageLayer(img, CGRect(x: -20, y: -20, width: 420, height: 600))
            l.anchorPoint = CGPoint(x: (x + w / 2 + 20) / 420, y: 20.0 / 600)
            l.position = CGPoint(x: x + w / 2, y: 0)
            s.far.addSublayer(l)
            let r = rnd(1.5, 3)
            loop(l, "transform.rotation.z", period: 2 * rnd(11, 17), phase: rnd(0, 1)) { v in (-r + 2 * r * self.swing(v)) * .pi / 180 }
            pulse(l, "opacity", period: 2 * rnd(6, 11), phase: rnd(0, 1), from: 0.45, to: 1)
        }
        // 鲸鱼：沿用原来的游法，只换成背深腹浅（反荫蔽色）；远处那头更淡
        let farC = dark ? (hex("#163b47"), hex("#24525f"), hex("#163b47")) : (hex("#6aa7b4"), hex("#a8d3db"), hex("#6aa7b4"))
        let nearC = dark ? (hex("#1c4552"), hex("#3a7180"), hex("#0b2530")) : (hex("#3f7f8f"), hex("#a7d3db"), hex("#2a5f6c"))
        addWhale(s.far, WhaleTrack.far, size: 0.45, opacity: dark ? 0.5 : 0.42, beat: 4.0, colors: farC)
        addWhale(s.far, WhaleTrack.mother, size: 0.95, opacity: dark ? 0.95 : 0.9, beat: 3.0, colors: nearC)
        addWhale(s.far, WhaleTrack.mother, size: 0.42, opacity: dark ? 0.95 : 0.9, beat: 1.9, lag: 1.6, offset: CGPoint(x: 14, y: 54), colors: nearC)
        fishSchool(s.far)
        turtle(s.far)
        // 悬浮微粒：慢慢往下漂
        for _ in 0..<46 {
            let sz = rnd(0.8, 2)
            let dot = shape(ellipse(0, 0, sz / 2, sz / 2), fill: dark ? col(150, 230, 240, rnd(0.35, 0.7)) : col(255, 255, 255, rnd(0.35, 0.7)))
            s.far.addSublayer(dot)
            drift(dot, x: rnd(0, 380), y: rnd(-40, 520), dx: rnd(-20, 20), dy: rnd(70, 140), period: rnd(18, 34), phase: rnd(0, 1))
        }
        // 海底：沙地 + 沙纹 + 礁石；海底也有淡淡的焦散
        let floor = SVGPath.path("M-6 700 L-6 572 C 60 562 130 576 200 566 S 320 560 386 570 L386 700Z")
        let fg = CAGradientLayer()
        fg.frame = CGRect(x: -6, y: 560, width: 392, height: 140)
        fg.colors = dark ? [hex("#0c2a31"), hex("#081d23")] : [hex("#b6d6cf"), hex("#a3c9c1")]
        fg.startPoint = CGPoint(x: 0.5, y: 0); fg.endPoint = CGPoint(x: 0.5, y: 0.6)
        let fm = CAShapeLayer()
        var t = CGAffineTransform(translationX: 6, y: -560)
        fm.path = floor.copy(using: &t)
        fg.mask = fm
        s.floor.addSublayer(fg)
        let rip = CGMutablePath()
        for _ in 0..<16 {
            let x = rnd(0, 340), y = rnd(585, 630)
            rip.move(to: CGPoint(x: x, y: y))
            rip.addQuadCurve(to: CGPoint(x: x + 28, y: y), control: CGPoint(x: x + 14, y: y - 3))
            rip.addQuadCurve(to: CGPoint(x: x + 56, y: y), control: CGPoint(x: x + 42, y: y + 3))
        }
        let ripL = shape(rip, fill: nil, stroke: dark ? hex("#14373f") : hex("#cfe6e0"), width: 1)
        ripL.opacity = 0.7
        s.floor.addSublayer(ripL)
        let rocks = CGMutablePath()
        for (x, y, rx, ry) in [(40.0, 584.0, 34.0, 16.0), (78, 590, 20, 10), (330, 582, 40, 18), (290, 592, 18, 9)] { rocks.addPath(ellipse(x, y, rx, ry)) }
        s.floor.addSublayer(shape(rocks, fill: dark ? hex("#0a2229") : hex("#6f9fa6")))
        let fc = noiseLayer(500, 80, fx: 0.04, fy: 0.06, octaves: 1, seed: 12, rgb: (255, 255, 255), amul: -5, aadd: 1.05, turbulence: true,
                            scale: 1.5, blur: 0.4, at: CGPoint(x: -60, y: 566), opacity: dark ? 0.06 : 0.35)
        fc.mask = fadeMask(fc.bounds.size, [(0, 0), (0.3, 1), (1, 1)])
        s.floor.addSublayer(fc)
        loop(fc, "transform.translation.x", period: 46, phase: 5.0 / 46) { v in -60 * self.swing(v) }
        kelp(s.floor)
        reef(s.floor)
        // 气泡：从海底冒出，边晃边升、越往上越大
        for _ in 0..<12 {
            let sz = rnd(3, 7), d = rnd(7, 12), ph = rnd(0, 1)
            let b = CALayer()
            b.addSublayer(shape(ellipse(0, 0, sz / 2, sz / 2), fill: nil, stroke: col(255, 255, 255, dark ? 0.35 : 0.75), width: 1))
            b.addSublayer(shape(ellipse(-sz * 0.15, -sz * 0.2, sz * 0.12, sz * 0.12), fill: col(255, 255, 255, dark ? 0.3 : 0.8)))
            let sway = CALayer()
            sway.addSublayer(b)
            let amp = rnd(2, 5)
            loop(sway, "transform.translation.x", period: 2 * rnd(0.9, 1.5), phase: rnd(0, 1)) { v in -amp + 2 * amp * self.swing(v) }
            loop(b, "transform.scale", period: d, phase: ph, samples: 2) { v in 0.55 + 0.95 * v }
            let mover = CALayer()
            mover.addSublayer(sway)
            s.floor.addSublayer(mover)
            let bx = [30.0, 50, 340, 350][Int(rnd(0, 3.999))] + rnd(-8, 8)
            drift(mover, x: bx, y: 590, dx: rnd(-20, 20), dy: -640, period: d, phase: ph)
        }
        if dark {
            // 发光浮游生物 + 一只发光水母
            for _ in 0..<55 {
                let sz = rnd(1, 2.4)
                let x = rnd(0, 380), y = rnd(80, 600)
                let g = glowL(s.far, x, y, sz * 3, sz * 3, (110, 230, 255), 0.5, mid: 0.3, midAt: 0.35)
                let dot = shape(ellipse(x, y, sz / 2, sz / 2), fill: hex("#9ff3ff"))
                dot.opacity = 0.7
                s.far.addSublayer(dot)
                let per = rnd(3, 7), ph = rnd(0, 1)
                table(dot, "opacity", period: per, phase: ph, FlickerTable.scint, scale: 0.7)
                table(g, "opacity", period: per, phase: ph, FlickerTable.scint, scale: 0.7)
            }
            jellyfish(s.far)
        }
    }

    /// 鱼群（原版游法：8 条成队，约 9 秒沿缓 S 形游过、22 秒一次，身体顺着方向、各自摆尾）+ 一条黄底黑纹的礁鱼反向窜过。
    mutating func fishSchool(_ parent: CALayer) {
        let (back, mid, belly, stripe) = dark ? ("#163039", "#2f5560", "#6a8f98", "#4d7480") : ("#2f5966", "#7fa4ad", "#e2ecee", "#c9dde0")
        let img = fishImage(back: back, mid: mid, belly: belly, stripe: stripe, eye: "#13262c")
        let school = CALayer()
        school.opacity = dark ? 0.85 : 0.92
        parent.addSublayer(school)
        func sf(_ v: Double) -> (CGPoint, Double) {
            guard v < 0.4 else { return (CGPoint(x: 470, y: 190), 0) }
            let u = (1 - cos(.pi * v / 0.4)) / 2, a = 1 - u
            let x = a * a * -90 + 2 * u * a * 190 + u * u * 470, y = a * a * 300 + 2 * u * a * 255 + u * u * 190
            let dx = 2 * a * 280 + 2 * u * 280, dy = 2 * a * -45 + 2 * u * -65
            return (CGPoint(x: x, y: y), atan2(dy, dx))
        }
        loop(school, "position", period: 22, phase: 3.0 / 22, samples: 60) { v in NSValue(point: sf(v).0) }
        loop(school, "transform.rotation.z", period: 22, phase: 3.0 / 22, samples: 60) { v in sf(v).1 }
        for (i, (dx, dy, sc)) in [(0.0, 0.0, 0.9), (-22, -12, 0.75), (-24, 14, 0.8), (-46, -2, 0.7), (-44, 24, 0.65),
                                  (-48, -24, 0.7), (-70, 10, 0.6), (-68, -14, 0.6)].enumerated() {
            let slot = group(CGPoint(x: dx, y: dy), scale: CGFloat(sc), school)
            let f = imageLayer(img, CGRect(x: -18, y: -8, width: 32, height: 16))
            slot.addSublayer(f)
            loop(f, "transform.rotation.z", period: 0.8, phase: Double(i) * 0.13 / 0.8) { v in (-9 + 18 * self.swing(v)) * .pi / 180 }
        }
        // 反向窜过的礁鱼
        let reefImg = dark ? fishImage(back: "#4a3a1a", mid: "#6a5528", belly: "#8a7550", stripe: nil, eye: "#13262c")
                           : fishImage(back: "#c98a1a", mid: "#f2c04a", belly: "#f8e3a0", stripe: "#3a2a10", eye: "#13262c")
        let dart = CALayer()
        parent.addSublayer(dart)
        loop(dart, "position", period: 17, phase: 2.0 / 17, samples: 60) { v in
            if v < 0.55 { return self.pt(420, 420) }
            if v > 0.9 { return self.pt(-40, 380) }
            let u = (v - 0.55) / 0.35
            return self.pt(420 - 460 * u, 420 - 40 * u)
        }
        let df = imageLayer(reefImg, CGRect(x: -18, y: -8, width: 32, height: 16))
        df.transform = CATransform3DMakeScale(-1.1, 1.1, 1)
        let wag = CALayer()
        wag.addSublayer(df)
        dart.addSublayer(wag)
        loop(wag, "transform.rotation.z", period: 0.6) { v in (-8 + 16 * self.swing(v)) * .pi / 180 }
    }

    /// 一条小鱼（头朝右）：背深、腹银的渐变，背鳍、尾鳍、侧线、眼睛。画布 32×16，鱼身原点在 (18, 8)。
    func fishImage(back: String, mid: String, belly: String, stripe: String?, eye: String) -> CGImage? {
        SkinTexture.draw(key: "fish|\(back)|\(mid)|\(stripe ?? "")", size: CGSize(width: 32, height: 16), scale: 3) { ctx in
            ctx.translateBy(x: 18, y: 8)
            ctx.fill("M-9 0 L-17 -6 L-15.5 0 L-17 6Z", self.hex(back))
            ctx.fillGradient(SVGPath.path("M-10 0 C -6 -5 4 -6 11 -1.5 C 12 0 12 .5 11 1.5 C 4 5.5 -6 5 -10 0Z"),
                             stops: [(0, self.hex(back)), (0.45, self.hex(mid)), (1, self.hex(belly))], from: CGPoint(x: 0, y: -5), to: CGPoint(x: 0, y: 5))
            ctx.fill("M-2 -4.6 L2 -7 L4 -4.4Z", self.hex(back, 0.9))
            if let stripe { ctx.strokeSVG("M-6 0 C 0 -1 6 -1 10 -.5", self.hex(stripe, 0.8), width: 0.9) }
            ctx.setFillColor(self.hex(eye)); ctx.fillEllipse(in: CGRect(x: 6.5, y: -1.9, width: 1.8, height: 1.8))
        }
    }

    /// 海龟：慢慢游过（75 秒），身体随路线轻轻起伏，两只前鳍交替划水。
    mutating func turtle(_ parent: CALayer) {
        let (shell, skin, line) = dark ? ("#22332e", "#2e423b", "#16241f") : ("#6f7f4c", "#9aa77a", "#4e5c33")
        let mover = CALayer()
        mover.opacity = dark ? 0.8 : 0.9
        parent.addSublayer(mover)
        loop(mover, "position", period: 75, phase: 0.55, samples: 40) { v in self.pt(440 - 560 * v, 380 + 26 * sin(v * 2 * .pi * 1.5)) }
        loop(mover, "transform.rotation.z", period: 75, phase: 0.55, samples: 40) { v in -4 * cos(v * 2 * .pi * 1.5) * .pi / 180 }
        let body = CALayer()
        body.transform = CATransform3DMakeScale(-0.95, 0.95, 1)   // 画稿头朝右，翻过来往左游
        mover.addSublayer(body)
        for (x, ang, d, ph) in [(-12.0, 22.0, 1.6, 0.0), (10, 28, 1.6, 0.5)] {
            let fl = shape(SVGPath.path("M0 0 C 6 6 4 18 -8 22 C -4 14 -4 6 0 0Z"), fill: hex(skin), at: CGPoint(x: x, y: 4))
            body.addSublayer(fl)
            loop(fl, "transform.rotation.z", period: 2 * d, phase: ph) { v in (-ang + 2 * ang * self.swing(v)) * .pi / 180 }
        }
        body.addSublayer(shape(ellipse(22, -1, 7, 5), fill: hex(skin)))
        body.addSublayer(shape(ellipse(25, -2.5, 0.9, 0.9), fill: hex("#1c2416")))
        let shellG = CAGradientLayer()
        shellG.type = .radial
        shellG.frame = CGRect(x: -24, y: -12, width: 42, height: 17)
        shellG.startPoint = CGPoint(x: 0.45, y: 0.4); shellG.endPoint = CGPoint(x: 1.1, y: 1.1)
        shellG.colors = [hex(shell), hex(line)]
        let sm = CAShapeLayer()
        var t = CGAffineTransform(translationX: 24, y: 12)
        sm.path = SVGPath.path("M-24 0 C -22 -14 14 -16 18 0 C 10 7 -16 7 -24 0Z").copy(using: &t)
        shellG.mask = sm
        body.addSublayer(shellG)
        let sc = shape(SVGPath.path("M-14 -5 L-6 -9 L4 -9 L11 -4 M-6 -9 L-4 -2 M4 -9 L3 -2 M-16 0 L11 0"), fill: nil, stroke: hex(line), width: 0.9)
        sc.opacity = 0.7
        body.addSublayer(sc)
        body.addSublayer(shape(SVGPath.path("M-24 1 L-31 3 L-24 4Z"), fill: hex(skin)))
    }

    /// 海带：根部摆一层、上半段再晚一点摆（像水流推过去）。
    mutating func kelp(_ parent: CALayer) {
        let (dark1, light1) = dark ? ("#0f3330", "#174640") : ("#5f9a7c", "#8bbf9c")
        for (x, hgt, sc) in [(24.0, 200.0, 1.0), (46, 150, 0.8), (60, 110, 0.7), (338, 180, 0.95), (356, 130, 0.75)] {
            let lower = SVGPath.path("M-3 0 C -8 -\(hgt * 0.25) 6 -\(hgt * 0.4) -2 -\(hgt * 0.55) L 4 -\(hgt * 0.55) C 10 -\(hgt * 0.4) -2 -\(hgt * 0.25) 3 0Z")
            let upper = SVGPath.path("M-2 0 C -10 -\(hgt * 0.2) 8 -\(hgt * 0.32) -3 -\(hgt * 0.45) C -1 -\(hgt * 0.4) 7 -\(hgt * 0.25) 4 0Z")
            let root = group(CGPoint(x: x, y: 600), scale: CGFloat(sc), parent)
            let base = CALayer()
            root.addSublayer(base)
            base.addSublayer(shape(lower, fill: hex(light1)))
            let top = CALayer()
            top.position = CGPoint(x: 0, y: -hgt * 0.52)
            top.addSublayer(shape(upper, fill: hex(dark1)))
            base.addSublayer(top)
            let d1 = rnd(5.5, 7.5), d2 = rnd(4, 5.5)
            loop(base, "transform.rotation.z", period: 2 * d1, phase: rnd(0, 1)) { v in (-4 + 8 * self.swing(v)) * .pi / 180 }
            loop(top, "transform.rotation.z", period: 2 * d2, phase: 0.15) { v in (-7 + 14 * self.swing(v)) * .pi / 180 }
        }
    }

    /// 礁石生物：鹿角珊瑚、扇形珊瑚、海葵（深色下触手尖发光）+ 两条小丑鱼（浅色）、海星、横着走走停停的小螃蟹。
    mutating func reef(_ parent: CALayer) {
        func branch(_ p: CGMutablePath, _ x: Double, _ y: Double, _ ang: Double, _ len: Double, _ depth: Int) {
            let x2 = x + len * sin(ang * .pi / 180), y2 = y - len * cos(ang * .pi / 180)
            p.move(to: CGPoint(x: x, y: y)); p.addLine(to: CGPoint(x: x2, y: y2))
            guard depth > 0 else { return }
            for d in [-26.0, 22.0] { branch(p, x2, y2, ang + d + rnd(-8, 8), len * rnd(0.62, 0.78), depth - 1) }
        }
        for (x, y, sc, c) in [(132.0, 612.0, 1.0, dark ? "#2c3a3e" : "#e7907c"), (176, 618, 0.75, dark ? "#26363a" : "#f2b06a")] {
            let p = CGMutablePath()
            for a in [-24.0, 0, 20] { branch(p, x, y, a, 18 * sc, 3) }
            let l = shape(p, fill: nil, stroke: hex(c), width: CGFloat(3.2 * sc))
            l.opacity = 0.88
            parent.addSublayer(l)
        }
        let fan = CGMutablePath()
        for k in 0..<13 {
            let a = (-60 + Double(k) * 10) * .pi / 180
            fan.move(to: .zero)
            fan.addQuadCurve(to: CGPoint(x: 40 * sin(a), y: -46 * cos(a)), control: CGPoint(x: 14 * sin(a), y: -20 * cos(a)))
        }
        for rr in [18.0, 30, 42] {
            fan.move(to: CGPoint(x: -rr * 0.87, y: -rr * 0.5 - 4))
            fan.addQuadCurve(to: CGPoint(x: rr * 0.87, y: -rr * 0.5 - 4), control: CGPoint(x: 0, y: -rr * 1.1))
        }
        let fanL = shape(fan, fill: nil, stroke: hex(dark ? "#2a2f44" : "#9a6cb0"), width: 1.3, at: CGPoint(x: 318, y: 616))
        fanL.opacity = 0.8
        parent.addSublayer(fanL)
        loop(fanL, "transform.rotation.z", period: 12, phase: 0.3) { v in (-3 + 6 * self.swing(v)) * .pi / 180 }
        // 海葵
        let anem = group(CGPoint(x: 254, y: 616), parent)
        let tc = hex(dark ? "#203a3c" : "#f0a8b8"), tip = hex(dark ? "#8ff0e0" : "#fff0f4")
        for k in 0..<15 {
            let ln = rnd(16, 24)
            let arm = CALayer()
            arm.transform = CATransform3DMakeRotation((-70 + Double(k) * 10) * .pi / 180, 0, 0, 1)
            anem.addSublayer(arm)
            let swayL = CALayer()
            arm.addSublayer(swayL)
            let p = CGMutablePath()
            p.move(to: .zero); p.addCurve(to: CGPoint(x: 0, y: -ln), control1: CGPoint(x: 2, y: -ln * 0.4), control2: CGPoint(x: -2, y: -ln * 0.7))
            swayL.addSublayer(shape(p, fill: nil, stroke: tc, width: 3))
            if dark { swayL.addSublayer(radial(0, -ln, 4, 4, col(127, 240, 224, 0.6), stops: [(0, 1), (1, 0)])) }
            swayL.addSublayer(shape(ellipse(0, -ln, 1.7, 1.7), fill: tip))
            loop(swayL, "transform.rotation.z", period: 2 * rnd(2.2, 3.2), phase: Double(k) * 0.06) { v in (-7 + 14 * self.swing(v)) * .pi / 180 }
        }
        anem.addSublayer(shape(ellipse(0, 2, 12, 5), fill: hex(dark ? "#16292b" : "#c9787f")))
        if !dark {
            let clown = fishImage(back: "#d4561c", mid: "#f07a2a", belly: "#f7a050", stripe: "#ffffff", eye: "#111111")
            for k in 0..<2 {
                let f = imageLayer(clown, CGRect(x: -18 * 0.62, y: -8 * 0.62, width: 32 * 0.62, height: 16 * 0.62))
                let mover = CALayer()
                mover.addSublayer(f)
                parent.addSublayer(mover)
                let kk = Double(k)
                let pts: [(Double, Double, Double)] = [(0, 250, 592), (0.25, 268 + kk * 6, 584), (0.5, 246 - kk * 10, 574 + kk * 4), (0.75, 230, 588), (1, 250, 592)]
                loop(mover, "position", period: 7 + kk * 2.4, phase: kk * 0.4, samples: 60) { v in self.waypoint(v, pts) }
            }
        }
        // 海星
        let star = CGMutablePath()
        for k in 0..<10 {
            let rr = k % 2 == 0 ? 9.0 : 3.6, a = Double(k) * 36 * .pi / 180
            let p = CGPoint(x: rr * sin(a), y: -rr * cos(a))
            if k == 0 { star.move(to: p) } else { star.addLine(to: p) }
        }
        star.closeSubpath()
        let starL = shape(star, fill: hex(dark ? "#2a2c2c" : "#e9875a"), stroke: hex(dark ? "#1e2020" : "#c8663c"), width: 1, at: CGPoint(x: 70, y: 604))
        starL.lineJoin = .round
        starL.transform = CATransform3DMakeRotation(14 * .pi / 180, 0, 0, 1)
        starL.opacity = 0.9
        parent.addSublayer(starL)
        // 小螃蟹：横着走一段、停一下、再走回来（24 秒）
        let cc = hex(dark ? "#2a2424" : "#d0603c")
        let crab = CALayer()
        crab.position = CGPoint(x: 84, y: 630)
        parent.addSublayer(crab)
        for sgn in [-1.0, 1.0] {
            for k in 0..<3 {
                let leg = shape(SVGPath.path("M0 0 l \(sgn * 5) \(-2 + Double(k) * 2) l \(sgn * 2) 3"), fill: nil, stroke: cc, width: 1.1, at: CGPoint(x: sgn * 4, y: 0))
                crab.addSublayer(leg)
                loop(leg, "transform.rotation.z", period: 0.36, phase: Double(k) * 0.3) { v in (-12 + 24 * self.swing(v)) * .pi / 180 }
            }
        }
        crab.addSublayer(shape(ellipse(0, -1, 6, 4), fill: cc))
        crab.addSublayer(shape(SVGPath.path("M-5 -4 C -9 -10 -12 -6 -9 -5 M5 -4 C 9 -10 12 -6 9 -5"), fill: nil, stroke: cc, width: 1.8))
        crab.addSublayer(shape(ellipse(-2, -5.5, 1, 1), fill: hex("#111111")))
        crab.addSublayer(shape(ellipse(2, -5.5, 1, 1), fill: hex("#111111")))
        let walk = CAKeyframeAnimation(keyPath: "transform.translation.x")
        walk.values = [0, 0, 110, 110, 96, 0, 0]
        walk.keyTimes = [0, 0.08, 0.38, 0.52, 0.62, 0.92, 1]
        walk.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: 6)
        walk.duration = 24; walk.repeatCount = .infinity; walk.beginTime = -24 * (1000 + 4.0 / 24); walk.isRemovedOnCompletion = false
        crab.add(walk, forKey: "walk")
    }

    /// 发光水母：伞盖一收一放地游，触手跟着飘；慢慢上下浮动。
    mutating func jellyfish(_ parent: CALayer) {
        let bob = CALayer()
        bob.position = CGPoint(x: 300, y: 400)
        parent.addSublayer(bob)
        loop(bob, "transform.translation.y", period: 28, phase: 0.1) { v in -14 + 28 * self.swing(v) }
        bob.addSublayer(radial(0, -6, 30, 26, col(150, 220, 255, 0.35), stops: [(0, 1), (1, 0)]))
        for x in [-10.0, -5, 0, 5, 10] {
            let p = CGMutablePath()
            p.move(to: CGPoint(x: x, y: 1)); p.addCurve(to: CGPoint(x: x, y: 40), control1: CGPoint(x: x - 4, y: 14), control2: CGPoint(x: x + 5, y: 24))
            let t = shape(p, fill: nil, stroke: col(190, 235, 255, 0.45), width: 0.8)
            t.anchorPoint = .zero
            bob.addSublayer(t)
            loop(t, "transform.rotation.z", period: 2 * rnd(2, 3), phase: rnd(0, 1)) { v in (-6 + 12 * self.swing(v)) * .pi / 180 * 0.15 }
        }
        let bell = CAGradientLayer()
        bell.type = .radial
        bell.frame = CGRect(x: -16, y: -17, width: 32, height: 19)
        bell.startPoint = CGPoint(x: 0.5, y: 0.9); bell.endPoint = CGPoint(x: 1.2, y: 0)
        bell.colors = [col(255, 214, 242, 0.75), col(168, 232, 255, 0.45), col(168, 232, 255, 0.05)]
        bell.locations = [0, 0.6, 1]
        let bm = CAShapeLayer()
        var t = CGAffineTransform(translationX: 16, y: 17)
        bm.path = SVGPath.path("M-16 0 C -16 -22 16 -22 16 0 C 10 3 -10 3 -16 0Z").copy(using: &t)
        bell.mask = bm
        bell.anchorPoint = CGPoint(x: 0.5, y: 0.9)
        bell.position = CGPoint(x: 0, y: 0)
        bob.addSublayer(bell)
        let pulseA = CAKeyframeAnimation(keyPath: "transform")
        pulseA.values = [(1.0, 1.0), (0.84, 1.08), (1.04, 0.96), (1.0, 1.0)].map { NSValue(caTransform3D: CATransform3DMakeScale($0.0, $0.1, 1)) }
        pulseA.keyTimes = [0, 0.3, 0.55, 1]
        pulseA.duration = 2.6; pulseA.repeatCount = .infinity; pulseA.beginTime = -2.6 * 1000; pulseA.isRemovedOnCompletion = false
        bell.add(pulseA, forKey: "pulse")
    }

    /// 关键帧路线：pts 是 (时刻 0…1, x, y)，每段缓入缓出。
    func waypointV(_ v: Double, _ pts: [(Double, Double, Double)]) -> NSValue { waypoint(v, pts) }

    // MARK: - 周四 · 林荫深色：夜里的花草 + 萤火虫（不要树干）

    mutating func woodNight(_ s: SceneLayers) {
        skyGradient(s, [(0, "#1d3a31"), (0.4, "#17322a"), (0.72, "#122a23"), (1, "#0f231d")])
        glowL(s.far, 330, 10, 200, 160, (190, 225, 215), 0.14)
        // 顶部虚化的树冠：两层，错开慢慢晃
        for k in 0..<2 {
            var blobs: [(CGFloat, CGFloat, CGFloat, CGColor)] = []
            for _ in 0..<17 {
                let sz = rnd(30, 90)
                let c = [(20.0, 50.0, 40.0), (28, 62, 48), (14, 38, 30)][Int(rnd(0, 2.999))]
                blobs.append((CGFloat(rnd(-30, 380)), CGFloat(rnd(-50, 50)), CGFloat(sz / 2), col(c.0, c.1, c.2, rnd(0.35, 0.7))))
            }
            let img = SkinTexture.draw(key: "canopy|\(k)", size: CGSize(width: 440, height: 160), scale: 1, blur: 9, pad: 0) { ctx in
                for (x, y, r, c) in blobs {
                    ctx.setFillColor(c); ctx.fillEllipse(in: CGRect(x: x + 30 - r, y: y + 60 - r, width: 2 * r, height: 2 * r))
                }
            }
            let l = imageLayer(img, CGRect(x: -30, y: -60, width: 440, height: 160))
            s.far.addSublayer(l)
            let amp = 3.0 + Double(k)
            loop(l, "transform.translation.x", period: 2 * (6 + Double(k) * 2), phase: Double(k) * 0.4) { v in -amp + 2 * amp * self.swing(v) }
        }
        // 两道淡淡的月光
        for (x, w) in [(150.0, 40.0), (240, 26)] {
            let img = SkinTexture.draw(key: "moonbeam|\(x)", size: CGSize(width: 380, height: 640), scale: 1, blur: 12, pad: 20) { ctx in
                let p = CGMutablePath()
                p.move(to: CGPoint(x: x, y: -20)); p.addLine(to: CGPoint(x: x + w, y: -20))
                p.addLine(to: CGPoint(x: x + w - 120, y: 640)); p.addLine(to: CGPoint(x: x - 170, y: 640)); p.closeSubpath()
                ctx.fillGradient(p, stops: [(0, self.col(190, 230, 220, 0.10)), (0.9, self.col(190, 230, 220, 0))], from: CGPoint(x: x, y: -20), to: CGPoint(x: x - 140, y: 640))
            }
            let l = imageLayer(img, CGRect(x: -20, y: -20, width: 420, height: 680))
            s.far.addSublayer(l)
            pulse(l, "opacity", period: 2 * rnd(8, 12), phase: rnd(0, 1), from: 0.4, to: 1)
        }
        for k in 0..<3 {
            mistBand(s.floor, x: -80 + CGFloat(k) * 60, y: 540 + CGFloat(k) * 22, w: 420, h: 60, rgb: (150, 195, 185), a: 0.16, sway: 40,
                     period: 2 * (30 + 11 * Double(k)), phase: Double(k) * 0.2)
        }
        // 草丛：后排（月光下偏灰绿）、前排剪影，一阵阵风
        for (layer, (y0, hmin, hmax, colr, step)) in [(612.0, 16.0, 38.0, "#1f3d33", 4.5), (628, 10, 30, "#0b1b16", 3.5)].enumerated() {
            let blades = CGMutablePath()
            var bx = -4.0
            while bx < 388 {
                let h = rnd(hmin, hmax), lean = rnd(-6, 6)
                blades.move(to: CGPoint(x: bx, y: 700))
                blades.addQuadCurve(to: CGPoint(x: bx + lean, y: y0 - h), control: CGPoint(x: bx + lean * 0.3, y: y0 - h * 0.5))
                blades.addQuadCurve(to: CGPoint(x: bx + 3, y: 700), control: CGPoint(x: bx + 1.5 + lean * 0.3, y: y0 - h * 0.5))
                blades.closeSubpath()
                bx += rnd(step * 0.6, step * 1.4)
            }
            let g = CALayer()
            g.frame = CGRect(x: 0, y: 540, width: 388, height: 160)
            g.anchorPoint = CGPoint(x: 0.5, y: 1)
            g.position = CGPoint(x: 194, y: 700)
            var t = CGAffineTransform(translationX: 0, y: -540)
            g.addSublayer(shape(blades.copy(using: &t) ?? blades, fill: hex(colr)))
            s.floor.addSublayer(g)
            let amp = 3.0 + Double(layer)
            loop(g, "transform", period: 2 * (4.2 + Double(layer) * 1.3), phase: Double(layer) * 0.3) { v in
                var tr = CATransform3DIdentity
                tr.m21 = CGFloat(tan((-amp + 2 * amp * self.swing(v)) * .pi / 180))
                return NSValue(caTransform3D: tr)
            }
            if layer == 0 { nightFlowers(s.floor) }
        }
        // 萤火虫：近处大而亮、远处小而暗；沿几条正弦叠出的弯路飞，按各自节奏一闪（有的连闪两下）
        for i in 0..<30 {
            let near = i < 12
            let x0 = rnd(20, 360), y0 = rnd(near ? 330 : 200, 625)
            let a1 = rnd(30, 70), a2 = rnd(10, 26), b1 = rnd(18, 40), b2 = rnd(6, 16)
            let p = (0..<4).map { _ in rnd(0, 6.28) }
            let period = rnd(18, 34)
            let sz = near ? rnd(2.6, 3.6) : rnd(1.4, 2.2)
            let fly = CALayer()
            s.floor.addSublayer(fly)
            loop(fly, "position", period: period, phase: rnd(0, 1), samples: 48) { v in
                self.pt(x0 + a1 * sin(2 * .pi * v + p[0]) + a2 * sin(6 * .pi * v + p[1]),
                        y0 + b1 * sin(4 * .pi * v + p[2]) + b2 * cos(2 * .pi * v + p[3]))
            }
            let light = CALayer()
            fly.addSublayer(light)
            light.addSublayer(radial(0, 0, sz * 9, sz * 9, col(190, 255, 110, near ? 0.28 : 0.14), stops: [(0, 1), (1, 0)]))
            light.addSublayer(radial(0, 0, sz * 3, sz * 3, col(214, 255, 120, 0.85), stops: [(0, 1), (1, 0)]))
            light.addSublayer(shape(ellipse(0, 0, sz / 2, sz / 2), fill: hex("#f1ffb8")))
            let double = rnd(0, 1) < 0.35
            let blink: (times: [Double], values: [Double]) = double
                ? ([0, 0.5, 0.53, 0.56, 0.59, 0.72, 1], [0, 0, 1, 0.15, 1, 0, 0])
                : ([0, 0.58, 0.63, 0.7, 1], [0, 0, 1, 0.85, 0])
            table(light, "opacity", period: rnd(2.6, 5.6), phase: rnd(0, 1), blink)
            light.opacity = rnd(0, 1) < 0.4 ? 1 : 0   // 静态快照（复制图、离屏截图）里约四成亮着
            if !near { fly.opacity = 0.75 }
        }
    }

    /// 夜里开的白花（月见草）和蒲公英绒球：茎随风摆，花瓣微微反光；偶尔有蒲公英种子被风带走。
    mutating func nightFlowers(_ parent: CALayer) {
        for _ in 0..<11 {
            let x = rnd(10, 370), h = rnd(34, 70)
            let stem = CALayer()
            stem.position = CGPoint(x: x, y: 640)
            parent.addSublayer(stem)
            let bend = rnd(-6, 6)
            let sp = CGMutablePath()
            sp.move(to: .zero); sp.addQuadCurve(to: CGPoint(x: 0, y: -h), control: CGPoint(x: bend, y: -h / 2))
            stem.addSublayer(shape(sp, fill: nil, stroke: hex("#1f3a30"), width: 1.2))
            let head = CALayer()
            head.position = CGPoint(x: 0, y: -h)
            stem.addSublayer(head)
            if rnd(0, 1) < 0.65 {
                head.addSublayer(radial(0, 0, 9, 9, col(230, 245, 220, 0.35), stops: [(0, 1), (1, 0)]))
                for a in stride(from: 0.0, to: 360, by: 72) {
                    let pet = shape(ellipse(0, -4, 2.6, 4.2), fill: col(236, 240, 226, 0.82))
                    pet.transform = CATransform3DMakeRotation(a * .pi / 180, 0, 0, 1)
                    head.addSublayer(pet)
                }
                head.addSublayer(shape(ellipse(0, 0, 1.6, 1.6), fill: hex("#f4e48a")))
            } else {
                head.addSublayer(shape(ellipse(0, 0, 6.5, 6.5), fill: col(230, 240, 235, 0.10)))
                let rays = CGMutablePath()
                for a in stride(from: 0.0, to: 360, by: 20) {
                    rays.move(to: .zero); rays.addLine(to: CGPoint(x: 6.5 * cos(a * .pi / 180), y: 6.5 * sin(a * .pi / 180)))
                }
                head.addSublayer(shape(rays, fill: nil, stroke: col(232, 240, 236, 0.55), width: 0.5))
                head.addSublayer(shape(ellipse(0, 0, 1, 1), fill: hex("#d8e4dc")))
            }
            let amp = rnd(3, 6)
            loop(stem, "transform.rotation.z", period: 2 * rnd(3.4, 5.2), phase: rnd(0, 1)) { v in (-amp + 2 * amp * self.swing(v)) * .pi / 180 }
        }
        for k in 0..<5 {
            let seedL = CALayer()
            let p = CGMutablePath()
            for a in stride(from: 200.0, through: 340, by: 28) {
                p.move(to: .zero); p.addLine(to: CGPoint(x: 3 * cos(a * .pi / 180), y: -3 - 2 * pow(sin(a * .pi / 180), 2)))
            }
            p.move(to: .zero); p.addLine(to: CGPoint(x: 0, y: 4))
            seedL.addSublayer(shape(p, fill: nil, stroke: col(232, 240, 236, 0.6), width: 0.4))
            let sway = CALayer()
            sway.addSublayer(seedL)
            loop(seedL, "transform.translation.x", period: 4.4, phase: Double(k) * 0.12) { v in -6 + 12 * self.swing(v) }
            parent.addSublayer(sway)
            drift(sway, x: rnd(40, 320), y: 590, dx: rnd(80, 160), dy: -rnd(140, 260), period: rnd(14, 22), phase: rnd(0, 1), maxOpacity: 0.9)
        }
    }
}
