import AppKit

private enum TestFailure: Error {
    case assertion(String)
}

@main
struct PopoverPlacementCheck {
    static func main() throws {
        // 换页只在宽度真的变了时才请 App 重新摆放弹窗（issue #105），其余一律不动（issue #97）。
        let layout = PanelLayoutContext(contentSize: CGSize(width: 322, height: 600))
        var refits = 0
        layout.onPageWidthChange = { refits += 1 }
        layout.pageDidChange("cards", width: 322)
        try expect(refits == 0, "reporting the current page again must not refit")
        layout.pageDidChange("settings", width: 640)
        try expect(refits == 1 && layout.page == "settings", "a wider page must refit once")
        layout.pageDidChange("settings", width: 640)
        try expect(refits == 1, "staying on the same page must not refit")
        let wide = PanelLayoutContext(contentSize: CGSize(width: 640, height: 600))
        var wideRefits = 0
        wide.onPageWidthChange = { wideRefits += 1 }
        wide.pageDidChange("settings", width: 640)
        wide.pageDidChange("dashboard", width: 640)
        wide.pageDidChange("cards", width: 640)
        try expect(wideRefits == 0 && wide.page == "cards",
                   "pages with the same width keep the fixed frame")

        let external = NSRect(x: 1920, y: 0, width: 1920, height: 1040)
        let focused = NSRect(x: 0, y: 0, width: 1512, height: 900)

        try expect(
            PanelPlacement.maximumHeight(
                anchorVisibleFrame: external,
                fallbackVisibleFrame: focused
            ) == 1040 * PanelPlacement.heightRatio,
            "the status-item screen must take precedence over the focused screen"
        )
        try expect(
            PanelPlacement.maximumHeight(
                anchorVisibleFrame: nil,
                fallbackVisibleFrame: focused
            ) == 900 * PanelPlacement.heightRatio,
            "the fallback screen should be used only when the anchor screen is unavailable"
        )
        try expect(
            PanelPlacement.maximumHeight(
                anchorVisibleFrame: NSRect(x: 0, y: 0, width: 800, height: 300),
                fallbackVisibleFrame: nil
            ) == PanelPlacement.minimumHeight,
            "small screens should retain a usable minimum panel height"
        )
        // 高度永远取这块屏幕的上限，不看页面内容：停在短页面（设置、数据）关掉，
        // 下次打开也不能矮一截，否则切回首页还是被装在矮框里。
        let ceilingExternal = (1040 * PanelPlacement.heightRatio).rounded(.up)
        try expect(
            PanelPlacement.panelSize(
                width: 380,
                anchorVisibleFrame: external,
                fallbackVisibleFrame: focused
            ) == CGSize(width: 380, height: ceilingExternal),
            "the panel always opens at the screen's ceiling height"
        )
        // 换一块屏幕就是另一个上限——没有哪台机器的数字被写死。
        try expect(
            PanelPlacement.panelSize(width: 380, anchorVisibleFrame: focused).height
                == (900 * PanelPlacement.heightRatio).rounded(.up),
            "the ceiling follows the screen, not a hardcoded constant"
        )
        // 小屏也要留住可用的最小高度；宽度不能比最窄可用宽度还窄。
        try expect(
            PanelPlacement.panelSize(
                width: 100,
                anchorVisibleFrame: NSRect(x: 0, y: 0, width: 800, height: 300)
            ) == CGSize(width: PanelPlacement.minimumWidth, height: PanelPlacement.minimumHeight),
            "tiny screens keep a usable minimum size"
        )
        // 面板记得上次停在哪一页：换到哪一页，重新打开的高度都一样。
        let remembered = PanelLayoutContext()
        remembered.update(anchorVisibleFrame: external, fallbackVisibleFrame: focused)
        let openedOnCards = remembered.contentSize
        remembered.pageDidChange("settings", width: PanelPlacement.provisionalSize.width)
        remembered.update(anchorVisibleFrame: external, fallbackVisibleFrame: focused)
        try expect(remembered.contentSize == openedOnCards && openedOnCards.height == ceilingExternal,
                   "reopening on a short page must not shrink the panel")
        // 换到更宽的页面：宽度跟着页面走，高度照旧是上限。
        remembered.pageDidChange("wide", width: 640)
        remembered.update(anchorVisibleFrame: external, fallbackVisibleFrame: focused)
        try expect(remembered.contentSize == CGSize(width: 640, height: ceilingExternal),
                   "width follows the page, height stays at the ceiling")

        try checkWindowFrame()
        try checkAutoCollapse()
        print("popover placement checks passed")
    }

