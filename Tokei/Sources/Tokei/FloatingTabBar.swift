import SwiftUI
import AppKit

// MARK: - 悬浮标签栏（2026-12-02 效果图定稿 v14）
// 液态玻璃皮肤下，底部 7 格改成：玻璃胶囊放 4 个常用页 + 右边单独一颗「更多」圆钮；
// 不用时整条收拢成底部正中一颗玻璃圆钮（里面是当前页图标），鼠标停过去展开。
// 设置 › 外观与皮肤 › 界面 里可以换回「经典」（原来贴底的 7 格），也可以关掉自动折叠。
//
// 动画只动位移、缩放、透明度和这一小块玻璃自己的外框。浅色玻璃不加背景模糊（面板本身已是一层毛玻璃，
// 见 LiquidGlass.swift 开头）；深色是「卡片同款」暗底，几乎不透明、挡住滚过的字（见 `FloatingGlass`）。

/// 标签栏样式（设置里那一行）。
enum TabBarStyle: String, CaseIterable {
    /// 悬浮胶囊 + 「更多」圆钮，可自动折叠（液态玻璃皮肤默认）。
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

/// 悬浮标签栏什么时候藏起来、折叠、展开（效果图右侧「什么时候折叠 / 展开 / 不折叠」三栏，2026-12-02 装机后改过）。
/// 只管状态和计时，不画东西；面板打开、滚动、悬停、切页时由 PanelView 喂事件进来。纯规则在 TokeiCore 的 `TabBarReveal`。
/// 只在主线程用（SwiftUI 视图和 AppKit 事件回调都在主线程）；计时用主队列的 DispatchWorkItem。
final class TabBarFoldModel: ObservableObject {
    /// 折叠成底部正中一颗圆钮（页面在顶部时这颗圆钮也藏起来，见 `presence`）。
    @Published private(set) var folded = false
    /// 页面还在顶部附近：折叠时整颗藏起来，往下滚过一段才弹出。
    @Published private(set) var nearTop = false
    /// 这次变化用的动画（nil = 直接到位，比如打开面板时）。在发布状态之前设好，视图重画时读到的就是这次的。
    private(set) var animation: Animation?

    var presence: TabBarReveal.Presence { TabBarReveal.presence(folded: folded, nearTop: nearTop) }

    /// 设置里「不用时自动折叠」；经典样式时外面会传 false。关掉后一直整条显示，也不藏。
    var autoFold = true {
        didSet {
            guard autoFold != oldValue else { return }
            if autoFold { refreshNearTop(animated: true); scheduleIdle() } else { cancelIdle(); update(folded: false, nearTop: false) }
        }
    }
    /// 「更多」菜单开着：不折叠。
    var menuOpen = false {
        didSet { menuOpen ? cancelIdle() : scheduleIdleIfIdle() }
    }
    /// 正在按住拖动选中镜片：不折叠。
    var dragging = false {
        didSet { dragging ? cancelIdle() : scheduleIdleIfIdle() }
    }

    static let idleDelay: TimeInterval = 2.5
    /// 鼠标离开后多久收起（原 0.8 秒，装机后嫌收得拖沓）。
    static let leaveDelay: TimeInterval = 0.5
    /// 鼠标停留 0.12 秒才展开：只是路过（比如去点最底下那行）不算。
    static let hoverIntentDelay: TimeInterval = 0.12
    /// 展开时连续往下滚超过 24pt 折叠。
    static let foldScrollDistance: CGFloat = 24
    /// 滚轮事件之后这么久内的滚动算用户自己滚的（程序滚动，比如展开工具卡时的跟随滚动，不折叠）。
    static let userScrollWindow: TimeInterval = 0.35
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
    private var idleTask: DispatchWorkItem?
    private var intentTask: DispatchWorkItem?
    private var leaveTask: DispatchWorkItem?
    private var scrollAccum: CGFloat = 0
    private var lastOffset: CGFloat = 0
    private var lastWheel: CFTimeInterval = 0
    private var wheelMonitor: Any?
    private var moveMonitors: [Any] = []
    private var scrollObservers: [NSObjectProtocol] = []

