import AppKit
import Combine

/// 面板的尺寸和位置怎么算。只依赖 AppKit，方便脱离界面单独测试。
enum PanelPlacement {
    /// 面板最多占屏幕可见高度的比例。
    ///
    /// 用比例封顶，面板在每块屏幕上占的份额一样，观感一致；写死像素值换到小屏会顶满。
    /// 试过 0.618、0.718、0.8 都偏矮；0.88 在可见高度 1122 的屏幕上是 987 点，离顶满（1082）还剩约 95 点。
    static let heightRatio: CGFloat = 0.88
    /// 屏幕上下共留的边距（点）。
    static let verticalMargin: CGFloat = 40
    static let minimumHeight: CGFloat = 320
    static let minimumWidth: CGFloat = 322
    /// 拿不到任何屏幕信息时，假定的可见高度。
    static let fallbackVisibleHeight: CGFloat = 900
    /// 启动那一刻、还没挂到菜单栏按钮下面时用的起始尺寸；真正打开前一定会按屏幕重算。
    /// 宽度和 `Theme.panelWidth` 相同，这里写字面量，是为了让本文件能单独编译、单独测试。
    static let provisionalSize = CGSize(width: 380, height: 640)

    /// 面板窗口的位置：顶边贴着可见区域的上沿（菜单栏下沿），水平以菜单栏按钮为中心，
    /// 再收进可见区域内（左右各留 `edgeMargin`）。没有箭头，也没有缝隙。
    ///
    /// 位置只看按钮所在那块屏幕的可见区域，不交给系统去选屏幕和锚点，
    /// 所以全屏 Space 和外接显示器下面板不会跑到别处（issue #97）。
    static func frame(size: CGSize, anchorFrame: NSRect, visibleFrame: NSRect,
                      edgeMargin: CGFloat = 8) -> NSRect {
        let left = visibleFrame.minX + edgeMargin
        let right = visibleFrame.maxX - edgeMargin - size.width
        let originX: CGFloat
        if right < left {
            // 面板比屏幕还宽（正常不会发生）：贴着左边，至少能看见。
            originX = visibleFrame.minX
        } else {
            originX = min(right, max(left, anchorFrame.midX - size.width / 2))
        }
        let originY = visibleFrame.maxY - size.height
        return NSRect(x: originX.rounded(), y: originY.rounded(), width: size.width, height: size.height)
    }

    /// 这块屏幕上面板最高能到多少：先按比例，再不超过「可见高度减上下边距」，最后保住最小高度。
    static func maximumHeight(anchorVisibleFrame: NSRect?,
                              fallbackVisibleFrame: NSRect? = nil) -> CGFloat {
        let visibleHeight = anchorVisibleFrame?.height ?? fallbackVisibleFrame?.height ?? fallbackVisibleHeight
        let byRatio = visibleHeight * heightRatio
        let byMargin = visibleHeight - verticalMargin
        return max(minimumHeight, min(byMargin, byRatio))
    }

    /// 面板该有多大：宽度跟着当前页，高度永远取这块屏幕的上限。
    ///
    /// 不按页面内容量高度：面板会记住上次停在哪一页，若按内容量，停在设置这类短页面时关掉，
    /// 下次打开整个面板就矮一截，切回首页也是矮的。首页内容比任何屏幕都长，所以统一取上限，
    /// 每次打开一样高，短页面底部留白即可。高度也不写死像素，免得换屏幕后不是浪费就是超出。
    ///
    /// 在面板打开之前调用；开着的时候只在换到宽度不同的页面时调用一次，并像打开时那样
    /// 重新挂到菜单栏按钮下（issue #105）。别的时候改尺寸会让窗口重新挑屏幕和锚点
    /// （全屏 Space、外接显示器下尤其明显），那正是固定画布要避免的。
    static func panelSize(width: CGFloat,
                          anchorVisibleFrame: NSRect?,
                          fallbackVisibleFrame: NSRect? = nil) -> CGSize {
        let height = maximumHeight(anchorVisibleFrame: anchorVisibleFrame,
                                   fallbackVisibleFrame: fallbackVisibleFrame)
        let finalWidth = max(width, minimumWidth).rounded(.up)
        return CGSize(width: finalWidth, height: height.rounded(.up))
    }
}

/// 面板内容画布的尺寸，以及「换页后宽度是否变了」的判断。
final class PanelLayoutContext: ObservableObject {
    @Published private(set) var contentSize: CGSize

    /// 面板当前停在哪一页（PanelView 报告，值由 App 解释）。
    /// 目前所有页面同宽，换页不改宽度；宽度判断留着，将来有页面要不同宽度时照旧生效（issue #105）。
    /// 画布在打开前按当前页的宽度和屏幕高度上限定好；开着时只有「换页且宽度变了」才重新摆放，
    /// 切页签、刷新数据都不动它（issue #97）。
    private(set) var page = "cards"
    /// 当前页要多宽（PanelView 换页时报告）。
    private(set) var pageWidth = PanelPlacement.provisionalSize.width
    var onPageWidthChange: (() -> Void)?

    init(contentSize: CGSize = PanelPlacement.provisionalSize) {
        self.contentSize = contentSize
    }

    func pageDidChange(_ page: String, width: CGFloat) {
        guard page != self.page else { return }
        self.page = page
        pageWidth = width
        if abs(width - contentSize.width) > 0.5 { onPageWidthChange?() }
    }

    func update(anchorVisibleFrame: NSRect?,
                fallbackVisibleFrame: NSRect?) {
        let target = PanelPlacement.panelSize(width: pageWidth,
                                              anchorVisibleFrame: anchorVisibleFrame,
                                              fallbackVisibleFrame: fallbackVisibleFrame)
        let widthMoved = abs(contentSize.width - target.width) > 0.5
        let heightMoved = abs(contentSize.height - target.height) > 0.5
        if widthMoved || heightMoved { contentSize = target }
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

    /// 返回 true 表示现在该收起。
    mutating func update(inside: Bool, suppressed: Bool, now: TimeInterval) -> Bool {
        if inside { armed = true }
        if inside || suppressed {
            outsideSince = nil
            return false
        }
        guard armed else { return false }
        let since = outsideSince ?? now
        outsideSince = since
        // 浮点误差留一点余地：102.6 - 102.0 在二进制里略小于 0.6。
        return now - since >= delay - 1e-6
    }
}
