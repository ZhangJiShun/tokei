import SwiftUI
import AppKit

extension Color {
    /// 0xRRGGBB。
    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: alpha)
    }

    /// 浅色 / 深色各给一个值，随系统外观（或 `.environment(\.colorScheme)`）自动切换。
    init(light: Color, dark: Color) {
        self.init(nsColor: NSColor(name: nil, dynamicProvider: { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(isDark ? dark : light)
        }))
    }
}

extension Font {
    /// 数字：SF 等宽数字（tabular）。刷新时不左右抖动，又不像代码字体那样"终端味"。
    /// 只用于数值；标识符（模型名、路径、命令）仍用 `design: .monospaced`。
    static func num(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight).monospacedDigit()
    }
}

// 设计系统:颜色 / 间距 / 圆角集中定义,组件语义化复用。
enum Theme {
    static func fontSize(_ points: CGFloat) -> CGFloat {
        TextScaleChoice.scaled(points)
    }

    /// 工具品牌色。浅色外观下向黑色混入 10%，避免琥珀、浅蓝这类亮色在白玻璃上发虚；
    /// 深色外观保持原色。
    private static func ink(_ r: Double, _ g: Double, _ b: Double) -> Color {
        Color(nsColor: NSColor(name: nil, dynamicProvider: { appearance in
            let base = NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
            if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua { return base }
            return base.blended(withFraction: 0.10, of: .black) ?? base
        }))
    }

    private static func registeredColor(_ id: String) -> Color {
        guard let rgb = ToolRegistry.rgb(for: id) else { return tTertiary }
        return ink(rgb.r, rgb.g, rgb.b)
    }

    /// 任意工具 ID、采集器键名（如 `workbuddy_ai`/`grok_bot`）或展示名的统一品牌色入口。
    static func toolColor(for key: String, fallback: Color = tTertiary) -> Color {
        guard let rgb = ToolRegistry.rgb(for: key) else { return fallback }
        return ink(rgb.r, rgb.g, rgb.b)
    }

