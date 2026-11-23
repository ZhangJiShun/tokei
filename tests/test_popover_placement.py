import sys
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


class PopoverPlacementTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin", "Native Swift app tests require macOS")
    def test_anchor_screen_takes_precedence(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "popover-placement-check"
            subprocess.run(
                [
                    "swiftc",
                    "-parse-as-library",
                    "-module-cache-path", str(Path(tmp) / "module-cache"),
                    "-framework", "AppKit",
                    str(ROOT / "Tokei/Sources/Tokei/PanelPlacement.swift"),
                    str(ROOT / "tests/swift/PopoverPlacementCheck.swift"),
                    "-o", str(binary),
                ],
                check=True,
                cwd=ROOT,
            )
            result = subprocess.run(
                [str(binary)],
                check=True,
                capture_output=True,
                text=True,
            )
            self.assertIn("popover placement checks passed", result.stdout)

    def test_app_uses_a_fixed_frame_without_reshowing_while_open(self):
        app_source = (ROOT / "Tokei/Sources/Tokei/main.swift").read_text()
        panel_source = "\n".join(p.read_text(encoding="utf-8") for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))

        self.assertIn("panelAnchorButton = sender", app_source)
        self.assertIn("button.window?.screen?.visibleFrame", app_source)
        self.assertIn("host.sizingOptions = []", app_source)
        self.assertIn("panelController.show(size: panelLayout.contentSize", app_source)
        self.assertNotIn("reanchorPopover", app_source)
        self.assertNotIn("PanelContentSizeKey", panel_source)
        self.assertNotIn("NSScreen.main?.visibleFrame", panel_source)

    def test_only_a_page_of_a_different_width_reshows_the_open_panel(self):
        """卡片不超过两张时首页是窄版，进设置、额度曲线会被固定画布裁掉（issue #105）。

        开着的面板只允许在「换页且宽度变了」时重新显示一次，走和打开时同一条路径；
        切页签、刷新数据仍然不能改画布（issue #97）。
        """
        app_source = (ROOT / "Tokei/Sources/Tokei/main.swift").read_text()
        panel_source = "\n".join(p.read_text(encoding="utf-8") for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))

        # 只有两处摆放：打开面板，以及换到宽度不同的页面
        self.assertEqual(app_source.count("panelController.show(size: "), 1)
        # 换页重摆一处，跟着状态栏窗口挪动一处（见 followAnchorWindow）
        self.assertEqual(app_source.count("panelController.reposition(size: "), 2)
        self.assertEqual(app_source.count("refitPanelForPage()"), 2, "定义一处，只由换页回调调用")
        self.assertIn("panelLayout.onPageWidthChange", app_source)
        # 关掉时停在设置页，重开也得按设置页量
        self.assertIn("PanelView.PanelMode(rawValue: panelLayout.page)", app_source)
        self.assertIn("layout.pageDidChange(next.rawValue, width: pageWidth(for: next))",
                      panel_source)

    def test_panel_sits_flush_under_the_menu_bar_without_an_arrow(self):
        """要的是顶边直接贴着菜单栏：没有 NSPopover 的箭头，也没有那道缝。"""
        app_source = (ROOT / "Tokei/Sources/Tokei/main.swift").read_text()
        window = (ROOT / "Tokei/Sources/Tokei/PanelWindow.swift").read_text()
        placement = (ROOT / "Tokei/Sources/Tokei/PanelPlacement.swift").read_text()

        self.assertNotIn("NSPopover", app_source)
        self.assertNotIn("popover.", app_source)
        self.assertIn("NSPanel", window)
        self.assertIn(".nonactivatingPanel", window)
        self.assertIn("visibleFrame.maxY - size.height", placement, "顶边 = 可见区域上沿 = 菜单栏下沿")
        # 位置由按钮所在屏幕决定，不让系统挑
        self.assertIn("button.window?.screen", window)
        # 四个角同一个半径：不再有「外扩圆角」那块多出来的窗口区域（玻璃会把它画成残留）
        self.assertIn("maskPath(in:", window)
        self.assertIn("CGPath(roundedRect:", window)
        for gone in ("flare", "外扩"):
            self.assertNotIn(gone, window + placement + app_source, f"{gone} 已删除")
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))
        self.assertNotIn("PanelWindow.flare", panel)

    def test_panel_is_real_frosted_glass_shaped_by_a_mask_image(self):
        """玻璃皮肤：整块面板是窗口级玻璃。macOS 26 起用 NSGlassEffectView（系统按圆角裁形）；
        更早的系统用毛玻璃，轮廓用 maskImage 裁（给它的图层加蒙版会让模糊失效）。"""
        window = (ROOT / "Tokei/Sources/Tokei/PanelWindow.swift").read_text()
        self.assertIn("NSVisualEffectView()", window)
        self.assertIn(".behindWindow", window)
        self.assertIn("NSGlassEffectView()", window)
        self.assertIn("#available(macOS 26.0, *)", window)
        self.assertIn("maskImage", window)
        self.assertIn("content.layer?.mask = maskLayer", window, "SwiftUI 内容用形状蒙版裁")
        self.assertIn("invalidateShadow()", window, "轮廓变了阴影要重算")

    def test_panel_collapses_on_outside_click_and_when_the_mouse_leaves(self):
        app_source = (ROOT / "Tokei/Sources/Tokei/main.swift").read_text()
        window = (ROOT / "Tokei/Sources/Tokei/PanelWindow.swift").read_text()
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))

        # 点外面收起，固定住的不收
        self.assertIn("!self.store.panelPinned", app_source)
        # 鼠标移开：这些时候不能收
        for needle in ("NSEvent.pressedMouseButtons", "menuTracking", "NSApp.modalWindow",
                       "NSTextView", "isPinned()"):
            self.assertIn(needle, window)
        # 定时器必须在 .common 模式（滚动、拖动时 runloop 会换模式）
        self.assertIn("forMode: .common", window)
        # 设置里能关；标题栏有固定图钉
        self.assertIn('@AppStorage("panelAutoCollapse")', panel)
        self.assertIn("store.panelPinned.toggle()", panel)

    def test_open_panel_follows_the_status_item_when_its_width_changes(self):
        """面板开着时在设置里切到「仅图标」，菜单栏按钮变窄、图标挪了位置，面板却还停在原处。

        跟着状态栏窗口的 didMove 只换定位矩形，不重新 show、不改尺寸（issue #97）。
        """
        app_source = (ROOT / "Tokei/Sources/Tokei/main.swift").read_text()

        self.assertIn("NSWindow.didMoveNotification", app_source)
        self.assertIn("self.panelController.reposition(", app_source)
        # 打开面板、换宽页重新挂上两处之后都要接着跟踪
        self.assertEqual(app_source.count("followAnchorWindow(of: "), 2)
        self.assertNotIn("popover.", app_source)

    def test_status_item_stays_visible_and_reopening_the_app_shows_the_panel(self):
        """macOS 26 上可变宽度初始化的状态栏项偶发被压没，进程在跑、图标却看不到（issue #8）。"""
        app_source = (ROOT / "Tokei/Sources/Tokei/main.swift").read_text()
        self.assertIn("statusItem(withLength: NSStatusItem.squareLength)", app_source)
        self.assertNotIn("statusItem(withLength: NSStatusItem.variableLength)", app_source)
        self.assertGreaterEqual(app_source.count("isVisible = true"), 3, "启动、下一轮、每次定宽都确认可见")
        # squareLength 是占位常量不是宽度，定宽的下限仍用菜单栏厚度
        self.assertIn("max(NSStatusBar.system.thickness, statusWidthFloor)", app_source)
        # 同一种布局内宽度只增不减，100%→99% 时菜单栏里别的图标不跟着抖；换布局才重新量
        self.assertIn("statusWidthFloor = max(statusWidthFloor, compactWidth)", app_source)
        self.assertIn("if layout != statusWidthLayout { statusWidthLayout = layout; statusWidthFloor = 0 }", app_source)
        self.assertIn("func applicationShouldHandleReopen", app_source)
        self.assertIn("button.window != nil", app_source, "按钮不在窗口里时不能硬挂弹窗")

    def test_content_animates_but_the_window_never_does(self):
        """切页、数据变化可以有过渡动画，但窗口的大小和位置永远不做动画。

        面板挂在菜单栏按钮上，窗口是固定画布：开着的时候让 AppKit 动画式地改窗口，
        会让它重新挑选屏幕和锚点——全屏 Space 与外接显示器下会把面板甩到屏幕边上（issue #97）。
        所以动的只能是画布里面的内容，窗口这一侧的几个入口都要守住。
        """
        app_source = (ROOT / "Tokei/Sources/Tokei/main.swift").read_text()
        window = (ROOT / "Tokei/Sources/Tokei/PanelWindow.swift").read_text()
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))

        self.assertIn("host.sizingOptions = []", app_source)
        self.assertIn("animationBehavior = .none", window)
        self.assertIn("setFrame(frame, display: true, animate: false)", window)
        # 内容的过渡只在固定画布里：每页是自己的滚动视图，淡入淡出，窗口大小仍由 layout 决定
        self.assertIn(".id(mode)", panel)
        self.assertIn("Motion.pageTransition", panel)
        self.assertIn("layout.pageDidChange(next.rawValue, width: pageWidth(for: next))", panel)

    def test_panel_size_follows_content_and_screen_not_a_hardcoded_constant(self):
        """面板高度不能是写死的数：对某台机器合适的值，换块屏幕不是浪费就是超出。

        之前 preferredHeight = 840，在 1152 高的屏幕上白白少用两百多点。
        """
        placement = (ROOT / "Tokei/Sources/Tokei/PanelPlacement.swift").read_text()
        app_source = (ROOT / "Tokei/Sources/Tokei/main.swift").read_text()

        self.assertNotIn("preferredHeight", placement, "高度不得写死")
        self.assertNotIn("preferredWidth", placement, "宽度不得写死")
        self.assertIn("fitting contentSize: CGSize", placement, "尺寸须由内容算出")
        self.assertIn("maximumHeight(", placement, "仍须被屏幕夹住")
        # 封顶按屏幕比例，不是绝对值——否则换块屏幕不是顶满就是浪费
        self.assertIn("heightRatio", placement, "上限须按屏幕比例")
        self.assertIn("visibleHeight * heightRatio", placement)
        # 量内容必须发生在打开之前：开着的时候改尺寸会让窗口重新挑选屏幕和锚点
        self.assertIn("measuredPanelSize()", app_source)
        self.assertIn("scrollable: false", app_source, "量的是不套滚动视图的那份")


if __name__ == "__main__":
    unittest.main()
