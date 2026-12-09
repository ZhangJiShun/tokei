import SwiftUI
import AppKit

/// 放进每张工具卡（总览工具列表的一行，含展开的详情）的背景里：把这张卡在面板里的位置报给「复制单张卡片图」
/// （`PageShareImage.copyCard`）。和 `PageScrollMarker` 一样只认正在显示的那一页。
struct ToolCardMarker: NSViewRepresentable {
    var id: String

    private final class WeakView { weak var view: NSView? }
    /// 各工具卡的位置标记（按工具 id），只记正在显示的那一页里的。
    private static var cards: [String: WeakView] = [:]

    static func view(for id: String) -> NSView? { cards[id]?.view }

    fileprivate static func register(_ id: String, view: NSView) {
        let box = cards[id] ?? WeakView()
        box.view = view
        cards[id] = box
    }

    func makeNSView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.id = id
        view.active = context.environment.tokeiPageActive
        return view
    }

    func updateNSView(_ view: MarkerView, context: Context) {
        view.id = id
        view.active = context.environment.tokeiPageActive
        view.report()
    }

    final class MarkerView: NSView {
        var id = ""
        var active = true

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            report()
        }

        override func layout() {
            super.layout()
            report()
        }

        func report() {
            guard active, window != nil, !id.isEmpty else { return }
            ToolCardMarker.register(id, view: self)
        }
    }
}
