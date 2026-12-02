import AppKit
import QuartzCore

// 面板背景的动画层：交给 Core Animation（系统的动画引擎）播放。
//
// 为什么不用 SwiftUI 画：SwiftUI 的 TimelineView 每走一帧，会让同一个承载视图里的整块面板
// 跟着重新排版、重新比对一遍（2026-11-04 采样：面板开着时主线程约 28% 耗在这上面）。
// 这里把场景（SkinScenes.swift）的每个元素怎么动都写成循环动画交给系统，Tokei 自己不逐帧干活。
//
// 图层放在窗口毛玻璃之上、SwiftUI 内容之下（见 PanelContainerView）；工具色渐变仍由 SwiftUI 画（静态）。
// 场景三层和面板滚动协调：远景轻微视差、近景跟着表盘、地面贴着内容底部（滚到底露出来）。
// 滚动位置和表盘位置由页面里的 SkinSceneAnchor 报过来，只在滚动、布局时改几个图层的位置，开销很小。

final class SkinLayerView: NSView {
    /// 主面板里的那一个（悬停卡片不跟皮肤，没有这一层）。页面里的锚点视图靠它报告滚动和表盘位置。
    static weak var main: SkinLayerView?

    /// 当前皮肤。换皮肤时新背景淡入（1.2 秒；「减少动态效果」时 0.12 秒）。
    var skin: PanelSkin = .glass {
        didSet { if skin != oldValue { rebuild(fade: true) } }
    }
    /// 面板可见、开着背景动效、系统没开「减少动态效果」时为真；否则整层暂停在当前画面。
    var animating = false {
        didSet { if animating != oldValue { applyAnimating() } }
    }
    /// 面板是否可见（与是否开着背景动效无关）。隐藏时外观、缩放、尺寸、换皮肤引起的重建只记一笔，下次显示前同步补上。
    var isPanelVisible = false {
        didSet {
            guard isPanelVisible != oldValue else { return }
            if isPanelVisible, needsRebuild { rebuild(fade: false) }
        }
    }
    private var needsRebuild = false
    private var hasBuilt = false
    private var envObservers: [(NotificationCenter, NSObjectProtocol)] = []

    /// 当前页面的滚动视图（地面贴着它的内容底部、远景按它的滚动量视差）。
    weak var scrollView: NSScrollView? {
        didSet { if scrollView !== oldValue { observeScroll() } }
    }
    /// 总览页的表盘（近景以它的中心对齐）；别的页面没有表盘，近景隐藏。
    weak var dialAnchor: NSView? {
        didSet { relayoutScene() }
    }

    private let root = CALayer()
    private var scene = SceneLayers()
    private var builtSize: CGSize = .zero
    private var scrollObservers: [NSObjectProtocol] = []

