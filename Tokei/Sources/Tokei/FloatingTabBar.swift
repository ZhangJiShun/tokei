import SwiftUI
import AppKit

// MARK: - 悬浮标签栏（2026-12-02 效果图定稿 v14）
// 液态玻璃皮肤下，底部 7 格改成：玻璃胶囊放 4 个常用页 + 右边单独一颗「更多」圆钮；
// 页面在顶部那段整条藏在面板底边下面，往下滚到能滚距离的 45% 整条滑上来（方案 B，照 Safari 滑动隐藏工具栏），
// 鼠标停到底部正中也能唤出。设置 › 外观与皮肤 › 界面 里可以换回「经典」（原来贴底的 7 格），也可以关掉自动隐藏。
//
// 动画只动整条的上下位移（一条不回弹的弹簧，见 `Motion.tabBarSlide`）。浅色玻璃不加背景模糊（面板本身已是一层毛玻璃，
// 见 LiquidGlass.swift 开头）；深色是「卡片同款」暗底，不透明、挡住滚过的字（见 `FloatingGlass`）。

/// 标签栏样式（设置里那一行）。
enum TabBarStyle: String, CaseIterable {
    /// 悬浮胶囊 + 「更多」圆钮，滚动时自动隐藏（液态玻璃皮肤默认）。
    case floating
    /// 原来贴底的 7 格。
    case classic

    static let defaultsKey = "tabBarStyle"
    static let autoFoldKey = "tabBarAutoFold"

    var label: String {
        switch self {
        case .floating: return L("悬浮")
        case .classic: return L("经典")
        }
    }
}

/// 悬浮标签栏什么时候藏起来、什么时候滑出来（2026-12-02 效果图选定方案 B「整条滑出」）。
/// 只管状态和计时，不画东西；面板打开、滚动、悬停、切页时由 PanelView 喂事件进来。纯规则在 TokeiCore 的 `TabBarReveal`。
/// 只跟着滚动位置走、不靠闲置计时自己收（苹果的做法）：顶部那段藏起，滚到能滚距离的 45% 滑出来，滚回去滑下去。
/// 只在主线程用（SwiftUI 视图和 AppKit 事件回调都在主线程）；计时用主队列的 DispatchWorkItem。
final class TabBarFoldModel: ObservableObject {
    /// 页面还在顶部那段：整条藏起来。
    @Published private(set) var nearTop = false
    /// 鼠标停在底部唤出来了，或刚点底栏换了页：藏起来的那段也整条显示，鼠标离开底栏再藏回去。
    @Published private(set) var peeking = false
    /// 这次变化用的动画（nil = 直接到位，比如打开面板时）。在发布状态之前设好，视图重画时读到的就是这次的。
    private(set) var animation: Animation?

    var presence: TabBarReveal.Presence { TabBarReveal.presence(nearTop: nearTop, peeking: peeking) }

