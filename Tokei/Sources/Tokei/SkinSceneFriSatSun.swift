import AppKit
import QuartzCore

// 周五 · 流金（银杏大道）、周六 · 沙丘、周日 · 朝阳 —— 2026-11-08 效果图 v12 定稿。

extension SceneBuilder {
    // MARK: - 周五 · 流金：散景树冠、逆光、钟摆飘落的银杏叶、近处虚化的大叶子、落叶地面（深色：路灯光束、城市散景）

    mutating func ginkgoV2(_ s: SceneLayers) {
        if dark {
            skyGradient(s, [(0, "#2c2114"), (0.4, "#2a1f12"), (0.7, "#251a10"), (1, "#1e150c")])
        } else {
            skyGradient(s, [(0, "#f5e3c0"), (0.38, "#f8ecd6"), (0.66, "#f7eedf"), (1, "#efdcc0")])
        }
        // 顶部虚化的金色树冠：一团团散景光斑，随风明暗
        for _ in 0..<46 {
            let sz = rnd(16, 80)
            let y = abs(gauss(70)) - 30
            let c = [(245.0, 196.0, 72.0), (240, 176, 50), (252, 222, 128), (230, 160, 40)][Int(rnd(0, 3.999))]
            let a = rnd(0.25, 0.65) * (dark ? 0.55 : 1)
            let b = radial(rnd(-20, 400), y, sz / 2, sz / 2, col(c.0, c.1, c.2, a), stops: [(0, 1), (0.7, 1), (0.88, 0.6), (1, 0)])
            s.far.addSublayer(b)
            pulse(b, "opacity", period: 2 * rnd(3, 8), phase: rnd(0, 1), from: rnd(0.4, 0.7), to: 1)
        }
        if !dark {
            // 右上逆光 + 镜头光斑
            glowL(s.far, 338, 26, 190, 170, (255, 236, 180), 0.75)
            glowL(s.far, 338, 26, 34, 34, (255, 255, 245), 1, mid: 0.8, midAt: 0.6)
            let streak = CAGradientLayer()
            streak.frame = CGRect(x: 150, y: 23, width: 380, height: 3)
            streak.colors = [col(255, 250, 230, 0), col(255, 250, 230, 0.8), col(255, 250, 230, 0)]
            streak.startPoint = CGPoint(x: 0, y: 0.5); streak.endPoint = CGPoint(x: 1, y: 0.5)
            s.far.addSublayer(streak)
            for (x, y, sz, c, a) in [(270.0, 100.0, 34.0, (255.0, 210.0, 140.0), 0.28), (214, 170, 20, (200, 220, 255), 0.22),
                                     (160, 236, 46, (255, 190, 120), 0.16), (120, 290, 14, (255, 240, 200), 0.3)] {
                let g = radial(x, y, sz / 2, sz / 2, col(c.0, c.1, c.2, a), stops: [(0, 0.4), (0.6, 0.4), (0.85, 1), (1, 0)])
                s.far.addSublayer(g)
                pulse(g, "opacity", period: 2 * rnd(6, 10), phase: rnd(0, 1), from: 0.5, to: 1)
            }
        } else {
            // 路灯：一束暖光从右上照下来；远处城市的灯虚化成光点
            glowL(s.far, 330, -10, 120, 90, (255, 206, 130), 0.7)
            let img = SkinTexture.draw(key: "lampcone", size: CGSize(width: 380, height: 640), scale: 1, blur: 18, pad: 30) { ctx in
                let p = CGMutablePath()
                p.move(to: CGPoint(x: 300, y: -10)); p.addLine(to: CGPoint(x: 360, y: -10))
                p.addLine(to: CGPoint(x: 380, y: 640)); p.addLine(to: CGPoint(x: 40, y: 640)); p.closeSubpath()
                ctx.fillGradient(p, stops: [(0, self.col(255, 200, 120, 0.32)), (0.55, self.col(255, 190, 110, 0.12)), (0.95, self.col(255, 190, 110, 0))],
                                 from: CGPoint(x: 330, y: -10), to: CGPoint(x: 280, y: 640))
            }
            s.far.addSublayer(imageLayer(img, CGRect(x: -30, y: -30, width: 440, height: 700)))
            for _ in 0..<26 {
                let sz = rnd(6, 20)
                let c = [(255.0, 200.0, 120.0), (255, 230, 180), (255, 170, 90), (200, 220, 255)][Int(rnd(0, 3.999))]
                let b = radial(rnd(0, 380), rnd(430, 560), sz / 2, sz / 2, col(c.0, c.1, c.2, 0.5), stops: [(0, 1), (0.6, 1), (0.85, 0.5), (1, 0)])
                s.floor.addSublayer(b)
                pulse(b, "opacity", period: 2 * rnd(4, 9), phase: rnd(0, 1), from: 0.5, to: 1)
            }
        }
        // 地面：铺满落叶（一张静态图），上面有晃动的光斑
        var leafSpecs: [(CGFloat, CGFloat, CGFloat, CGFloat, CGColor)] = []
        let leafCols = dark ? ["#7a5520", "#6a481a", "#8a6226", "#5a3c14"] : ["#f2c04a", "#e8a93a", "#f6d470", "#d99a30", "#c88a2a"]
        for _ in 0..<150 {
            leafSpecs.append((CGFloat(rnd(-10, 390)), CGFloat(rnd(588, 650)), CGFloat(rnd(0, 360)), CGFloat(rnd(0.35, 0.6)),
                              hex(leafCols[Int(rnd(0, Double(leafCols.count) - 0.001))])))
        }
        let groundImg = SkinTexture.draw(key: "gingkoground|\(dark)", size: CGSize(width: 400, height: 130), scale: 2) { ctx in
            ctx.translateBy(x: 10, y: -580)
            let g = SVGPath.path("M-10 700 L-10 596 C 120 588 260 592 390 598 L390 700Z")
            ctx.fillGradient(g, stops: dark ? [(0, self.hex("#3e2c14")), (1, self.hex("#2c1f0e"))] : [(0, self.hex("#e8c27a")), (1, self.hex("#d9a85a"))],
                             from: CGPoint(x: 0, y: 590), to: CGPoint(x: 0, y: 700))
            let leaf = SVGPath.path("M0 4 C -9 2 -16 -5 -15 -14 C -9 -11 -4 -12 0 -8 C 4 -12 9 -11 15 -14 C 16 -5 9 2 0 4Z")
            for (x, y, a, sc, c) in leafSpecs {
                ctx.saveGState()
                ctx.translateBy(x: x, y: y); ctx.rotate(by: a * .pi / 180); ctx.scaleBy(x: sc, y: sc)
                ctx.addPath(leaf); ctx.setFillColor(c); ctx.fillPath()
                ctx.restoreGState()
            }
        }
        s.floor.addSublayer(imageLayer(groundImg, CGRect(x: -10, y: 580, width: 400, height: 130)))
        if dark {
            glowL(s.floor, 250, 612, 180, 34, (255, 190, 110), 0.35)
        } else {
            for _ in 0..<6 {
                let w = rnd(60, 110)
                mistBand(s.floor, x: CGFloat(rnd(-40, 320)), y: CGFloat(rnd(588, 625)), w: CGFloat(w), h: 24, rgb: (255, 246, 210), a: 0.55,
                         sway: rnd(8, 18), period: 2 * rnd(7, 12), phase: rnd(0, 1))
            }
        }
        // 银杏叶：钟摆式飘落（左右摆荡 + 翻面）；另有近处虚化的大叶子偶尔快速掠过（景深）
        let leafImg = ginkgoImage(dark ? ("#f0c050", "#c98a26", "#8a5c16") : ("#f8d45c", "#e3a52e", "#b9811f"), blur: 0)
        for _ in 0..<10 {
            let d = rnd(15, 24)
            pendulumLeaf(s.far, leafImg, size: rnd(13, 20), x: rnd(10, 350), period: d, phase: rnd(0, 1), dx: rnd(-60, 60), sway: rnd(16, 30),
                         swayPeriod: 2 * rnd(2.2, 3.6))
        }
        let fgImg = ginkgoImage(("#f3c64c", "#d89a2a", "#a87318"), blur: 5)
        for (x, d, dl) in [(60.0, 26.0, 4.0), (280, 33, 19)] {
            pendulumLeaf(s.far, fgImg, size: 64, x: x, period: d, phase: dl / d, dx: 80, sway: 40, swayPeriod: 4.8,
                         y0: -90, y1: 720, foreground: true, opacity: dark ? 0.5 : 0.75)
        }
    }

