import SwiftUI
import AppKit

/// `ImageRenderer` 离屏截图时 NSView 工具提示 overlay 会渲染成破损图标，需跳过。
enum OffscreenRender {
    static var suppressTips = false
}

/// 离屏截图（`Tokei --shot`）用：ImageRenderer 画不出 AppKit 视图（毛玻璃、悬浮提示），
/// 截图模式下改用等价的纯 SwiftUI 底（无模糊），方便逐页检查配色与排版。
enum RenderMode {
    static var offscreen = false
    /// 离屏截图加 `--no-backdrop`：不画面板底（近似毛玻璃、皮肤静态帧），只出透明底的内容层，
    /// 用来把真实面板叠到效果图里的动画背景上。
    static var transparentBackdrop = false
    /// `--page-shot` / `--share-shot`：面板放在真实窗口里截，AppKit 小部件（比如工具卡的位置标记）照常放。
    static var realWindowShot = false
    /// 是否处于只读 fixture 离屏截图模式（`--usage` 搭配 `--shot` / `--share-shot` / `--page-shot`）。
    static var isOfflineShot: Bool {
        CommandLine.arguments.contains("--usage") &&
            (CommandLine.arguments.contains("--shot") || CommandLine.arguments.contains("--share-shot")
                || CommandLine.arguments.contains("--page-shot"))
    }
}

// 整个面板统一的动效：曲线和时长只在这里定义，所有页面引用它，之后调一处全局生效。
//
// 原则：
//   · 动的是**内容**——页面淡入、卡片依次浮现、数字滚动、环和条生长、背景色渐变；
//   · 不动的是**窗口**——大小和位置从来不做动画（窗口是固定画布，见 PanelPlacement / PanelWindow）；
//   · 后台每 10 秒的自动刷新只让数字、环、条本身变化，不让整页排版晃；
//   · 系统开了「减少动态效果」时，全部降级成 0.12 秒的淡入。
//
// 只用 macOS 13 就有的接口（withAnimation / transition / contentTransition / TimelineView）。

enum Motion {
    /// 系统「减少动态效果」。每次用到时现读，设置里改了立刻生效。
    static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private static let fade = Animation.easeInOut(duration: 0.12)