    /// 设置里「滚动时自动隐藏」；经典样式时外面会传 false。关掉后一直整条显示，也不藏。
    var autoFold = true {
        didSet {
            guard autoFold != oldValue else { return }
            // 刚在设置里打开：先整条留着，按「点过标签栏」处理（鼠标不在底栏上，0.5 秒后在顶部就滑下去，正好看到效果）。
            if autoFold { holdUntilPointerLeaves(); refreshNearTop(animated: true) } else { update(nearTop: false, peeking: false) }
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
        intentTask?.cancel()
        leaveTask?.cancel()
        animation = nil
        openedAt = CACurrentMediaTime()
        update(nearTop: computeNearTop(), peeking: false, animated: false)
    }

    func panelClosed() {
        stopPointerMonitor()
        stopWheelMonitor()
        overZone = false
        intentTask?.cancel()
        leaveTask?.cancel()
    }

    /// 切页、点过标签栏、从「更多」选了一页：新页面在顶部时，底栏先留着，等鼠标离开底栏 0.5 秒再滑下去，
    /// 之后滚到出现线再滑上来（12/3 用户定：切到模块页后不要一直显示）。
    /// 不能在鼠标底下立刻藏掉（12/2 装机实测像点完就消失），所以按「唤出」处理：鼠标还停在底栏上就一直在。
    func interacted() {
        guard autoFold, presence == .expanded else { return }
        // 新页面的数据可能晚一点才加载完、页才变长：和刚打开面板一样，这 1 秒内变长仍按「在顶部就藏」。
        openedAt = CACurrentMediaTime()
        holdUntilPointerLeaves()
    }

    /// 先整条留着（不播动画，本来就显示着），鼠标不在底栏上了再按位置决定藏不藏。
    private func holdUntilPointerLeaves() {
        if !peeking {
            animation = nil
            peeking = true
        }
        scheduleLeave()
    }

    /// 鼠标在唤出热区里：藏起来时只认贴底正中一小条（底部 32pt、左右各 80pt），显示时是底部一整条。
    private func zoneHover(_ inside: Bool) {
        guard inside != overZone else { return }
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

    private func computeNearTop() -> Bool {
        guard autoFold, let scroll = scrollView, let doc = scroll.documentView else { return false }
        let visibleHeight = scroll.contentView.bounds.height
        return TabBarReveal.isNearTop(offset: Double(scrollOffset),
                                      maxOffset: Double(doc.bounds.height - visibleHeight),
                                      scrollable: contentScrollable, wasNearTop: nearTop)
    }

    /// `allowHide`：false 时只许滑出、不许藏（内容变高变矮不是用户在滚，不能把正显示着的底栏收走）。
    private func refreshNearTop(animated: Bool, allowHide: Bool = true) {
        let top = computeNearTop()
        guard top != nearTop else { return }
        if top, !allowHide, presence == .expanded { return }
        // 鼠标正停在底栏上、「更多」菜单开着、正拖着选中块时页面滚回顶部那段：先不藏，等这些都结束。
        let peek = peeking || (top && (hovering || menuOpen || dragging))
        update(nearTop: top, peeking: peek, animated: animated)
        if peek && !hovering { scheduleLeave() }
    }

    private func pointerChanged() {
        if hovering {
            leaveTask?.cancel()
            guard presence == .hidden else { return }
            intentTask = after(Self.hoverIntentDelay, replacing: intentTask) { [weak self] in
                guard let self, self.hovering else { return }
                self.update(nearTop: self.nearTop, peeking: true)
            }
        } else {
            intentTask?.cancel()
            scheduleLeave()
        }
    }

    /// 鼠标不在底栏上了：过一会儿撤掉「唤出」，页面在顶部那段就藏回去。
    private func scheduleLeave() {
        guard peeking, !hovering else { return }
        leaveTask = after(Self.leaveDelay, replacing: leaveTask) { [weak self] in
            guard let self, !self.hovering, !self.menuOpen, !self.dragging else { return }
            self.update(nearTop: self.computeNearTop(), peeking: false)
        }
    }

    /// 滚动位置变了：过了出现线滑出来；回到顶部那段只有用户自己滚上去才藏。程序滚动（资讯切「热点 / 日报」
    /// 回到顶部、展开工具卡的跟随滚动）不收走底栏，不然人刚点完东西底栏就没了。
    private func scrollChanged() {
        refreshNearTop(animated: true, allowHide: CACurrentMediaTime() - lastWheel < Self.userScrollWindow)
    }

    /// 内容变高变矮（展开工具卡、换统计区间、数据加载完）：只许让底栏出来，不许把显示着的收走
    /// （比如在总览顶部展开一张工具卡，页面变得能滚了，底栏不能突然藏掉）。刚打开面板、刚换页那 1 秒除外。
    private func contentResized() {
        refreshNearTop(animated: true, allowHide: CACurrentMediaTime() - openedAt < Self.openSettleWindow)
    }

    /// 主队列上延迟执行；同一个计时只留最新的一次。
    private func after(_ delay: TimeInterval, replacing old: DispatchWorkItem?, _ body: @escaping () -> Void) -> DispatchWorkItem {
        old?.cancel()
        let item = DispatchWorkItem(block: body)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }

    /// 出来用 `tabBarSlide`，藏起用稍快的 `tabBarSlideOut`（退场比进场快一点，苹果的习惯）。
    private func update(nearTop nextTop: Bool, peeking nextPeek: Bool, animated: Bool = true) {
        guard nextTop != nearTop || nextPeek != peeking else { return }
        let willHide = TabBarReveal.presence(nearTop: nextTop, peeking: nextPeek) == .hidden
        self.animation = animated ? (willHide ? Motion.tabBarSlideOut : Motion.tabBarSlide) : nil
        nearTop = nextTop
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
            self.refreshNearTop(animated: true)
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

    /// 热区以当前页滚动区为准（悬浮标签栏贴着它的底边、和它一样宽）。
    private func pointerMoved() {
        guard let scroll = scrollView, let window = scroll.window, window.isVisible else { zoneHover(false); return }
        let p = scroll.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        let b = scroll.bounds
        guard b.contains(p) else { zoneHover(false); return }
        let fromBottom = scroll.isFlipped ? b.maxY - p.y : p.y - b.minY
        let inside = presence == .hidden
            ? fromBottom <= FloatingTabBar.hiddenZoneHeight && abs(p.x - b.midX) <= FloatingTabBar.hiddenZoneHalfWidth
            : fromBottom <= FloatingTabBar.expandedZoneHeight
        zoneHover(inside)
    }
}

/// 放进页面滚动内容里：把外面那个 NSScrollView 交给折叠规则（能不能滚、滚到哪了、滚轮落在哪）。
/// 和 `SkinSceneAnchor` 一样在进窗口、每次布局时都上报：只在 SwiftUI 刷新时找一次会漏（装机实测没接上）。
struct TabBarScrollProbe: NSViewRepresentable {
    let model: TabBarFoldModel

    func makeNSView(context: Context) -> ProbeView { ProbeView(model: model) }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.model = model
        view.report()
    }

    final class ProbeView: NSView {
        weak var model: TabBarFoldModel?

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
            guard window != nil, let scroll = enclosingScrollView, let model, model.scrollView !== scroll else { return }
            model.scrollView = scroll
        }
    }
}

/// 悬浮标签栏本体：展开 = 胶囊（4 格，沿用 `LiquidTrack` 液态切换）+ 「更多」圆钮；折叠 = 正中一颗圆钮。
struct FloatingTabBar: View {
    var mainTabs: [PanelTab]
    var moreTabs: [PanelTab]
    var selected: String
    var badged: Set<String> = []
    @ObservedObject var model: TabBarFoldModel
    var onSelect: (String) -> Void