    /// 银杏叶（扇形、带叶柄和叶脉，金色渐变）。画布 34×36，叶子中心在 (17, 18)。
    func ginkgoImage(_ c: (String, String, String), blur: CGFloat) -> CGImage? {
        SkinTexture.draw(key: "ginkgo|\(c.0)|\(blur)", size: CGSize(width: 34, height: 36), scale: 3, blur: blur, pad: blur * 2) { ctx in
            ctx.translateBy(x: 17, y: 18)
            ctx.strokeSVG("M0 15 L0 4", self.hex(c.2), width: 1.2)
            ctx.fillGradient(SVGPath.path("M0 4 C -9 2 -16 -5 -15 -14 C -9 -11 -4 -12 -1 -9 L0 -6 L1 -9 C 4 -12 9 -11 15 -14 C 16 -5 9 2 0 4Z"),
                             stops: [(0, self.hex(c.0)), (1, self.hex(c.1))], from: CGPoint(x: 0, y: -14), to: CGPoint(x: 0, y: 4))
            ctx.strokeSVG("M0 3 L-9 -10 M0 3 L-4 -10 M0 3 L4 -10 M0 3 L9 -10", self.hex(c.2, 0.5), width: 0.4)
        }
    }

    /// 钟摆式落叶：整体往下飘（可带横向漂移），绕上方一点左右摆荡，同时翻面（左右压扁）。
    /// foreground：近处的大叶子——大部分时间在画面外，只在周期最后 24% 快速掠过。
    mutating func pendulumLeaf(_ parent: CALayer, _ img: CGImage?, size: Double, x: Double, period: Double, phase: Double, dx: Double,
                               sway: Double, swayPeriod: Double, y0: Double = -40, y1: Double = 690, foreground: Bool = false, opacity: Double = 1) {
        let mover = CALayer()
        parent.addSublayer(mover)
        if foreground {
            let a = CAKeyframeAnimation(keyPath: "position")
            a.values = [pt(x, y0), pt(x, y0), pt(x + dx, y1)]
            a.keyTimes = [0, 0.76, 1]
            a.duration = period; a.repeatCount = .infinity; a.beginTime = -period * (1000 + phase); a.isRemovedOnCompletion = false
            mover.add(a, forKey: "position")
            mover.position = CGPoint(x: x, y: y0)
            table(mover, "opacity", period: period, phase: phase, ([0, 0.76, 0.78, 1], [0, 0, opacity, opacity]))
        } else {
            drift(mover, x: x, y: y0, dx: dx, dy: y1 - y0, period: period, phase: phase, maxOpacity: opacity)
        }
        let pend = CALayer()
        pend.position = CGPoint(x: size / 2, y: -0.6 * size)
        mover.addSublayer(pend)
        let r = 30.0
        loop(pend, "transform", period: swayPeriod, phase: rnd(0, 1)) { v in
            let w = -1 + 2 * self.swing(v)
            return NSValue(caTransform3D: CATransform3DRotate(CATransform3DMakeTranslation(sway * w, 0, 0), r * w * .pi / 180, 0, 0, 1))
        }
        let leaf = imageLayer(img, CGRect(x: -size / 2, y: 0.6 * size, width: size, height: size * 36 / 34))
        pend.addSublayer(leaf)
        loop(leaf, "transform.scale.x", period: 2 * rnd(0.9, 1.6), phase: rnd(0, 1)) { v in 1 - 0.82 * self.swing(v) }
    }

