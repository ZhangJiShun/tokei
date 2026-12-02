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
    /// 悬浮标签栏展开（2026-12-02 效果图定稿 A3「水滴分裂」）：胶囊撑开、「更多」圆钮同时从正中分出去。
    /// 装机后先嫌慢（0.48 秒弹簧），改快后又嫌生硬（定时曲线戛然而止）：全部用弹簧，约 0.3 秒看着到位、
    /// 余下一点点减速收尾，外框变形和格子淡入重叠着走。上下限有 tests/test_tab_bar_reveal.py 守着。
    static var tabBarExpand: Animation { reduced ? fade : .spring(response: 0.34, dampingFraction: 0.82) }
    /// 悬浮标签栏折叠：不回弹的弹簧（临界阻尼），比展开稍快，收尾是减速停住而不是一下卡住。
    static var tabBarFold: Animation { reduced ? fade : .spring(response: 0.3, dampingFraction: 1) }
    /// 往下滚过页面顶部那段：折叠圆钮从正中弹出来（轻回弹）。
    static var tabBarAppear: Animation { reduced ? fade : .spring(response: 0.3, dampingFraction: 0.8) }
    /// 滚回页面顶部：圆钮缩小淡出，不回弹。
    static var tabBarHide: Animation { reduced ? fade : .spring(response: 0.26, dampingFraction: 1) }
    /// 标签栏里的格子、圆钮图标淡入淡出：跟在外框后面一点点，和外框变形重叠。
    static var tabBarContent: Animation { reduced ? fade : .easeOut(duration: 0.2).delay(0.05) }
    /// 控件的高亮块、开关：弹簧。
    static var spring: Animation { reduced ? fade : .spring(response: 0.34, dampingFraction: 0.8) }
    /// 液态玻璃皮肤的选中镜片滑动：0.55 秒，滑过头一点再回来（2026-11-08 效果图 v10 定稿：cubic-bezier(.34,1.42,.5,1)）。
    static var liquidSlide: Animation { reduced ? fade : .timingCurve(0.34, 1.42, 0.5, 1, duration: 0.55) }
    /// 切换时整条轻轻鼓一下：0.12 秒鼓起，再缓缓回落。
    static var liquidBulgeIn: Animation { .easeOut(duration: 0.12) }
    static var liquidBulgeOut: Animation { .spring(response: 0.38, dampingFraction: 0.7) }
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
        // 新页晚一点点再淡入并轻轻上浮 6pt：旧页先让开，两页不长时间叠影。
        .asymmetric(insertion: (reduced ? AnyTransition.opacity : AnyTransition.opacity.combined(with: .offset(y: 6)))
                        .animation(page.delay(reduced ? 0 : 0.05)),
                    removal: AnyTransition.opacity.animation(pageOut))
    }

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
extension EnvironmentValues {
    /// 主面板当前是否正在屏幕上显示；隐藏时用于门控骨架屏与连续动画，离屏截图默认为 true。
    var tokeiPanelVisible: Bool {
        get { self[TokeiPanelVisibleKey.self] }
        set { self[TokeiPanelVisibleKey.self] = newValue }
    }
}

/// 面板长时隐藏后的轻量清理信号：只触发 `KeepAliveSwitch` 卸载非当前子页，不唤醒整个 `StoreGate`。
final class PanelTrimModel: ObservableObject {
    @Published var token: Int = 0
}

// MARK: - 页内切换（不重建）

/// 页面里的「A | B」切换（如统计页的额度 | 用量）：看过的那几页都留着，切换只是显示其中一页，
/// 不重新搭建、不重新加载，所以分段控件的镜片动画不会被换页的重活卡住。
/// 新显示的那页只淡入（同切页节奏，不移动），被藏起来的页不占高度、不响应点击。
struct KeepAliveSwitch<ID: Hashable, Content: View>: View {
    var selection: ID
    var ids: [ID]
    @ObservedObject var trimModel: PanelTrimModel
    @ViewBuilder var content: (ID) -> Content
    @State private var visited: Set<ID> = []
    /// 刚被换下去、还在淡出的那页：淡出的 0.1 秒里仍占着位置、叠在新页下面，
    /// 不会一下子缩没，中间就不会闪一帧空白。
    @State private var leaving: ID?
    @State private var current: ID?

    init(selection: ID, ids: [ID], trimModel: PanelTrimModel = PanelTrimModel(),
         @ViewBuilder content: @escaping (ID) -> Content) {
        self.selection = selection
        self.ids = ids
        self._trimModel = ObservedObject(wrappedValue: trimModel)
        self.content = content
    }

    var body: some View {
        ZStack(alignment: .top) {
            ForEach(ids, id: \.self) { id in
                if id == selection || visited.contains(id) {
                    let on = id == selection
                    let kept = on || id == leaving
                    content(id)
                        .frame(height: kept ? nil : 0, alignment: .top)
                        .clipped()
                        // 显示 / 藏起来时排版一步到位，不做动画——否则卡片、数字会从压扁的位置飞过来。
                        // 只在 `on` 变的那一下关掉动画，页面自己的数字滚动、展开收起照常。
                        .animation(nil, value: kept)
                        .opacity(on ? 1 : 0)
                        .animation(on ? Motion.page : Motion.pageOut, value: on)
                        .allowsHitTesting(on)
                        .accessibilityHidden(!on)
                        .zIndex(on ? 1 : 0)
                }
            }
        }
        .onAppear { visited.insert(selection); current = selection }
        .onChange(of: selection) { next in
            visited.insert(next)
            let old = current
            current = next
            leaving = old
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                if leaving == old { leaving = nil }
            }
        }
        .onChange(of: trimModel.token) { _ in
            visited = [selection]
            leaving = nil
            current = selection
        }
    }
}

// MARK: - 卡片依次浮现

/// 视图第一次出现时从下方 10pt 淡入，`index` 越大越晚。
/// 离屏截图（ImageRenderer）里不会触发 onAppear，所以那边直接是最终状态。
private struct StaggerIn: ViewModifier {
    var index: Int
    @State private var shown = RenderMode.offscreen

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || Motion.reduced ? 0 : 10)
            .onAppear {
                guard !shown else { return }
                withAnimation(Motion.stagger(index)) { shown = true }
            }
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