    /// 切页：新页面淡入，卡片再依次浮现（见 `staggerIn`）。
    static var page: Animation { reduced ? fade : .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.28) }
    /// 旧页面很快淡出，让位给新页面（0.1 秒：两页叠在一起的时间越短，越不发糊）。
    static var pageOut: Animation { reduced ? fade : .easeIn(duration: 0.1) }
    /// 数值变化：数字滚动、文字淡换。
    static var value: Animation { reduced ? fade : .easeOut(duration: 0.5) }
    /// 页内切换（时间范围、工具）时次要数字和文字原地快速淡换（2026-11-17 定稿「建议版」）。
    static var swap: Animation { reduced ? fade : .easeOut(duration: 0.2) }
    /// 环和进度条从旧值长到新值。
    static var ring: Animation { reduced ? fade : .timingCurve(0.4, 0, 0.2, 1, duration: 0.85) }
    /// 背景色（切换表盘工具）渐变。
    static var tint: Animation { reduced ? fade : .easeInOut(duration: 0.7) }
    /// 换皮肤（每天 0 点轮换、设置里换一套）：新背景 1.2 秒淡入。
    static var skin: Animation { reduced ? fade : .easeInOut(duration: 1.2) }
    /// 页内小块的切换（如会话同步的按钮换成确认框）。可折叠内容一律用 `disclose(opening:)` 和 `DisclosureReveal`。
    static var expand: Animation { reduced ? fade : .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.32) }
    /// 折叠 / 展开（2026-11-18 效果图 v8 定稿「A 平滑」）：不回弹的平滑弹簧，展开 0.42 秒、收起 0.30 秒（收起更快，不让人等）。
    /// 弹簧的好处是动画中途再点会顺着当前速度立刻反向。等价于 SwiftUI `.smooth(duration:)`（macOS 14 起才有，这里用 response + 临界阻尼写）。
    /// 「减少动态效果」时高度直接到位（返回 nil），内容只做 0.12 秒淡入淡出（见 `discloseFade`）。
    static func disclose(opening: Bool) -> Animation? {
        reduced ? nil : .spring(response: opening ? 0.42 : 0.30, dampingFraction: 1)
    }
    /// 折叠内容的淡入淡出：展开时晚 0.04 秒、用 0.26 秒淡入（先让出一点空间再出现）；收起时 0.14 秒先淡掉。
    static func discloseFade(opening: Bool) -> Animation {
        reduced ? fade : (opening ? .easeOut(duration: 0.26).delay(0.04) : .easeOut(duration: 0.14))
    }
    /// 「边缘显影」每一块的出场（2026-12-01 效果图 v3 定稿「聚光卡片底 + C1 边缘显影」）：
    /// 展开时等长开的边缘到达这块（`revealDelay`），再用 0.36 秒平滑弹簧从下沉 6pt 淡入落位；收起时 0.16 秒原地淡掉。
    static func revealItem(opening: Bool, delay: Double) -> Animation? {
        reduced ? nil : (opening ? .spring(response: 0.36, dampingFraction: 1).delay(delay) : .easeIn(duration: 0.16))
    }
    /// 显影块里的额度条、缓存环从 0 长到当前值：比这块晚 0.06 秒，0.95 秒先快后缓；收起时跟着块一起淡掉。
    static func revealGrow(opening: Bool, delay: Double) -> Animation? {
        reduced ? nil : (opening ? .timingCurve(0.22, 1, 0.36, 1, duration: 0.95).delay(delay + 0.06) : .easeIn(duration: 0.18))
    }
    /// 「高亮变卡片」的透明度：展开时立刻不透明（第一帧和悬停高亮重合，看起来是高亮在长大），
    /// 收起时等形状缩回高亮的样子（约 0.2 秒）再用 0.12 秒淡掉。
    static func spotlightFade(opening: Bool) -> Animation? {
        reduced ? fade : (opening ? nil : .easeOut(duration: 0.12).delay(0.2))
    }
    /// 收起淡完之后，块悄悄挪回下沉位的时刻（比 0.18 秒的淡出略晚）。
    static let revealParkDelay: Double = 0.24
    /// 长开的边缘到达内容里 y 处的时刻：按 `disclose(opening: true)` 那条临界阻尼弹簧（response 0.42）反算，提前 0.03 秒开始，
    /// 让块刚好在底边渐隐里浮出来。
    static func revealDelay(y: CGFloat, height: CGFloat) -> Double {
        guard height > 0, y.isFinite else { return 0 }
        let fraction = min(1, max(0, Double(y + 6) / Double(height)))
        let omega = 2 * Double.pi / 0.42
        var t = 0.0
        while t < 0.62, 1 - (1 + omega * t) * exp(-omega * t) < fraction { t += 0.01 }
        // 最多晚 0.22 秒：边缘到底部要 0.6 秒，照实等会让下面几块「一顿一顿」地冒出来（真机反馈卡顿的原因之一）。
        return min(0.22, max(0, t * 0.6 - 0.02))
    }
    /// 总览弧形转盘的转动：无回弹的弹簧（临界阻尼），被打断时接着当前速度走，约 0.4 秒停稳（2026-11-25 效果图 v9）。
    static var carousel: Animation { reduced ? fade : .spring(response: 0.42, dampingFraction: 1) }
    /// 弧形转盘的弧线进场：从中间往两边画出，1 秒。
    static var arcDraw: Animation { reduced ? fade : .timingCurve(0.33, 0, 0.2, 1, duration: 1.0) }
    /// 弧形转盘每个图标按距中心格数错峰浮现。
    static func carouselAppear(distance: Double) -> Animation? {
        reduced ? nil : .easeOut(duration: 0.46).delay(0.14 + distance * 0.085)
    }
    /// 弧形转盘底部工具色光晕淡入。
    static var carouselTint: Animation? {
        reduced ? nil : .easeOut(duration: 0.5).delay(0.5)
    }
    /// 悬浮标签栏整条滑上来（2026-12-02 效果图选定方案 B，照 Safari 滑动隐藏工具栏）：不回弹的弹簧，
    /// 约 0.42 秒停稳（等同 SwiftUI 的 smooth 预设，macOS 13 没有那个写法）；动画中途反着滚会从当前位置接着走。
    static var tabBarSlide: Animation { reduced ? fade : .spring(response: 0.42, dampingFraction: 1) }
    /// 悬浮标签栏整条滑下去：比出来快一点（退场让路，不拖着），同样不回弹。
    static var tabBarSlideOut: Animation { reduced ? fade : .spring(response: 0.34, dampingFraction: 1) }
    /// 圆钮展开 / 收起时，别的格子、页名、选中块的淡入淡出（12-03 方案 A）：单独一次事务，不改形变的弹簧。
    /// 展开时等玻璃先长出一点再淡进（不然字挤在还没长开的玻璃里）；收起时很快淡掉，只剩当前页图标滑回圆心。
    static func tabBarContent(show: Bool) -> Animation {
        reduced ? fade : (show ? .easeOut(duration: 0.2).delay(0.06) : .easeOut(duration: 0.1))
    }
    /// 控件的高亮块、开关：弹簧。
    static var spring: Animation { reduced ? fade : .spring(response: 0.34, dampingFraction: 0.8) }
    /// 液态玻璃皮肤的选中镜片滑动（2026-12-04 方案 4「节奏收紧」）：弹簧，约 0.38 秒停稳，轻轻回弹一次。
    /// 原来是 0.55 秒、过冲 42% 的固定曲线：尾巴拖得长，连点时被打断会从零速度重新起步、轨迹折一下；
    /// 弹簧被打断时接着当时的速度走，连点也是一条顺滑的线。
    static var liquidSlide: Animation { reduced ? fade : .spring(response: 0.34, dampingFraction: 0.74) }
    /// 液态玻璃开关：按住时滑块变大变透明。
    static var liquidKnob: Animation { reduced ? fade : .spring(response: 0.3, dampingFraction: 0.6) }
    /// 亮度弹层展开：带一点回弹的弹簧，从标题栏按钮下面长出来。
    static var popoverOpen: Animation { reduced ? fade : .spring(response: 0.42, dampingFraction: 0.74) }
    /// 亮度弹层收起：比展开快，干脆。
    static var popoverClose: Animation { reduced ? fade : .easeIn(duration: 0.16) }
    /// 亮度胶囊的填充长到新值（展开时、点固定档位时；拖动时不用，要跟手）。
    static var brightnessFill: Animation { reduced ? fade : .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.3) }
    /// 鼠标悬停的高亮：很快，不拖泥带水。
    static var hover: Animation { reduced ? fade : .easeOut(duration: 0.12) }
    /// 表盘悬停标签跟着鼠标绕圈：跟手、略带惯性的弹簧，鼠标停下约 0.25 秒停稳，不回弹（2026-12-01 效果图方案 B）。
    /// 「减少动态效果」时直接到位（返回 nil）。
    static var ringHoverFollow: Animation? { reduced ? nil : .interactiveSpring(response: 0.26, dampingFraction: 0.9) }
    /// 表盘悬停标签的出现和消失。
    static var ringHoverFade: Animation { reduced ? fade : .easeOut(duration: 0.18) }
    /// 深链跳到设置某一行时那一行闪一下底色（亮起和褪掉都用它）。
    static var flash: Animation { reduced ? fade : .easeOut(duration: 0.45) }
    /// 庆祝类的弹出（成就徽标）：偏弹的弹簧。「减少动态效果」时调用方应直接跳过这类动画。
    static var pop: Animation { .spring(response: 0.45, dampingFraction: 0.5) }
    /// 成就徽标上扫过的一道微光。
    /// 清洁键盘：按住解锁时进度匀速填满；松手后很快退回。
    static func holdFill(_ seconds: Double) -> Animation { .linear(duration: seconds) }
    static var holdRelease: Animation { .easeOut(duration: 0.2) }

    static var shine: Animation { .easeInOut(duration: 0.8) }
    /// 额外重置：状态胶囊的呼吸点（临近 / 进行中），来回循环。
    static var resetPulse: Animation { .easeInOut(duration: 0.8).repeatForever(autoreverses: true) }
    /// 额外重置：进度轨道的流光、等待确认节点的闪烁，单向循环。
    static var resetFlow: Animation { .linear(duration: 1.6).repeatForever(autoreverses: false) }
    /// 撒花的彩屑下落。
    static func fall(duration: Double, delay: Double) -> Animation { .easeIn(duration: duration).delay(delay) }
    /// 从顶部滑入并淡入；「减少动态效果」时只淡入。
    static var dropIn: AnyTransition {
        reduced ? .opacity : .opacity.combined(with: .move(edge: .top))
    }

    /// 卡片错开出现：每张晚 30ms，最多错开 6 张（再往后的和第 6 张同时）。
    static let staggerStep = 0.03
    static let staggerLimit = 6
    static func stagger(_ index: Int) -> Animation {
        page.delay(reduced ? 0 : Double(min(max(index, 0), staggerLimit)) * staggerStep)
    }

    /// 页面整体的出入场：新页淡入、旧页淡出，各用各的节奏。
    static var pageTransition: AnyTransition {
        // 新页不靠出现时的过渡淡入：它先在后面悄悄搭好（看不见），下一轮再由 `pageReveal` 淡入上浮（见 `PanelView.go(to:)`）。
        // 这里只管旧页离开时很快淡出。
        .asymmetric(insertion: .identity, removal: AnyTransition.opacity.animation(pageOut))
    }

    /// 新页从后面换上来：晚一点点再淡入并轻轻上浮 6pt，旧页先让开，两页不长时间叠影。
    static var pageReveal: Animation { reduced ? page : page.delay(0.05) }
    /// 换页的淡入（`pageReveal`：晚 0.05 秒 + 0.28 秒）跑完要多久。页面换上来以后要做的加载、重算等它跑完再做，
    /// 加载完引起的重排就不会撞上淡入和镜片滑动（见 `onPageShown`）。
    static var pageSettle: TimeInterval { reduced ? 0.14 : 0.34 }

    /// 页内切换（顶部选项不动、下面换内容，如回顾的时间范围、额度周期的工具）的通用规则
    /// （2026-11-17 对比效果图定稿「建议版」，回到改版前的节奏）：
    /// - 只有主数字逐位滚（`numberTransition`），其余数字和文字原地快速淡换（`swapTransition`，0.2 秒）；
    /// - 列表行、卡片多了少了直接到位，排版不做动画——一起滑会让卡片斜着飞、新旧行叠影；
    /// - 会跟着排版移位的视图（列表行里的数字、下方模块里的柱子）不加单独动画，否则会和所在那一行错开。
}