    @State private var menuOpen = false

    static let barHeight = CGFloat(TabBarReveal.expandedHeight)
    static let margin = CGFloat(TabBarReveal.bottomMargin)
    static let gap: CGFloat = 8
    /// 页面内容底部要留的空白：滚到底时胶囊一定出来，放得下整条胶囊。
    static let contentInset = CGFloat(TabBarReveal.contentInset)
    /// 藏起来时往下滑的距离：整条出了面板底边。
    static let hiddenOffset = CGFloat(TabBarReveal.hiddenOffset)
    /// 鼠标唤出热区：藏起来时贴着底边正中一小条（底部 32pt、左右各 80pt：要点最底下那行内容时不会误唤出来盖住它），
    /// 显示时底部 64pt 整条。
    static let hiddenZoneHeight: CGFloat = 32
    static let hiddenZoneHalfWidth: CGFloat = 80
    static let expandedZoneHeight: CGFloat = 64

    private var selectedMore: PanelTab? { moreTabs.first { $0.id == selected } }
    private var moreBadged: Bool { moreTabs.contains { badged.contains($0.id) } }

    var body: some View {
        ZStack(alignment: .bottom) {
            if menuOpen {
                // 点菜单外面任何地方收起（不挡滚动：只认点击）。
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture { menuOpen = false }
            }
            // 藏起来 = 整条往下滑出面板底边、同时淡出（外面裁掉），形状不变；减弱动态效果时只淡出，不滑。
            // 先拍成一层再动：位移和透明度作用在一整块上，淡出途中胶囊、格子、「更多」不会各自半透明叠出重影。
            expanded
                .compositingGroup()
                .offset(y: hidden && !Motion.reduced ? Self.hiddenOffset : 0)
                .opacity(hidden ? 0 : 1)
                .allowsHitTesting(!hidden)
                .accessibilityHidden(hidden)
        }
        .animation(model.animation, value: model.presence)
        .onChange(of: menuOpen) { model.menuOpen = $0 }
        .onChange(of: model.presence) { if $0 == .hidden { menuOpen = false } }
    }

