import SwiftUI
import AppKit

// MARK: - 悬浮标签栏（2026-12-02 效果图定稿 v14；12-03 加效果图方案 A「圆钮」，和方案 B「整条滑出」二选一）
// 液态玻璃皮肤下，底部 7 格改成：玻璃胶囊放 4 个常用页 + 右边单独一颗「更多」圆钮。
// 什么时候出现（12-03 用户看效果图定）：跟着滚动方向，往下滚出现、往上滚藏起（同一方向连续滚够 16pt 才算）；
// 刚打开面板、换页后新页面在顶部时藏着。设置 › 外观与皮肤 › 界面 里「标签栏动画」二选一（`TabBarReveal.Mode`）：
// - 整条滑出（默认）：出现的是整条底栏，从面板底边下面滑上来（12-02 那版的动画）。
// - 圆钮：出现的是正中一颗收起的圆钮（里面是当前页图标），不自动展开；鼠标移到圆钮上停一下（或点一下）才展开成整条，
//   离开半秒收回。
// 两种都是藏着时鼠标停到底部正中能直接唤出。同一处还能换回「经典」（原来贴底的 7 格），也可以关掉自动隐藏。
//
// 动画：圆钮 ↔ 展开是同一组视图改尺寸位置（一条不回弹的弹簧，见 `Motion.tabBarSlide`），不是两个视图互换；
// 藏起 ↔ 出现是整组上下沉浮 + 淡入淡出。浅色玻璃不加背景模糊（面板本身已是一层毛玻璃，见 LiquidGlass.swift 开头）；
// 深色是「卡片同款」暗底，不透明、挡住滚过的字（见 `FloatingGlass`）。

/// 标签栏样式（设置里那一行）。
enum TabBarStyle: String, CaseIterable {
    /// 悬浮胶囊 + 「更多」圆钮，滚动时自动隐藏（液态玻璃皮肤默认）。
    case floating
    /// 原来贴底的 7 格。
    case classic

    static let defaultsKey = "tabBarStyle"
    static let autoFoldKey = "tabBarAutoFold"
    /// 悬浮样式的动画（`TabBarReveal.Mode` 的 rawValue）：整条滑出（默认）/ 圆钮。
    static let motionKey = "tabBarMotion"

    var label: String {
        switch self {
        case .floating: return L("悬浮")
        case .classic: return L("经典")
        }
    }
}

extension TabBarReveal.Mode {
    /// 设置里「标签栏动画」的选项名。
    var label: String {
        switch self {
        case .orb: return L("圆钮")
        case .slide: return L("整条滑出")
        }
    }
}

/// 悬浮标签栏什么时候藏起来、什么时候出现、什么时候展开（12-03：整条滑出默认、圆钮可选；跟着滚动方向出现 / 藏起）。
/// 只管状态和计时，不画东西；面板打开、滚动、悬停、切页时由 PanelView 喂事件进来。纯规则在 TokeiCore 的 `TabBarReveal`。
/// 藏起 / 出现只跟着用户滚动的方向走（往下滚出现，往上滚藏起；刚打开面板、换页后在顶部时藏着）；
/// 圆钮那种展开只跟着鼠标走（移上去展开，离开收回），不靠闲置计时自己收（苹果的做法）。
/// 只在主线程用（SwiftUI 视图和 AppKit 事件回调都在主线程）；计时用主队列的 DispatchWorkItem。
final class TabBarFoldModel: ObservableObject {
    /// 滚动认定该藏起（往上滚了，或页面在顶部）：没展开时藏起来。
    @Published private(set) var scrollHidden = false
    /// 展开着：鼠标移到圆钮 / 底部正中停了一下、点了圆钮，或刚点底栏换了页。鼠标离开底栏半秒收回（顶部那段直接藏起）。
    @Published private(set) var peeking = false
    /// 这次变化用的动画（nil = 直接到位，比如打开面板时）。在发布状态之前设好，视图重画时读到的就是这次的。
    private(set) var animation: Animation?

    var presence: TabBarReveal.Presence { TabBarReveal.presence(mode, scrollHidden: scrollHidden, peeking: peeking) }

    /// 设置里「标签栏动画」：整条滑出（默认，12-03 用户选定）/ 圆钮（12-03 方案 A，留着可选）。
    var mode: TabBarReveal.Mode = .slide {
        willSet {
            guard newValue != mode else { return }
            // 换动画直接到位、不播形变：在设置页里换，底栏本来就不在视线焦点上；硬播的话两种排法之间没有像样的中间态。
            animation = nil
            objectWillChange.send()
        }
    }

    /// 设置里「滚动时自动隐藏」；经典样式时外面会传 false。关掉后不藏：圆钮那种一直留着圆钮（鼠标移上去照样展开），
    /// 整条滑出那种一直整条显示。
    var autoFold = true {
        didSet {
            guard autoFold != oldValue else { return }
            // 刚在设置里打开：不立刻收走，按「点过标签栏」处理（鼠标不在底栏上，0.5 秒后按位置收起或藏起，正好看到效果）。
            // 圆钮露着时不撑开成整条，只是晚一点再按位置决定藏不藏。
            if !autoFold {
                deferredHide = false
                update(scrollHidden: false, peeking: false)
            } else if presence == .expanded {
                holdUntilPointerLeaves()
                apply(hidden: restHidden(), animated: true)
            } else {
                settleLater()
            }
        }
    }
    /// 「更多」菜单开着：不藏。
    var menuOpen = false {
        didSet { if !menuOpen { scheduleLeave() } }
    }
    /// 正在按住拖动选中镜片：不藏。
    var dragging = false {
        didSet { if !dragging { scheduleLeave() } }
    }