extension View {
    /// 环、条从旧值长到新值（不依赖外层有没有动画，后台刷新同样平滑）。
    func ringTransition<V: Equatable>(_ value: V) -> some View {
        animation(Motion.ring, value: value)
    }
}

private struct TokeiPanelVisibleKey: EnvironmentKey { static let defaultValue = true }
private struct TokeiPageActiveKey: EnvironmentKey { static let defaultValue = true }
private struct TokeiStaggerStillKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// 主面板当前是否正在屏幕上显示；隐藏时用于门控骨架屏与连续动画，离屏截图默认为 true。
    var tokeiPanelVisible: Bool {
        get { self[TokeiPanelVisibleKey.self] }
        set { self[TokeiPanelVisibleKey.self] = newValue }
    }
    /// 这一页是不是当前显示的页。换页时新页先在后面悄悄搭好（见 `PanelView.go(to:)`），那时为 false：
    /// 卡片的依次浮现先不开始，滚动区也先不报给底栏、皮肤背景，等它真正换上来再说。
    var tokeiPageActive: Bool {
        get { self[TokeiPageActiveKey.self] }
        set { self[TokeiPageActiveKey.self] = newValue }
    }
    /// 卡片出现时直接到位、不从下方 10pt 升上来（`staggerIn`），由外层容器整块淡入。资讯页用：原来翻天、筛选时
    /// 上面的日期不动、下面的卡片往上飘，看着像文字在漂（2026-12-04 Jason 反馈，选「方案 1 原地淡换」）。
    var tokeiStaggerStill: Bool {
        get { self[TokeiStaggerStillKey.self] }
        set { self[TokeiStaggerStillKey.self] = newValue }
    }
}