    /// 设计稿里表盘中心的位置（近景以它为原点对齐真实表盘）。
    static let designDialCenter = CGPoint(x: 190, y: 178)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        root.masksToBounds = true
        layer = root
        wantsLayer = true
        // 和设计稿一样 y 向下。AppKit 会按视图的 isFlipped 管理图层的翻转，所以视图本身也声明成翻转的。
        root.isGeometryFlipped = true
        root.speed = 0                     // 先暂停，等可见再动
        // 低电量模式、过热、「减少动态效果」随时可能变：变了就重新评估要不要动（静态画面保留，不隐藏）。
        let reevaluate: (Notification) -> Void = { [weak self] _ in self?.applyAnimating() }
        let pc = NotificationCenter.default
        let wc = NSWorkspace.shared.notificationCenter
        envObservers = [
            (pc, pc.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main, using: reevaluate)),
            (pc, pc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main, using: reevaluate)),
            (wc, wc.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main, using: reevaluate)),
        ]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        scrollObservers.forEach(NotificationCenter.default.removeObserver)
        envObservers.forEach { $0.0.removeObserver($0.1) }
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.frame = bounds
        CATransaction.commit()
        if bounds.size != builtSize { rebuild(fade: false) } else { relayoutScene() }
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
        // 面板隐藏时不重建场景（创建几十个图层很贵），记下来等显示前补；第一次一定要建，免得首帧空白。
        if hasBuilt, !isPanelVisible { needsRebuild = true; return }
        hasBuilt = true
        needsRebuild = false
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
        scene = SkinSceneComposer.compose(skin: skin, dark: isDark, size: bounds.size, accent: accent, into: root)
        CATransaction.commit()
        relayoutScene()
    }

    /// 面板长时间收起时卸载离屏场景子图层，保留 `hasBuilt = true` 以便下次打开前同步无感重建。
    func trimOffscreenLayers() {
        guard hasBuilt, !isPanelVisible else { return }
        needsRebuild = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.speed = 0
        root.sublayers?.forEach { $0.removeFromSuperlayer() }
        scene = SceneLayers()
        CATransaction.commit()
    }

    /// 按滚动位置和表盘位置摆三层（远景视差、近景对齐表盘、地面贴内容底部）。
    func relayoutScene() {
        guard bounds.width > 0 else { return }
        var offset: CGFloat = 0
        var contentBottom = bounds.height
        if let scroll = scrollView, scroll.window === window, let doc = scroll.documentView {
            offset = scroll.contentView.bounds.origin.y
            contentBottom = convert(doc.bounds, from: doc).maxY
        }
        var dial: CGPoint?
        if let anchor = dialAnchor, anchor.window === window, anchor.window != nil {
            let r = convert(anchor.bounds, from: anchor)
            dial = CGPoint(x: r.midX, y: r.midY)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        SkinSceneComposer.place(scene, width: bounds.width, height: bounds.height, scrollOffset: offset, dialCenter: dial, contentBottom: contentBottom)
        CATransaction.commit()
    }

    private func observeScroll() {
        scrollObservers.forEach(NotificationCenter.default.removeObserver)
        scrollObservers = []
        guard let scroll = scrollView else { return }
        scroll.contentView.postsBoundsChangedNotifications = true
        let center = NotificationCenter.default
        scrollObservers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            self?.relayoutScene()
        })
        if let doc = scroll.documentView {
            doc.postsFrameChangedNotifications = true
            scrollObservers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: doc, queue: .main) { [weak self] _ in
                self?.relayoutScene()
            })
        }
        relayoutScene()
    }

    /// 暂停 / 继续整层动画（苹果文档的做法：speed 置 0 并记下 timeOffset）。暂停时不占 CPU。
    private func applyAnimating() {
        let info = ProcessInfo.processInfo
        let moving = animating && !Motion.reduced && !info.isLowPowerModeEnabled && info.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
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

/// 把一幅场景装进根图层：皮肤底色渐变 + 远景 / 近景 / 地面三层（玻璃皮肤只有一团缓移的强调色光斑）。
enum SkinSceneComposer {
    static func compose(skin: PanelSkin, dark: Bool, size: CGSize, accent: CGColor, into root: CALayer) -> SceneLayers {
        if skin == .liquid {
            liquidGlow(size: size, dark: dark).forEach(root.addSublayer)
            return SceneLayers()
        }
        guard let tone = skin.tone(dark: dark) else {
            root.addSublayer(glassGlow(size: size, dark: dark, accent: accent))
            return SceneLayers()
        }
        let base = CAGradientLayer()
        base.frame = CGRect(origin: .zero, size: size)
        base.colors = [tone.base.cg(dark ? 0.95 : 0.9), tone.baseBottom.cg(dark ? 0.97 : 0.88)]
        base.locations = [0, 0.7]
        base.startPoint = CGPoint(x: 0.5, y: 0)
        base.endPoint = CGPoint(x: 0.5, y: 1)
        root.addSublayer(base)
        var builder = SceneBuilder(skin: skin, dark: dark)
        let scene = builder.build()
        // 从下到上：天空底色 → 远景（日月星云）→ 地面（贴内容底）→ 地平线以下的景物（贴面板底）→ 近景（贴表盘）
        for layer in [scene.sky, scene.far, scene.ground, scene.floor, scene.near] {
            layer.frame = CGRect(origin: .zero, size: size)
            root.addSublayer(layer)
        }
        place(scene, width: size.width, height: size.height, scrollOffset: 0, dialCenter: nil, contentBottom: size.height)
        return scene
    }

    /// 三层的位置（都用 sublayerTransform 从设计稿坐标换到面板坐标，按面板宽度等比缩放）。
    static func place(_ scene: SceneLayers, width: CGFloat, height: CGFloat, scrollOffset: CGFloat, dialCenter: CGPoint?, contentBottom: CGFloat) {
        let k = width / 380
        // 天空底色和地平线以下的景物：设计稿 y = 640 对齐面板底边（面板比 640 高时，地平线跟着底边往下走，天空往上延伸）
        let bottom = CATransform3DScale(CATransform3DMakeTranslation(0, height - 640 * k, 0), k, k, 1)
        scene.sky.sublayerTransform = bottom
        scene.floor.sublayerTransform = bottom
        // 远景：内容滚 100，它只往上移 10（视差），最多 60。
        let parallax = min(60, max(0, scrollOffset * 0.1))
        scene.far.sublayerTransform = CATransform3DScale(CATransform3DMakeTranslation(0, -parallax, 0), k, k, 1)
        // 近景：设计稿里的表盘中心对齐真实表盘；没有表盘（别的页面）就不显示。
        if let c = dialCenter {
            scene.near.isHidden = false
            let o = SkinLayerView.designDialCenter
            scene.near.sublayerTransform = CATransform3DScale(CATransform3DMakeTranslation(c.x - o.x * k, c.y - o.y * k, 0), k, k, 1)
        } else {
            scene.near.isHidden = true
        }
        // 地面：设计稿 y = 640 对齐内容底部（滚到底时从下面露出来）。
        scene.ground.sublayerTransform = CATransform3DScale(CATransform3DMakeTranslation(0, contentBottom - 640 * k, 0), k, k, 1)
    }

    /// 玻璃：顶部一团系统强调色光斑左右缓移（一个来回 18 秒）。
    static func glassGlow(size: CGSize, dark: Bool, accent: CGColor) -> CALayer {
        let w = Double(size.width), h = Double(size.height)
        let rx = 0.30 * w, ry = 0.24 * min(h, 900)
        let g = CAGradientLayer()
        g.type = .radial
        g.startPoint = CGPoint(x: 0.5, y: 0.5)
        g.endPoint = CGPoint(x: 1, y: 1)
        g.colors = [accent.copy(alpha: dark ? 0.44 : 0.34) ?? accent, accent.copy(alpha: 0) ?? accent, accent.copy(alpha: 0) ?? accent]
        g.locations = [0, 0.72, 1]
        g.bounds = CGRect(x: 0, y: 0, width: 2 * rx, height: 2 * ry)
        let anim = CAKeyframeAnimation(keyPath: "position")
        anim.values = (0...48).map { i -> NSValue in
            let v = Double(i) / 48
            let swing = (1 - cos(v * 2 * .pi)) / 2
            return NSValue(point: CGPoint(x: w * (0.75 - 0.5 * swing), y: 0.08 * h))
        }
        anim.duration = 18
        anim.repeatCount = .infinity
        anim.beginTime = -18 * 1000
        anim.isRemovedOnCompletion = false
        g.add(anim, forKey: "position")
        g.position = anim.values?.first.map { ($0 as! NSValue).pointValue } ?? .zero
        return g
    }

    /// 液态玻璃：素净的底 + 几团工具色柔光（Codex 天青、Grok Bot 星莓、Claude 珊瑚）慢慢漂，玻璃卡片后面透出颜色。
    static func liquidGlow(size: CGSize, dark: Bool) -> [CALayer] {
        let w = Double(size.width), h = Double(max(size.height, 640))
        let base = CALayer()
        base.frame = CGRect(origin: .zero, size: size)
        base.backgroundColor = dark ? CGColor(srgbRed: 10 / 255, green: 10 / 255, blue: 15 / 255, alpha: 0.55)
                                    : CGColor(srgbRed: 244 / 255, green: 245 / 255, blue: 249 / 255, alpha: 0.5)
        var out: [CALayer] = [base]
        let blobs: [(Double, Double, Double, (Double, Double, Double), Double, Double, Double, Double)] = [
            // 中心 x、y（占宽 / 高的比例）、半径（占宽）、颜色、浅 / 深透明度、周期、漂移量
            (0.12, 0.10, 0.62, (96, 158, 232), 0.42, 0.50, 28, 40),
            (0.95, 0.52, 0.50, (222, 88, 150), 0.26, 0.32, 33, 46),
            (0.20, 0.86, 0.56, (217, 119, 87), 0.26, 0.30, 31, 38),
            (0.90, 1.05, 0.48, (96, 158, 232), 0.20, 0.25, 36, 34),
        ]
        for (i, (cx, cy, r, c, aL, aD, period, drift)) in blobs.enumerated() {
            let g = CAGradientLayer()
            g.type = .radial
            g.startPoint = CGPoint(x: 0.5, y: 0.5)
            g.endPoint = CGPoint(x: 1, y: 1)
            let col = CGColor(srgbRed: c.0 / 255, green: c.1 / 255, blue: c.2 / 255, alpha: dark ? aD : aL)
            g.colors = [col, col.copy(alpha: col.alpha * 0.45) ?? col, col.copy(alpha: 0) ?? col]
            g.locations = [0, 0.45, 1]
            g.bounds = CGRect(x: 0, y: 0, width: 2 * r * w, height: 2 * r * w)
            let p0 = CGPoint(x: cx * w, y: cy * min(h, 900))
            g.position = p0
            let anim = CAKeyframeAnimation(keyPath: "position")
            anim.values = (0...48).map { k -> NSValue in
                let v = Double(k) / 48
                let sw = (1 - cos(v * 2 * .pi)) / 2
                let dx = (i % 2 == 0 ? 1 : -1) * drift * sw, dy = (i < 2 ? 1 : -1) * drift * 0.75 * sw
                return NSValue(point: CGPoint(x: p0.x + dx, y: p0.y + dy))
            }
            anim.duration = period
            anim.repeatCount = .infinity
            anim.beginTime = -period * (1000 + Double(i) / 4)
            anim.isRemovedOnCompletion = false
            g.add(anim, forKey: "position")
            out.append(g)
        }
        return out
    }

    /// 静态的一帧（离屏截图、复制图片、悬停卡片样本用）：同一套场景，取各动画的第一帧，近景按设计稿位置。
    static func snapshot(skin: PanelSkin, dark: Bool, size: CGSize, scale: CGFloat = 2) -> CGImage? {
        guard size.width > 0, size.height > 0, skin != .glass else { return nil }
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: size)
        root.isGeometryFlipped = true
        let scene = compose(skin: skin, dark: dark, size: size, accent: NSColor.controlAccentColor.cgColor, into: root)
        place(scene, width: size.width, height: size.height, scrollOffset: 0,
              dialCenter: CGPoint(x: SkinLayerView.designDialCenter.x * size.width / 380, y: SkinLayerView.designDialCenter.y * size.width / 380),
              contentBottom: size.height)
        let w = Int((size.width * scale).rounded()), h = Int((size.height * scale).rounded())
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        // 单独渲染一个图层时，它自己的「y 向下」翻转不生效（窗口里由上层合成时才翻）；这里手动翻过来。
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        root.render(in: ctx)
        return ctx.makeImage()
    }
}

extension SkinRGB {
    func cg(_ alpha: Double) -> CGColor {
        CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: alpha)
    }
}