    /// 鼠标离开后多久藏回去。
    static let leaveDelay: TimeInterval = 0.5
    /// 鼠标停留 0.12 秒才唤出：只是路过（比如去点最底下那行）不算。
    static let hoverIntentDelay: TimeInterval = 0.12
    /// 面板关上多久后把页面滚回顶部（等收起动画走完）。
    static let scrollResetDelay: TimeInterval = 0.4

    /// 当前页的滚动区（每页一个，切页时由 `TabBarScrollProbe` 换掉）：换了就改听新的滚动位置。
    weak var scrollView: NSScrollView? {
        didSet {
            guard scrollView !== oldValue else { return }
            observeScroll()
        }
    }

    private var overZone = false
    /// 光标停着没动、是要藏时才发现它在底栏上（`apply`）：鼠标一动按「移上去」重新处理。
    private var parkedHover = false
    /// 用户滚动的方向（往下滚出现、往上滚藏起）。
    private var direction = TabBarReveal.ScrollDirection()
    /// 该藏了，但鼠标还停在底栏上 / 菜单开着 / 正在拖：等这些结束再藏（`settle`）。
    private var deferredHide = false
    /// 面板打开 / 换页的时刻：之后 1 秒内内容变高（数据刚加载完）仍按「在顶部就藏」处理，之后内容变高不收走底栏。
    private var openedAt: CFTimeInterval = 0
    static let openSettleWindow: CFTimeInterval = 1.0
    /// 最近一次滚轮 / 触控板事件（含惯性）：这之后这么久内的滚动算用户自己滚的。
    private var lastWheel: CFTimeInterval = 0
    static let userScrollWindow: CFTimeInterval = 0.35
    private var wheelMonitor: Any?
    private var intentTask: DispatchWorkItem?
    private var leaveTask: DispatchWorkItem?
    private var moveMonitors: [Any] = []
    private var scrollObservers: [NSObjectProtocol] = []

    /// 鼠标在唤出热区里（热区盖住了胶囊；「更多」菜单开着另由 menuOpen 挡住藏起）。
    private var hovering: Bool { overZone }

    // MARK: 事件

    /// 面板打开：页面在顶部就直接藏着、不播动画；一屏放得下的页直接整条显示。
    func panelOpened() {
        startPointerMonitor()
        startWheelMonitor()
        overZone = false
        parkedHover = false
        intentTask?.cancel()
        leaveTask?.cancel()
        animation = nil
        deferredHide = false
        openedAt = CACurrentMediaTime()
        direction.reset(offset: Double(scrollOffset), at: openedAt)
        update(scrollHidden: restHidden(), peeking: false, animated: false)
    }

    func panelClosed() {
        stopPointerMonitor()
        stopWheelMonitor()
        overZone = false
        parkedHover = false
        intentTask?.cancel()
        leaveTask?.cancel()
    }

    /// 切页、点过标签栏、从「更多」选了一页：新页面在顶部时，底栏先留着，等鼠标离开底栏 0.5 秒再滑下去，
    /// 之后往下滚再出来（12/3 用户定：切到模块页后不要一直显示）。
    /// 不能在鼠标底下立刻藏掉（12/2 装机实测像点完就消失），所以按「唤出」处理：鼠标还停在底栏上就一直在。
    func interacted() {
        guard autoFold else { return }
        // 新页面的数据可能晚一点才加载完、页才变长：和刚打开面板一样，这 1 秒内变长仍按「在顶部就藏」（藏起时换页也一样）。
        openedAt = CACurrentMediaTime()
        switch presence {
        case .expanded: holdUntilPointerLeaves()
        // 圆钮露着时从别处换页（标题栏「主页」、统计页切「额度 / 用量」等）：不撑开，0.5 秒后在顶部就藏起。
        // 统计页两页共用一个滚动区，切过去只有程序滚回顶部（不许藏），不这样处理圆钮会一直留在新页顶部（12-03 审查）。
        case .collapsed: settleLater()
        case .hidden: break
        }
    }

    /// 圆钮露着（没展开）：不撑开，0.5 秒后鼠标不在底栏上、菜单没开、没在拖，在顶部就藏起。
    private func settleLater() {
        leaveTask = after(Self.leaveDelay, replacing: leaveTask) { [weak self] in
            guard let self, !self.hovering, !self.menuOpen, !self.dragging, !self.peeking else { return }
            self.settle()
        }
    }

    /// 鼠标走了、菜单关了、拖完了：该藏就藏（往上滚过、等着藏、或者页面在顶部），否则按滚动方向留着。
    private func settle() {
        let hide = scrollHidden || deferredHide || restHidden()
        deferredHide = false
        update(scrollHidden: hide, peeking: false)
    }

    /// 先整条留着（不播动画，本来就显示着），鼠标不在底栏上了再按位置决定藏不藏。
    private func holdUntilPointerLeaves() {
        if !peeking {
            animation = nil
            peeking = true
        }
        recheckPointer()
        scheduleLeave()
    }

