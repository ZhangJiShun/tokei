import SwiftUI
import AppKit

// MARK: - 悬浮标签栏（2026-12-02 效果图定稿 v14）
// 液态玻璃皮肤下，底部 7 格改成：玻璃胶囊放 4 个常用页 + 右边单独一颗「更多」圆钮；
// 不用时整条收拢成底部正中一颗玻璃圆钮（里面是当前页图标），鼠标停过去展开。
// 设置 › 外观与皮肤 › 界面 里可以换回「经典」（原来贴底的 7 格），也可以关掉自动折叠。
//
// 动画只动位移、缩放、透明度和这一小块玻璃自己的外框。浅色玻璃不加背景模糊（面板本身已是一层毛玻璃，
// 见 LiquidGlass.swift 开头）；深色是「卡片同款」暗底，下面垫一层系统毛玻璃把滚过的字糊掉（见 `FloatingGlass`）。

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

/// 悬浮标签栏什么时候折叠、什么时候展开（效果图右侧「什么时候折叠 / 展开 / 不折叠」三栏）。
/// 只管状态和计时，不画东西；面板打开、滚动、悬停、切页时由 PanelView 喂事件进来。
/// 只在主线程用（SwiftUI 视图和 AppKit 事件回调都在主线程）；计时用主队列的 DispatchWorkItem。
final class TabBarFoldModel: ObservableObject {
    /// 折叠成底部正中一颗圆钮。
    @Published private(set) var folded = false
    /// 这次折叠 / 展开要不要播动画：打开面板时直接到位，不晃一下。
    @Published private(set) var animates = true

