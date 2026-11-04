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
    /// 让所在的 ScrollView 用跟随皮肤的细滚动条。
    func skinScroller() -> some View {
        background(SkinScrollerInstaller().frame(width: 0, height: 0))
    }
}
