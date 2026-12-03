import SwiftUI
import AppKit

// 面板里的竖向滚动条跟随皮肤：不要槽，一根 5pt 宽的圆头细滑块，用当前皮肤的文字墨色（半透明），
// 滚动时出现、停下淡出（系统的浮动样式负责淡入淡出）。
// 接了鼠标时 macOS 默认换成「传统滚动条」（常驻白槽），在皮肤底色上很扎眼，所以这里固定用浮动样式。

/// 只画滑块、不画槽的滚动条。
final class SkinScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}

    override func drawKnob() {
        let rect = rect(for: .knob)
        guard rect.width > 0, rect.height > 0 else { return }
        let width: CGFloat = 5
        let knob = NSRect(x: rect.maxX - width - 3, y: rect.minY + 2, width: width, height: max(width, rect.height - 4))
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let color: NSColor = SkinRuntime.current.tone(dark: dark).map { $0.ink.nsColor.withAlphaComponent(0.32) }
            ?? NSColor.labelColor.withAlphaComponent(0.32)
        color.setFill()
        NSBezierPath(roundedRect: knob, xRadius: width / 2, yRadius: width / 2).fill()
    }
}

/// 放进 ScrollView 内容里：找到外面那个 NSScrollView，换上皮肤滚动条并固定用浮动样式。
/// 系统偏好的滚动条样式变了（插拔鼠标）时再套一次，免得被系统改回传统样式。
struct SkinScrollerInstaller: NSViewRepresentable {
    func makeNSView(context: Context) -> InstallerView { InstallerView() }
    func updateNSView(_ view: InstallerView, context: Context) { view.install() }

    final class InstallerView: NSView {
        private var observer: NSObjectProtocol?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            install()
            if observer == nil {
                observer = NotificationCenter.default.addObserver(
                    forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main
                ) { [weak self] _ in
                    // 系统先按新偏好改样式，下一轮再改回浮动的。
                    DispatchQueue.main.async { self?.install() }
                }
            }
        }

        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

        func install() {
            guard let scroll = enclosingScrollView else { return }
            if !(scroll.verticalScroller is SkinScroller) {
                scroll.verticalScroller = SkinScroller()
            }
            if scroll.scrollerStyle != .overlay { scroll.scrollerStyle = .overlay }
            scroll.verticalScroller?.needsDisplay = true
        }
    }
}

extension View {
    /// 让所在的 ScrollView 用跟随皮肤的细滚动条。离屏截图画不出 AppKit 视图，那时不加。
    func skinScroller() -> some View {
        background(RenderMode.offscreen ? AnyView(EmptyView()) : AnyView(SkinScrollerInstaller().frame(width: 0, height: 0)))
    }
}

// MARK: - 场景锚点：把表盘位置、页面滚动报给背景动画层（SkinLayerView）

/// 放在表盘或页面滚动内容的背景里：表盘 → 近景（篝火、小猫）对齐它；滚动视图 → 远景视差、地面贴内容底部。
struct SkinSceneAnchor: NSViewRepresentable {
    enum Role { case dial, scroll }
    var role: Role

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView(role: role)
        view.active = context.environment.tokeiPageActive
        return view
    }
    func updateNSView(_ view: AnchorView, context: Context) {
        view.active = context.environment.tokeiPageActive
        view.report()
    }

    final class AnchorView: NSView {
        let role: Role
        /// 所在的页是不是正在显示：换页时新页先在后面搭（见 `PanelView.go(to:)`），那时不报，背景不跟着看不见的页走。
        /// 2026-12-04 起主页面常驻：总览切走只是藏起来、表盘还在窗口里，所以变成不显示时也要像离开窗口一样交出表盘锚点。
        var active = true {
            didSet { if oldValue && !active { resignDial() } }
        }
        init(role: Role) {
            self.role = role
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            report()
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            // 离开窗口（换到别的页面）：表盘没了，近景跟着隐藏。
            if newWindow == nil { resignDial() }
            super.viewWillMove(toWindow: newWindow)
        }

        /// 表盘不在眼前了（离开窗口，或所在的页被藏到后面）：近景跟着隐藏，切回来 `report()` 会再接上。
        private func resignDial() {
            if role == .dial, let main = SkinLayerView.main, main.dialAnchor === self {
                main.dialAnchor = nil
            }
        }

        override func layout() {
            super.layout()
            report()
        }

        func report() {
            guard active, let main = SkinLayerView.main, let window, window === main.window else { return }
            switch role {
            case .dial:
                if main.dialAnchor !== self { main.dialAnchor = self } else { main.relayoutScene() }
            case .scroll:
                if let scroll = enclosingScrollView, main.scrollView !== scroll { main.scrollView = scroll }
            }
        }
    }
}

extension View {
    /// 告诉背景动画层这里是表盘 / 页面滚动区（见 SkinSceneAnchor）。离屏截图画不出 AppKit 视图，那时不加。
    func skinSceneAnchor(_ role: SkinSceneAnchor.Role) -> some View {
        background(RenderMode.offscreen ? AnyView(EmptyView()) : AnyView(SkinSceneAnchor(role: role)))
    }
}
