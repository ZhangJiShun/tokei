import SwiftUI
import AppKit

// MARK: - 液态玻璃皮肤（2026-11-08 效果图 tokei-redesign-液态玻璃）
// 只换材质：半透明底 + 斜向高光 + 上亮下暗的亮边 + 柔和投影。不加背景模糊（面板本身已是一层毛玻璃，
// 卡片再模糊会嵌套），所以离屏截图和真实窗口长得一样。尺寸、间距全部沿用原组件。

/// 普通卡片的底（数据页、回顾这类自己画底的卡片用）：原皮肤 = 中性半透明 + 细边；液态玻璃 = 玻璃面。
struct CardChrome: View {
    var radius: CGFloat
    var gradientEdge = false
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if Theme.liquid {
            LiquidContentSurface(shape: shape)
        } else {
            shape.fill(Theme.cardFill).overlay(shape.strokeBorder(
                gradientEdge ? AnyShapeStyle(LinearGradient(colors: [Theme.cardHighlight, Theme.cardEdge], startPoint: .top, endPoint: .bottom))
                             : AnyShapeStyle(Theme.cardEdge), lineWidth: 0.5))
        }
    }
}

/// 液态玻璃皮肤里「内容层」卡片的底：`Card`、`CardChrome`、`glassCard` 三个入口共用，所有页面的内容卡片都走这里。
/// 苹果 HIG：液态玻璃只给控件层、不给内容层；深色下上层只能比下层「亮一档」，白色层层叠会把整块提灰。
/// 所以深色时：略沉的暗底 + 0.5pt 发丝边，不要光泽、不要投影；分段控件的选中镜片仍是液态玻璃，浮在卡上。
/// 浅色时和 `LiquidGlassSurface` 完全一样。
struct LiquidContentSurface<S: InsettableShape>: View {
    var shape: S
    /// 浅色照旧传给玻璃面；深色下大于 1 视为悬停，只微微提亮。
    var lift: Double = 1
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        if scheme == .dark {
            shape.fill(Theme.contentCardFillDark)
                .overlay(shape.fill(Color.white.opacity(lift > 1 ? Theme.contentCardHoverLiftDark : 0)))
                .overlay(shape.strokeBorder(LinearGradient(colors: [Theme.contentCardEdgeTopDark, Theme.contentCardEdgeBottomDark],
                                                           startPoint: .top, endPoint: .bottom), lineWidth: 0.5))
        } else {
            LiquidGlassSurface(shape: shape, lift: lift)
        }
    }
}

/// 液态玻璃分段控件的「槽」：深色下是凹进去的暗槽 + 发丝边，选中镜片仍是液态玻璃、浮在槽上；浅色同原来的玻璃槽。
struct LiquidTrackSurface<S: InsettableShape>: View {
    var shape: S
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        if scheme == .dark {
            shape.fill(Theme.trackGrooveFillDark)
                .overlay(shape.strokeBorder(LinearGradient(colors: [Theme.trackGrooveEdgeTopDark, Theme.trackGrooveEdgeBottomDark],
                                                           startPoint: .top, endPoint: .bottom), lineWidth: 0.5))
        } else {
            LiquidGlassSurface(shape: shape, lift: 0.75)
        }
    }
}

/// 液态玻璃皮肤里单独立着的小控件的底：筛选胶囊（未选中）、下拉按钮、图标按钮悬停。
/// 深色下不叠白玻璃，只是很淡的一层 + 0.5pt 细边（上亮下淡），悬停稍亮；选中的仍用镜片（`LiquidSelectionLens`），
/// 所以「选中更深、带亮弧」和「未选中只是一圈细边」能一眼分清。浅色同原来的玻璃面。
struct LiquidControlSurface<S: InsettableShape>: View {
    var shape: S
    var lift: Double = 0.8
    var hover = false
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        if scheme == .dark {
            shape.fill(Color.white.opacity(hover ? Theme.controlSurfaceHoverDark : Theme.controlSurfaceFillDark))
                .overlay(shape.strokeBorder(LinearGradient(colors: [Theme.controlSurfaceEdgeTopDark, Theme.controlSurfaceEdgeBottomDark],
                                                           startPoint: .top, endPoint: .bottom), lineWidth: 0.5))
        } else {
            LiquidGlassSurface(shape: shape, lift: lift)
        }
    }
}