extension Motion {
    /// 等这一轮界面更新（刚改的状态引起的重算、重排、重画）提交完，下一轮再执行 `body`。
    /// 用来把重活和动画起步分到前后两轮：先换好内容，再开始动，动画就不会被换内容冻在半路
    /// （2026-12-03 实测：切到统计页一次占住界面线程 0.12–0.16 秒）。
    /// 做法：在主线程这一轮快要休眠、系统已经把这一轮的界面提交完之后（排在 Core Animation 提交之后），
    /// 再把 `body` 排到下一轮。
    static func afterCommit(_ body: @escaping () -> Void) {
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, commitOrder + 1) { _, _ in
            DispatchQueue.main.async(execute: body)
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        // 主线程这一轮可能已经没有别的事、会一直睡下去：叫醒它一次，保证很快走到「快要休眠」这一步。
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// Core Animation 在「快要休眠」时提交界面用的次序（系统固定值 2000000）；排在它后面才算这一轮提交完了。
    static let commitOrder = 2_000_000

    /// 所有切换控件共用的顺序（底栏、分段条、会换行的胶囊……都调这一个，改顺序只改这里）：
    /// 按下那一帧调用方先把新选项变成选中样式；画出来后执行 `select`（换内容）；提交完再执行 `settle`（收尾）。
    /// 镜片 / 高亮块什么时候起步由调用方按「新内容是不是已经搭好」决定（2026-12-04 方案 4，见 `LiquidTrack`「顺序」）：
    /// - 搭好了（`ready`，绝大多数切换）：按下那一帧就起步，`select` 只是换个显示，很轻，镜片全程不被冻住；
    /// - 还没搭好（整页第一次打开等）：镜片留在原处，等 `settle`——内容搭完、提交完才起步，不会滑到一半被搭页的重活冻住。
    static func switchInOrder(select: @escaping () -> Void, settle: @escaping () -> Void) {
        afterCommit {
            select()
            afterCommit(settle)
        }
    }
}

/// 面板长时隐藏后的轻量清理信号：触发隐藏子页及重型视图卸载，不唤醒整个 `StoreGate`。
final class PanelTrimModel: ObservableObject {
    @Published var token: Int = 0
    @Published var isTrimmed: Bool = false
}

// MARK: - 页内切换（不重建）

/// 页面里的「A | B」切换（如统计页的额度 | 用量）：看过的那几页都留着，切换只是显示其中一页，
/// 不重新搭建、不重新加载，所以分段控件的镜片动画不会被换页的重活卡住。
/// 新显示的那页只淡入（同切页节奏，不移动），被藏起来的页不占高度、不响应点击。
///
/// 顺序和整页切换一样（2026-12-03 实测：额度 ↔ 用量来回切一次占住界面线程 0.07–0.12 秒）：
/// 外面换了选中，这一轮先把新的那页在后面排好版（看不见）；排好、提交完，下一轮才淡入、旧页淡出。
/// 原来排版和淡入在同一轮，淡入刚开始就被排版冻住，排完一下子跳到半透明。
///
/// 访问过的子页会保留下来，搭好了哪几半用 `onBuilt` 报给外面，切换控件据此决定镜片按下当帧就走还是等搭好再滑。
struct KeepAliveSwitch<ID: Hashable, Content: View>: View {
    var selection: ID
    var ids: [ID]
    @ObservedObject var trimModel: PanelTrimModel
    /// 每一页是自己的滚动区（统计页「额度 | 用量」）：藏着的页保持撑满，不压成 0 高度。
    /// 为什么要各自一个滚动区：两半放在同一个滚动区里时，藏着的那一半也跟着每次滚动重算一遍
    /// （2026-12-04 实测：统计页一半的帧超过 120Hz 的 8.3ms，分开后几乎不再超）。
    var fillsSpace: Bool
    var onBuilt: (Set<ID>) -> Void
    @ViewBuilder var content: (ID) -> Content
    @State private var visited: Set<ID> = []
    /// 刚被换下去、还在淡出的那页：淡出的 0.1 秒里仍占着位置、叠在新页下面，
    /// 不会一下子缩没，中间就不会闪一帧空白。
    @State private var leaving: ID?
    /// 正在显示的那页：外面换了选中后先不跟，等新页在后面排好版再换（见上面「顺序」）。
    @State private var current: ID?
    /// 新选中、正在后面排版的那页（看不见、不能点）。
    @State private var preparing: ID?
    /// 外层整页还在后面悄悄搭时（见 `PanelView.go(to:)`），里面的卡片也先不浮现。
    @Environment(\.tokeiPageActive) private var pageActive
    /// 面板开着（藏在后面的常驻页是 false，见 `PanelView`）：同步给子页用于门控连续动画。
    @Environment(\.tokeiPanelVisible) private var panelVisible