    /// 点了收起的圆钮：直接展开（不等悬停 0.12 秒），鼠标离开再收。
    /// 读屏（VoiceOver）展开时鼠标不在底栏上，不排「离开就收」，等鼠标真动了再说，不然来不及移到格子上。
    func tapExpand(fromAccessibility: Bool = false) {
        intentTask?.cancel()
        update(scrollHidden: scrollHidden, peeking: true)
        guard !fromAccessibility else { return }
        recheckPointer()
        scheduleLeave()
    }

    /// 按鼠标此刻的位置重算在不在热区里。热区平时只在鼠标移动时算：触控板双指滚动时光标不动，底栏浮到光标下面，
    /// 这时「在不在底栏上」还是之前藏着时算的，点完 0.5 秒就会在鼠标底下收起 / 藏掉（12-03 审查）。
    /// 只在点过之后重算；不在每次出现时重算，不然滚动时圆钮浮到静止的光标下会自己展开（展开只跟着鼠标走）。
    private func recheckPointer() {
        pointerMoved()
    }

    /// 鼠标在热区里（藏起 / 圆钮 / 展开三种热区见 `TabBarReveal.pointerInZone`）。
    /// `parkedHover`：要藏时才发现光标停在底栏上（见 `apply`），只记「在上面」、没排展开；鼠标一动就按正常移上去处理。
    private func zoneHover(_ inside: Bool) {
        guard inside != overZone || (inside && parkedHover) else { return }
        parkedHover = false
        overZone = inside
        pointerChanged()
    }

    // MARK: 规则

    private var contentScrollable: Bool {
        guard let scroll = scrollView, let doc = scroll.documentView else { return true }
        return TabBarReveal.isScrollable(contentHeight: doc.bounds.height, visibleHeight: scroll.contentView.bounds.height)
    }

    /// 往下滚了多少（0 = 顶部）。SwiftUI 的滚动内容是翻转坐标，保险起见两种都算。
    private var scrollOffset: CGFloat {
        guard let scroll = scrollView, let doc = scroll.documentView else { return 0 }
        let visible = scroll.contentView.bounds
        return doc.isFlipped ? visible.minY : doc.bounds.height - visible.maxY
    }

    /// 能滚的最大距离。
    private var maxScrollOffset: CGFloat {
        guard let scroll = scrollView, let doc = scroll.documentView else { return 0 }
        return max(0, doc.bounds.height - scroll.contentView.bounds.height)
    }

    /// 不是用户在滚的时候（刚打开面板、换页、数据刚加载完）该不该藏着：能滚的页在顶部就藏，一屏放得下的不藏。
    private func restHidden() -> Bool {
        autoFold && scrollView != nil && TabBarReveal.hiddenAtRest(offset: Double(scrollOffset), scrollable: contentScrollable)
    }

    /// 改「该不该藏」。鼠标正停在底栏上、「更多」菜单开着、正拖着选中块时要藏：先不藏（圆钮也不撑开），
    /// 记下来等这些都结束再藏（`settle`）——任何时候都不在鼠标底下把底栏藏掉。
    private func apply(hidden: Bool, animated: Bool) {
        if !hidden { deferredHide = false }
        // 触控板双指滚动时光标不动，底栏浮到光标下面也不会有「移上去」：往上滚要藏时按光标此刻的位置再看一眼，
        // 在底栏上就算停在上面（只记下、不排展开，圆钮不会自己撑开），等鼠标移开再藏（12-03 第二轮审查）。
        if hidden, !scrollHidden, !overZone, pointerInZoneNow() {
            overZone = true
            parkedHover = true
        }
        if hidden, !scrollHidden, hovering || menuOpen || dragging {
            deferredHide = true
            return
        }
        guard hidden != scrollHidden else { return }
        update(scrollHidden: hidden, peeking: peeking, animated: animated)
        if peeking && !hovering { scheduleLeave() }
    }

    private func pointerChanged() {
        if hovering {
            leaveTask?.cancel()
            guard presence != .expanded else { return }
            intentTask = after(Self.hoverIntentDelay, replacing: intentTask) { [weak self] in
                guard let self, self.hovering else { return }
                self.update(scrollHidden: self.scrollHidden, peeking: true)
            }
        } else {
            intentTask?.cancel()
            scheduleLeave()
        }
    }

    /// 鼠标不在底栏上了：过一会儿收起 / 藏起（圆钮那种收回圆钮，往上滚过或在顶部就藏起）。
    private func scheduleLeave() {
        guard peeking || deferredHide, !hovering else { return }
        leaveTask = after(Self.leaveDelay, replacing: leaveTask) { [weak self] in
            guard let self, !self.hovering, !self.menuOpen, !self.dragging else { return }
            self.settle()
        }
    }

    /// 滚动位置变了：只认用户自己滚的（滚轮、触控板和它的惯性），往下滚够 16pt 出现、往上滚够 16pt 藏起。
    /// 程序滚动（资讯切「热点 / 日报」回到顶部、展开工具卡的跟随滚动）只记位置、不算方向，不改显示，
    /// 不然人刚点完东西底栏就没了。
    private func scrollChanged() {
        let now = CACurrentMediaTime()
        guard now - lastWheel < Self.userScrollWindow else {
            direction.reset(offset: Double(scrollOffset), at: now)
            return
        }
        let show = direction.feed(offset: Double(scrollOffset), maxOffset: Double(maxScrollOffset), at: now)
        guard autoFold, contentScrollable, let show else { return }
        apply(hidden: !show, animated: true)
    }