/// 液态玻璃的面：lift 越大越「浮」（底更亮、投影更深）；卡片 1，控件槽 0.75，悬停 1.25。
struct LiquidGlassSurface<S: InsettableShape>: View {
    var shape: S
    var lift: Double = 1
    var body: some View {
        shape.fill(Color(light: .white.opacity(0.40 + 0.10 * lift), dark: .white.opacity(0.055 + 0.03 * lift)))
            .overlay(shape.fill(LinearGradient(stops: [
                .init(color: Color(light: .white.opacity(0.42), dark: .white.opacity(0.12)), location: 0),
                .init(color: .white.opacity(0), location: 0.34),
                .init(color: .white.opacity(0), location: 0.72),
                .init(color: Color(light: .white.opacity(0.16), dark: .white.opacity(0.05)), location: 1),
            ], startPoint: .topLeading, endPoint: .bottomTrailing)))
            .overlay(shape.strokeBorder(LinearGradient(colors: [
                Color(light: .white.opacity(0.95), dark: .white.opacity(0.24)),
                Color(light: .white.opacity(0.35), dark: .white.opacity(0.06)),
            ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
            .shadow(color: Color(light: Color(red: 0.16, green: 0.2, blue: 0.35).opacity(0.10 * lift), dark: .black.opacity(0.32 * lift)),
                    radius: 10 * lift, y: 4 * lift)
    }
}

/// 液态玻璃的「切换」手感（2026-11-08 效果图 v10 定稿；底部标签栏、分段控件、表盘工具切换共用）。
/// 一次切换 0.42 秒（2026-12-04 方案 4「节奏收紧」，原来 0.6 秒）：镜片鼓起、由内发光 → 横向拉到最长（和镜片
/// 最快的那一刻对齐，约 0.09 秒）→ 略窄一点回弹 → 静止。图标放大减弱、峰值不再前后错开；彩虹边和棱镜错位保持原来的亮度
/// （12-04 一度减半，用户反馈「彩虹弥散效果没了」后恢复，只跟着变短）。
/// 每一帧都按时间从关键帧曲线上取值（`TimelineView`，跟随屏幕刷新率，120Hz 屏就是 120 帧），
/// 关键帧之间用单调三次插值连起来，速度连续，不会像分段动画那样在接缝处顿一下。
/// 拖动时镜片「被拿起来」：保持略鼓、发光、彩虹边（`held`）。
struct LiquidFXValues: Equatable {
    var lensScale = CGSize(width: 1, height: 1)
    var barScale = CGSize(width: 1, height: 1)
    var rim: Double = 0
    var rimAngle: Double = 180
    var glow: Double = 0
    var depth: Double = 0
    var iconScale: CGFloat = 1
    var prism: Double = 0
    var labelDrop: CGFloat = 0

    static let rest = LiquidFXValues()
    /// 拖动中：镜片被拿起来。
    static let held = LiquidFXValues(lensScale: CGSize(width: 1.16, height: 1.12), barScale: CGSize(width: 1.012, height: 1.03),
                                     rim: 0.45, rimAngle: 230, glow: 0.35, depth: 1, iconScale: 1.12, prism: 0.3, labelDrop: 0.8)
    static let duration: Double = 0.42

    /// 时间 t（0…1，占 0.42 秒的比例）上的取值。镜片位移是约 0.38 秒停稳的弹簧（`Motion.liquidSlide`），
    /// 拉伸的峰值放在 0.22（约 0.09 秒）——正是弹簧跑得最快的时候；整条不再鼓（barScale 恒为 1）。
    static func at(_ t: Double) -> LiquidFXValues {
        let t = min(max(t, 0), 1)
        return LiquidFXValues(
            lensScale: CGSize(width: curve([(0, 1), (0.22, 1.24), (0.5, 1.06), (0.75, 0.98), (1, 1)], t),
                              height: curve([(0, 1), (0.22, 1.08), (0.5, 1.02), (1, 1)], t)),
            rim: curve([(0, 0), (0.12, 0.55), (0.7, 0.3), (1, 0)], t),
            rimAngle: 180 + 120 * t,
            glow: curve([(0, 0.7), (0.35, 0.3), (0.85, 0), (1, 0)], t),
            depth: curve([(0, 0), (0.25, 1), (1, 0)], t),
            iconScale: curve([(0, 1), (0.3, 1.16), (0.65, 0.985), (1, 1)], t),
            prism: curve([(0, 0), (0.2, 0.6), (0.35, 0.55), (0.6, 0), (1, 0)], t),
            labelDrop: curve([(0, 0), (0.3, 0.8), (1, 0)], t))
    }

    /// 两组取值之间按 k（0…1）过渡：拿起、放下时从当前样子平滑接过去，不跳。
    static func mix(_ a: LiquidFXValues, _ b: LiquidFXValues, _ k: Double) -> LiquidFXValues {
        let k = min(max(k, 0), 1)
        func m(_ x: Double, _ y: Double) -> Double { x + (y - x) * k }
        func m(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * CGFloat(k) }
        return LiquidFXValues(lensScale: CGSize(width: m(a.lensScale.width, b.lensScale.width), height: m(a.lensScale.height, b.lensScale.height)),
                              barScale: CGSize(width: m(a.barScale.width, b.barScale.width), height: m(a.barScale.height, b.barScale.height)),
                              rim: m(a.rim, b.rim), rimAngle: m(a.rimAngle, b.rimAngle), glow: m(a.glow, b.glow), depth: m(a.depth, b.depth),
                              iconScale: m(a.iconScale, b.iconScale), prism: m(a.prism, b.prism), labelDrop: m(a.labelDrop, b.labelDrop))
    }

    /// 按控件大小缩小幅度（缩放类只缩「离 1 的距离」）。
    func scaled(_ k: CGFloat) -> LiquidFXValues {
        var v = self
        v.lensScale = CGSize(width: 1 + (lensScale.width - 1) * k, height: 1 + (lensScale.height - 1) * k)
        v.barScale = CGSize(width: 1 + (barScale.width - 1) * k, height: 1 + (barScale.height - 1) * k)
        v.iconScale = 1 + (iconScale - 1) * k
        v.labelDrop = labelDrop * k
        return v
    }

    /// 离屏截图专用：`TOKEI_LIQUID_FX=0…1` 让切换动效停在那一刻（如 0.5 = 拉伸最长），方便看镜片拉伸、发光、彩虹边。
    static let shotTime: Double? = ProcessInfo.processInfo.environment["TOKEI_LIQUID_FX"].flatMap(Double.init)

    /// 单调三次插值（Fritsch–Carlson）：过每个关键帧、不越过相邻关键帧、速度连续。
    private static func curve(_ keys: [(Double, Double)], _ t: Double) -> Double {
        guard let last = keys.last else { return 0 }
        if t <= keys[0].0 { return keys[0].1 }
        if t >= last.0 { return last.1 }
        let n = keys.count
        var slopes = [Double](repeating: 0, count: n - 1)
        for i in 0..<(n - 1) { slopes[i] = (keys[i + 1].1 - keys[i].1) / (keys[i + 1].0 - keys[i].0) }
        var tangents = [Double](repeating: 0, count: n)
        tangents[0] = slopes[0]; tangents[n - 1] = slopes[n - 2]
        for i in 1..<(n - 1) { tangents[i] = slopes[i - 1] * slopes[i] <= 0 ? 0 : (slopes[i - 1] + slopes[i]) / 2 }
        for i in 0..<(n - 1) where slopes[i] == 0 { tangents[i] = 0; tangents[i + 1] = 0 }
        var i = 0
        while i < n - 2 && t > keys[i + 1].0 { i += 1 }
        let h = keys[i + 1].0 - keys[i].0, s = (t - keys[i].0) / h
        let s2 = s * s, s3 = s2 * s
        return (2 * s3 - 3 * s2 + 1) * keys[i].1 + (s3 - 2 * s2 + s) * h * tangents[i]
            + (-2 * s3 + 3 * s2) * keys[i + 1].1 + (s3 - s2) * h * tangents[i + 1]
    }
}

/// 播放一次切换动效（`LiquidFXValues.duration`，0.42 秒）的计时器：`trigger` 变了就从头播；播完自动停（不播时 TimelineView 暂停，不耗电）。
/// 用在不能拖动的切换上（胶囊一排的选项、表盘工具块）。
struct LiquidFXTimeline<Trigger: Equatable, Content: View>: View {
    var trigger: Trigger
    var enabled: Bool
    var content: (LiquidFXValues) -> Content
    @State private var start: Date?

    private struct TriggerState: Equatable {
        var trigger: Trigger
        var enabled: Bool
    }

    init(trigger: Trigger, enabled: Bool = true, @ViewBuilder content: @escaping (LiquidFXValues) -> Content) {
        self.trigger = trigger; self.enabled = enabled; self.content = content
    }

    var body: some View {
        // 跟随屏幕刷新率（120Hz 屏就是 120 帧）：和镜片位移同一个节拍，形状不比位置慢一拍（2026-12-04 撤掉 60 帧上限）。
        TimelineView(.animation(minimumInterval: nil, paused: start == nil)) { context in
            content(values(at: context.date))
        }
        .onChange(of: TriggerState(trigger: trigger, enabled: enabled)) { next in
            guard next.trigger != trigger, next.enabled, !Motion.reduced else { return }
            let begin = Date()
            start = begin
            DispatchQueue.main.asyncAfter(deadline: .now() + LiquidFXValues.duration + 0.05) {
                if start == begin { start = nil }
            }
        }
    }

    private func values(at date: Date) -> LiquidFXValues {
        if let shot = LiquidFXValues.shotTime, enabled { return .at(shot) }
        guard let start else { return .rest }
        return .at(date.timeIntervalSince(start) / LiquidFXValues.duration)
    }
}

/// 液态玻璃的「切换条」：一排等宽格子 + 一颗镜片。
/// - 点格子：镜片用弹簧滑过去（轻轻回弹一次），同时播放切换动效。
/// - 拖动（按住镜片或条上任意位置拖）：镜片被「拿起来」跟着鼠标走，经过的格子跟着高亮；松手吸到最近的格子并选中它。
/// 底部标签栏、总览顶部日期、设置 / 额度 / 数据页的分段控件都用它（2026-11-09 用户要求：所有切换都能拖）。
///
/// 性能（2026-11-09 用户反馈切换卡顿后重做）：
/// - 镜片的位置交给系统动画（`Motion.liquidSlide`，弹簧），每帧只动一个位移，最轻；
///   而且镜片的位移放在逐帧计时器的外面——放在里面时，计时器一启动就会打断位移动画，镜片直接跳到终点。
/// - 逐帧计算（拉伸、发光、彩虹边）只发生在镜片自己身上；新图标的放大只发生在新选中的那一格上；
///   其他格子在切换时不重算。整条不再鼓一下（2026-12-04 去掉）。
///
/// 顺序（2026-12-04 方案 4，效果图 https://claude.ai/artifact/7FSuau5xigMdfCHbGDht3m）：
/// 换内容可能是重活（第一次搭统计页占住界面线程 0.11–0.17 秒），这期间 SwiftUI 的动画全部停住。12-03 的改法是
/// 每次都先等内容搭好再滑，代价是每次起步前都停 0.18 秒左右（装机后用户反馈「卡顿停滞」）。现在按内容是否已经搭好分两条路：
/// - 搭好了（`ready` 返回 true，默认）：按下那一帧镜片就起步、新格子同时高亮，这一帧提交完再通知外面换内容——
///   换的只是显示（整页留着、页内两半留着），很轻，镜片全程不被冻住；
/// - 还没搭好（整页第一次打开、页内另一半第一次切过去）：沿用 12-03 的三步——按下先高亮、镜片不动；
///   画出来后通知外面换内容；内容搭好、提交完镜片才滑。
/// 外面自己改了选中（别处跳页）：等那一轮提交完再滑。
struct LiquidTrack<Cell: View, Lens: View, Surface: View>: View {
    var count: Int
    /// 选中的格子；-1 表示这一排里没有选中项，镜片淡出。
    var selected: Int
    var spacing: CGFloat = 2
    /// 外壳到格子的内边距（镜片也在这个范围里）。
    var padding: CGFloat = 2
    /// 镜片比格子左右各宽多少。
    var lensOutset: CGFloat = 0
    /// 动效幅度（底部标签栏 0.8，分段控件 0.5）。
    var intensity: CGFloat = 1
    /// 格子自己要不要跑 `LiquidFXTimeline`（只有底栏之类会让图标放大、文字下沉的才需要，分段条设成 false 省掉冗余计时器）。
    var cellUsesFX: Bool = true
    /// 这一格的新内容是不是已经搭好（见上面「顺序」）：是就按下当帧起步；不是就等内容搭好再滑。
    /// 默认是：大多数切换只是换个数、换个显示。会触发搭整页的（底栏换页、统计「额度 | 用量」、资讯「热点 | 日报」）由调用方告诉它。
    var ready: (Int) -> Bool = { _ in true }
    var onSelect: (Int) -> Void
    /// 开始 / 结束拖动时通知外面。
    var onDragging: ((Bool) -> Void)? = nil
    var surface: () -> Surface
    var lens: (LiquidFXValues) -> Lens
    /// 格子内容：序号、是否高亮（被选中，或拖动时镜片正压在上面）、动效取值（只有新选中的格子收到非 rest）。
    var cell: (Int, Bool, LiquidFXValues) -> Cell

    @State private var pos: CGFloat = 0
    @State private var placed = false
    @State private var dragging = false
    @State private var dragBegan: Date?
    /// 按下时的位置：按下那一刻就选中（不等松开），挪开 3pt 以上才算拖动。
    @State private var pressX: CGFloat?
    /// 每次切换加一：镜片和新选中的那一格据此各自从头播放 0.42 秒的动效。
    @State private var fxTrigger = 0
    @State private var width: CGFloat = 0
    /// 按下了、正等外面换好内容的那一格：先按它高亮，镜片等内容换好再滑（见上面「顺序」，内容还没搭好的那条路）。
    @State private var pending: Int?
    /// 镜片已经先滑过去、外面还没换过来的那一格（内容已搭好的那条路）：高亮跟着镜片先到这一格。
    @State private var leading: Int?
    /// 外面传进来的选中，记在状态里：推迟执行的那几步要读到最新的值（结构体里的 `selected` 是按下那一刻的旧值）。
    @State private var current = -1
    /// 第几次按下：连点两格时，只让最后一次的「换好了」放下等待，前一次的不抢先把镜片滑走。
    @State private var pressSerial = 0
    /// 内容已经搭好、但外面还没正式换过来的那一格（整页切换要再等一轮才换页，见 `PanelView.go(to:)`）：
    /// 高亮先留在它上面，外面一换过来，镜片就和新页淡入同一刻起步。
    @State private var awaiting: Int?

    var body: some View {
        let lit = dragging ? min(max(Int(pos.rounded()), 0), count - 1) : (pending ?? awaiting ?? leading ?? selected)
        HStack(spacing: spacing) {
            ForEach(0..<count, id: \.self) { i in
                Group {
                    if cellUsesFX {
                        // 每格一个平时暂停的计时器：哪一格变成高亮（或切换时它正高亮），哪一格就播放一次图标放大、棱镜错位、文字下沉；
                        // 其他格子不跑计时器、不重算。
                        // 等内容换好、镜片起步时才播（pending 期间不播，不然按下就开始、搭页时冻住、起步时又重播一遍）。
                        LiquidFXTimeline(trigger: "\(fxTrigger)|\(i == lit)", enabled: i == lit && !dragging && pending == nil && awaiting == nil) { fx in
                            cell(i, i == lit, i == lit ? fx.scaled(intensity) : .rest)
                        }
                    } else {
                        cell(i, i == lit, .rest)
                    }
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
        }
        .background(alignment: .leading) { lensLayer }
        .background(GeometryReader { g in Color.clear.preference(key: LiquidTrackWidthKey.self, value: g.size.width) })
        .onPreferenceChange(LiquidTrackWidthKey.self) { width = $0 }
        .gesture(drag)
        .padding(padding)
        .background(surface())
        .onAppear {
            current = selected
            if !placed { pos = CGFloat(max(selected, 0)); placed = true }
        }
        .onChange(of: selected) { value in
            current = value
            // 镜片已经先滑到这一格（内容已搭好的那条路）：外面跟上了，什么都不用动。
            if let leading, leading == value { return }
            // 点出来的、内容已搭好正等外面换过来：外面这一刻正式换页（新页开始淡入），镜片同一刻滑。
            if let awaiting, awaiting == value {
                self.awaiting = nil
                // 直接用 value：同一次更新里刚写的 @State 马上读回来可能还是旧值。
                if !dragging, pos != CGFloat(value) { move(to: CGFloat(value)) }
                return
            }
            // 点出来的、还在等内容换好：等 `settle` 再滑。外面自己改了选中（比如别处跳到设置页）：
            // 也等这一轮提交完再滑，这一轮里往往有换页的重活。
            guard pending == nil, awaiting == nil, !dragging, value >= 0 else { return }
            Motion.afterCommit { slideToCurrent() }
        }
    }

    private var cellWidth: CGFloat {
        count > 0 ? max(0, (width - spacing * CGFloat(count - 1)) / CGFloat(count)) : 0
    }

    /// 镜片：位移在计时器外面（系统动画平滑插值），拉伸 / 发光 / 彩虹边在里面逐帧算。
    private var lensLayer: some View {
        let w = cellWidth
        return LiquidLensTimeline(trigger: fxTrigger, heldSince: dragBegan) { fx in
            lens(fx.scaled(intensity))
        }
        .frame(width: w + lensOutset * 2)
        .offset(x: (placed ? pos : CGFloat(max(selected, 0))) * (w + spacing) - lensOutset)
        .opacity(selected >= 0 || dragging ? 1 : 0)
        .animation(Motion.hover, value: selected >= 0 || dragging)
        .allowsHitTesting(false)
    }

    /// 一个手势管点和拖：按下立刻选中那一格（镜片马上开始滑，像系统分段控件一样不等松开），
    /// 按住挪开 3pt 以上变成拖动，镜片跟手；松手吸到最近一格。
    private var drag: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                guard cellWidth > 0 else { return }
                if pressX == nil {
                    pressX = value.startLocation.x
                    choose(cellIndex(at: value.startLocation.x))
                    return
                }
                if !dragging {
                    guard abs(value.location.x - (pressX ?? 0)) >= 3 else { return }
                    dragging = true; dragBegan = Date(); onDragging?(true)
                }
                let raw = (value.location.x - cellWidth / 2) / (cellWidth + spacing)
                // 拖出两头时有一点阻力（橡皮筋），不会整颗拖出去。
                let lo: CGFloat = 0, hi = CGFloat(count - 1)
                let clamped = raw < lo ? lo - min(0.25, (lo - raw) * 0.3) : (raw > hi ? hi + min(0.25, (raw - hi) * 0.3) : raw)
                pos = clamped   // 拖动时镜片直接跟手（不套动画）
            }
            .onEnded { value in
                pressX = nil
                guard dragging else { return }
                let predicted = (value.predictedEndLocation.x - cellWidth / 2) / (cellWidth + spacing)
                let target = min(max(Int(((pos + (predicted - pos) * 0.25)).rounded()), 0), count - 1)
                dragging = false
                dragBegan = nil
                onDragging?(false)
                // 拖到别的格子：和点一样（内容搭好了就直接吸过去，没搭好就先高亮、换内容，换好再吸过去）；拖回原格子直接吸回去。
                // 「原格子」是正在进行的选择（按下那一刻已经选了按下的格子），不是外面还没换过来的旧选中——
                // 不然按下 B、拖回 A 松手，B 那次照样走完，停在和松手位置相反的页（审查发现）。
                let effective = pending ?? awaiting ?? leading ?? selected
                if target != effective { choose(target) } else { move(to: CGFloat(target)) }
            }
    }

    private func cellIndex(at x: CGFloat) -> Int {
        min(max(Int(x / max(1, cellWidth + spacing)), 0), count - 1)
    }

    /// 见上面「顺序」。内容已搭好：这一帧镜片起步、新格子高亮，画出来后通知外面换内容。
    /// 还没搭好：这一帧先高亮新格子；画出来后通知外面换内容；内容换好提交完，镜片再滑。
    private func choose(_ index: Int) {
        guard index != (pending ?? awaiting ?? leading ?? selected) else { return }
        awaiting = nil
        pressSerial &+= 1
        let serial = pressSerial
        if ready(index) {
            pending = nil
            leading = index
            move(to: CGFloat(index))
            Motion.switchInOrder(select: { onSelect(index) },
                                 settle: { if serial == pressSerial { release(index) } })
            return
        }
        leading = nil
        pending = index
        Motion.switchInOrder(select: { onSelect(index) },
                             settle: { if serial == pressSerial { settle(index) } })
    }

    /// 镜片先走的那条路收尾：外面已经换过来就结束；还没换过来（整页切换的第二步在下一轮）再等一轮，
    /// 还没换过来就是外面没接受这次选择，镜片滑回外面现在的选中。
    private func release(_ index: Int) {
        guard leading == index else { return }
        guard current != index else { leading = nil; return }
        Motion.afterCommit {
            guard leading == index else { return }
            leading = nil
            slideToCurrent()
        }
    }

    /// 内容换好了：放下「等待」，镜片滑到外面现在的选中。
    /// 外面还没换过来（整页切换的第二步和这里在同一轮）：高亮留在新格子上等它（见 `awaiting`）；
    /// 再过一轮还没换过来，就是外面没接受这次选择，回到原来那格。
    private func settle(_ index: Int) {
        pending = nil
        guard current != index else { slideToCurrent(); return }
        awaiting = index
        Motion.afterCommit {
            guard awaiting == index else { return }
            awaiting = nil
            slideToCurrent()
        }
    }

    private func slideToCurrent() {
        guard pending == nil, awaiting == nil, leading == nil, !dragging, current >= 0, pos != CGFloat(current) else { return }
        move(to: CGFloat(current))
    }

    /// 镜片用弹簧滑到 target，同时播放切换动效（整条不再鼓一下，2026-12-04）。
    private func move(to target: CGFloat) {
        withAnimation(Motion.liquidSlide) { pos = target }
        guard !Motion.reduced else { return }
        fxTrigger += 1
    }
}

/// 镜片自己的计时器：切换时播放 0.42 秒动效；拖动时保持「拿起来」的样子。不播时暂停。
private struct LiquidLensTimeline<Content: View>: View {
    var trigger: Int
    var heldSince: Date?
    var content: (LiquidFXValues) -> Content
    @State private var start: Date?

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: start == nil && heldSince == nil)) { context in
            content(values(at: context.date))
        }
        .onChange(of: trigger) { _ in
            guard !Motion.reduced else { return }
            let begin = Date()
            start = begin
            DispatchQueue.main.asyncAfter(deadline: .now() + LiquidFXValues.duration + 0.05) {
                if start == begin { start = nil }
            }
        }
    }

    private func values(at date: Date) -> LiquidFXValues {
        if let shot = LiquidFXValues.shotTime { return .at(shot) }
        if let heldSince { return .mix(.rest, .held, date.timeIntervalSince(heldSince) / 0.12) }
        guard let start else { return .rest }
        return .at(date.timeIntervalSince(start) / LiquidFXValues.duration)
    }
}

private struct LiquidTrackWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// 选中镜片：灰色半透明 + 内圈白边 + 左上高光；切换时按动效取值拉伸、由内发光、闪彩虹边、阴影加深。
/// `filled` 为 false 时只画动效层（用在已有选中样式的块上）。
struct LiquidSelectionLens<S: InsettableShape>: View {
    var shape: S
    var fx: LiquidFXValues = .rest
    var filled = true