    /// 面板窗口：顶边贴菜单栏下沿，水平以按钮为中心，夹在可见区域内。
    private static func checkWindowFrame() throws {
        // 一块 1440×900 的屏幕，菜单栏 24 高 → 可见区域上沿在 y=876
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 876)
        let size = CGSize(width: 440, height: 700)
        let button = NSRect(x: 1000, y: 876, width: 60, height: 24)

        let centered = PanelPlacement.frame(size: size, anchorFrame: button, visibleFrame: visible)
        try expect(centered.maxY == visible.maxY, "the top edge sits flush against the menu bar, no gap")
        try expect(centered.midX == button.midX, "the panel is centred under the status item")
        try expect(centered.size == size, "size is passed through untouched")

        // 按钮靠近右边：夹在右边缘内，留 8
        let right = PanelPlacement.frame(size: size, anchorFrame: NSRect(x: 1400, y: 876, width: 30, height: 24),
                                         visibleFrame: visible)
        try expect(right.maxX == visible.maxX - 8, "clamped inside the right edge")
        // 按钮靠近左边
        let left = PanelPlacement.frame(size: size, anchorFrame: NSRect(x: 4, y: 876, width: 30, height: 24),
                                        visibleFrame: visible)
        try expect(left.minX == visible.minX + 8, "clamped inside the left edge")

        // 外接显示器在主屏右边：x 用屏幕自己的坐标，不是从 0 开始
        let secondary = NSRect(x: 1440, y: -200, width: 1920, height: 1056)
        let onSecondary = PanelPlacement.frame(
            size: size, anchorFrame: NSRect(x: 3300, y: 856, width: 40, height: 24), visibleFrame: secondary)
        try expect(onSecondary.maxY == secondary.maxY, "flush to the top of the secondary screen's visible area")
        try expect(onSecondary.maxX == secondary.maxX - 8 && onSecondary.minX > secondary.minX,
                   "clamped on the secondary screen, not the primary one")

        // 面板比屏幕还宽：贴左，不会落到屏幕外
        let tiny = PanelPlacement.frame(size: CGSize(width: 900, height: 300), anchorFrame: button,
                                        visibleFrame: NSRect(x: 0, y: 0, width: 800, height: 600))
        try expect(tiny.minX == 0, "a panel wider than the screen falls back to the left edge")
    }

    /// 鼠标移开后自动收起的状态机。
    private static func checkAutoCollapse() throws {
        var c = PanelAutoCollapse()
        // 鼠标从没进来过（比如从 Finder 重新打开）：不收
        try expect(!c.update(inside: false, suppressed: false, now: 0), "not armed yet")
        try expect(!c.update(inside: false, suppressed: false, now: 100), "never collapses before the mouse has been inside")

        // 进来过，再出去：满 0.6 秒才收
        try expect(!c.update(inside: true, suppressed: false, now: 101), "inside")
        try expect(!c.update(inside: false, suppressed: false, now: 102.0), "just left")
        try expect(!c.update(inside: false, suppressed: false, now: 102.5), "0.5s outside is not enough")
        try expect(c.update(inside: false, suppressed: false, now: 102.6), "0.6s outside collapses")

        // 中途回来重新计时
        var d = PanelAutoCollapse()
        _ = d.update(inside: true, suppressed: false, now: 0)
        _ = d.update(inside: false, suppressed: false, now: 1)
        try expect(!d.update(inside: true, suppressed: false, now: 1.4), "coming back cancels the countdown")
        try expect(!d.update(inside: false, suppressed: false, now: 1.5), "the countdown starts over")
        try expect(!d.update(inside: false, suppressed: false, now: 2.0), "0.5s after restarting")
        try expect(d.update(inside: false, suppressed: false, now: 2.1), "0.6s after restarting")

        // 菜单展开 / 拖选 / 输入 / 已固定：不收，并且清掉计时（结束后要再等满 0.6 秒）
        var e = PanelAutoCollapse()
        _ = e.update(inside: true, suppressed: false, now: 0)
        _ = e.update(inside: false, suppressed: false, now: 1)
        try expect(!e.update(inside: false, suppressed: true, now: 5), "suppressed: never collapses")
        try expect(!e.update(inside: false, suppressed: false, now: 5.1), "the timer was cleared while suppressed")
        try expect(e.update(inside: false, suppressed: false, now: 5.7), "and collapses 0.6s after suppression ends")

        // 重新打开：状态清零
        e.reset()
        try expect(!e.update(inside: false, suppressed: false, now: 50), "reset un-arms it again")
    }

    private static func expect(_ condition: @autoclosure () -> Bool,
                               _ message: String) throws {
        if !condition() {
            throw TestFailure.assertion(message)
        }
    }
}
