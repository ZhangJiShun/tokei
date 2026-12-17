import AppKit

private func expect(_ ok: @autoclosure () -> Bool, _ why: String, line: UInt = #line) {
    guard ok() else {
        FileHandle.standardError.write(Data("PopoverPlacementCheck 第 \(line) 行失败：\(why)\n".utf8))
        exit(1)
    }
}

private func ceiling(of height: CGFloat) -> CGFloat {
    (height * PanelPlacement.heightRatio).rounded(.up)
}

@main struct PopoverPlacementCheck {
    static func main() {
        checkPageRefit()
        checkHeights()
        checkRememberedSize()
        checkWindowFrame()
        checkAutoCollapse()
        print("popover placement checks passed")
    }

    /// 换页只有在宽度真的变了才请 App 重摆弹窗（issue #105），其余一概不动（issue #97）。
    private static func checkPageRefit() {
        let narrow = PanelLayoutContext(contentSize: CGSize(width: 322, height: 600))
        var narrowRefits = 0
        narrow.onPageWidthChange = { narrowRefits += 1 }
        narrow.pageDidChange("cards", width: 322)
        expect(narrowRefits == 0, "重复报当前页，不该重摆")
        narrow.pageDidChange("settings", width: 640)
        expect(narrowRefits == 1 && narrow.page == "settings", "换到更宽的页，应重摆一次")
        narrow.pageDidChange("settings", width: 640)
        expect(narrowRefits == 1, "停在同一页，不该再重摆")

        let roomy = PanelLayoutContext(contentSize: CGSize(width: 640, height: 600))
        var roomyRefits = 0
        roomy.onPageWidthChange = { roomyRefits += 1 }
        for name in ["settings", "dashboard", "cards"] { roomy.pageDidChange(name, width: 640) }
        expect(roomyRefits == 0 && roomy.page == "cards", "宽度相同的页之间切换，画布保持不动")
    }

    /// 高度永远取当前屏幕的上限，不看页面内容；换屏幕就换上限，没有写死的数字。
    private static func checkHeights() {
        let secondScreen = NSRect(x: 1920, y: 0, width: 1920, height: 1040)
        let laptop = NSRect(x: 0, y: 0, width: 1512, height: 900)
        let tinyScreen = NSRect(x: 0, y: 0, width: 800, height: 300)

        expect(PanelPlacement.maximumHeight(anchorVisibleFrame: secondScreen, fallbackVisibleFrame: laptop)
               == 1040 * PanelPlacement.heightRatio, "状态栏图标所在的屏幕优先于当前焦点屏幕")
        expect(PanelPlacement.maximumHeight(anchorVisibleFrame: nil, fallbackVisibleFrame: laptop)
               == 900 * PanelPlacement.heightRatio, "只有拿不到图标所在屏幕时才用备用屏幕")
        expect(PanelPlacement.maximumHeight(anchorVisibleFrame: tinyScreen, fallbackVisibleFrame: nil)
               == PanelPlacement.minimumHeight, "小屏幕也要保住可用的最小高度")

        expect(PanelPlacement.panelSize(width: 380, anchorVisibleFrame: secondScreen, fallbackVisibleFrame: laptop)
               == CGSize(width: 380, height: ceiling(of: 1040)), "面板总是以屏幕上限的高度打开")
        expect(PanelPlacement.panelSize(width: 380, anchorVisibleFrame: laptop).height == ceiling(of: 900),
               "上限跟着屏幕走")
        expect(PanelPlacement.panelSize(width: 100, anchorVisibleFrame: tinyScreen)
               == CGSize(width: PanelPlacement.minimumWidth, height: PanelPlacement.minimumHeight),
               "极小的屏幕也保住最小宽高")
    }

    /// 面板记得停在哪一页：停在短页面关掉再开，也不能矮一截；换到更宽的页只改宽度。
    private static func checkRememberedSize() {
        let secondScreen = NSRect(x: 1920, y: 0, width: 1920, height: 1040)
        let laptop = NSRect(x: 0, y: 0, width: 1512, height: 900)
        let layout = PanelLayoutContext()
        layout.update(anchorVisibleFrame: secondScreen, fallbackVisibleFrame: laptop)
        let first = layout.contentSize

        layout.pageDidChange("settings", width: PanelPlacement.provisionalSize.width)
        layout.update(anchorVisibleFrame: secondScreen, fallbackVisibleFrame: laptop)
        expect(layout.contentSize == first && first.height == ceiling(of: 1040), "停在短页重开，面板不能变矮")

        layout.pageDidChange("wide", width: 640)
        layout.update(anchorVisibleFrame: secondScreen, fallbackVisibleFrame: laptop)
        expect(layout.contentSize == CGSize(width: 640, height: ceiling(of: 1040)), "宽度跟页面走，高度仍是上限")
    }