    init(selection: ID, ids: [ID], trimModel: PanelTrimModel = PanelTrimModel(),
         fillsSpace: Bool = false, onBuilt: @escaping (Set<ID>) -> Void = { _ in },
         @ViewBuilder content: @escaping (ID) -> Content) {
        self.selection = selection
        self.ids = ids
        self._trimModel = ObservedObject(wrappedValue: trimModel)
        self.fillsSpace = fillsSpace
        self.onBuilt = onBuilt
        self.content = content
    }

    var body: some View {
        Group {
            if trimModel.isTrimmed && !RenderMode.offscreen {
                EmptyView()
            } else {
                let front = current ?? selection
                ZStack(alignment: .top) {
                    ForEach(ids, id: \.self) { id in
                        if id == selection || id == front || visited.contains(id) {
                            let on = id == front
                            let kept = on || id == leaving || id == preparing
                            content(id)
                                // 藏起来时仍按纵向自然高度排版（只在外层压成 0 并裁切），避免每次切走/切回都逼着图表和热力图按 0 高度重排一遍。
                                // 每一页自带滚动区时（`fillsSpace`）不压：藏着的滚动区照样撑满、只是透明。
                                .modifier(KeepAliveCollapse(kept: kept, fillsSpace: fillsSpace))
                                // 显示 / 藏起来时排版一步到位，不做动画——否则卡片、数字会从压扁的位置飞过来。
                                // 只在 `on` 变的那一下关掉动画，页面自己的数字滚动、展开收起照常。
                                .animation(nil, value: kept)
                                .opacity(on ? 1 : 0)
                                .animation(on ? Motion.page : Motion.pageOut, value: on)
                                .allowsHitTesting(on)
                                .accessibilityHidden(!on)
                                .zIndex(on ? 1 : 0)
                                .environment(\.tokeiPageActive, on && pageActive)
                                // 和外层常驻页同一条规矩（见 `PanelView`）：藏着的子页不跑骨架微光、呼吸灯这类连续动画，
                                // 否则它们每秒几十次让整张视图图重算，滚动正在显示的那页也跟着变慢。
                                .environment(\.tokeiPanelVisible, on && panelVisible)
                        }
                    }
                }
                .onAppear {
                    // 报给外面的名单就地算好再传：@State 刚写完马上读，同一次更新里可能还是旧值。
                    let built = visited.union([selection])
                    visited = built
                    current = selection
                    onBuilt(built)
                }
                .onChange(of: selection) { next in
                    let built = visited.union([next])
                    visited = built
                    onBuilt(built)
                    // 还没换过去就又切回正在显示的这页：不用再排版，作废上一次。
                    guard next != current else { preparing = nil; return }
                    preparing = next
                    Motion.afterCommit {
                        // 这期间又换了一次：以最后一次为准。
                        guard preparing == next else { return }
                        let old = current
                        current = next
                        preparing = nil
                        leaving = old
                        // 等新页 0.28 秒淡入跑完再把旧页压成 0 高度，避免在动画正中间触发整页重排。
                        DispatchQueue.main.asyncAfter(deadline: .now() + (Motion.reduced ? 0.14 : 0.32)) {
                            if leaving == old { leaving = nil }
                        }
                    }
                }
            }
        }
        .onChange(of: trimModel.token) { _ in
            let trimmed = trimModel.isTrimmed && !RenderMode.offscreen
            visited = trimmed ? [] : [selection]
            leaving = nil
            preparing = nil
            current = trimmed ? nil : selection
            onBuilt(trimmed ? [] : [selection])
        }
    }
}

/// `KeepAliveSwitch` 里藏着的页怎么占位：默认按纵向自然高度排好、外层压成 0 高度并裁掉；
/// 每页自带滚动区时（`fillsSpace`）原样撑满，只靠透明藏起来。
private struct KeepAliveCollapse: ViewModifier {
    var kept: Bool
    var fillsSpace: Bool