    /// 内容变高变矮（展开工具卡、换统计区间、数据加载完）：变成一屏放得下就出现；刚打开面板、刚换页那 1 秒内
    /// 在顶部就藏（数据晚到页才变长）；其余时候不动（比如在总览顶部展开一张工具卡，底栏不能突然藏掉）。
    /// 那 1 秒内只许藏、不许露：不在顶部时显不显示归滚动方向管，不然刚往上滚藏起的底栏、程序滚到重置区时，
    /// 数据一到就自己冒出来，鼠标停在底栏上记下的「等着藏」也会被清掉（12-03 第二轮审查）。
    private func contentResized() {
        guard autoFold, scrollView != nil else { return }
        if !contentScrollable {
            apply(hidden: false, animated: true)
        } else if CACurrentMediaTime() - openedAt < Self.openSettleWindow, restHidden() {
            apply(hidden: true, animated: true)
        }
    }

    /// 主队列上延迟执行；同一个计时只留最新的一次。
    private func after(_ delay: TimeInterval, replacing old: DispatchWorkItem?, _ body: @escaping () -> Void) -> DispatchWorkItem {
        old?.cancel()
        let item = DispatchWorkItem(block: body)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }

    /// 变大（浮出、展开）用 `tabBarSlide`，变小（收起、藏起）用稍快的 `tabBarSlideOut`（退场比进场快一点，苹果的习惯）。
    private func update(scrollHidden nextHidden: Bool, peeking nextPeek: Bool, animated: Bool = true) {
        guard nextHidden != scrollHidden || nextPeek != peeking else { return }
        let next = TabBarReveal.presence(mode, scrollHidden: nextHidden, peeking: nextPeek)
        self.animation = animated ? (next < presence ? Motion.tabBarSlideOut : Motion.tabBarSlide) : nil
        scrollHidden = nextHidden
        peeking = nextPeek
    }

    // MARK: 滚动位置

    private func observeScroll() {
        scrollObservers.forEach(NotificationCenter.default.removeObserver)
        scrollObservers = []
        guard let scroll = scrollView else { return }
        let center = NotificationCenter.default
        scroll.contentView.postsBoundsChangedNotifications = true
        scrollObservers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            self?.scrollChanged()
        })
        if let doc = scroll.documentView {
            // 内容变高变矮（展开工具卡、换统计区间）：能不能滚、还在不在顶部都可能变。
            doc.postsFrameChangedNotifications = true
            // 这个通知在布局过程中同步送到：推到下一轮再改状态，不在 SwiftUI 刷新途中发布变化。
            scrollObservers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: doc, queue: .main) { [weak self] _ in
                DispatchQueue.main.async { self?.contentResized() }
            })
        }
        // 切到新页面（新的滚动区，在顶部）：探针是在 SwiftUI 刷新 / 布局途中交来滚动区的，状态推到下一轮再改。
        // 刚点过标签栏时 peeking 开着，新页面在顶部也先不藏，鼠标离开底栏再藏。
        DispatchQueue.main.async { [weak self, weak scroll] in
            guard let self, let scroll, self.scrollView === scroll else { return }
            self.direction.reset(offset: Double(self.scrollOffset), at: CACurrentMediaTime())
            self.apply(hidden: self.restHidden(), animated: true)
        }
    }

    private func startWheelMonitor() {
        guard wheelMonitor == nil else { return }
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            self?.handleWheel(event)
            return event
        }
    }

    private func stopWheelMonitor() {
        if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
        wheelMonitor = nil
    }

    /// 只记下「用户刚滚过」（滚轮、触控板和它的惯性都会来）；滚了多少从滚动位置算。
    private func handleWheel(_ event: NSEvent) {
        guard let scroll = scrollView, let window = scroll.window, event.window === window else { return }
        guard scroll.bounds.contains(scroll.convert(event.locationInWindow, from: nil)) else { return }
        lastWheel = CACurrentMediaTime()
    }

    deinit {
        stopWheelMonitor()
        stopPointerMonitor()
        scrollObservers.forEach(NotificationCenter.default.removeObserver)
    }

    /// 鼠标位置：和悬停卡片一样用全局 + 本地两个 mouseMoved 监视。macOS 26/27 的菜单栏面板收不到
    /// NSTrackingArea（SwiftUI 的 onHover / onContinuousHover 靠它），装机实测一下子移到底部正中唤不出底栏、
    /// 点下去穿到了后面的工具行。全局监视收发给别的应用的移动，本地的补上发给 Tokei 自己窗口的。
    private func startPointerMonitor() {
        guard moveMonitors.isEmpty else { return }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] _ in
            self?.pointerMoved()
        }) { moveMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] event in
            self?.pointerMoved()
            return event
        }) { moveMonitors.append(local) }
    }

    private func stopPointerMonitor() {
        moveMonitors.forEach(NSEvent.removeMonitor)
        moveMonitors = []
    }

    private func pointerMoved() {
        zoneHover(pointerInZoneNow())
    }

    /// 光标此刻在不在当前样子的热区里（只算、不改状态）。热区以当前页滚动区为准（悬浮标签栏贴着它的底边、和它一样宽）。
    private func pointerInZoneNow() -> Bool {
        guard let scroll = scrollView, let window = scroll.window, window.isVisible else { return false }
        let p = scroll.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        let b = scroll.bounds
        guard b.contains(p) else { return false }
        let fromBottom = scroll.isFlipped ? b.maxY - p.y : p.y - b.minY
        return TabBarReveal.pointerInZone(presence, fromBottom: Double(fromBottom), fromCenterX: Double(p.x - b.midX))
    }
}

