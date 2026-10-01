import AppKit
import Combine

enum PanelPlacement {
    static let verticalMargin: CGFloat = 40
    /// 面板最多占屏幕可见高度的多少。
    ///
    /// 内容天然比任何屏幕都长（实测约 1569 点），所以"贴合内容"如果不封顶，
    /// 等于每次都顶满屏幕，看着很压抑。按比例封顶才是跟着屏幕走的做法：
    /// 之前写死的 840 在 1112 高的屏幕上正好约 3/4，换到 13 寸上却会顶满。
    /// 面板占屏幕的份额固定，无论哪块屏幕看起来都是同一个观感。
    /// 实测取值：0.618 / 0.718 / 0.8 依次偏短，0.88 在 1122 高的屏幕上约 987 点，
    /// 距离顶满（1082）仍留约 95 点余量，不至于贴边。
    static let heightRatio: CGFloat = 0.88
    static let minimumHeight: CGFloat = 320
    static let minimumWidth: CGFloat = 322
    static let fallbackVisibleHeight: CGFloat = 900
    /// 还没量到内容时用的尺寸（启动那一刻）。面板真正打开前一定会按内容重量一次，
    /// 所以这只是个不至于太离谱的起点，不是目标尺寸。
    /// 宽度与 `Theme.panelWidth` 一致；这里写字面量，是为了让本文件能脱离 UI 代码单独编译、单独测试。
    static let provisionalSize = CGSize(width: 380, height: 640)

    /// 面板窗口的位置：**顶边贴着菜单栏下沿**（可见区域的上沿），水平以菜单栏按钮为中心，
    /// 再夹进可见区域（面板本体左右各留 `edgeMargin`）。没有箭头、没有空隙。
    ///
    /// 位置只由「按钮所在屏幕」的可见区域决定——不让系统替我们挑屏幕和锚点，
    /// 这样全屏 Space、外接显示器下面板也不会被甩到别处（issue #97）。
    static func frame(size: CGSize, anchorFrame: NSRect, visibleFrame: NSRect,
                      edgeMargin: CGFloat = 8) -> NSRect {
        let minX = visibleFrame.minX + edgeMargin
        let maxX = visibleFrame.maxX - edgeMargin - size.width
        let centered = anchorFrame.midX - size.width / 2
        // 面板比屏幕还宽（不该发生）：贴左边，至少看得到。
        let x = maxX < minX ? visibleFrame.minX : min(max(centered, minX), maxX)
        return NSRect(x: x.rounded(), y: (visibleFrame.maxY - size.height).rounded(),
                      width: size.width, height: size.height)
    }

    /// 这块屏幕上面板最高能有多少：按比例取，再留出上下边距，并保住最小可用高度。
    static func maximumHeight(anchorVisibleFrame: NSRect?,
                              fallbackVisibleFrame: NSRect? = nil) -> CGFloat {
        let visibleHeight = anchorVisibleFrame?.height
            ?? fallbackVisibleFrame?.height
            ?? fallbackVisibleHeight
        let room = visibleHeight - verticalMargin
        return max(minimumHeight, min(room, visibleHeight * heightRatio))
    }

    /// 面板该有多大：内容要多少给多少，再夹进这块屏幕装得下的范围。
    ///
    /// 不写死高度。写死的值对某一台机器也许刚好，换一块屏幕不是浪费就是超出——
    /// 之前的 840 在 1152 高的屏幕上白白少用了两百多点，而在 13 寸上又偏高。
    ///
    /// 在面板打开**之前**调用；开着的时候只在换到宽度不同的页面时调用一次，并像打开时
    /// 一样挂到菜单栏按钮下重新显示（issue #105）。其余时候开着改尺寸会让 NSPopover 重新
    /// 挑选屏幕和锚点（全屏 Space、外接显示器下尤其明显），那正是固定画布要挡掉的事。
    static func contentSize(fitting contentSize: CGSize,
                            anchorVisibleFrame: NSRect?,
                            fallbackVisibleFrame: NSRect? = nil) -> CGSize {
        let ceiling = maximumHeight(anchorVisibleFrame: anchorVisibleFrame,
                                    fallbackVisibleFrame: fallbackVisibleFrame)
        let height = contentSize.height > 0
            ? min(max(contentSize.height, minimumHeight), ceiling)
            : min(provisionalSize.height, ceiling)
        let width = contentSize.width > 0
            ? max(contentSize.width, minimumWidth)
            : provisionalSize.width
        return CGSize(width: width.rounded(.up), height: height.rounded(.up))
    }
}

final class PanelLayoutContext: ObservableObject {
    @Published private(set) var contentSize: CGSize

    /// 面板当前停在哪一页（PanelView 报告，值由 App 解释）。
    ///
    /// 现在所有页面同宽（Theme.panelWidth），换页不再改变宽度；`pageDidChange` 的宽度判断
    /// 保留着，将来有页面要不同宽度时照旧生效（issue #105）。
    /// 画布在打开前按当前页量好；开着的时候只有「换页并且宽度变了」才需要重新摆放
    /// 弹窗。切页签、刷新数据宽度都不变，照旧是固定画布（issue #97）。
    private(set) var page = "cards"
    var onPageWidthChange: (() -> Void)?

    init(contentSize: CGSize = PanelPlacement.provisionalSize) {
        self.contentSize = contentSize
    }

    func pageDidChange(_ page: String, width: CGFloat) {
        guard page != self.page else { return }
        self.page = page
        guard abs(width - contentSize.width) > 0.5 else { return }
        onPageWidthChange?()
    }

    func update(fitting fittingSize: CGSize,
                anchorVisibleFrame: NSRect?,
                fallbackVisibleFrame: NSRect?) {
        let nextSize = PanelPlacement.contentSize(
            fitting: fittingSize,
            anchorVisibleFrame: anchorVisibleFrame,
            fallbackVisibleFrame: fallbackVisibleFrame
        )
        guard abs(contentSize.width - nextSize.width) > 0.5
                || abs(contentSize.height - nextSize.height) > 0.5 else { return }
        contentSize = nextSize
    }
}

/// 鼠标移开面板后自动收起的判定。纯状态机：由调用方每隔一小会儿喂一次「鼠标在不在面板里」。
///
/// - 鼠标至少进来过一次才「上膛」：从键盘、从 Finder 重新打开时鼠标本来就不在面板上，不能一开就收。
/// - 鼠标出去后要持续 `delay` 秒才收；中途回来就重新计时。
/// - 有事情在进行（菜单展开、正在拖选、正在输入、已固定）时不收，并且清掉计时：
///   这些事情结束后还要再等满 `delay`，而不是立刻收。
struct PanelAutoCollapse {
    var delay: TimeInterval = 0.6
    private(set) var armed = false
    private var outsideSince: TimeInterval?

    mutating func reset() {
        armed = false
        outsideSince = nil
    }

    /// - Returns: true = 现在应该收起。
    mutating func update(inside: Bool, suppressed: Bool, now: TimeInterval) -> Bool {
        if inside { armed = true }
        if inside || suppressed {
            outsideSince = nil
            return false
        }
        guard armed else { return false }
        if outsideSince == nil { outsideSince = now }
        // 留一点浮点误差的余地：102.6 - 102.0 在二进制里略小于 0.6。
        return now - (outsideSince ?? now) >= delay - 1e-6
    }
}