    func body(content: Content) -> some View {
        if fillsSpace {
            content
        } else {
            content
                .fixedSize(horizontal: false, vertical: true)
                .frame(height: kept ? nil : 0, alignment: .top)
                .clipped()
        }
    }
}

// MARK: - 常驻页的「显示出来了」

/// 页面真正显示出来时做的事（加载数据、记成看过……）。原来写在 onAppear 里：页面每次切过去都重新搭，onAppear 每次都会来。
/// 2026-12-04 方案 4 主页面常驻以后，切走只是藏起来，切回来不再触发 onAppear；在后面先排好、还没切上来的页出现时也还没人看。
/// 所以改成认「这一页是不是正在显示且面板可见」（`tokeiPageActive && tokeiPanelVisible`）：出现时就在显示、或者从藏着变成显示，都算一次，
/// 等换页淡入跑完（`Motion.pageSettle`）再执行；这期间切走、收起面板或卸载就取消延迟任务。
private struct PageShown: ViewModifier {
    var action: () -> Void
    @Environment(\.tokeiPageActive) private var pageActive
    @Environment(\.tokeiPanelVisible) private var panelVisible
    @State private var holder = DelayHolder()

    private final class DelayHolder {
        var serial = 0
        var workItem: DispatchWorkItem?
        var isActive = false
        deinit { workItem?.cancel() }
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                let active = pageActive && panelVisible
                holder.isActive = active
                if active { fire() } else { cancel() }
            }
            .onChange(of: pageActive && panelVisible) { active in
                holder.isActive = active
                if active { fire() } else { cancel() }
            }
            .onDisappear {
                holder.isActive = false
                cancel()
            }
    }

    private func fire() {
        cancel()
        let mine = holder.serial
        let item = DispatchWorkItem { [weak holder] in
            guard let holder, holder.serial == mine, holder.isActive else { return }
            holder.workItem = nil
            action()
        }
        holder.workItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Motion.pageSettle, execute: item)
    }

    private func cancel() {
        holder.serial &+= 1
        holder.workItem?.cancel()
        holder.workItem = nil
    }
}

/// 报告这一页是不是正在显示：出现时报一次，之后每次变化再报（给要在回调里判断「现在在不在显示」的视图存一份）。
private struct PageActivity: ViewModifier {
    var perform: (Bool) -> Void
    @Environment(\.tokeiPageActive) private var pageActive

    func body(content: Content) -> some View {
        content
            .onAppear { perform(pageActive) }
            .onChange(of: pageActive, perform: perform)
    }
}

extension View {
    /// 页面真正显示出来时执行（见 `PageShown`）：取代页面里的 onAppear 加载，常驻页每次切回来都会再执行一次，
    /// 在后面先排好、还没显示的时候不执行。等换页淡入跑完（`Motion.pageSettle`）再执行。
    func onPageShown(perform action: @escaping () -> Void) -> some View {
        modifier(PageShown(action: action))
    }

    /// 这一页是不是正在显示，出现时和每次变化时报告（见 `PageActivity`）。
    func onPageActivity(_ perform: @escaping (Bool) -> Void) -> some View {
        modifier(PageActivity(perform: perform))
    }
}

// MARK: - 原地交叉淡换（2026-12-04 Jason 选效果图「方案 1 原地淡换」）

extension Motion {
    /// 原地淡换里旧内容淡出：0.14 秒、先慢后快。
    static var crossOut: Animation { reduced ? fade : .easeIn(duration: 0.14) }
    /// 原地淡换里新内容淡入：晚 0.04 秒起步、0.24 秒、先快后慢，和旧内容叠着过渡，中间没有空白。
    static var crossIn: Animation { reduced ? fade : .easeOut(duration: 0.24).delay(0.04) }
    /// 淡出跑完多久把旧内容拆掉。
    static var crossSettle: TimeInterval { 0.2 }
}

/// 整块换内容（日报 ‹ › 翻天、筛选后的列表……以后页面里「换一批内容」都用它）：**原地交叉淡换，不位移、不浮起**。
/// 顺序和整页切换一样（见 `KeepAliveSwitch`）：外面换了 `key` 的这一轮，新内容在后面排版（透明、不做动画、
/// `tokeiPageActive` 为 false），旧内容仍盖在上面原样显示（叠在新内容上、不占位，排版高度按新内容）；
/// 提交完下一轮旧的淡出（`Motion.crossOut`）、新的淡入（`Motion.crossIn`），淡出跑完再拆掉旧的。只动透明度。
/// 调用方换 `key` 时要关掉动画（`Transaction.disablesAnimations`），不然新内容会被逐行变形过来。
struct CrossfadeSwitch<Key: Hashable, Content: View>: View {
    var key: Key
    /// 先在后面悄悄搭好的几份（日报：前一天、后一天）：点过去时不用现搭，切换几乎没有重活。
    /// 等当前这份淡入跑完（`Motion.pageSettle`）、而且这一页正显示着、面板开着才搭；藏着时不占高度、看不见、不能点。
    var prewarm: [Key] = []
    @ViewBuilder var content: (Key) -> Content
    /// 已经淡入、正在显示的 key；和 `key` 不一样说明新内容还在后面排版。
    @State private var settled: Key?
    /// 正在淡出的旧内容（连点时可能不止一份，各自淡完各自拆）。
    @State private var fading: [Fade] = []
    /// 换了一次就加一：连点几下时，只有最后一次的「排好了」算数；也给每份淡出的旧内容编号，拆的时候只拆自己那份。
    @State private var serial = 0
    /// 已经在后面搭好的几份（见 `prewarm`）。
    @State private var warm: [Key] = []
    @State private var warmSerial = 0
    @Environment(\.tokeiPageActive) private var pageActive
    @Environment(\.tokeiPanelVisible) private var panelVisible