    /// 鼠标在展开热区里（热区盖住了胶囊和圆钮；「更多」菜单开着另由 menuOpen 挡住折叠）。
    private var hovering: Bool { overZone }

    // MARK: 事件

    /// 面板打开：长页面直接是折叠状态、不播动画（在顶部时连圆钮也不出现）；短页面保持展开。
    func panelOpened() {
        startWheelMonitor()
        startPointerMonitor()
        scrollAccum = 0
        lastOffset = scrollOffset
        overZone = false
        let fold = autoFold && contentFoldable
        update(folded: fold, nearTop: computeNearTop(), animation: nil)
        if !fold { scheduleIdle() }
    }

    func panelClosed() {
        stopWheelMonitor()
        stopPointerMonitor()
        overZone = false
        cancelIdle()
        intentTask?.cancel()
        leaveTask?.cancel()
    }

    /// 切页、点过标签栏、从「更多」选了一页：展开一下，再按闲置规则收回（新页面在顶部就收成藏起来）。
    func interacted() {
        scrollAccum = 0
        setFolded(false)
        scheduleIdleIfIdle()
    }

    /// 鼠标在展开热区里：折叠或藏起来时只认底部正中一小块（底部 52pt、左右各 80pt），展开时是底部一整条。
    private func zoneHover(_ inside: Bool) {
        guard inside != overZone else { return }
        overZone = inside
        pointerChanged()
    }

    /// 点折叠圆钮：立即展开。
    func expandNow() {
        intentTask?.cancel()
        setFolded(false)
        scheduleIdleIfIdle()
    }

    // MARK: 规则

    private var contentScrollable: Bool {
        guard let scroll = scrollView, let doc = scroll.documentView else { return true }
        return TabBarReveal.isScrollable(contentHeight: doc.bounds.height, visibleHeight: scroll.contentView.bounds.height)
    }

