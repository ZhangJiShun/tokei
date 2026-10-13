import AppKit
import SwiftUI

// 菜单栏项的悬停卡片：鼠标在 Tokei 的菜单栏项上停一会儿，在它下面弹出一张深色圆角卡片，
// 写着当前工具各窗口的余量和重置倒计时。代替系统自带的纯文字提示。
//
// 怎么知道「鼠标在不在菜单栏项上」——这是个坑：在 macOS 26 / 27 上，菜单栏项的窗口**不会**把鼠标进出
// 事件交给应用，NSTrackingArea 和系统 toolTip 都收不到（实测：同样的真实鼠标移动，Dock 的悬停标签能弹，
// 菜单栏项上两者都没反应）。能收到的只有**全局鼠标移动监视**，所以这里用它：每次鼠标移动时看一眼
// 位置在不在菜单栏项的矩形里。处理函数第一行就按位置排除，鼠标不在屏幕顶部时几乎没有开销。

/// 卡片上写什么。纯数据，和界面无关。
struct StatusHoverContent: Equatable {
    var title: String
    /// 明细行（灰色）：每个额度窗口一行，或空闲时每个额度来源一行。
    var lines: [String] = []
    /// 页脚行（更淡）：「正在使用 · 3 分钟无活动后恢复」「同时在用：Codex」「保持唤醒已开启」…
    var footnotes: [String] = []

    /// 没有明细也没有页脚时，卡片只剩一个标题，没必要弹。
    var isEmpty: Bool { lines.isEmpty && footnotes.isEmpty }

    /// 辅助功能（读屏）用的一行文字版。
    var accessibilityText: String { ([title] + lines + footnotes).joined(separator: " · ") }

    /// 系统提示用的多行文字版（卡片还没确认能收到悬停事件时，临时顶替）。
    var plainText: String { ([title] + lines + footnotes).joined(separator: "\n") }
}

final class StatusHoverModel: ObservableObject {
    @Published var content = StatusHoverContent(title: "Tokei")
}

private struct StatusHoverCardView: View {
    @ObservedObject var model: StatusHoverModel

    // 悬停卡刻意是深色底（像系统提示），文字色因此写死成浅色，不跟随 Theme 的浅 / 深色 token。
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(model.content.title)
                .font(.system(size: Theme.fontSize(13), weight: .semibold))
                .foregroundColor(.white)
                .padding(.bottom, 2)
            ForEach(Array(model.content.lines.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.system(size: Theme.fontSize(11.5)).monospacedDigit())
                    .foregroundColor(Color(white: 0.67))
                    .lineSpacing(2)
            }
            ForEach(Array(model.content.footnotes.enumerated()), id: \.offset) { index, note in
                Text(note)
                    .font(.system(size: Theme.fontSize(11.5)))
                    .foregroundColor(Color(white: 0.58))
                    .padding(.top, index == 0 && !model.content.lines.isEmpty ? 5 : 1)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(minWidth: 210, alignment: .leading)
        .fixedSize()
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color(red: 30 / 255, green: 30 / 255, blue: 34 / 255).opacity(0.95))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
        )
        // 窗口比卡片大一圈，留给系统阴影。
        .padding(10)
    }
}

/// 管理悬停卡片的出现、消失和摆放。
final class StatusHoverCardController: NSObject {
    /// 鼠标停多久才弹，和系统提示的节奏接近。
    static let showDelay: TimeInterval = 0.35

    /// 面板已经打开时不弹（面板本身就是详情）。
    var isSuppressed: () -> Bool = { false }

    private let model = StatusHoverModel()
    private let window: NSPanel
    private let host: NSHostingView<StatusHoverCardView>
    private weak var button: NSStatusBarButton?
    private var isHovering = false
    private var showTimer: Timer?
    private var moveMonitor: Any?

    var isShown: Bool { window.isVisible }

    /// 真的检测到过一次鼠标悬停。检测到之前，调用方保留系统自带的提示作后备（有的系统版本上它能用）；
    /// 检测到之后卡片接管，系统提示撤掉（免得两个同时出现）。
    private(set) var hasReceivedHover = false

    override init() {
        // 卡片的大小由内容决定（要用 fittingSize 量），所以这里不能像面板那样关掉 sizingOptions。
        host = NSHostingView(rootView: StatusHoverCardView(model: model))
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 100),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        window.contentView = host
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .statusBar
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.animationBehavior = .none
        // 只是看的，鼠标穿过去：不能挡住菜单栏里别的东西，也不抢焦点。
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
    }

    /// 挂到菜单栏按钮上，开始监视鼠标。
    func attach(to button: NSStatusBarButton) {
        self.button = button
        if let moveMonitor { NSEvent.removeMonitor(moveMonitor) }
        moveMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            self?.pointerMoved()
        }
    }

    deinit {
        if let moveMonitor { NSEvent.removeMonitor(moveMonitor) }
    }

    /// 鼠标动了：在菜单栏项的矩形里就是「悬停」，出来了就是「离开」。
    /// 先用 y 坐标一刀排除——绝大多数鼠标移动发生在屏幕中间，到这里就返回了。
    private func pointerMoved() {
        guard let window = button?.window else { return }
        let point = NSEvent.mouseLocation
        let frame = window.frame
        if point.y < frame.minY - 2 || point.y > frame.maxY + 2 {
            if isHovering { pointerExited() }
            return
        }
        let inside = frame.insetBy(dx: -1, dy: 0).contains(point)
        if inside && !isHovering { pointerEntered() } else if !inside && isHovering { pointerExited() }
    }

    /// 内容变了。已经弹着就原地更新（大小可能变，所以重新摆放）。
    func update(_ content: StatusHoverContent) {
        guard model.content != content else { return }
        model.content = content
        if window.isVisible {
            if content.isEmpty { hide(); return }
            host.layoutSubtreeIfNeeded()
            place()
        }
    }

    func hide() {
        showTimer?.invalidate()
        showTimer = nil
        window.orderOut(nil)
    }

    func pointerEntered() {
        if !hasReceivedHover {
            hasReceivedHover = true
            // 马上撤掉系统提示（它要停一秒才弹，来得及）。
            button?.toolTip = nil
        }
        isHovering = true
        showTimer?.invalidate()
        let timer = Timer(timeInterval: Self.showDelay, repeats: false) { [weak self] _ in self?.show() }
        RunLoop.main.add(timer, forMode: .common)
        showTimer = timer
    }

    func pointerExited() {
        isHovering = false
        hide()
    }

    private func show() {
        showTimer = nil
        guard isHovering, !isSuppressed(), !model.content.isEmpty else { return }
        host.layoutSubtreeIfNeeded()
        place()
        window.alphaValue = 0
        window.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            window.animator().alphaValue = 1
        }
    }

    /// 卡片贴在菜单栏下面、水平居中于按钮，夹在屏幕可见区域内。
    private func place() {
        guard let button, let buttonWindow = button.window else { return }
        let visible = buttonWindow.screen?.visibleFrame ?? NSScreen.screens.first?.visibleFrame ?? .zero
        let anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let size = host.fittingSize
        let x = min(max(anchor.midX - size.width / 2, visible.minX + 4), visible.maxX - size.width - 4)
        // 内容外面有 10 的阴影留白，所以窗口顶边比卡片高 10：卡片离菜单栏约 4。
        window.setFrame(NSRect(x: x.rounded(), y: (visible.maxY + 6 - size.height).rounded(),
                               width: size.width, height: size.height), display: true, animate: false)
    }
}
