import AppKit
import SwiftUI

/// 菜单栏面板的窗口。
///
/// 不再用 NSPopover：它必带一个箭头，而且和菜单栏之间永远隔着一道缝。这里是一个无边框、
/// 不抢焦点的 NSPanel，顶边直接贴在菜单栏下沿，四个角用同一个圆角半径。
final class PanelWindow: NSPanel {
    var onEscape: (() -> Void)?

    // 无边框窗口默认拿不到键盘：输入框（设置里的地址、Key）要靠它。
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) { onEscape?() }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: PanelAnchoring.provisionalSize.width, height: 600),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        level = .statusBar
        // 不随「应用失去焦点」自动隐藏：Tokei 平时就不是前台应用。
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        // 面板自己的出现 / 消失不做系统动画：页面切换时动画式布局会让 AppKit 重新挑屏幕（issue #97）。
        animationBehavior = .none
        // 全屏 App 所在的 Space 里也要能唤出来。
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }
}

/// 面板的内容容器，把窗口画成面板的轮廓：四个角用同一个半径（`cornerRadius`）。
///
/// 底层是一整块毛玻璃（`NSVisualEffectView`，模糊窗口背后的桌面），用 `maskImage` 裁成同一个轮廓
/// ——毛玻璃的形状只能这样裁，给它的图层加蒙版会让模糊失效。毛玻璃上面是 SwiftUI 内容，
/// 内容用显式的形状蒙版裁（不依赖 `maskedCorners`，离屏渲染也能原样画出来，方便检查）。
final class PanelContainerView: NSView {
    static let cornerRadius: CGFloat = Theme.panelCornerRadius
    /// 实例自己的圆角半径：主面板用 `Theme.panelCornerRadius`，迷你悬停面板按自身宽度传入独立值。
    let cornerRadius: CGFloat
    /// `liquid` 为真且系统是 macOS 26 及以上时，用系统的液态玻璃（折射、高光、边缘都由系统画，和 Dimble 同一套做法），
    /// 内容交给玻璃托管；否则是普通毛玻璃，内容叠在上面。主面板仍用普通毛玻璃（2026-11-02 试过液态版，用户要求恢复）。
    private let glass: NSView
    private let content: NSView
    /// 皮肤底色和背景动画（系统动画引擎播放），夹在毛玻璃和内容之间。只有主面板有（`withBackdrop`）；
    /// 悬停卡片不跟皮肤，没有这一层。
    let backdrop: SkinLayerView?
    private let maskLayer = CAShapeLayer()
    private var maskedSize: CGSize = .zero

    init(content: NSView, liquid: Bool = false, withBackdrop: Bool = false,
         cornerRadius: CGFloat = PanelContainerView.cornerRadius) {
        self.content = content
        self.cornerRadius = cornerRadius
        var useLiquid = false
        if #available(macOS 26.0, *), liquid { useLiquid = true }
        if #available(macOS 26.0, *), useLiquid {
            let g = NSGlassEffectView()
            g.cornerRadius = cornerRadius
            // 内容交给玻璃自己托管（和 Dimble 一样）：系统才会按背后的亮暗调整玻璃和文字的衬度。
            g.contentView = content
            glass = g
            backdrop = nil
        } else {
            let g = NSVisualEffectView()
            g.material = .popover
            g.blendingMode = .behindWindow
            g.state = .active
            glass = g
            backdrop = withBackdrop ? SkinLayerView(frame: NSRect(origin: .zero, size: content.frame.size)) : nil
            if let backdrop { SkinLayerView.main = backdrop }
        }
        super.init(frame: NSRect(origin: .zero, size: content.frame.size))
        wantsLayer = true

        glass.frame = bounds
        glass.autoresizingMask = [.width, .height]
        addSubview(glass)

        content.wantsLayer = true
        content.layer?.mask = maskLayer
        // 液态玻璃的内容已在它的 contentView 里，由玻璃布局；毛玻璃则把内容叠在上面。
        if let backdrop {
            backdrop.frame = bounds
            backdrop.autoresizingMask = [.width, .height]
            // 背景层的圆角裁形：和内容同一个连续曲率轮廓（毛玻璃靠 maskImage，图层用自己的连续圆角）。
            backdrop.layer?.cornerRadius = cornerRadius
            backdrop.layer?.cornerCurve = .continuous
            addSubview(backdrop)
        }
        if glass is NSVisualEffectView {
            content.frame = bounds
            content.autoresizingMask = [.width, .height]
            addSubview(content)
        }
        updateMask()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        updateMask()
    }

    /// 面板轮廓：四个角用苹果连续曲率（squircle），与 SwiftUI `.continuous` 和分享图完全一致。
    static func maskPath(in rect: CGRect, radius r: CGFloat) -> CGPath {
        Path(roundedRect: rect, cornerRadius: r, style: .continuous).cgPath
    }

    private func updateMask() {
        maskLayer.frame = bounds
        let path = Self.maskPath(in: bounds, radius: cornerRadius)
        maskLayer.path = path
        guard bounds.size != maskedSize, bounds.width > 0, bounds.height > 0 else { return }
        maskedSize = bounds.size
        // 液态玻璃自己按圆角裁形，不需要蒙版图；只有普通毛玻璃才要。
        (glass as? NSVisualEffectView)?.maskImage = NSImage(size: bounds.size, flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.addPath(path)
            context.setFillColor(NSColor.black.cgColor)
            context.fillPath()
            return true
        }
        // 窗口阴影跟着轮廓走，轮廓变了要让系统重算。
        window?.invalidateShadow()
    }
}