    /// 能不能收成圆钮（比「能滚」宽一点：胶囊会压住最后一行的页也收）。
    private var contentFoldable: Bool {
        guard let scroll = scrollView, let doc = scroll.documentView else { return true }
        return TabBarReveal.canFold(contentHeight: doc.bounds.height, visibleHeight: scroll.contentView.bounds.height)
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

    private func refreshNearTop(animated: Bool) {
        let top = computeNearTop()
        guard top != nearTop else { return }
        update(folded: folded, nearTop: top, animation: animated ? transition(to: TabBarReveal.presence(folded: folded, nearTop: top)) : nil)
    }

    private func pointerChanged() {
        if hovering {
            leaveTask?.cancel()
            cancelIdle()
            guard folded else { return }
            intentTask = after(Self.hoverIntentDelay, replacing: intentTask) { [weak self] in
                guard let self, self.hovering else { return }
                self.setFolded(false)
            }
        } else {
            intentTask?.cancel()
            leaveTask?.cancel()
            leaveTask = after(Self.leaveDelay, replacing: leaveTask) { [weak self] in
                self?.foldIfIdle()
            }
        }
    }

    /// 滚动位置变了（用户滚、程序滚、内容变高变矮都会来）：过了顶部那一段弹出圆钮、回到顶部藏起来；
    /// 展开时用户自己往下滚一段就收成圆钮。往上滚、滚到底不再自动展开（一路滚下来底栏不来回伸缩）。
    private func scrollChanged() {
        let offset = scrollOffset
        let delta = offset - lastOffset
        lastOffset = offset
        guard autoFold else { return }
        if delta != 0, CACurrentMediaTime() - lastWheel < Self.userScrollWindow {
            scrollAccum = (scrollAccum == 0 || (delta > 0) == (scrollAccum > 0)) ? scrollAccum + delta : delta
            // 还在顶部那段时先不收：不然一次下滑里会先「收起藏掉」、滚过 100pt 又「弹出」，播两段动画。
            if scrollAccum > Self.foldScrollDistance, !folded, !hovering, !menuOpen, !dragging, !computeNearTop() {
                scrollAccum = 0
                update(folded: true, nearTop: computeNearTop(), animation: transition(to: .folded))
                return
            }
        }
        refreshNearTop(animated: true)
    }

    private func scheduleIdleIfIdle() {
        guard !hovering else { return }
        scheduleIdle()
    }

    private func scheduleIdle() {
        cancelIdle()
        guard autoFold else { return }
        idleTask = after(Self.idleDelay, replacing: nil) { [weak self] in
            self?.foldIfIdle()
        }
    }

    /// 主队列上延迟执行；同一个计时只留最新的一次。
    private func after(_ delay: TimeInterval, replacing old: DispatchWorkItem?, _ body: @escaping () -> Void) -> DispatchWorkItem {
        old?.cancel()
        let item = DispatchWorkItem(block: body)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }

    private func cancelIdle() {
        idleTask?.cancel()
        idleTask = nil
    }

    private func foldIfIdle() {
        guard autoFold, !folded, !hovering, !menuOpen, !dragging, contentFoldable else { return }
        setFolded(true)
    }

    private func setFolded(_ value: Bool) {
        let top = computeNearTop()
        update(folded: value, nearTop: top, animation: transition(to: TabBarReveal.presence(folded: value, nearTop: top)))
    }

    /// 从现在的样子变到 `next` 用哪条动画。
    private func transition(to next: TabBarReveal.Presence) -> Animation? {
        switch (presence, next) {
        case (_, .expanded): return Motion.tabBarExpand
        case (.hidden, .folded): return Motion.tabBarAppear
        case (.folded, .hidden): return Motion.tabBarHide
        default: return Motion.tabBarFold
        }
    }

    private func update(folded nextFolded: Bool, nearTop nextTop: Bool, animation: Animation? = Motion.tabBarFold) {
        guard nextFolded != folded || nextTop != nearTop else { return }
        self.animation = animation
        folded = nextFolded
        nearTop = nextTop
    }

    // MARK: 滚动位置与滚轮

    private func observeScroll() {
        scrollObservers.forEach(NotificationCenter.default.removeObserver)
        scrollObservers = []
        scrollAccum = 0
        guard let scroll = scrollView else { return }
        lastOffset = scrollOffset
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
                DispatchQueue.main.async { self?.scrollChanged() }
            })
        }
        // 切到新页面（新的滚动区，在顶部）：标签栏这时多半正展开着，直接到位。探针是在 SwiftUI 刷新 / 布局途中
        // 交来滚动区的，状态推到下一轮再改。
        DispatchQueue.main.async { [weak self, weak scroll] in
            guard let self, let scroll, self.scrollView === scroll else { return }
            self.lastOffset = self.scrollOffset
            let top = self.computeNearTop()
            guard top != self.nearTop else { return }
            self.update(folded: self.folded, nearTop: top,
                        animation: self.folded ? self.transition(to: TabBarReveal.presence(folded: true, nearTop: top)) : nil)
        }
    }

    private func startWheelMonitor() {
        guard wheelMonitor == nil else { return }
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            self?.handleWheel(event)
            return event
        }
    }

    deinit {
        stopWheelMonitor()
        stopPointerMonitor()
        scrollObservers.forEach(NotificationCenter.default.removeObserver)
    }

    private func stopWheelMonitor() {
        if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
        wheelMonitor = nil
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
        let inside = folded
            ? fromBottom <= FloatingTabBar.foldedZoneHeight && abs(p.x - b.midX) <= FloatingTabBar.foldedZoneHalfWidth
            : fromBottom <= FloatingTabBar.expandedZoneHeight
        zoneHover(inside)
    }

    /// 只记下「用户刚滚过」：真正的滚动距离从滚动位置算（滚轮、触控板惯性都准）。
    private func handleWheel(_ event: NSEvent) {
        guard let scroll = scrollView, let window = scroll.window, event.window === window else { return }
        let point = scroll.convert(event.locationInWindow, from: nil)
        guard scroll.bounds.contains(point) else { return }
        lastWheel = CACurrentMediaTime()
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
    @Namespace private var glass

    static let barHeight = CGFloat(TabBarReveal.expandedHeight)
    static let foldedSize = CGFloat(TabBarReveal.foldedSize)
    static let margin = CGFloat(TabBarReveal.bottomMargin)
    static let gap: CGFloat = 8
    /// 页面内容底部要留的空白：只放得下折叠圆钮（悬浮的胶囊展开时盖住一点内容没关系）。
    static let contentInset = CGFloat(TabBarReveal.contentInset)
    /// 关掉自动折叠时胶囊一直展开：按胶囊留空，最后一行滚到底不被盖住。
    static let expandedContentInset = CGFloat(TabBarReveal.expandedContentInset)
    /// 鼠标展开热区：折叠或藏起来时圆钮周围（底部 52pt、左右各 80pt），展开时底部 64pt 整条。
    static let foldedZoneHeight: CGFloat = 52
    static let foldedZoneHalfWidth: CGFloat = 80
    static let expandedZoneHeight: CGFloat = 64

    private var allTabs: [PanelTab] { mainTabs + moreTabs }
    private var currentTab: PanelTab? { allTabs.first { $0.id == selected } }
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
            if model.folded { folded } else { expanded }
        }
        .animation(model.animation, value: model.presence)
        // 页面在顶部、圆钮藏着时新版本橙点出现 / 消失：圆钮跟着弹出 / 收起，不突然闪现。
        .animation(hidden ? Motion.tabBarHide : Motion.tabBarAppear, value: hidden)
        .onChange(of: menuOpen) { model.menuOpen = $0 }
        .onChange(of: model.folded) { if $0 { menuOpen = false } }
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
                .transition(.opacity.animation(Motion.tabBarContent))
                .frame(height: Self.barHeight)
                .background {
                    FloatingGlass(shape: Capsule(style: .continuous))
                        .matchedGeometryEffect(id: "glass", in: glass)
                }
            moreButton
                .matchedGeometryEffect(id: "more", in: glass)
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
                    onSelect(tab.id)
                }
            }
        }
        .padding(5)
        .frame(width: 172)
        .background(FloatingGlass(shape: RoundedRectangle(cornerRadius: 18, style: .continuous)))
    }

    // MARK: 折叠

    private var folded: some View {
        Button { model.expandNow() } label: {
            ZStack {
                FloatingGlass(shape: Circle())
                    .matchedGeometryEffect(id: "glass", in: glass)
                if let tab = currentTab {
                    Image(systemName: tab.icon)
                        .symbolVariant(.fill)
                        .font(.system(size: Theme.fontSize(16), weight: .medium))
                        .foregroundStyle(Theme.tPrimary)
                        .transition(.scale(scale: 1.3).combined(with: .opacity).animation(Motion.tabBarContent))
                }
            }
            .frame(width: Self.foldedSize, height: Self.foldedSize)
            .overlay(alignment: .topTrailing) {
                // 折叠后「更多」圆钮收起来了，有新版本的橙点挂到这颗圆钮上，不丢提示。
                if foldedBadged {
                    Circle().fill(Color.orange).frame(width: 7, height: 7).offset(x: -6, y: 6)
                }
            }
            .background {
                // 「更多」圆钮缩小、收进正中，展开时从这里分出去（A3 水滴分裂）。
                Circle().fill(Color.clear)
                    .frame(width: Self.foldedSize * 0.4, height: Self.foldedSize * 0.4)
                    .matchedGeometryEffect(id: "more", in: glass)
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(currentTab?.label ?? "")
        // 页面在顶部：整颗缩小淡出、点不到；往下滚过一段从正中弹出来。
        .scaleEffect(hidden ? 0.5 : 1)
        .opacity(hidden ? 0 : 1)
        .allowsHitTesting(!hidden)
        .accessibilityHidden(hidden)
        .padding(.bottom, Self.margin)
    }

    /// 有新版本时折叠圆钮挂着橙点（「更多」收起来了，别处不显示），在顶部也不藏，不丢提示。
    private var hidden: Bool { model.presence == .hidden && !foldedBadged }
    private var foldedBadged: Bool { !badged.isEmpty && !badged.contains(selected) }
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
/// 在偏色的面板上像一块黑胶布。胶囊下面有内容滚过，所以底色几乎不透明，颜色直接取大卡的平均色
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