    private static var rainbow: [Color] {
        [Color(red: 1, green: 0.27, blue: 0.55), Color(red: 1, green: 0.78, blue: 0.24), Color(red: 0.31, green: 0.90, blue: 0.63),
         Color(red: 0.24, green: 0.67, blue: 1), Color(red: 0.67, green: 0.35, blue: 1), Color(red: 1, green: 0.27, blue: 0.55)]
    }

    var body: some View {
        let d = fx.depth
        return ZStack {
            if filled {
                shape.fill(Color(light: Color(red: 120 / 255, green: 120 / 255, blue: 135 / 255).opacity(0.15), dark: .black.opacity(0.34)))
                    .overlay(shape.strokeBorder(Color(light: .white.opacity(0.6 + 0.2 * d), dark: .white.opacity(0.14 + 0.1 * d)), lineWidth: 1))
                    // 光从左上来：左上一道亮弧，右下略暗。
                    .overlay(shape.strokeBorder(LinearGradient(stops: [
                        .init(color: Color(light: .white.opacity(0.95), dark: .white.opacity(0.45)), location: 0),
                        .init(color: .white.opacity(0), location: 0.35),
                        .init(color: .black.opacity(0), location: 0.7),
                        .init(color: Color(light: .black.opacity(0.10), dark: .black.opacity(0.35)), location: 1),
                    ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1.2))
            }
            if fx.glow > 0.001 {
                shape.fill(RadialGradient(colors: [Color(light: .white.opacity(0.85), dark: .white.opacity(0.3)), .white.opacity(0)],
                                          center: UnitPoint(x: 0.5, y: 0.55), startRadius: 0, endRadius: 28))
                    .opacity(fx.glow)
            }
            if fx.rim > 0.001 {
                // 不加模糊：模糊每帧都要重画，是切换时掉帧的来源之一。
                // 彩虹边转圈：圆锥渐变只画一次、整块转（转动交给图层合成），描边当遮罩。原来每帧按新角度在界面线程上
                // 用 CPU 重画一遍圆锥渐变（2026-12-03 采样：镜片动画里单这一项就占了不少）。圆锥渐变绕中心转和改起始角度
                // 看起来一样。渐变画成边长等于对角线的正方形再转，转到任何角度都盖得住整个镜片
                // （分段条的镜片宽高比能到 7:1，只按比例放大会在两头漏掉一截，审查发现）。
                GeometryReader { g in
                    let side = (g.size.width * g.size.width + g.size.height * g.size.height).squareRoot()
                    let wheel = AngularGradient(colors: Self.rainbow, center: .center)
                        .frame(width: side, height: side)
                    Group {
                        if RenderMode.offscreen {
                            wheel
                        } else {
                            // 圆锥渐变缓存成一张纹理再交给图层旋转，避免每帧在主线程按像素重画一遍。
                            wheel.drawingGroup()
                        }
                    }
                    .rotationEffect(.degrees(fx.rimAngle))
                    .position(x: g.size.width / 2, y: g.size.height / 2)
                }
                .mask(shape.strokeBorder(Color.white, lineWidth: 1))
                .opacity(fx.rim)
                .allowsHitTesting(false)
            }
        }
        // 阴影半径固定（只在透明度上渐变），避免每一帧按新半径重算一次模糊卷积。
        .shadow(color: Color(light: Color(red: 30 / 255, green: 40 / 255, blue: 70 / 255).opacity(0.16 * d), dark: .black.opacity(0.5 * d)),
                radius: d > 0.001 ? 6 : 0, y: d > 0.001 ? 4 : 0)
        .scaleEffect(x: fx.lensScale.width, y: fx.lensScale.height)
    }
}

/// 新选中图标的「放大 + 棱镜错位 + 回弹」（右粉、左青、上黄三层错开）；不动时不画错位层。
struct LiquidIconPop: ViewModifier {
    var fx: LiquidFXValues
    func body(content: Content) -> some View {
        let p = fx.prism
        if p > 0.001 {
            content
                .shadow(color: Color(red: 1, green: 0.16, blue: 0.47).opacity(0.6 * p), radius: 0, x: 1.2)
                .shadow(color: Color(red: 0, green: 0.67, blue: 1).opacity(0.6 * p), radius: 0, x: -1.2)
                .shadow(color: Color(red: 1, green: 0.82, blue: 0).opacity(0.45 * p), radius: 0, y: -1)
                .scaleEffect(fx.iconScale)
        } else {
            content.scaleEffect(fx.iconScale)
        }
    }
}

/// 液态玻璃开关：滑块是一颗横向的玻璃胶囊；按住时变大变透明（像透镜），松手弹到另一头。尺寸与原开关相同。
struct PanelSwitchButtonStyle: ButtonStyle {
    var isOn: Bool
    var width: CGFloat
    var height: CGFloat
    func makeBody(configuration: Configuration) -> some View {
        let pad: CGFloat = 1.5, kh = height - pad * 2, kw = (width * 0.62).rounded()
        let pressed = configuration.isPressed
        return ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule(style: .continuous)
                .fill(isOn ? Color(nsColor: .controlAccentColor) : Theme.switchOffFill)
                .overlay(Capsule(style: .continuous).strokeBorder(Color(light: .black.opacity(0.06), dark: .black.opacity(0.25)), lineWidth: 0.5))
            Capsule(style: .continuous)
                .fill(Color.white)
                .overlay(Capsule(style: .continuous).strokeBorder(Color.black.opacity(0.06), lineWidth: 0.5))
                .frame(width: kw, height: kh)
                .shadow(color: .black.opacity(0.18), radius: 1, y: 0.5)
                .shadow(color: .black.opacity(0.10), radius: 3, y: 1)
                // 按住时滑块略微拉长（和系统开关按下时一样），松手弹回。
                .scaleEffect(x: pressed ? 1.08 : 1, y: 1, anchor: isOn ? .trailing : .leading)
                .padding(pad)
        }
        .frame(width: width, height: height)
        .contentShape(Capsule())
        .animation(Motion.liquidKnob, value: pressed)
    }
}