    private struct Fade { var key: Key; var token: Int }

    var body: some View {
        // 「还在后面排版」就地按传进来的 key 算：换 key 的这一轮立刻藏好新内容、旧内容原样盖着，不会闪一帧。
        let entering = settled != nil && settled != key
        let fadingKeys = fading.map(\.key).filter { $0 != key }
        let holding: [Key] = entering ? [settled!].filter { !fadingKeys.contains($0) } : []
        let shown = fadingKeys + holding + [key]
        let parked = warm.filter { !shown.contains($0) }
        ZStack(alignment: .top) {
            // 按 key 认身份：刚才显示的那份原样留下来淡出（不重搭、卡片不重播浮现），新的一份是一棵新树，
            // 不让上一批的行、卡片逐个变形成下一批。旧的叠在新的上面；淡出期间高度按两者较大的算，
            // 不会压到下面的内容（同 `KeepAliveSwitch` 的 `leaving`），拆掉后一步到位。
            // 后面搭好的几份也在这里（同一个身份）：点过去时直接拿来用，不重搭。
            ForEach(shown + parked, id: \.self) { k in
                let front = k == key
                let isParked = !shown.contains(k)
                content(k)
                    .fixedSize(horizontal: false, vertical: true)
                    // 藏着的那几份：按自然高度排好版，只在外层压成 0 并裁掉（同 `KeepAliveSwitch`）。
                    .frame(height: isParked ? 0 : nil, alignment: .top)
                    // 只裁藏着的：正显示的那份不裁，玻璃卡的投影不会被切掉（裁不裁只换形状，不换视图身份）。
                    .clipShape(ParkedClip(parked: isParked))
                    .opacity(isParked ? 0 : front ? (entering ? 0 : 1) : (fadingKeys.contains(k) ? 0 : 1))
                    .environment(\.tokeiPageActive, pageActive && front && !entering)
                    // 藏着的那几份不跑连续动画、卡片不挂悬停跟踪区域（跟踪区域不认裁切和透明，同 `KeepAliveSwitch`）。
                    .environment(\.tokeiPanelVisible, panelVisible && !isParked)
                    .allowsHitTesting(front && !entering)
                    .accessibilityHidden(!front)
                    .zIndex(front ? 0 : 1)
            }
        }
        .onAppear {
            settled = key
            scheduleWarm(prewarm, active: pageActive && panelVisible)
        }
        // 只用传进来的新值（macOS 13 的 onChange 闭包里读属性、环境值是上一次的）。
        .onChange(of: WarmInput(keys: prewarm, active: pageActive && panelVisible)) { input in
            scheduleWarm(input.keys, active: input.active)
        }
        .onChange(of: key) { next in
            serial &+= 1
            let mine = serial
            guard !RenderMode.offscreen else { settled = next; fading = []; return }
            Motion.afterCommit {
                guard mine == serial else { return }
                let old = settled
                // 刚才显示的那份（同一个 key、同一棵树，不重搭）开始淡出，新的同时淡入。
                // 动画只跟这一次修改走：同一轮恰好到达的网络回包（骨架换正文）不会被一起带上动画。
                withAnimation(Motion.crossOut) {
                    fading.removeAll { $0.key == next }
                    if let old, old != next { fading.append(Fade(key: old, token: mine)) }
                }
                withAnimation(Motion.crossIn) { settled = next }
                // 刚离开的那份接着留在后面（翻回去不用重搭）：淡出拆掉后直接转成藏着的，不拆树。
                if let old, old != next, !warm.contains(old) {
                    var quiet = Transaction()
                    quiet.disablesAnimations = true
                    withTransaction(quiet) { warm.append(old) }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + Motion.crossSettle) {
                    fading.removeAll { $0.token == mine }
                }
            }
        }
    }

    private struct WarmInput: Equatable {
        var keys: [Key]
        var active: Bool
    }

    /// 等淡入跑完再在后面搭（搭的那一下会占住界面线程，不能撞上切换动画）；一轮只搭一份，提交完再搭下一份。
    /// 页面藏着、面板关着时不搭，已经搭好的留着（切回来还能用）。离屏截图不搭。
    private func scheduleWarm(_ keys: [Key], active: Bool) {
        warmSerial &+= 1
        let mine = warmSerial
        guard active, !RenderMode.offscreen, !(keys.isEmpty && warm.isEmpty) else { return }
        // 从 key 变化算起：没预搭的那一份要先搭（约 0.1 秒）再淡入 0.28 秒，留够余量不压在淡入尾段。
        DispatchQueue.main.asyncAfter(deadline: .now() + Motion.pageSettle + 0.12) { warmStep(keys, mine) }
    }

    private func warmStep(_ keys: [Key], _ mine: Int) {
        guard mine == warmSerial else { return }
        // 不再是邻居的拆掉（很轻）；还缺的只补一份。
        var next = warm.filter { keys.contains($0) }
        if let missing = keys.first(where: { !next.contains($0) }) { next.append(missing) }
        if next != warm {
            var quiet = Transaction()
            quiet.disablesAnimations = true
            withTransaction(quiet) { warm = next }
        }
        if keys.contains(where: { !next.contains($0) }) {
            Motion.afterCommit { warmStep(keys, mine) }
        }
    }
}