    /// 窗口位置：顶边贴着菜单栏下沿，水平以图标为中心，并夹在可见区域里留 8 的边。
    private static func checkWindowFrame() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 876)   // 1440×900 的屏幕去掉 24 高的菜单栏
        let size = CGSize(width: 440, height: 700)
        let icon = NSRect(x: 1000, y: 876, width: 60, height: 24)

        let normal = PanelPlacement.frame(size: size, anchorFrame: icon, visibleFrame: screen)
        expect(normal.maxY == screen.maxY, "顶边紧贴菜单栏，没有缝")
        expect(normal.midX == icon.midX, "面板在图标正下方居中")
        expect(normal.size == size, "尺寸原样透传")

        let nearRight = PanelPlacement.frame(size: size, anchorFrame: NSRect(x: 1400, y: 876, width: 30, height: 24),
                                             visibleFrame: screen)
        expect(nearRight.maxX == screen.maxX - 8, "靠右时夹在右边缘内")
        let nearLeft = PanelPlacement.frame(size: size, anchorFrame: NSRect(x: 4, y: 876, width: 30, height: 24),
                                            visibleFrame: screen)
        expect(nearLeft.minX == screen.minX + 8, "靠左时夹在左边缘内")

        // 副屏在主屏右侧：横坐标用它自己的坐标，不是从 0 起
        let second = NSRect(x: 1440, y: -200, width: 1920, height: 1056)
        let onSecond = PanelPlacement.frame(size: size, anchorFrame: NSRect(x: 3300, y: 856, width: 40, height: 24),
                                            visibleFrame: second)
        expect(onSecond.maxY == second.maxY, "副屏上同样贴着可见区域顶边")
        expect(onSecond.maxX == second.maxX - 8 && onSecond.minX > second.minX, "夹在副屏内，而不是主屏")

        let oversize = PanelPlacement.frame(size: CGSize(width: 900, height: 300), anchorFrame: icon,
                                            visibleFrame: NSRect(x: 0, y: 0, width: 800, height: 600))
        expect(oversize.minX == 0, "面板比屏幕还宽时贴左，不落到屏幕外")
    }

    /// 鼠标离开后自动收起的状态机：离开满 0.6 秒才收，中途回来重新计时。
    private static func checkAutoCollapse() {
        func step(_ m: inout PanelAutoCollapse, inside: Bool, held: Bool = false, at t: Double) -> Bool {
            m.update(inside: inside, suppressed: held, now: t)
        }

        var fresh = PanelAutoCollapse()
        expect(!step(&fresh, inside: false, at: 0), "还没进入过，不会收")
        expect(!step(&fresh, inside: false, at: 100), "鼠标没进来过就永远不收")

        var left = PanelAutoCollapse()
        _ = step(&left, inside: true, at: 101)
        expect(!step(&left, inside: false, at: 102.0), "刚离开")
        expect(!step(&left, inside: false, at: 102.5), "离开 0.5 秒还不够")
        expect(step(&left, inside: false, at: 102.6), "离开满 0.6 秒收起")

        var returning = PanelAutoCollapse()
        _ = step(&returning, inside: true, at: 0)
        _ = step(&returning, inside: false, at: 1)
        expect(!step(&returning, inside: true, at: 1.4), "中途回来要取消倒计时")
        expect(!step(&returning, inside: false, at: 1.5), "重新开始计时")
        expect(!step(&returning, inside: false, at: 2.0), "重新计时后 0.5 秒")
        expect(step(&returning, inside: false, at: 2.1), "重新计时后 0.6 秒收起")

        // 菜单展开、拖选、输入、已固定等情况下不收，并且清掉计时，结束后要再等满 0.6 秒
        var held = PanelAutoCollapse()
        _ = step(&held, inside: true, at: 0)
        _ = step(&held, inside: false, at: 1)
        expect(!step(&held, inside: false, held: true, at: 5), "被抑制时绝不收起")
        expect(!step(&held, inside: false, at: 5.1), "抑制期间计时已被清掉")
        expect(step(&held, inside: false, at: 5.7), "抑制结束后满 0.6 秒才收")

        held.reset()
        expect(!step(&held, inside: false, at: 50), "重置后回到未进入状态")
    }
}
