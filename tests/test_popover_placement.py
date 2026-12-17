from unittest import TestCase
from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift
def swift_text(name):
    return (SRC / name).read_text(encoding="utf-8")
def panel_views_text():
    return "\n".join(path.read_text(encoding="utf-8") for path in sorted(SRC.glob("PanelView*.swift")))
class PanelPlacementTests(TestCase):
    def has_all(self, text, *needles):
        for needle in needles:
            self.assertIn(needle, text)
    def has_none(self, text, *needles):
        for needle in needles:
            self.assertNotIn(needle, text)
    @skip_unless_macos_swift()
    def test_screen_of_the_menu_bar_button_decides_where_the_panel_goes(self):
        files = [SRC / "PanelPlacement.swift", SWIFT_TESTS_DIR / "PopoverPlacementCheck.swift"]
        self.assertIn("popover placement checks passed", run_swift_check(files, frameworks=("AppKit",)).stdout)
    def test_open_panel_keeps_a_fixed_frame_and_is_never_reshown_to_follow_content(self):
        delegate, views = swift_text("AppDelegate.swift"), panel_views_text()
        self.has_all(delegate, "panelAnchorButton = sender", "button.window?.screen?.visibleFrame",
                     "host.sizingOptions = []", "panelController.show(size: panelLayout.contentSize")
        self.has_none(delegate, "reanchorPopover")
        self.has_none(views, "PanelContentSizeKey", "NSScreen.main?.visibleFrame")
    def test_only_a_page_with_another_width_makes_the_open_panel_show_again(self):
        """卡片少于三张时首页是窄版，进设置页或额度曲线页会被固定画布裁掉（issue #105）。
        所以开着的面板只在「换了页、而且宽度变了」时重新显示一次，走和打开面板同一条路径；
        切页签、刷新数据都不许改画布（issue #97）。"""
        delegate, views = swift_text("AppDelegate.swift"), panel_views_text()
        # 摆放入口只有：打开面板一处，以及换到宽度不同的页面一处
        self.assertEqual(1, delegate.count("panelController.show(size: "))
        # 换页重摆一处，跟着状态栏窗口挪动一处（见 followAnchorWindow）
        self.assertEqual(2, delegate.count("panelController.reposition(size: "))
        self.assertEqual(2, delegate.count("refitPanelForPage()"), "一处定义，一处由换页回调调用")
        self.has_all(delegate, "panelLayout.onPageWidthChange")
        self.has_all(views, "layout.pageDidChange(newMode.rawValue, width: pageWidth(for: newMode))")
    def test_panel_hangs_directly_under_the_menu_bar_with_no_arrow_or_gap(self):
        """顶边要直接贴着菜单栏：没有 NSPopover 的箭头，也没有那道缝。"""
        delegate, window, placement = (swift_text(n) for n in ("AppDelegate.swift", "PanelWindow.swift", "PanelPlacement.swift"))
        self.has_none(delegate, "NSPopover", "popover.")
        self.has_all(window, "NSPanel", ".nonactivatingPanel")
        self.assertIn("visibleFrame.maxY - size.height", placement, "顶边 = 可见区域上沿 = 菜单栏下沿")
        # 位置由按钮所在的屏幕决定，不交给系统挑
        self.assertIn("button.window?.screen", window)
        # 四个角共用同一个连续曲率半径，不再有「外扩圆角」多出来的窗口区域（玻璃会把它画成残留）
        self.has_all(window, "maskPath(in:", "Path(roundedRect: rect, cornerRadius: r, style: .continuous).cgPath",
                     "cornerCurve = .continuous")
        everything = window + placement + delegate
        for removed in ("flare", "外扩"):
            self.assertNotIn(removed, everything, f"{removed} 已删除")
        self.assertNotIn("PanelWindow.flare", panel_views_text())
    def test_glass_panel_is_a_window_level_effect_clipped_by_a_mask_image(self):
        """玻璃皮肤：整块面板是窗口级玻璃。macOS 26 起用 NSGlassEffectView（系统按圆角裁形）；
        更早的系统用毛玻璃，轮廓靠 maskImage 裁（给它的图层加蒙版会让模糊失效）。"""
        window = swift_text("PanelWindow.swift")
        self.has_all(window, "NSVisualEffectView()", ".behindWindow", "NSGlassEffectView()",
                     "#available(macOS 26.0, *)", "maskImage")
        self.assertIn("content.layer?.mask = maskLayer", window, "SwiftUI 内容用形状蒙版裁")
        self.assertIn("invalidateShadow()", window, "轮廓变了阴影要重算")
    def test_panel_closes_on_an_outside_click_or_when_the_mouse_leaves_unless_pinned(self):
        delegate, window, views = swift_text("AppDelegate.swift"), swift_text("PanelWindow.swift"), panel_views_text()
        # 点外面收起，固定住的不收
        self.assertIn("!self.store.panelPinned", delegate)
        # 鼠标移开：下面这些时候不能收
        self.has_all(window, "NSEvent.pressedMouseButtons", "menuTracking", "NSApp.modalWindow", "NSTextView",
                     "isPinned()")
        # 定时器要放在 .common 模式（滚动、拖动时 runloop 会换模式）
        self.assertIn("forMode: .common", window)
        # 设置里可以关；标题栏有固定图钉
        self.has_all(views, '@AppStorage("panelAutoCollapse")', "store.panelPinned.toggle()")
    def test_open_panel_tracks_the_status_item_when_the_menu_bar_button_resizes(self):
        """面板开着时在设置里切成「仅图标」，菜单栏按钮变窄、图标挪了位置，面板却留在原处。
        所以要跟着状态栏窗口的 didMove 只更新定位矩形：不重新 show，也不改尺寸（issue #97）。"""
        delegate = swift_text("AppDelegate.swift")
        self.has_all(delegate, "NSWindow.didMoveNotification", "self.panelController.reposition(")
        # 打开面板、换到宽度不同的页面之后，这两处都要继续跟踪
        self.assertEqual(2, delegate.count("followAnchorWindow(of: "))
        self.has_none(delegate, "popover.")
    def test_status_item_is_kept_visible_and_relaunching_the_app_opens_the_panel(self):
        """macOS 26 上用可变宽度创建的状态栏项偶尔会被压没，进程在跑却看不到图标（issue #8）。"""
        delegate = swift_text("AppDelegate.swift")
        self.assertIn("statusItem(withLength: NSStatusItem.squareLength)", delegate)
        self.assertNotIn("statusItem(withLength: NSStatusItem.variableLength)", delegate)
        self.assertGreaterEqual(delegate.count("isVisible = true"), 3, "启动、下一轮、每次定宽都确认可见")
        # squareLength 只是占位常量而不是宽度，宽度下限仍取菜单栏厚度
        self.assertIn("max(NSStatusBar.system.thickness, statusWidthFloor)", delegate)
        # 同一种布局内宽度只增不减，100% 变 99% 时别的菜单栏图标不抖；换布局才重新量
        self.has_all(delegate, "statusWidthFloor = max(statusWidthFloor, compactWidth)",
                     "if layout != statusWidthLayout { statusWidthLayout = layout; statusWidthFloor = 0 }",
                     "func applicationShouldHandleReopen")
        self.assertIn("button.window != nil", delegate, "按钮不在窗口里时不能硬挂弹窗")
    def test_content_may_animate_but_the_window_itself_never_does(self):
        """切页、数据变化可以有过渡动画，窗口的大小和位置却永远不做动画。
        面板挂在菜单栏按钮上、窗口是固定画布：开着时让 AppKit 用动画改窗口，
        它会重新挑屏幕和锚点，全屏 Space 或外接显示器下面板会被甩到屏幕边缘（issue #97）。
        所以只有画布里面的内容能动，窗口这一侧的几个入口都得守住。"""
        delegate, window, views = swift_text("AppDelegate.swift"), swift_text("PanelWindow.swift"), panel_views_text()
        self.assertIn("host.sizingOptions = []", delegate)
        self.has_all(window, "animationBehavior = .none", "setFrame(frame, display: true, animate: false)")
        # 内容过渡只发生在固定画布里：每页自己一个滚动视图、淡入淡出，窗口尺寸仍由 layout 决定
        self.assertIn("ForEach(pageSlots, id: \\.pageKey)", views, "每页一个滚动视图，按页面身份区分")
        self.has_all(views, "Motion.pageTransition", "layout.pageDidChange(newMode.rawValue, width: pageWidth(for: newMode))")
    def test_panel_height_comes_from_the_screen_limit_not_from_page_content(self):
        """面板高度只看屏幕，不看页面内容，也不写死数字。
        早先按「上次停留的那一页」的内容量高度：停在设置、数据这类短页面关掉，下次打开就矮一截，
        开着又不改尺寸，切回首页还是那个矮框；写死的数（旧的 840）换块屏幕不是浪费就是超出。"""
        placement, delegate = swift_text("PanelPlacement.swift"), swift_text("AppDelegate.swift")
        for hardcoded, why in (("preferredHeight", "高度不得写死"), ("preferredWidth", "宽度不得写死")):
            self.assertNotIn(hardcoded, placement, why)
        # 封顶要按屏幕比例而不是绝对值，否则换块屏幕不是顶满就是浪费
        self.has_all(placement, "heightRatio", "visibleHeight * heightRatio")
        self.assertIn("let height = maximumHeight(", placement, "高度直接取屏幕上限")
        # 不能回到按页面内容量面板的做法：短页面会把下次打开的面板压矮
        for banned in ("fitting contentSize", "measuredPanelSize", "sizeThatFits"):
            self.assertNotIn(banned, placement + delegate,
                             f"不要按页面内容量面板高度（{banned}）：高度只取屏幕上限，见 PanelPlacement.panelSize")