/// `CrossfadeSwitch` 藏着的那几份裁成自己的框；正显示的那份四周放宽，投影、溢出照常画。
private struct ParkedClip: Shape {
    var parked: Bool
    func path(in rect: CGRect) -> Path {
        Path(parked ? rect : rect.insetBy(dx: -400, dy: -400))
    }
}

/// 原地淡换的一小段文字 / 小部件（日报日期的每一位数字、「周五 · 日报」、「今天」角标）：
/// 外面换值的那一轮先不动，提交完下一轮旧的淡出、新的淡入，叠在同一个位置，**不位移**，和 `CrossfadeSwitch` 同时开始。
/// 值没变的不动——日期 12.04 → 12.03 只有最后一位在换，别的字纹丝不动。
struct SwapIn<Value: Hashable, Content: View>: View {
    var value: Value
    @ViewBuilder var content: (Value) -> Content
    @State private var shown: Value?
    @State private var serial = 0

    var body: some View {
        let v = shown ?? value
        ZStack {
            content(v)
                .id(v)
                .transition(.asymmetric(insertion: .opacity.animation(Motion.crossIn),
                                        removal: .opacity.animation(Motion.crossOut)))
        }
        .onAppear { shown = value }
        .onChange(of: value) { next in
            serial &+= 1
            let mine = serial
            guard !RenderMode.offscreen else { shown = next; return }
            Motion.afterCommit {
                guard mine == serial else { return }
                withAnimation(Motion.crossIn) { shown = next }
            }
        }
    }
}

// MARK: - 卡片依次浮现

/// 视图第一次出现时从下方 10pt 淡入，`index` 越大越晚。
/// 离屏截图（ImageRenderer）里不会触发 onAppear，所以那边直接是最终状态。
private struct StaggerIn: ViewModifier {
    var index: Int
    @State private var shown = RenderMode.offscreen
    /// 新页先在后面搭好时不开始浮现，等它真正换上来（和页面淡入同一时刻）再开始。
    @Environment(\.tokeiPageActive) private var pageActive
    /// 这一页要求卡片「不浮起」（见 `tokeiStaggerStill`）：只淡入、不从下方升上来。
    @Environment(\.tokeiStaggerStill) private var still

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || Motion.reduced || still ? 0 : 10)
            .onAppear { start(active: pageActive) }
            .onChange(of: pageActive) { start(active: $0) }
    }

    private func start(active: Bool) {
        guard !shown, active else { return }
        // 「不浮起」的页面由外层容器整块淡入（`CrossfadeSwitch`、`KeepAliveSwitch`），卡片直接到位，
        // 不再叠一层自己的淡入（两层淡入相乘，交叉淡换的中段会暗一下，2026-12-04 审查发现）。
        if still {
            var quiet = Transaction()
            quiet.disablesAnimations = true
            withTransaction(quiet) { shown = true }
            return
        }
        withAnimation(Motion.stagger(index)) { shown = true }
    }
}

extension View {
    /// 切页后卡片依次浮现。`index` 是它在页面里的次序（0 起）。
    func staggerIn(_ index: Int) -> some View { modifier(StaggerIn(index: index)) }

    /// 数字变化时滚动（`contentTransition(.numericText())`），而不是硬切。
    /// `value` 传显示出来的文字本身：它变了才动画，后台刷新值没变就纹丝不动。
    func numberTransition<V: Equatable>(_ value: V) -> some View {
        contentTransition(.numericText())
            .animation(Motion.value, value: value)
    }

    /// 原地快速淡换（0.2 秒）：页内切换时的次要数字、文字。只用在位置不会跟着变的视图上。
    func swapTransition<V: Equatable>(_ value: V) -> some View {
        contentTransition(.opacity)
            .animation(Motion.swap, value: value)
    }
}

// MARK: - 骨架屏（首次加载）

/// 内容还没到时的占位块，带一道缓缓扫过的微光。系统「减少动态效果」时只是一块静止的底色。
struct SkeletonBlock: View {
    var height: CGFloat
    var radius: CGFloat = 12
    var fill: Color = Color(NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(red: 120 / 255, green: 120 / 255, blue: 128 / 255, alpha: isDark ? 0.26 : 0.14)
    })
    @Environment(\.tokeiPanelVisible) private var panelVisible

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(fill)
            .frame(height: height)
            .overlay {
                if panelVisible && !Motion.reduced && !RenderMode.offscreen {
                    GeometryReader { geo in
                        TimelineView(.animation(minimumInterval: 1.0 / 24)) { context in
                            let t = context.date.timeIntervalSinceReferenceDate
                                .truncatingRemainder(dividingBy: 1.3) / 1.3
                            LinearGradient(colors: [.clear, Color.primary.opacity(0.07), .clear],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: geo.size.width * 0.6)
                                .offset(x: (t * 1.6 - 0.5) * geo.size.width)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                }
            }
            .accessibilityHidden(true)
    }
}
