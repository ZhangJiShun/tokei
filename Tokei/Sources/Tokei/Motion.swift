import SwiftUI
import AppKit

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
    /// 旧页面很快淡出，让位给新页面。
    static var pageOut: Animation { reduced ? fade : .easeIn(duration: 0.14) }
    /// 数值变化：数字滚动、文字淡换。
    static var value: Animation { reduced ? fade : .easeOut(duration: 0.5) }
    /// 环和进度条从旧值长到新值。
    static var ring: Animation { reduced ? fade : .timingCurve(0.4, 0, 0.2, 1, duration: 0.85) }
    /// 背景色（切换表盘工具）渐变。
    static var tint: Animation { reduced ? fade : .easeInOut(duration: 0.7) }
    /// 换皮肤（每天 0 点轮换、设置里换一套）：新背景 1.2 秒淡入。
    static var skin: Animation { reduced ? fade : .easeInOut(duration: 1.2) }
    /// 展开 / 收起。
    static var expand: Animation { reduced ? fade : .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.32) }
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
    /// 庆祝类的弹出（成就徽标）：偏弹的弹簧。「减少动态效果」时调用方应直接跳过这类动画。
    static var pop: Animation { .spring(response: 0.45, dampingFraction: 0.5) }
    /// 成就徽标上扫过的一道微光。
    /// 清洁键盘：按住解锁时进度匀速填满；松手后很快退回。
    static func holdFill(_ seconds: Double) -> Animation { .linear(duration: seconds) }
    static var holdRelease: Animation { .easeOut(duration: 0.2) }

    static var shine: Animation { .easeInOut(duration: 0.8) }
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
        .asymmetric(insertion: AnyTransition.opacity.animation(page),
                    removal: AnyTransition.opacity.animation(pageOut))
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
}

// MARK: - 骨架屏（首次加载）

/// 内容还没到时的占位块，带一道缓缓扫过的微光。系统「减少动态效果」时只是一块静止的底色。
struct SkeletonBlock: View {
    var height: CGFloat
    var radius: CGFloat = 12

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(Theme.controlFill)
            .frame(height: height)
            .overlay {
                if !Motion.reduced && !RenderMode.offscreen {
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