    // MARK: 展开

    private var expanded: some View {
        HStack(spacing: Self.gap) {
            LiquidTrack(count: mainTabs.count, selected: mainTabs.firstIndex { $0.id == selected } ?? -1,
                        padding: 4, intensity: 0.8,
                        onSelect: { i in
                            let id = mainTabs[i].id
                            DispatchQueue.main.async { onSelect(id) }
                        },
                        onDragging: { model.dragging = $0 },
                        surface: { FloatingTrackBacking() },
                        lens: { fx in LiquidSelectionLens(shape: Capsule(style: .continuous), fx: fx) },
                        cell: { i, on, fx in FloatingTabCell(tab: mainTabs[i], on: on, badged: badged.contains(mainTabs[i].id), fx: fx) })
                .compositingGroup()
                .frame(height: Self.barHeight)
                .background { FloatingGlass(shape: Capsule(style: .continuous)) }
            moreButton
        }
        .padding(.horizontal, Self.margin)
        .padding(.bottom, Self.margin)
        .overlay(alignment: .bottomTrailing) {
            if menuOpen {
                moreMenu
                    .padding(.trailing, Self.margin)
                    .padding(.bottom, Self.margin + Self.barHeight + Self.gap)
                    .transition(.scale(scale: 0.55, anchor: .bottomTrailing).combined(with: .opacity))
            }
        }
        .animation(menuOpen ? Motion.popoverOpen : Motion.popoverClose, value: menuOpen)
    }

    private var moreButton: some View {
        Button { menuOpen.toggle() } label: {
            ZStack {
                FloatingGlass(shape: Circle())
                if let tab = selectedMore, !menuOpen {
                    // 在「更多」里的页：圆钮里换成那一页的图标，带同一种选中镜片。
                    LiquidSelectionLens(shape: Circle(), fx: .rest).padding(4)
                    Image(systemName: tab.icon).symbolVariant(.fill)
                } else {
                    Image(systemName: menuOpen ? "xmark" : "ellipsis")
                }
            }
            .font(.system(size: Theme.fontSize(15), weight: .medium))
            .foregroundStyle(Theme.tPrimary)
            .frame(width: Self.barHeight, height: Self.barHeight)
            .overlay(alignment: .topTrailing) {
                if moreBadged && !menuOpen {
                    Circle().fill(Color.orange).frame(width: 7, height: 7).offset(x: -10, y: 9)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(L("更多"))
    }

    private var moreMenu: some View {
        VStack(spacing: 0) {
            ForEach(moreTabs) { tab in
                FloatingMenuRow(tab: tab, on: tab.id == selected, badged: badged.contains(tab.id)) {
                    menuOpen = false
                    // 和胶囊里的格子一样推到下一轮再换页：先让菜单收起的第一帧画出来，
                    // 不然新页面的搭建和菜单收起挤在同一帧，点下去像卡了一下（装机实测）。
                    let id = tab.id
                    DispatchQueue.main.async { onSelect(id) }
                }
            }
        }
        .padding(5)
        .frame(width: 172)
        .background(FloatingGlass(shape: RoundedRectangle(cornerRadius: 18, style: .continuous)))
    }

    /// 页面在顶部那段：整条藏起来、点不到。
    private var hidden: Bool { model.presence == .hidden }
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
    var fx: LiquidFXValues
    @State private var hover = false

    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: tab.icon)
                .font(.system(size: Theme.fontSize(15), weight: .regular))
                .symbolVariant(on ? .fill : .none)
                .frame(height: 20)
                .modifier(LiquidIconPop(fx: fx))
            Text(tab.label)
                .font(.system(size: Theme.fontSize(10), weight: on ? .semibold : .medium))
                .lineLimit(1)
                .offset(y: fx.labelDrop)
        }
        .foregroundStyle(Theme.tPrimary.opacity(on || hover ? 1 : 0.86))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            if badged {
                Circle().fill(Color.orange).frame(width: 7, height: 7).offset(x: -12, y: 6)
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
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(hover ? Theme.controlFill : Color.clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}