    /// 设置里「不用时自动折叠」；经典样式时外面会传 false。
    var autoFold = true {
        didSet {
            guard autoFold != oldValue else { return }
            if autoFold { scheduleIdle() } else { cancelIdle(); setFolded(false) }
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
    static let leaveDelay: TimeInterval = 0.8
    /// 鼠标停留 0.12 秒才展开：只是路过（比如去点最底下那行）不算。
    static let hoverIntentDelay: TimeInterval = 0.12
    /// 连续往下滚超过 24pt 折叠、往上滚超过 20pt 展开。
    static let foldScrollDistance: CGFloat = 24
    static let expandScrollDistance: CGFloat = 20
    /// 内容比可见区高出这么多才算「要滚动」；一屏放得下的页不折叠（折了也露不出新内容）。
    static let scrollableSlack: CGFloat = 40

    /// 当前页的滚动区（每页一个，切页时由 `TabBarScrollProbe` 换掉）。
    weak var scrollView: NSScrollView?

    private var overBar = false
    private var overZone = false
    private var idleTask: DispatchWorkItem?
    private var intentTask: DispatchWorkItem?
    private var leaveTask: DispatchWorkItem?
    private var scrollAccum: CGFloat = 0
    private var wheelMonitor: Any?

    private var hovering: Bool { overBar || overZone }

    // MARK: 事件

    /// 面板打开：长页面直接是折叠状态、不播动画（圆钮里的图标已经说明在哪页）；短页面保持展开。
    func panelOpened() {
        startWheelMonitor()
        scrollAccum = 0
        overBar = false
        overZone = false
        let fold = autoFold && contentScrollable
        if fold != folded { setFolded(fold, animated: false) }
        if !fold { scheduleIdle() }
    }

    func panelClosed() {
        stopWheelMonitor()
        cancelIdle()
        intentTask?.cancel()
        leaveTask?.cancel()
    }

    /// 切页、点过标签栏、从「更多」选了一页：展开一下，再按闲置规则收回。
    func interacted() {
        scrollAccum = 0
        setFolded(false)
        scheduleIdleIfIdle()
    }

    /// 鼠标在标签栏（胶囊、圆钮、菜单）上。
    func barHover(_ inside: Bool) {
        overBar = inside
        pointerChanged()
    }

    /// 鼠标在展开热区里：折叠时只认圆钮周围（底部 56pt、左右各 80pt），展开时是底部 64pt。
    func zoneHover(_ inside: Bool) {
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
        return doc.bounds.height - scroll.contentView.bounds.height > Self.scrollableSlack
    }

    private var atContentEnd: Bool {
        guard let scroll = scrollView, let doc = scroll.documentView else { return false }
        let visible = scroll.contentView.bounds
        return doc.isFlipped ? visible.maxY >= doc.bounds.height - 4 : visible.minY <= 4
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

    /// 用户自己滚（滚轮 / 触控板）。程序滚动（展开工具卡时的跟随滚动）不产生滚轮事件，天然不算。
    private func userScrolled(deltaY: CGFloat) {
        guard autoFold, deltaY != 0 else { return }
        if atContentEnd {
            // 滚到底：展开，看完了正好切页（iOS 也是这样）。
            scrollAccum = 0
            if folded { setFolded(false); scheduleIdleIfIdle() }
            return
        }
        // AppKit 的 deltaY < 0 是往下翻（看更下面的内容）。
        let down = -deltaY
        scrollAccum = (scrollAccum == 0 || (down > 0) == (scrollAccum > 0)) ? scrollAccum + down : down
        if scrollAccum > Self.foldScrollDistance, !folded, !hovering, !menuOpen, !dragging {
            setFolded(true)
            scrollAccum = 0
        } else if scrollAccum < -Self.expandScrollDistance, folded {
            setFolded(false)
            scrollAccum = 0
            scheduleIdleIfIdle()
        }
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
        guard autoFold, !folded, !hovering, !menuOpen, !dragging, contentScrollable else { return }
        setFolded(true)
    }

    private func setFolded(_ value: Bool, animated: Bool = true) {
        guard value != folded || animates != animated else { return }
        animates = animated
        folded = value
        if !animated {
            // 下一轮恢复成播动画（这一轮的变化已经按「不播」提交）。
            DispatchQueue.main.async { [weak self] in self?.animates = true }
        }
    }

    // MARK: 滚轮

    private func startWheelMonitor() {
        guard wheelMonitor == nil else { return }
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            self?.handleWheel(event)
            return event
        }
    }

    deinit { stopWheelMonitor() }

    private func stopWheelMonitor() {
        if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
        wheelMonitor = nil
    }

    private func handleWheel(_ event: NSEvent) {
        guard let scroll = scrollView, let window = scroll.window, event.window === window else { return }
        let point = scroll.convert(event.locationInWindow, from: nil)
        guard scroll.bounds.contains(point) else { return }
        userScrolled(deltaY: event.scrollingDeltaY)
    }
}

/// 放进页面滚动内容里：把外面那个 NSScrollView 交给折叠规则（判断能不能滚、滚到底没有、滚轮落在哪）。
struct TabBarScrollProbe: NSViewRepresentable {
    let model: TabBarFoldModel

    func makeNSView(context: Context) -> NSView { NSView(frame: .zero) }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { [weak view] in
            guard let scroll = view?.enclosingScrollView else { return }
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

    static let barHeight: CGFloat = 56
    static let foldedSize: CGFloat = 44
    static let margin: CGFloat = 14
    static let gap: CGFloat = 8
    /// 页面内容底部要留的空白：展开时最后一行能滚到胶囊上面。
    static let contentInset: CGFloat = barHeight + margin + 6
    /// 鼠标展开热区：折叠时圆钮周围（底部 56pt、左右各 80pt），展开时底部 64pt 整条。
    static let foldedZoneHeight: CGFloat = 56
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
        .animation(model.animates ? (model.folded ? Motion.tabBarFold : Motion.tabBarExpand) : nil, value: model.folded)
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
                        surface: { Color.clear },
                        lens: { fx in LiquidSelectionLens(shape: Capsule(style: .continuous), fx: fx) },
                        cell: { i, on, fx in FloatingTabCell(tab: mainTabs[i], on: on, badged: badged.contains(mainTabs[i].id), fx: fx) })
                .transition(.opacity.animation(Motion.tabBarContent))
                .frame(height: Self.barHeight)
                .background {
                    FloatingGlass(shape: Capsule(style: .continuous))
                        .matchedGeometryEffect(id: "glass", in: glass)
                }
                .onHover { model.barHover($0) }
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
        .onHover { model.barHover($0) }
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
        .onHover { model.barHover($0) }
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
                if !badged.isEmpty && !badged.contains(selected) {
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
        .onHover { model.barHover($0) }
        .help(currentTab?.label ?? "")
        .padding(.bottom, Self.margin)
    }
}

/// 悬浮胶囊、圆钮、菜单共用的底：不透一点底下的字（内容会从下面滚过去）。
/// 浅色：控件层的亮边玻璃 + 轻投影。
/// 深色（2026-12-02 效果图「卡片同款」定稿）：和总览大卡同一种暗底（`LiquidContentSurface`：略沉的暗面 +
/// 上亮下淡的 0.5pt 发丝边，无光泽、无投影），整页只剩一种暗面。原来写死的近黑底（白 12% × 82%）+ 黑 32% 投影
/// 在偏色的面板上像一块黑胶布。胶囊下面有内容滚过，所以先垫一层系统毛玻璃把字糊掉；糊开的字会把底提亮，
/// 暗面给到黑 32%（卡片是 16%），看上去和卡片一样深。
private struct FloatingGlass<S: InsettableShape>: View {
    var shape: S
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if scheme == .dark {
            shape.fill(.ultraThinMaterial)
                .overlay(shape.fill(Theme.floatingBarFillDark))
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