/// 放进页面滚动内容里：把外面那个 NSScrollView 交给折叠规则（能不能滚、滚到哪了、滚轮落在哪）。
/// 和 `SkinSceneAnchor` 一样在进窗口、每次布局时都上报：只在 SwiftUI 刷新时找一次会漏（装机实测没接上）。
struct TabBarScrollProbe: NSViewRepresentable {
    let model: TabBarFoldModel

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView(model: model)
        view.active = context.environment.tokeiPageActive
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.model = model
        view.active = context.environment.tokeiPageActive
        view.report()
    }

    final class ProbeView: NSView {
        weak var model: TabBarFoldModel?
        /// 所在的页是不是正在显示：换页时新页先在后面搭（见 `PanelView.go(to:)`），那时不报，免得底栏跟着看不见的页走。
        var active = true

        init(model: TabBarFoldModel) {
            self.model = model
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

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
            guard active, window != nil, let scroll = enclosingScrollView, let model, model.scrollView !== scroll else { return }
            model.scrollView = scroll
        }
    }
}

/// 悬浮标签栏本体：展开 = 胶囊（4 格，沿用 `LiquidTrack` 液态切换）+ 「更多」圆钮。
/// 圆钮那种（12-03 效果图方案 A）：收起 = 正中一颗 44pt 玻璃圆，里面是当前页图标；藏起 = 圆钮沉到面板底边下面、淡出。
/// 整条滑出那种（12-02 方案 B）：一直是展开的排法，藏起 = 整条滑到面板底边下面、淡出。
///
/// 收起 ↔ 展开不是两个视图互相顶替（12-02 下午那版的毛病：格子露在缩小的玻璃外、当前页图标叠出两份、
/// 「…」不跟着缩），而是同一组视图一直在，只改尺寸和位置，跟同一条弹簧走：
/// - 玻璃从圆长成胶囊，两边长、中线不动；
/// - 整排格子一直按展开的位置排好，只露出玻璃范围里的那部分（遮罩和玻璃同步）；收起时整排平移到当前页图标对准圆心，
///   展开时整排滑回原位，图标、页名、选中块一起到（12-03 效果图评论：图标不能比页名晚到，所以不单独「飞」图标）；
/// - 「更多」收起时缩成一滴融进圆里，展开时从右边分出去（液态玻璃的融合 / 分离）。当前页在「更多」里时，圆就是「更多」。
/// 别的格子、页名、选中块、「更多」的图标另走一条短的淡入淡出（`contentShown`，单独一次事务，不干扰形变）：
/// 收起时先很快淡掉，只剩当前页图标滑回圆心；展开时玻璃先长出来，内容稍后淡进。
struct FloatingTabBar: View {
    var mainTabs: [PanelTab]
    var moreTabs: [PanelTab]
    var selected: String
    var badged: Set<String> = []
    /// 这一格的页面是不是已经搭好留着（见 `PanelView.pageIsReady`）：是就镜片按下当帧起步，不是就等新页搭好再滑。
    var ready: (String) -> Bool = { _ in false }
    @ObservedObject var model: TabBarFoldModel
    var onSelect: (String) -> Void

    @State private var menuOpen = false
    /// 格子、页名、选中块、「更多」图标露不露出来：跟着展开 / 收起，但单独用一条短的淡入淡出。
    @State private var contentShown = false
    /// 当前页图标在格子那一排里的中心（按排版位置量，不受收起时的平移影响）：收起时据此把它对准圆心。
    @State private var iconCenter: CGPoint?
    /// 圆钮刚展开的这一小会儿，圆钮那块仍由圆钮接住点击（见 `catchOrbTaps`）。
    @State private var orbCatch = false
    @State private var orbCatchTask: DispatchWorkItem?
    @State private var lastPresence: TabBarReveal.Presence?

    static let barHeight = CGFloat(TabBarReveal.expandedHeight)
    static let margin = CGFloat(TabBarReveal.bottomMargin)
    static let gap: CGFloat = 8
    static let orbSize = CGFloat(TabBarReveal.orbSize)
    static let orbBottom = CGFloat(TabBarReveal.orbBottom)
    /// 收起时「更多」缩成的那一滴（藏在圆钮右半边里）。
    static let dropSize: CGFloat = 22
    /// 页面内容底部要留的空白：放得下滚到底时露着的样子（圆钮那种是圆钮，整条滑出那种是整条胶囊）。
    static func contentInset(_ mode: TabBarReveal.Mode) -> CGFloat { CGFloat(TabBarReveal.contentInset(mode)) }
    /// 藏起来时往下沉的距离：圆钮（或整条）完全出了面板底边。
    static func hiddenOffset(_ mode: TabBarReveal.Mode) -> CGFloat { CGFloat(TabBarReveal.hiddenOffset(mode)) }
    /// 格子那一排的坐标系名字（量当前页图标位置用）。
    static let trackSpace = "FloatingTabBar.track"
    /// 圆钮展开后多久内，点圆钮那块仍算点圆钮（约等于展开动画的时长）。
    static let orbCatchWindow: TimeInterval = 0.45