    static func toolNSColor(for key: String, fallback: NSColor = .secondaryLabelColor) -> NSColor {
        guard let rgb = ToolRegistry.rgb(for: key) else { return fallback }
        return NSColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1)
    }

    static let claude = registeredColor("claude")
    static let codex = registeredColor("codex")
    static let gemini = registeredColor("gemini")
    static let cursor = registeredColor("cursor")
    static let zed = registeredColor("zed")
    static let sub2api = registeredColor("sub2api")
    static let zai = registeredColor("zai")
    static let grok = registeredColor("grok")
    static let grokBot = registeredColor("grok-bot")
    static let doubaoWork = registeredColor("doubaowork")
    static let qoder = registeredColor("qoder")
    static let qoderwork = registeredColor("qoderwork")
    static let qodercli = registeredColor("qodercli")
    static let qodercliCN = registeredColor("qodercli_cn")
    static let hermes = registeredColor("hermes")
    static let zcode = registeredColor("zcode")
    static let mimocode = registeredColor("mimocode")
    static let openclaw = registeredColor("openclaw")
    static let pi = registeredColor("pi")
    static let primeAgent = registeredColor("prime_agent")
    static let workbuddy = registeredColor("workbuddy")
    static let workbuddyAI = registeredColor("workbuddy-ai")
    static let codebuddy = registeredColor("codebuddy")
    static let deepseekHarness = registeredColor("deepseek_harness")
    static let opencode = registeredColor("opencode")
    static let qwencode = registeredColor("qwencode")
    static let qwenwork = registeredColor("qwenwork")
    static let kimicode = registeredColor("kimicode")
    static let musecode = registeredColor("musecode")
    static let cmdcode = registeredColor("cmdcode")
    static let copilot = registeredColor("copilot")
    static let devin = registeredColor("devin")
    static let minimax = registeredColor("minimax")

    /// 所有页面统一的面板宽度（不再有 322 / 640 两套）。
    static let panelWidth: CGFloat = 380
    /// 面板四角的苹果连续曲率圆角半径（窗口、复制出来的图、离屏轮廓截图共用）。
    static let panelCornerRadius: CGFloat = 44
    /// 迷你悬停面板（宽 232）的独立连续圆角，按同比例收敛避免切角。
    static let miniPanelCornerRadius: CGFloat = 26
    /// 面板内悬浮弹层（快捷 / 提醒 / 额外重置 / 悬浮底栏「更多」菜单）共用圆角。
    static let popoverCornerRadius: CGFloat = 22
    /// 久坐提醒 HUD（320×80，内嵌 44pt 品牌标 r≈12.6 + 边距 12）同心圆角。
    static let hudCornerRadius: CGFloat = 24
    /// 总览「用量一体卡」圆角与内部时间分段边距。
    static let hubCardRadius: CGFloat = 24
    static let hubCardInset: CGFloat = 8
    /// 资讯页头条 / 日报首卡等重点大卡片圆角。
    static let featureCardRadius: CGFloat = 22
    /// 标准内容卡片圆角（账号 / 额度 / 设置 / 回顾 / 展开工具卡 / 单卡分享图共用）。
    static let cardRadius: CGFloat = 18
    /// 卡片内部次级嵌套卡圆角（热力图详情、额外重置说明卡）。
    static let subCardRadius: CGFloat = 14
    /// 标题栏为大圆角留出的左右 / 顶部安全内边距（真实面板与分享图头部共用）。
    static let headerHorizontalPad: CGFloat = 18
    static let headerTopPad: CGFloat = 15
    static let outerPad: CGFloat = 12
    static let cardSpacing: CGFloat = 10

    // MARK: 玻璃 Glass —— 苹果原生毛玻璃，深浅色、强调色都跟随系统
    // 所有页面都经由这些 token 取色，换肤只需改这里。
    /// 品牌珊瑚只留给 Logo；选中态、链接等交互色一律用强调色（玻璃 = 系统强调色，七曜皮肤 = 当天的颜色）。
    static var accent: Color { skinTokens.accent }
    /// 液态玻璃皮肤（独立皮肤，不参与七曜轮换）：只换材质和控件的样子，排版、尺寸、间距一律不变。
    static var liquid: Bool { SkinRuntime.current == .liquid }
    static let onAccent = Color.white

    // MARK: 皮肤（Skin.swift）—— 强调色、文字层级、轨道、分隔线按当前皮肤取值；玻璃 = 原来的值
    private struct SkinTokens {
        let accent, tPrimary, tSecondary, tTertiary, trackFill, separator: Color
    }
    private static var skinTokenCache: [PanelSkin: SkinTokens] = [:]
    private static var skinTokens: SkinTokens {
        let skin = SkinRuntime.current
        if let hit = skinTokenCache[skin] { return hit }
        let made = makeSkinTokens(skin)
        skinTokenCache[skin] = made
        return made
    }
    private static func makeSkinTokens(_ skin: PanelSkin) -> SkinTokens {
        guard let tones = skin.tones else {
            return SkinTokens(accent: .accentColor, tPrimary: Glass.tPrimary, tSecondary: Glass.tSecondary,
                              tTertiary: Glass.tTertiary, trackFill: Glass.trackFill, separator: Glass.separator)
        }
        // 七曜：文字用这套皮肤的墨色，三级透明度 7 套一致（主 90% / 次 64% / 弱 44%），哪天都一样好读。
        func ink(light: Double, dark: Double) -> Color {
            Color(light: tones.light.ink.color(light), dark: tones.dark.ink.color(dark))
        }
        return SkinTokens(
            accent: Color(light: tones.light.accent.color(), dark: tones.dark.accent.color()),
            tPrimary: ink(light: 0.90, dark: 0.90),
            tSecondary: ink(light: 0.64, dark: 0.64),
            tTertiary: ink(light: 0.44, dark: 0.44),
            trackFill: ink(light: 0.13, dark: 0.12),
            separator: ink(light: 0.11, dark: 0.09))
    }

    /// 品牌渐变：应用图标、面板标题栏方块、久坐提醒共用这一份（#F9B396 → #EE8A6E → #DC6450）。
    static var brand: LinearGradient {
        LinearGradient(colors: [Color(red: 0xF9 / 255, green: 0xB3 / 255, blue: 0x96 / 255),
                                Color(red: 0xEE / 255, green: 0x8A / 255, blue: 0x6E / 255),
                                Color(red: 0xDC / 255, green: 0x64 / 255, blue: 0x50 / 255)],
                       startPoint: .top, endPoint: .bottom)
    }

    // MARK: 文字层级（浅 / 深各一套，随系统切换）
    private static let labelGray = Color(red: 60 / 255, green: 60 / 255, blue: 67 / 255)
    private static let labelGrayDark = Color(red: 235 / 255, green: 235 / 255, blue: 245 / 255)
    /// 放在 tPrimary / tSecondary 这类随明暗翻转的实心底上的文字色：浅色模式白，深色模式近黑。
    static let badgeInk = Color(light: .white, dark: .black.opacity(0.82))
    /// 玻璃（原版）的文字层级与轨道、分隔线：不跟皮肤。悬停卡片始终是系统液态玻璃，直接用这一套。
    enum Glass {
        static let tPrimary   = Color(light: .black.opacity(0.86), dark: .white.opacity(0.90))
        static let tSecondary = Color(light: labelGray.opacity(0.70), dark: labelGrayDark.opacity(0.64))
        static let tTertiary  = Color(light: labelGray.opacity(0.54), dark: labelGrayDark.opacity(0.46))
        static let trackFill  = Color(light: fillGray.opacity(0.16), dark: fillGray.opacity(0.30))
        static let separator  = Color(light: labelGray.opacity(0.16), dark: .white.opacity(0.11))
    }
    static var tPrimary: Color   { skinTokens.tPrimary }
    static var tSecondary: Color { skinTokens.tSecondary }
    static var tTertiary: Color  { skinTokens.tTertiary }

    // MARK: 材质与控件
    /// 控件底（分段控件槽、进度条轨道、按钮）：系统填充灰。
    private static let fillGray = Color(red: 120 / 255, green: 120 / 255, blue: 128 / 255)
    static let controlFill = Color(light: fillGray.opacity(0.14), dark: fillGray.opacity(0.26))
    static let controlFillStrong = Color(light: fillGray.opacity(0.22), dark: fillGray.opacity(0.36))
    /// 开关「关」的轨道：系统填充灰（与原生 NSSwitch 关闭态一致）。
    static let switchOffFill = Color(light: fillGray.opacity(0.22), dark: fillGray.opacity(0.36))
    static var trackFill: Color { skinTokens.trackFill }
    static let segmentThumb = Color(light: .white, dark: .white.opacity(0.30))
    static var separator: Color { skinTokens.separator }
    /// 七曜皮肤的底部标签栏胶囊底色（皮肤底色的下端）；玻璃皮肤没有场景，返回 nil。
    static var tabBarWash: Color? {
        guard let t = SkinRuntime.current.tones else { return nil }
        return Color(light: t.light.baseBottom.color(), dark: t.dark.baseBottom.color())
    }

    /// 卡片：玻璃上一层很淡的中性半透明。不再模糊，避免嵌套模糊。
    static let cardFill = Color(light: .white.opacity(0.60), dark: .white.opacity(0.075))
    static let cardFillHover = Color(light: .white.opacity(0.76), dark: .white.opacity(0.105))
    static let cardEdge = Color(light: .black.opacity(0.055), dark: .white.opacity(0.075))
    static let cardHighlight = Color(light: .white.opacity(0.95), dark: .white.opacity(0.11))

    /// 液态玻璃皮肤「内容层」卡片的深色值（2026-11-25，`LiquidContentSurface` 用）：
    /// 深色下内容层要比面板背景略沉，不叠白；只留 0.5pt 发丝边（上 9% → 下 3.5%）。浅色不用这几个值。
    static let contentCardFillDark = Color.black.opacity(0.16)
    static let contentCardEdgeTopDark = Color.white.opacity(0.09)
    static let contentCardEdgeBottomDark = Color.white.opacity(0.035)
    /// 悬浮标签栏深色底（`FloatingGlass`）：取实机里总览大卡（面板毛玻璃 + 黑 16%）的平均色，偏一点面板的冷紫。
    /// 完全不透明：「更多」菜单只有这一层底，94% 时底下的白字还能隐约看见（装机实测）。不用系统毛玻璃，
    /// 因为它跟不上展开 / 折叠的变形，前几帧会没有底色。
    static let floatingBarFillDark = Color(red: 38 / 255, green: 32 / 255, blue: 37 / 255)
    /// 深色内容卡片悬停时叠的白（只微微提亮，不浮起）。
    static let contentCardHoverLiftDark = 0.03
    /// 液态分段控件的槽（`LiquidTrackSurface`）深色值：浅浅的凹槽，上边暗、下边亮一点；选中镜片仍是玻璃。
    static let trackGrooveFillDark = Color.black.opacity(0.12)
    static let trackGrooveEdgeTopDark = Color.white.opacity(0.04)
    static let trackGrooveEdgeBottomDark = Color.white.opacity(0.09)
    /// 液态单独小控件（`LiquidControlSurface`：筛选胶囊、下拉按钮、图标按钮悬停）深色值：淡底 + 上亮下淡的细边。
    static let controlSurfaceFillDark = 0.035
    static let controlSurfaceHoverDark = 0.07
    static let controlSurfaceEdgeTopDark = Color.white.opacity(0.13)
    static let controlSurfaceEdgeBottomDark = Color.white.opacity(0.05)

    /// 图表悬停气泡：浅色下是白，深色下是深灰蓝；文字色随之自动切换。
    static let bubbleFill = Color(light: .white.opacity(0.96), dark: Color(red: 0.10, green: 0.11, blue: 0.14).opacity(0.96))
    static let bubbleEdge = Color(light: .black.opacity(0.10), dark: .white.opacity(0.14))
    static let gridLine = Color.primary.opacity(0.08)

    /// 预警色：系统的橙、红、绿。
    static let warnOrange = Color.orange
    static let warnRed = Color.red
    static let okGreen = Color.green
    /// 读数过期的琥珀色（状态胶囊）：比告急的橙更黄，不会和「额度快用完」混。
    static let staleAmber = Color(light: Color(red: 0.80, green: 0.55, blue: 0.10), dark: Color(red: 0.93, green: 0.69, blue: 0.29))

    /// 额度剩余的着色：≤15% 红、15–30% 橙（口径来自 QuotaPolicy），其余用工具色。
    static func quotaTint(remaining pct: Double, base: Color) -> Color {
        switch QuotaPolicy.alertLevel(remainingPct: pct) {
        case .critical: return warnRed
        case .warning: return warnOrange
        case .ok: return base
        }
    }

    /// 多窗口额度条 / 圆点的颜色（通用规则，见 `QuotaPolicy` / `WindowTier`）：同一工具按窗口从短到长变浅；
    /// 告急（≤30%）一律满色的橙、红；读数过期整体变淡。
    static func quotaBarColor(remaining pct: Double, base: Color, tier: Int, stale: Bool = false) -> Color {
        if stale { return base.opacity(QuotaPolicy.staleOpacity) }
        if QuotaPolicy.alertLevel(remainingPct: pct) != .ok { return quotaTint(remaining: pct, base: base) }
        return base.opacity(QuotaPolicy.tierOpacity(forIndex: tier))
    }
}

extension View {
    /// 一句话定字号（随「字体大小」设置缩放）和文字颜色：界面里到处都是「字号 + 一档文字色」的组合，收在这里。
    func ink(_ size: CGFloat, _ color: Color, weight: Font.Weight? = nil) -> some View {
        font(.system(size: Theme.fontSize(size), weight: weight))
            .foregroundStyle(color)
    }
}