/// 面板的显示、定位和「鼠标移开自动收起」。
final class PanelController: NSObject {
    let window = PanelWindow()

    /// 固定住：点外面、鼠标移开都不收。
    var isPinned: () -> Bool = { false }
    /// 设置里的「鼠标移开自动收起」。
    var autoCollapseEnabled: () -> Bool = { true }
    /// 显示 / 隐藏时回调（给 Store.popoverVisible 用）。
    var onVisibilityChange: ((Bool) -> Void)?

    private weak var anchorButton: NSStatusBarButton?
    private var collapse = PanelAutoCollapse()
    private var collapseTimer: Timer?
    private var menuTracking = 0
    private var observers: [NSObjectProtocol] = []

    var isShown: Bool { window.isVisible }

    init(content: NSView) {
        super.init()
        window.contentView = PanelContainerView(content: content, withBackdrop: true)
        window.onEscape = { [weak self] in
            guard let self, !self.isPinned() else { return }
            self.hide()
        }
        // 菜单（语言下拉、防休眠右键菜单…）展开时，鼠标会离开面板去点菜单项，这时不能收。
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            self?.menuTracking += 1
        })
        observers.append(center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.menuTracking = max(0, self.menuTracking - 1)
        })
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    /// 按给定尺寸显示，顶边贴在按钮所在屏幕的菜单栏下沿。
    func show(size: CGSize, anchorButton button: NSStatusBarButton) {
        anchorButton = button
        place(size: size, anchorButton: button)
        collapse.reset()
        menuTracking = 0
        // 先通知「要显示了」（开闸、补发隐藏期间的数据变化），再上屏，免得第一帧还是旧内容。
        onVisibilityChange?(true)
        window.orderFrontRegardless()
        window.makeKey()
        window.invalidateShadow()
        button.highlight(true)
        startCollapseTimer()
    }

    /// 已经显示着，按新尺寸重新摆放（只在换到宽度不同的页面时用，见 `PanelLayoutContext`）。
    func reposition(size: CGSize, anchorButton button: NSStatusBarButton) {
        guard isShown else { return }
        anchorButton = button
        place(size: size, anchorButton: button)
        window.invalidateShadow()
    }

    func hide() {
        guard isShown else { return }
        stopCollapseTimer()
        window.orderOut(nil)
        anchorButton?.highlight(false)
        onVisibilityChange?(false)
    }

    private func place(size: CGSize, anchorButton button: NSStatusBarButton) {
        let screen = button.window?.screen ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let anchor = button.window.map { $0.convertToScreen(button.convert(button.bounds, to: nil)) }
            ?? NSRect(x: visible.midX, y: visible.maxY, width: 0, height: 0)
        let frame = PanelAnchoring.frame(size: size, anchorFrame: anchor, visibleFrame: visible)
        window.setFrame(frame, display: true, animate: false)
    }

    // MARK: 鼠标移开自动收起

    func refreshCollapseTimer() {
        if isShown && autoCollapseEnabled() && !isPinned() {
            if collapseTimer == nil { startCollapseTimer() }
        } else {
            stopCollapseTimer()
        }
    }

    private func startCollapseTimer() {
        stopCollapseTimer()
        guard autoCollapseEnabled(), !isPinned() else { return }
        // .common：滚动、拖动时 runloop 会换模式，默认模式的定时器会停摆。
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in self?.collapseTick() }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        collapseTimer = timer
    }

    private func stopCollapseTimer() {
        collapseTimer?.invalidate()
        collapseTimer = nil
    }

    private func collapseTick() {
        guard isShown else { return stopCollapseTimer() }
        // 设置里中途关掉了或已固定：停掉，不再每 0.15 秒轮询。
        guard autoCollapseEnabled(), !isPinned() else { return stopCollapseTimer() }
        let mouse = NSEvent.mouseLocation
        let inside = window.frame.insetBy(dx: -10, dy: -10).contains(mouse) || isOverAnchor(mouse)
        if collapse.update(inside: inside, suppressed: isSuppressed(), now: ProcessInfo.processInfo.systemUptime) {
            hide()
        }
    }

    private func isOverAnchor(_ mouse: NSPoint) -> Bool {
        guard let button = anchorButton, let host = button.window else { return false }
        return host.convertToScreen(button.convert(button.bounds, to: nil)).insetBy(dx: -4, dy: -4).contains(mouse)
    }

    /// 这些时候鼠标在面板外面也不能收。
    private func isSuppressed() -> Bool {
        if isPinned() { return true }
        // 正在拖选文字、拖动滚动条、按着鼠标
        if NSEvent.pressedMouseButtons != 0 { return true }
        // 有菜单展开着
        if menuTracking > 0 { return true }
        // 模态窗口（选择同步目录的 NSOpenPanel 等）
        if NSApp.modalWindow != nil || window.attachedSheet != nil { return true }
        // 正在输入：焦点在输入框的编辑器里
        if let editor = window.firstResponder as? NSTextView, editor.isEditable { return true }
        return false
    }
}