    private var selectedMore: PanelTab? { moreTabs.first { $0.id == selected } }
    private var moreBadged: Bool { moreTabs.contains { badged.contains($0.id) } }
    /// 收起时圆钮右上角的橙点：除了当前页，别的页有新东西（展开后才看得到是哪页）。
    private var orbBadged: Bool { badged.contains { $0 != selected } }
    /// 按圆钮排（圆钮那种收起、藏起都是；藏起 = 圆钮沉下去）。整条滑出那种一直按展开排。
    private var compact: Bool { model.mode == .orb && model.presence != .expanded }
    /// 格子、页名、选中块该不该露出来：展开着才露；整条滑出那种一直露着（藏起时整条一起淡出）。
    private var contentTarget: Bool { model.mode == .slide || model.presence == .expanded }
    /// 页面在顶部那段：藏起来、点不到。
    private var hidden: Bool { model.presence == .hidden }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                if menuOpen {
                    // 点菜单外面任何地方收起（不挡滚动：只认点击）。
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture { menuOpen = false }
                }
                // 藏起来 = 圆钮（或整条）往下沉出面板底边、同时淡出（外面裁掉）；减弱动态效果时只淡出，不沉。
                // 先拍成一层再动：位移和透明度作用在一整块上，淡出途中玻璃、格子、「更多」不会各自半透明叠出重影。
                bar(Layout(size: geo.size))
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                    .compositingGroup()
                    .offset(y: hidden && !Motion.reduced ? Self.hiddenOffset(model.mode) : 0)
                    .opacity(hidden ? 0 : 1)
                    .allowsHitTesting(!hidden)
                    .accessibilityHidden(hidden)
                if menuOpen {
                    moreMenu
                        .padding(.trailing, Self.margin)
                        .padding(.bottom, Self.margin + Self.barHeight + Self.gap)
                        .frame(width: geo.size.width, height: geo.size.height, alignment: .bottomTrailing)
                        .transition(.scale(scale: 0.55, anchor: .bottomTrailing).combined(with: .opacity))
                }
            }
        }
        .animation(model.animation, value: model.presence)
        .animation(menuOpen ? Motion.popoverOpen : Motion.popoverClose, value: menuOpen)
        .onAppear {
            contentShown = contentTarget
            lastPresence = model.presence
        }
        .onChange(of: menuOpen) { model.menuOpen = $0 }
        .onChange(of: model.presence) { presence in
            if presence != .expanded { menuOpen = false }
            if presence == .expanded, model.mode == .orb, lastPresence != .expanded { catchOrbTaps() }
            lastPresence = presence
            syncContent(animated: model.animation != nil)
        }
        // 设置里换了动画：直接到位（模型那边这次不带动画）。
        .onChange(of: model.mode) { _ in syncContent(animated: false) }
    }

    /// 内容淡入淡出单独一次事务：只改透明度，不会把玻璃、格子平移的弹簧换成淡入淡出的节奏。
    private func syncContent(animated: Bool) {
        let show = contentTarget
        guard show != contentShown else { return }
        if animated {
            withAnimation(Motion.tabBarContent(show: show)) { contentShown = show }
        } else {
            contentShown = show
        }
    }

    /// 圆钮刚展开时，圆钮原来那块继续由圆钮接住点击：鼠标停上去 0.12 秒就展开了，人「移过去再点」的那一下
    /// 会落在展开后正中那一格（资讯 / 账号）上，按下就换页，被带去了别的页（12-03 审查）。过了展开动画再点，
    /// 就是看着整条点的，交给格子。
    private func catchOrbTaps() {
        orbCatchTask?.cancel()
        orbCatch = true
        let task = DispatchWorkItem { orbCatch = false }
        orbCatchTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.orbCatchWindow, execute: task)
    }

    /// 各部分在面板里的位置（左上角为原点）。
    private struct Layout {
        let capsule: CGRect
        let more: CGRect
        let orb: CGRect
        let drop: CGRect

        init(size: CGSize) {
            let m = FloatingTabBar.margin, h = FloatingTabBar.barHeight, o = FloatingTabBar.orbSize, d = FloatingTabBar.dropSize
            let capsuleWidth = max(0, size.width - m * 2 - FloatingTabBar.gap - h)
            capsule = CGRect(x: m, y: size.height - m - h, width: capsuleWidth, height: h)
            more = CGRect(x: size.width - m - h, y: capsule.minY, width: h, height: h)
            orb = CGRect(x: (size.width - o) / 2, y: size.height - FloatingTabBar.orbBottom - o, width: o, height: o)
            drop = CGRect(x: orb.maxX - d, y: orb.midY - d / 2, width: d, height: d)
        }
    }

    private func bar(_ l: Layout) -> some View {
        let inMore = selectedMore != nil
        let glass = compact ? l.orb : l.capsule
        let moreRect = compact ? (inMore ? l.orb : l.drop) : l.more
        // 收起时整排平移：当前页图标对准圆心（圆心和胶囊中线同高，上下只挪几 pt，把「图标在上、字在下」的图标挪到正中）。
        var shift = CGSize.zero
        if compact, !inMore, let c = iconCenter {
            shift = CGSize(width: l.orb.midX - l.capsule.minX - c.x, height: l.orb.midY - l.capsule.minY - c.y)
        }
        // 玻璃在格子那一排里的位置：格子只露出这一块。整条滑出那种不形变，放宽一圈不裁：
        // 切换时选中块轻鼓出胶囊边一点，和 12-02 那版一样。
        let window = model.mode == .slide
            ? CGRect(origin: .zero, size: l.capsule.size).insetBy(dx: -24, dy: -24)
            : glass.offsetBy(dx: -l.capsule.minX, dy: -l.capsule.minY)
        return ZStack(alignment: .topLeading) {
            FloatingGlass(shape: Capsule(style: .continuous))
                .frame(width: glass.width, height: glass.height)
                .offset(x: glass.minX, y: glass.minY)
                .opacity(compact && inMore ? 0 : 1)
            track
                .frame(width: l.capsule.width, height: l.capsule.height)
                .offset(shift)
                .mask(alignment: .topLeading) {
                    Capsule(style: .continuous)
                        .frame(width: window.width, height: window.height)
                        .offset(x: window.minX, y: window.minY)
                }
                .offset(x: l.capsule.minX, y: l.capsule.minY)
                .opacity(compact && inMore ? 0 : 1)
                .allowsHitTesting(!compact)
                .accessibilityHidden(compact)
            moreButton(inMore: inMore)
                .frame(width: moreRect.width, height: moreRect.height)
                .offset(x: moreRect.minX, y: moreRect.minY)
                .allowsHitTesting(!compact)
                // 收起时（当前页在「更多」里，圆钮看着就是「更多」）也交给「展开标签栏」，读屏里不叠两个按钮。
                .accessibilityHidden(compact)
            orbButton
                .frame(width: l.orb.width, height: l.orb.height)
                .offset(x: l.orb.minX, y: l.orb.minY)
                .allowsHitTesting(compact || orbCatch)
                .accessibilityHidden(!compact)
        }
    }

    // MARK: 展开

    private var track: some View {
        LiquidTrack(count: mainTabs.count, selected: mainTabs.firstIndex { $0.id == selected } ?? -1,
                    padding: 4, intensity: 0.8,
                    ready: { i in ready(mainTabs[i].id) },
                    // 组件自己会等新格子高亮那一帧画出来再通知换页（见 `LiquidTrack`「顺序」），这里不再多推一轮。
                    onSelect: { i in onSelect(mainTabs[i].id) },
                    onDragging: { model.dragging = $0 },
                    surface: { FloatingTrackBacking() },
                    lens: { fx in LiquidSelectionLens(shape: Capsule(style: .continuous), fx: fx).opacity(contentShown ? 1 : 0) },
                    cell: { i, on, fx in
                        FloatingTabCell(tab: mainTabs[i], on: on, badged: badged.contains(mainTabs[i].id), revealed: contentShown, fx: fx)
                    })
            .coordinateSpace(name: Self.trackSpace)
            .compositingGroup()
            .onPreferenceChange(FloatingIconCenterKey.self) { center in
                // 只在真变了时更新（零点几 pt 的抖动不算），避免多余的重算。
                if let center, let old = iconCenter, abs(center.x - old.x) < 0.5, abs(center.y - old.y) < 0.5 { return }
                iconCenter = center
            }
    }

    private func moreButton(inMore: Bool) -> some View {
        Button { menuOpen.toggle() } label: {
            ZStack {
                // 玻璃跟着形变的弹簧一起缩成一滴、一起淡掉（像融进圆钮里）。
                FloatingGlass(shape: Circle())
                    .opacity(compact && !inMore ? 0 : 1)
                Group {
                    if let tab = selectedMore, !menuOpen {
                        // 在「更多」里的页：圆钮里换成那一页的图标，带同一种选中镜片；收起时它就是正中那颗圆钮。
                        LiquidSelectionLens(shape: Circle(), fx: .rest).padding(4)
                        Image(systemName: tab.icon).symbolVariant(.fill)
                    } else {
                        Image(systemName: menuOpen ? "xmark" : "ellipsis")
                    }
                }
                .opacity(contentShown || inMore ? 1 : 0)
            }
            .font(.system(size: Theme.fontSize(15), weight: .medium))
            .foregroundStyle(Theme.tPrimary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) {
                if moreBadged && !menuOpen {
                    Circle().fill(Color.orange).frame(width: 7, height: 7).offset(x: -10, y: 9)
                        .opacity(contentShown ? 1 : 0)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(L("更多"))
    }

    /// 收起时盖在圆钮上：点一下直接展开（鼠标停 0.12 秒也会展开，见 `TabBarFoldModel`）。
    private var orbButton: some View {
        Color.clear
            .contentShape(Circle())
            .onTapGesture { model.tapExpand() }
            .overlay(alignment: .topTrailing) {
                if orbBadged {
                    Circle().fill(Color.orange).frame(width: 7, height: 7).offset(x: -3, y: 3)
                        .opacity(compact && !contentShown ? 1 : 0)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityElement()
            .accessibilityLabel(L("展开标签栏"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.tapExpand(fromAccessibility: true) }
            .help(L("展开标签栏"))
    }

    private var moreMenu: some View {
        VStack(spacing: 0) {
            ForEach(moreTabs) { tab in
                FloatingMenuRow(tab: tab, on: tab.id == selected, badged: badged.contains(tab.id)) {
                    // 和胶囊里的格子同一套顺序（2026-12-03）：先换页——新页在后面悄悄搭好，菜单这时不动；
                    // 搭好、提交完，菜单收起和新页淡入同一刻开始。原来先收菜单、下一轮再搭页，
                    // 菜单收到一半被搭页冻住（装机实测「卡一下」）。
                    onSelect(tab.id)
                    Motion.afterCommit { menuOpen = false }
                }
            }
        }
        .padding(5)
        .frame(width: 172)
        .background(FloatingGlass(shape: RoundedRectangle(cornerRadius: Theme.popoverCornerRadius, style: .continuous)))
    }
}

/// 当前页那一格的图标中心（在 `FloatingTabBar.trackSpace` 里）。
private struct FloatingIconCenterKey: PreferenceKey {
    static let defaultValue: CGPoint? = nil
    static func reduce(value: inout CGPoint?, nextValue: () -> CGPoint?) { value = value ?? nextValue() }
}

/// 深色时胶囊里的格子自带一层同色暗底，和格子一起淡入淡出：外框从圆钮变形、从藏起状态出来的那几帧，
/// 格子底下也一定有底色，不会直接压在页面的字上（2026-12-02 实机逐帧）。浅色沿用原来的透明，不动。
private struct FloatingTrackBacking: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        if scheme == .dark { Capsule(style: .continuous).fill(Theme.floatingBarFillDark) } else { Color.clear }
    }
}

/// 悬浮胶囊、圆钮、菜单共用的底：不透一点底下的字（内容会从下面滚过去）。
/// 浅色：控件层的亮边玻璃 + 轻投影。
/// 深色（2026-12-02 效果图「卡片同款」定稿）：和总览大卡同一种暗底（`LiquidContentSurface`：略沉的暗面 +
/// 上亮下淡的 0.5pt 发丝边，无光泽、无投影），整页只剩一种暗面。原来写死的近黑底（白 12% × 82%）+ 黑 32% 投影
/// 在偏色的面板上像一块黑胶布。胶囊下面有内容滚过，所以底色不透明，颜色直接取大卡的平均色
/// （见 `Theme.floatingBarFillDark`）。不垫系统毛玻璃：它不跟着胶囊变形，展开 / 折叠的前几帧图标会直接压在字上。
private struct FloatingGlass<S: InsettableShape>: View {
    var shape: S
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if scheme == .dark {
            shape.fill(Theme.floatingBarFillDark)
                .overlay(shape.strokeBorder(LinearGradient(colors: [Theme.contentCardEdgeTopDark, Theme.contentCardEdgeBottomDark],
                                                           startPoint: .top, endPoint: .bottom), lineWidth: 0.5))
        } else {
            shape.fill(Color.white.opacity(0.78))
                .overlay(LiquidControlSurface(shape: shape, lift: 1.2))
                .shadow(color: Color.black.opacity(0.14), radius: 10, y: 4)
        }
    }
}

/// 胶囊里的一格：和贴底标签栏的格子一样（选中变实心图标 + 加粗，文字仍是正文色），切换时图标放大带棱镜错位。
private struct FloatingTabCell: View {
    var tab: PanelTab
    var on: Bool
    var badged: Bool
    /// 展开着：格子、页名都露出来。收起时只留当前页那格的图标（整排平移后对准圆心），别的都淡掉。
    var revealed = true
    var fx: LiquidFXValues
    @State private var hover = false

    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: tab.icon)
                .font(.system(size: Theme.fontSize(15), weight: .regular))
                .symbolVariant(on ? .fill : .none)
                .frame(height: 20)
                .background {
                    // 当前页图标在整排里的位置：收起时把它对准圆心（按排版位置量，切换动效的放大不算）。
                    if on {
                        GeometryReader { g in
                            let f = g.frame(in: .named(FloatingTabBar.trackSpace))
                            Color.clear.preference(key: FloatingIconCenterKey.self, value: CGPoint(x: f.midX, y: f.midY))
                        }
                    }
                }
                .modifier(LiquidIconPop(fx: fx))
            Text(tab.label)
                .font(.system(size: Theme.fontSize(10), weight: on ? .semibold : .medium))
                .lineLimit(1)
                .offset(y: fx.labelDrop)
                .opacity(revealed ? 1 : 0)
        }
        .foregroundStyle(Theme.tPrimary.opacity(on || hover ? 1 : 0.86))
        .opacity(revealed || on ? 1 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            if badged {
                Circle().fill(Color.orange).frame(width: 7, height: 7).offset(x: -12, y: 6)
                    .opacity(revealed ? 1 : 0)
            }
        }
        .onHover { hover = $0 }
    }
}

/// 「更多」菜单的一行：图标放进小方块，选中的方块换成选中镜片。
private struct FloatingMenuRow: View {
    var tab: PanelTab
    var on: Bool
    var badged: Bool
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                ZStack {
                    if on {
                        LiquidSelectionLens(shape: RoundedRectangle(cornerRadius: 7, style: .continuous), fx: .rest)
                    } else {
                        RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.controlFill)
                    }
                    Image(systemName: tab.icon)
                        .symbolVariant(on ? .fill : .none)
                        .font(.system(size: Theme.fontSize(11), weight: .medium))
                }
                .frame(width: 24, height: 24)
                Text(tab.label)
                    .font(.system(size: Theme.fontSize(12), weight: on ? .semibold : .regular))
                if badged {
                    Circle().fill(Color.orange).frame(width: 6, height: 6)
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(Theme.tPrimary)
            .padding(.leading, 6).padding(.trailing, 8)
            .frame(height: 34)
            .background {
                RoundedRectangle(cornerRadius: Theme.popoverCornerRadius - 5, style: .continuous)
                    .fill(hover ? Theme.controlFill : Color.clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}