    // MARK: - 周六 · 沙丘：亮面 / 阴影面被锐利脊线分开、风卷细沙、远处小驼队（深色：右侧柔和银河、星空）

    mutating func duneV2(_ s: SceneLayers) {
        let lit: [String], shade: [String], rip: String, far: [String], cam: String
        if dark {
            skyGradient(s, [(0, "#121630"), (0.35, "#1b1f3d"), (0.62, "#2a2847"), (0.8, "#3a304a"), (1, "#3a2f45")])
            // 银河：右侧一条柔和的光带，星星沿光带更密（表盘背后只留干净的星空）
            let band = SkinTexture.draw(key: "milkyband", size: CGSize(width: 150, height: 560), scale: 1, blur: 10, pad: 30) { ctx in
                if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                      colors: [self.col(200, 200, 255, 0), self.col(214, 206, 240, 0.16), self.col(255, 226, 210, 0.13), self.col(200, 200, 255, 0)] as CFArray,
                                      locations: [0, 0.38, 0.56, 1]) {
                    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 150, y: 0), options: [])
                }
            }
            let bl = imageLayer(band, CGRect(x: 246, y: -90, width: 210, height: 620))
            bl.setAffineTransform(CGAffineTransform(rotationAngle: 14 * .pi / 180))
            s.floor.addSublayer(bl)
            starField(s.floor, n: 380, rect: CGRect(x: 0, y: 0, width: 380, height: 470), r: (0.25, 0.65), colors: ["#ffffff", "#e6e9ff", "#fff1db"], a: (0.3, 0.85),
                      band: (300, 470, 400, -20, 14))
            starField(s.floor, n: 120, rect: CGRect(x: 0, y: 0, width: 380, height: 470), r: (0.3, 0.9), colors: ["#ffffff", "#d6dcff", "#ffe8cc"], a: (0.3, 0.9))
            brightStars(s.floor, [(40, 60, 1.2), (150, 30, 1.0), (330, 140, 1.2), (90, 200, 0.9), (260, 260, 1.0)])
            meteorV2(s.floor, x: 250, y: 40, dx: -170, dy: 120, angle: 145, length: 90, period: 23, phase: 14.0 / 23)
            let hz = CAGradientLayer()
            hz.frame = CGRect(x: 0, y: 410, width: 380, height: 60)
            hz.colors = [col(120, 90, 120, 0), col(120, 90, 120, 0.35), col(120, 90, 120, 0)]
            hz.locations = [0, 0.7, 1]
            hz.startPoint = CGPoint(x: 0.5, y: 0); hz.endPoint = CGPoint(x: 0.5, y: 1)
            s.floor.addSublayer(hz)
            far = ["#3c3a5c", "#34324f"]
            lit = ["#5a5a7e", "#535376", "#5f6084"]; shade = ["#2a2944", "#26253f", "#2c2b47"]; rip = "#24233c"; cam = "#1a1930"
        } else {
            skyGradient(s, [(0, "#cfdde6"), (0.26, "#dfe3df"), (0.48, "#efe4d4"), (0.66, "#f6dfc6"), (1, "#f3d6b8")])
            glowL(s.far, 300, 70, 200, 180, (255, 248, 226), 0.55)
            glowL(s.far, 300, 70, 46, 46, (255, 253, 244), 1, mid: 0.7, midAt: 0.35)
            let hz = CAGradientLayer()
            hz.frame = CGRect(x: 0, y: 400, width: 380, height: 70)
            hz.colors = [col(255, 236, 210, 0), col(255, 236, 210, 0.7), col(255, 236, 210, 0)]
            hz.locations = [0, 0.7, 1]
            hz.startPoint = CGPoint(x: 0.5, y: 0); hz.endPoint = CGPoint(x: 0.5, y: 1)
            s.floor.addSublayer(hz)
            far = ["#ecd2b6", "#e6c29e"]
            lit = ["#f0c896", "#eebf89", "#f3cd9d"]; shade = ["#d29a68", "#c98c5a", "#d8a271"]; rip = "#c2875a"; cam = "#7a5a46"
        }
        // 远处沙丘 + 驼队（很小、走在远处脊线上，一颠一颠，约三分钟走过；白天有长影子）
        s.floor.addSublayer(shape(SVGPath.path("M-6 700 L-6 462 C 60 448 120 440 190 452 S 320 446 386 456 L386 700Z"), fill: hex(far[0])))
        s.floor.addSublayer(shape(SVGPath.path("M-6 700 L-6 476 C 80 466 160 470 230 462 S 340 470 386 474 L386 700Z"), fill: hex(far[1])))
        let camel = SVGPath.path("M0 0 L1 -9 C 1 -14 5 -16 8 -14 C 10 -21 15 -21 17 -15 C 19 -19 23 -19 24 -13 L26 -12 L30 -20 L33 -21 L34 -18 L31 -16 L28 -7 L27 0 "
                                 + "L25.5 0 L25.5 -6 L22 -6 L22 0 L20.5 0 L20.5 -6 L6 -6 L6 0 L4.5 0 L4.5 -6 L2.5 -6 L2.5 0Z")
        let caravan = CALayer()
        caravan.transform = CATransform3DMakeScale(0.55, 0.55, 1)
        let mover = CALayer()
        mover.addSublayer(caravan)
        s.floor.addSublayer(mover)
        loop(mover, "position", period: 170, phase: 70.0 / 170, samples: 2, still: true) { v in self.pt(420 - 530 * v, 459) }
        for (i, (cx, cy)) in [(0.0, 0.0), (36, 1), (70, 0), (102, 1)].enumerated() {
            if !dark {
                let sh = shape(camel, fill: hex(cam), at: CGPoint(x: cx + 10, y: cy))
                var t = CATransform3DMakeScale(-1, -0.3, 1)
                t.m21 = CGFloat(tan(-60 * Double.pi / 180)) * 0.3
                sh.transform = t
                sh.opacity = 0.25
                caravan.addSublayer(sh)
            }
            let c = shape(camel, fill: hex(cam), at: CGPoint(x: cx, y: cy))
            c.transform = CATransform3DMakeScale(-1, 1, 1)
            caravan.addSublayer(c)
            loop(c, "transform.translation.y", period: 1.1, phase: Double(i) * 0.18) { v in -1.4 * self.swing(v) }
        }
        let walker = CGMutablePath()
        walker.addPath(ellipse(-8, -17, 2, 2))
        walker.addPath(SVGPath.path("M-10 -15 L-6 -15 L-6 -6 L-7 0 L-8.5 0 L-8 -6 L-9 0 L-10.5 0 L-10 -6Z"))
        let wl = shape(walker, fill: hex(cam))
        caravan.addSublayer(wl)
        loop(wl, "transform.translation.y", period: 1.0) { v in -1.4 * self.swing(v) }
        // 中景、近景沙丘：一张静态图（亮面竖向渐变、脊线一侧的阴影面、细细的沙纹）
        var ripples: [(Int, Double, Double)] = []
        for k in 0..<3 { for _ in 0..<10 { ripples.append((k, rnd(-10, 360), rnd(510 + Double(k) * 40, 640))) } }
        let dunes: [(String, String)] = [
            ("M-6 700 L-6 532 C 40 522 90 500 140 488 C 180 496 230 522 280 560 C 320 590 360 610 386 616 L386 700Z",
             "M140 488 C 180 496 230 522 280 560 C 320 590 360 610 386 616 L386 700 L250 700 C 232 602 206 566 176 538 C 160 522 148 506 140 488Z"),
            ("M170 700 C 220 592 270 550 330 522 C 350 526 370 532 386 536 L386 700Z", ""),
            ("M-6 700 L-6 608 C 50 600 120 590 190 586 C 240 594 300 610 386 620 L386 700Z", "")]
        let topC = dark ? "#8a8bb0" : "#fff3e0"
        let duneImg = SkinTexture.draw(key: "dunes|\(dark)", size: CGSize(width: 400, height: 230), scale: 2) { ctx in
            ctx.translateBy(x: 10, y: -470)
            for (k, (d1, d2)) in dunes.enumerated() {
                let p1 = SVGPath.path(d1)
                ctx.addPath(p1); ctx.setFillColor(self.hex(lit[k])); ctx.fillPath()
                let box = p1.boundingBoxOfPath
                ctx.fillGradient(p1, stops: [(0, self.hex(topC, 0.55)), (0.35, self.hex(lit[k], 0)), (1, self.col(0, 0, 0, 0.08))],
                                 from: CGPoint(x: 0, y: box.minY), to: CGPoint(x: 0, y: min(box.maxY, 660)))
                for (kk, x, y) in ripples where kk == k {
                    ctx.move(to: CGPoint(x: x, y: y)); ctx.addQuadCurve(to: CGPoint(x: x + 36, y: y - 1), control: CGPoint(x: x + 18, y: y - 4))
                }
                ctx.setStrokeColor(self.hex(rip, 0.35)); ctx.setLineWidth(0.8); ctx.strokePath()
                if !d2.isEmpty {
                    let p2 = SVGPath.path(d2)
                    ctx.addPath(p2); ctx.setFillColor(self.hex(shade[k])); ctx.fillPath()
                    let b2 = p2.boundingBoxOfPath
                    ctx.fillGradient(p2, stops: [(0, self.col(0, 0, 0, 0.18)), (0.5, self.col(0, 0, 0, 0)), (1, self.hex(topC, 0.12))],
                                     from: CGPoint(x: b2.minX, y: 0), to: CGPoint(x: b2.maxX, y: 0))
                }
            }
        }
        s.floor.addSublayer(imageLayer(duneImg, CGRect(x: -10, y: 470, width: 400, height: 230)))
        // 风从脊线卷起细沙，一阵一阵
        for (px, py) in [(140.0, 488.0), (330, 522), (190, 586)] {
            let gust = CALayer()
            s.floor.addSublayer(gust)
            for _ in 0..<12 {
                let d = rnd(1.4, 2.6)
                let g = CALayer()
                g.bounds = CGRect(x: 0, y: 0, width: rnd(5, 12), height: 1.2)
                g.cornerRadius = 0.6
                g.backgroundColor = dark ? col(170, 170, 210, 0.8) : col(255, 236, 206, 0.8)
                gust.addSublayer(g)
                drift(g, x: px + rnd(-14, 4), y: py + rnd(-2, 3), dx: rnd(40, 110), dy: rnd(-14, 4), period: d, phase: rnd(0, 1), maxOpacity: 0.9)
            }
            table(gust, "opacity", period: rnd(8, 12), phase: rnd(0, 1), ([0, 0.35, 0.5, 0.66, 1], [0.1, 0.2, 1, 0.85, 0.1]))
        }
    }

    /// 流星：偶尔一颗（大部分时间看不见），拖尾渐细。
    func meteorV2(_ parent: CALayer, x: Double, y: Double, dx: Double, dy: Double, angle: Double, length: Double, period: Double, phase: Double) {
        let m = CAGradientLayer()
        m.colors = [col(255, 255, 255, 0), col(255, 255, 255, 0.9)]
        m.startPoint = CGPoint(x: 0, y: 0.5); m.endPoint = CGPoint(x: 1, y: 0.5)
        m.bounds = CGRect(x: 0, y: 0, width: length, height: 2)
        m.anchorPoint = CGPoint(x: 1, y: 0.5)
        m.cornerRadius = 1
        m.setAffineTransform(CGAffineTransform(rotationAngle: angle * .pi / 180))
        parent.addSublayer(m)
        let p = CAKeyframeAnimation(keyPath: "position")
        p.values = [pt(x, y), pt(x, y), pt(x + dx, y + dy), pt(x + dx, y + dy)]
        p.keyTimes = [0, 0.93, 0.975, 1]
        p.duration = period; p.repeatCount = .infinity; p.beginTime = -period * (1000 + phase); p.isRemovedOnCompletion = false
        m.add(p, forKey: "position")
        m.position = CGPoint(x: x, y: y)
        table(m, "opacity", period: period, phase: phase, ([0, 0.93, 0.94, 0.975, 1], [0, 0, 1, 0, 0]))
    }

    // MARK: - 周日 · 朝阳：太阳低挂在云海上、下沿被照亮的高积云、雁阵、热气球一直上升并不时喷火（深色：黎明前）

    mutating func sunriseV2(_ s: SceneLayers) {
        let cloudTop: (Double, Double, Double), cloudBot: (Double, Double, Double), ca: Float, sea: (Double, Double, Double), hills: [String]
        let bal: [(String, String, String, String)]
        if dark {
            skyGradient(s, [(0, "#14152e"), (0.28, "#1f1d3c"), (0.5, "#3a2a4f"), (0.64, "#7a3f5e"), (0.72, "#c8705f"), (0.76, "#e39a6c"), (0.84, "#5a3550"), (1, "#352540")])
            glowL(s.floor, 250, 470, 300, 80, (255, 150, 110), 0.35)
            starField(s.floor, n: 120, rect: CGRect(x: 0, y: 0, width: 380, height: 330), r: (0.3, 0.85), colors: ["#ffffff", "#e8e6ff"], a: (0.25, 0.9))
            brightStars(s.floor, [(60, 70, 1.0), (200, 40, 1.1)])
            glowL(s.floor, 320, 362, 14, 14, (255, 220, 190), 0.35)                       // 启明星
            s.floor.addSublayer(shape(ellipse(320, 362, 2, 2), fill: hex("#fffbe9")))
            cloudTop = (58, 40, 72); cloudBot = (240, 140, 120); ca = 0.9; sea = (110, 70, 110); hills = ["#3a2944", "#2a1f36"]
            bal = [("#4a3048", "#2a1d33", "#3a2840", "#1a1424"), ("#3c2c48", "#251c32", "#30243e", "#1a1424"), ("#5a3e58", "#3e2c46", "#4a3650", "#2a2034")]
        } else {
            skyGradient(s, [(0, "#c9d6ea"), (0.24, "#dcdbe6"), (0.46, "#f1dcd4"), (0.62, "#fbd8b8"), (0.72, "#ffdcae"), (1, "#fbe2c6")])
            glowL(s.floor, 250, 446, 380, 260, (255, 206, 140), 0.55)
            glowL(s.floor, 250, 446, 120, 110, (255, 236, 190), 0.9)
            // 淡淡的晨光光束（静态图，整体慢慢明暗）
            let rays = SkinTexture.draw(key: "sunrays", size: CGSize(width: 380, height: 640), scale: 1, blur: 4, pad: 10) { ctx in
                for a in stride(from: 200.0, to: 345, by: 16) {
                    let a0 = (a - 2) * .pi / 180, a1 = (a + 2) * .pi / 180
                    let p = CGMutablePath()
                    p.move(to: CGPoint(x: 250, y: 446))
                    p.addLine(to: CGPoint(x: 250 + 600 * cos(a0), y: 446 + 600 * sin(a0)))
                    p.addLine(to: CGPoint(x: 250 + 600 * cos(a1), y: 446 + 600 * sin(a1)))
                    p.closeSubpath()
                    ctx.saveGState(); ctx.addPath(p); ctx.clip()
                    if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                          colors: [self.col(255, 244, 220, 0.16), self.col(255, 244, 220, 0.16), self.col(255, 244, 220, 0)] as CFArray, locations: [0, 0.1, 1]) {
                        ctx.drawRadialGradient(g, startCenter: CGPoint(x: 250, y: 446), startRadius: 0, endCenter: CGPoint(x: 250, y: 446), endRadius: 300, options: [])
                    }
                    ctx.restoreGState()
                }
            }
            let rl = imageLayer(rays, CGRect(x: -10, y: -10, width: 400, height: 660))
            s.floor.addSublayer(rl)
            pulse(rl, "opacity", period: 28, phase: 0.1, from: 0.5, to: 1)
            daySun(s.floor, cx: 250, cy: 446, scale: 1.15)
            cloudTop = (190, 170, 205); cloudBot = (255, 196, 160); ca = 0.75; sea = (255, 238, 226); hills = ["#d9b9b8", "#c8a2a8"]
            bal = [("#ffb48a", "#e05a3a", "#ffd76a", "#7a4a36"), ("#a9c6ff", "#4a72b8", "#e8f0ff", "#5a6a86"), ("#f7d48c", "#d8a050", "#fff2d0", "#8a6a4a")]
        }
        // 高积云：下沿被太阳照成粉金、上面偏冷，慢慢飘过
        for (y, w, h, d, ph, seed) in [(110.0, 420, 90, 260.0, 0.15, 5), (196, 380, 70, 320, 0.6, 9), (300, 420, 60, 280, 0.45, 13)] {
            let c = CALayer()
            let size = CGSize(width: w, height: h)
            c.bounds = CGRect(origin: .zero, size: size)
            let a = noiseLayer(w, h, fx: 0.010, fy: 0.028, octaves: 5, seed: seed, rgb: cloudTop, amul: 3.2, aadd: -1.4, vignette: 0.4, at: .zero)
            let b = noiseLayer(w, h, fx: 0.010, fy: 0.028, octaves: 5, seed: seed, rgb: cloudBot, amul: 3.2, aadd: -1.4, vignette: 0.4, at: CGPoint(x: 0, y: 3))
            b.mask = fadeMask(size, [(0, 0), (0.35, 0), (0.75, 1), (1, 1)])
            c.addSublayer(a); c.addSublayer(b)
            c.opacity = ca
            let mover = CALayer()
            mover.addSublayer(c)
            c.frame = CGRect(x: 0, y: 0, width: Double(w), height: Double(h))
            s.far.addSublayer(mover)
            loop(mover, "position", period: d, phase: ph, samples: 2, still: true) { v in self.pt(-Double(w) + (380 + Double(w)) * v, y) }
        }
        // 远处雁阵
        let flock = CALayer()
        s.far.addSublayer(flock)
        let geese = CAKeyframeAnimation(keyPath: "position")
        geese.values = [pt(-60, 170), pt(440, 120), pt(440, 120)]
        geese.keyTimes = [0, 0.45, 1]
        geese.duration = 80; geese.repeatCount = .infinity; geese.beginTime = -80 * (1000 + 12.0 / 80); geese.isRemovedOnCompletion = false
        flock.add(geese, forKey: "position")
        let mirror = CALayer()
        mirror.transform = CATransform3DMakeScale(-1, 1, 1)
        flock.addSublayer(mirror)
        for k in [0, 1, 2, 3, -1, -2] {
            let b = shape(SVGPath.path("M-5 0 Q -2 -3 0 0 Q 2 -3 5 0"), fill: nil, stroke: hex(dark ? "#1e1628" : "#8a6a70"), width: 1,
                          at: CGPoint(x: -Double(k) * 9, y: k == 0 ? 0 : Double(abs(k)) * 5))
            mirror.addSublayer(b)
            loop(b, "transform.scale.y", period: 1.0, phase: Double(abs(k)) * 0.12) { v in 1 - 1.5 * self.swing(v) }
        }
        // 地平线：山头 + 远处的热气球（从云海后面升起）+ 两层流动的云海 + 近处山丘 + 近处两个热气球
        s.floor.addSublayer(shape(ridgePath(y0: 482, amp: 22, base: 0.005), fill: hex(hills[0])))
        balloon(s.floor, bal[2], x: 180, y: 560, scale: 0.42, alpha: 0.62, burn: 7.5, rise: 62, dx: -20, dy: -440, phase: 22.0 / 62, sway: 3.4, swayPeriod: 2 * 11)
        for (y, seed, d, a) in [(462.0, 3, 70.0, Float(0.8)), (500, 7, 90, 0.95)] {
            let n = noiseLayer(560, 110, fx: 0.008, fy: 0.03, octaves: 5, seed: seed, rgb: sea, amul: 2.6, aadd: -0.9, at: CGPoint(x: -90, y: y), opacity: a)
            n.mask = fadeMask(n.bounds.size, [(0, 0), (0.4, 1), (1, 1)])
            s.floor.addSublayer(n)
            loop(n, "transform.translation.x", period: 2 * d, phase: 1.0 / 6) { v in -80 * (1 - self.swing(v)) }
        }
        s.floor.addSublayer(shape(ridgePath(y0: 590, amp: 14, base: 0.006), fill: hex(hills[1])))
        balloon(s.floor, bal[0], x: 74, y: 700, scale: 1.25, alpha: 1, burn: 5.5, rise: 36, dx: 30, dy: -840, phase: 8.0 / 36, sway: 10, swayPeriod: 14)
        balloon(s.floor, bal[1], x: 292, y: 700, scale: 0.74, alpha: 0.88, burn: 6.5, rise: 48, dx: -26, dy: -820, phase: 30.0 / 48, sway: 6, swayPeriod: 18)
    }

    /// 热气球：球面受光（亮点偏向太阳一侧）、竖条纹、吊篮；一直往上升（两头淡入淡出）、左右轻飘；
    /// 每隔几秒喷一次火——燃烧器喷出向上的火舌（底部发蓝、中间亮黄、外圈橙），火光照亮球口内侧和吊篮。
    mutating func balloon(_ parent: CALayer, _ c: (String, String, String, String), x: Double, y: Double, scale: Double, alpha: Double,
                          burn: Double, rise: Double, dx: Double, dy: Double, phase: Double, sway: Double, swayPeriod: Double) {
        let env = SVGPath.path("M0 -30 C 21 -30 28 -12 21 4 C 16 13 7 20 5 24 L-5 24 C -7 20 -16 13 -21 4 C -28 -12 -21 -30 0 -30Z")
        let key = "balloon|\(c.0)|\(c.1)"
        let img = SkinTexture.draw(key: key, size: CGSize(width: 60, height: 72), scale: 4) { ctx in
            ctx.translateBy(x: 30, y: 32)
            ctx.saveGState(); ctx.addPath(env); ctx.clip()
            if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [self.hex(c.0), self.hex(c.1), self.hex(c.1)] as CFArray, locations: [0, 0.65, 1]) {
                ctx.drawRadialGradient(g, startCenter: CGPoint(x: 12, y: -11), startRadius: 0, endCenter: CGPoint(x: 0, y: -3), endRadius: 41,
                                       options: [.drawsAfterEndLocation])
            }
            ctx.setStrokeColor(self.hex(c.2, 0.55))
            for k in [-14.0, -7, 0, 7, 14] {
                ctx.setLineWidth(k == 0 ? 3.2 : 1.2)
                ctx.move(to: CGPoint(x: 0, y: -30)); ctx.addCurve(to: CGPoint(x: k * 0.22, y: 24), control1: CGPoint(x: k, y: -24), control2: CGPoint(x: k * 1.25, y: -6))
                ctx.strokePath()
            }
            ctx.restoreGState()
            ctx.setStrokeColor(self.hex(c.3)); ctx.setLineWidth(0.8)
            ctx.move(to: CGPoint(x: -5, y: 24)); ctx.addLine(to: CGPoint(x: -4, y: 31)); ctx.move(to: CGPoint(x: 5, y: 24)); ctx.addLine(to: CGPoint(x: 4, y: 31)); ctx.strokePath()
            ctx.setFillColor(self.hex(c.3)); ctx.fill(CGRect(x: -4.5, y: 31, width: 9, height: 6))
        }
        let body = CALayer()
        body.transform = CATransform3DMakeScale(scale, scale, 1)
        body.addSublayer(imageLayer(img, CGRect(x: -30, y: -32, width: 60, height: 72)))
        // 喷火：球口内侧被照亮 + 一团暖光 + 向上的火舌
        let fire = CALayer()
        body.addSublayer(fire)
        let innerImg = SkinTexture.draw(key: "balloonglow|\(dark)", size: CGSize(width: 60, height: 72), scale: 3) { ctx in
            ctx.translateBy(x: 30, y: 32)
            ctx.addPath(env); ctx.clip()
            if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [self.col(255, 176, 96, self.dark ? 0.9 : 0.55), self.col(255, 128, 48, 0)] as CFArray, locations: [0, 1]) {
                ctx.drawRadialGradient(g, startCenter: CGPoint(x: 0, y: 24), startRadius: 0, endCenter: CGPoint(x: 0, y: 24), endRadius: 34, options: [])
            }
        }
        fire.addSublayer(imageLayer(innerImg, CGRect(x: -30, y: -32, width: 60, height: 72)))
        fire.addSublayer(radial(0, 27, 11, 9, col(255, 190, 90, 0.45), stops: [(0, 1), (1, 0)]))
        let jet = CALayer()
        jet.position = CGPoint(x: 0, y: 31)
        fire.addSublayer(jet)
        let outer = CAGradientLayer()
        outer.frame = CGRect(x: -3.6, y: -22, width: 7.2, height: 22)
        outer.colors = [col(255, 90, 26, 0), col(255, 138, 42, 0.9), hex("#ffd25a"), hex("#fff7d6")]
        outer.locations = [0, 0.3, 0.65, 1]
        outer.startPoint = CGPoint(x: 0.5, y: 0); outer.endPoint = CGPoint(x: 0.5, y: 1)
        let om = CAShapeLayer()
        om.path = SVGPath.path("M3.6 22 C 0 17 0.6 10 3.6 0 C 6.6 10 7.2 17 3.6 22Z")
        outer.mask = om
        jet.addSublayer(outer)
        jet.addSublayer(shape(SVGPath.path("M0 0 C -1.6 -3 -1.4 -7 0 -13 C 1.4 -7 1.6 -3 0 0Z"), fill: hex("#fffbe8")))
        jet.addSublayer(shape(ellipse(0, -0.6, 1.6, 1), fill: hex("#8ab8ff")))
        loop(jet, "transform.scale.y", period: 0.22) { v in 0.86 + 0.26 * self.swing(v) }
        table(fire, "opacity", period: burn, phase: 0.3, ([0, 0.5, 0.52, 0.55, 0.58, 0.62, 0.66, 0.72, 0.75, 0.78, 1], [0, 0, 1, 0.7, 1, 0.8, 1, 0.85, 1, 0, 0]))
        fire.opacity = 0
        let swayL = CALayer()
        swayL.addSublayer(body)
        loop(swayL, "transform.translation.x", period: swayPeriod, phase: rnd(0, 1)) { v in -sway + 2 * sway * self.swing(v) }
        let mover = CALayer()
        mover.addSublayer(swayL)
        parent.addSublayer(mover)
        drift(mover, x: x, y: y, dx: dx, dy: dy, period: rise, phase: phase, maxOpacity: alpha)
    }
}
