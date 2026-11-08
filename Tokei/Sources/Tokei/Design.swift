import SwiftUI

/// 面板背后的系统毛玻璃（`.popover` 材质，随系统深浅色和壁纸自动变化）。
/// 面板本身的毛玻璃在窗口层画（见 PanelWindow.swift 里的 PanelContainerView，按面板轮廓裁形）；
/// 这个视图给久坐提醒这类普通小窗用。
struct VisualEffect: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) { v.material = material }
}

private class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct Tip: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> NSView {
        let v = PassthroughView(); v.toolTip = text; return v
    }
    func updateNSView(_ v: NSView, context: Context) { v.toolTip = text }
}

/// `ImageRenderer` 离屏截图时 NSView 工具提示 overlay 会渲染成破损图标，需跳过。
enum OffscreenRender {
    static var suppressTips = false
}

extension View {
    func tip(_ text: String) -> some View { overlay { if !RenderMode.offscreen && !OffscreenRender.suppressTips { Tip(text: text) } } }
    /// 有内容才挂提示（nil 时什么都不加）。
    @ViewBuilder func optionalTip(_ text: String?) -> some View {
        if let text { tip(text) } else { self }
    }
    /// 只有图标的按钮：提示文字同时是 VoiceOver 读出的名字。
    func iconTip(_ text: String) -> some View { tip(text).accessibilityLabel(text) }
    /// 同时有美元和人民币时，悬停说明「+」的含义。
    func moneyTip(_ usd: Double, _ cny: Double?) -> some View {
        optionalTip(usd > 0 && (cny ?? 0) > 0 ? L("美元与人民币各自计价，不折算") : nil)
    }
}

/// 美元为主色、人民币降为次要色的金额文字；只有一种货币时和 Text(nativeMoney(...)) 外观一致。
func moneyText(_ usd: Double, _ cny: Double? = nil) -> Text {
    let p = nativeMoneyParts(usd, cny)
    guard let s = p.secondary else { return Text(p.primary) }
    return Text(p.primary) + Text(" " + s).foregroundColor(Theme.tSecondary).fontWeight(.regular)
}

/// 离屏截图（`Tokei --shot`）用：ImageRenderer 画不出 AppKit 视图（毛玻璃、悬浮提示），
/// 截图模式下改用等价的纯 SwiftUI 底（无模糊），方便逐页检查配色与排版。
enum RenderMode {
    static var offscreen = false
    /// 离屏截图加 `--no-backdrop`：不画面板底（近似毛玻璃、皮肤静态帧），只出透明底的内容层，
    /// 用来把真实面板叠到效果图里的动画背景上。
    static var transparentBackdrop = false
}

/// 复制页面图的瞬间为 true：账号邮箱等个人信息要打码（见 `PageShareImage`）。
private struct MaskPersonalInfoKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var maskPersonalInfo: Bool {
        get { self[MaskPersonalInfoKey.self] }
        set { self[MaskPersonalInfoKey.self] = newValue }
    }
}

/// 面板标题栏左边的品牌标识：Logo + 「Tokei / 知度 · AI 用量」。面板和复制出来的图共用这一份。
struct PanelBrandLabel: View {
    /// 节日皮肤：特定日期 logo 旁挂个小角标。
    static func festiveEmoji() -> String? {
        let c = Calendar.current.dateComponents([.month, .day], from: Date())
        switch (c.month ?? 0, c.day ?? 0) {
        case (12, 24), (12, 25): return "🎄"
        case (1, 1):             return "🎉"
        case (10, 31):           return "🎃"
        case (2, 14):            return "❤️"
        case (2, 16), (2, 17), (2, 18): return "🧧"   // 2026 春节
        default:                 return nil
        }
    }

    var body: some View {
        HStack(spacing: 9) {
            // 品牌 Logo：香槟金。
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Theme.brand)
                Image(systemName: "timer")
                    .font(.system(size: Theme.fontSize(14), weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 28, height: 28)
            .shadow(color: .black.opacity(0.18), radius: 1, y: 0.5)
            .overlay(alignment: .topTrailing) {
                if let e = Self.festiveEmoji() {
                    Text(e).font(.system(size: Theme.fontSize(11))).offset(x: 6, y: -6)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                Text("Tokei")
                    .font(.system(size: Theme.fontSize(14), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                    .lineLimit(1)
                Text(L("知度 · AI 用量"))
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }
}

/// 头部右上角的小标签（复制出来的图里写时间范围 / 页面名）。
struct SharePill: View {
    var text: String
    var body: some View {
        Text(text)
            .font(.system(size: Theme.fontSize(11), weight: .semibold))
            .foregroundStyle(Theme.tSecondary)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Capsule().fill(Theme.tSecondary.opacity(0.14)))
    }
}

enum Privacy {
    /// `someone@example.com` → `som•••@example.com`；不是邮箱的账号名只留前两个字符。
    static func mask(_ identity: String) -> String {
        if let at = identity.firstIndex(of: "@"), at != identity.startIndex {
            let local = identity[..<at]
            return String(local.prefix(local.count > 3 ? 3 : 1)) + "•••" + identity[at...]
        }
        return String(identity.prefix(2)) + "•••"
    }
}

extension View {
    /// 复制出来的图的轮廓：和面板展开后一样的圆角（所有分享图通用）。
    func shareImageShape() -> some View {
        clipShape(RoundedRectangle(cornerRadius: Theme.panelCornerRadius, style: .continuous))
    }
}

/// 复制出来的图的底。真实面板的底是系统毛玻璃（`NSVisualEffectView` 的 `.popover`，颜色由系统按桌面壁纸
/// 实时算出来，代码里没有固定值），截不下来；这里用系统自己的窗口背景色近似，跟着深 / 浅色走。
/// 顶部的工具色渐变由 `PanelBackdrop` 叠上去。
struct ShareGlassBase: View {
    var body: some View {
        Color(nsColor: .windowBackgroundColor)
    }
}

/// 截图模式下的"壁纸 + 玻璃着色"，近似真实面板在彩色壁纸上的观感。
struct OffscreenGlass: View {
    var body: some View {
        ZStack {
            Color(light: Color(red: 0.94, green: 0.91, blue: 0.98), dark: Color(red: 0.06, green: 0.06, blue: 0.15))
            RadialGradient(colors: [Color(light: Color(red: 1.0, green: 0.81, blue: 0.64), dark: Color(red: 0.42, green: 0.25, blue: 0.82)), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 520)
            RadialGradient(colors: [Color(light: Color(red: 0.66, green: 0.83, blue: 1.0), dark: Color(red: 0.11, green: 0.44, blue: 0.88)), .clear],
                           center: .topTrailing, startRadius: 0, endRadius: 520)
            RadialGradient(colors: [Color(light: Color(red: 1.0, green: 0.70, blue: 0.84), dark: Color(red: 0.76, green: 0.19, blue: 0.54)), .clear],
                           center: .bottomTrailing, startRadius: 0, endRadius: 620)
            RadialGradient(colors: [Color(light: Color(red: 0.72, green: 0.94, blue: 0.85), dark: Color(red: 0.05, green: 0.56, blue: 0.49)), .clear],
                           center: .bottomLeading, startRadius: 0, endRadius: 520)
            Color(light: Color(red: 0.96, green: 0.96, blue: 0.98).opacity(0.62),
                  dark: Color(red: 0.15, green: 0.15, blue: 0.16).opacity(0.58))
        }
    }
}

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
        PanelFontSize.scaled(points)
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

    static let claude = ink(0.92, 0.52, 0.40)   // 柔珊瑚
    static let codex  = ink(0.42, 0.68, 0.98)   // 天青
    static let gemini = ink(0.62, 0.52, 0.92)   // 薰衣草
    static let cursor = ink(0.72, 0.77, 0.90)   // 光标银蓝
    static let zed = ink(0.93, 0.38, 0.30)      // Zed 珊瑚红
    static let sub2api = ink(0.18, 0.78, 0.85)  // API 青
    static let zai = ink(0.38, 0.67, 0.98)      // GLM 蓝
    static let grok   = ink(0.65, 0.68, 0.75)   // 冷灰银
    static let grokBot = ink(0.95, 0.40, 0.64)  // 星莓红
    static let doubaoWork = ink(0.65, 0.82, 0.29)  // 青柠（原豆包蓝和 Codex 天青撞色）
    static let qoder  = ink(0.90, 0.75, 0.35)   // 琥珀金
    static let qoderwork = ink(0.75, 0.65, 0.30)  // 暗琥珀
    static let qodercli = ink(0.96, 0.84, 0.45)  // 亮琥珀
    static let qodercliCN = ink(0.98, 0.62, 0.35) // 橙珊瑚（国内版）
    static let hermes = ink(0.40, 0.82, 0.60)   // 翠绿
    static let zcode = ink(0.52, 0.80, 0.34)    // 青柠绿
    static let mimocode = ink(0.95, 0.50, 0.26) // 暖橙
    static let openclaw = ink(0.85, 0.45, 0.68) // 玫红
    static let pi = ink(0.74, 0.58, 0.95)       // 柔紫
    static let primeAgent = ink(0.96, 0.58, 0.28) // 活力橙
    static let workbuddy = ink(0.25, 0.78, 0.72) // 青绿
    static let workbuddyAI = ink(0.36, 0.66, 0.94) // 国际版蓝
    static let codebuddy = ink(0.46, 0.58, 0.96) // CodeBuddy 蓝紫
    static let deepseekHarness = ink(0.18, 0.58, 0.94) // 深海蓝
    static let opencode = ink(0.55, 0.75, 0.90) // 天蓝灰
    static let qwencode = ink(0.48, 0.55, 0.95) // 靛蓝
    static let qwenwork = ink(0.24, 0.72, 0.68) // 千问青
    static let kimicode = ink(0.20, 0.78, 0.66) // 月石青
    static let musecode = ink(0.10, 0.42, 0.92) // Meta 蓝
    static let cmdcode = ink(0.22, 0.68, 0.32) // 终端绿
    static let copilot = ink(0.54, 0.34, 0.90) // GitHub Copilot 紫（#8957E5 系）
    static let devin = ink(0.42, 0.47, 0.98)    // 深蓝紫
    static let minimax = ink(0.91, 0.25, 0.40)  // MiniMax 玫红

    /// 所有页面统一的面板宽度（不再有 322 / 640 两套）。
    static let panelWidth: CGFloat = 380
    /// 面板四角的圆角半径（窗口、复制出来的图共用）。
    static let panelCornerRadius: CGFloat = 20
    static let cardRadius: CGFloat = 14
    static let outerPad: CGFloat = 12
    static let cardSpacing: CGFloat = 10

    // MARK: 玻璃 Glass —— 苹果原生毛玻璃，深浅色、强调色都跟随系统
    // 所有页面都经由这些 token 取色，换肤只需改这里。
    /// 品牌珊瑚只留给 Logo；选中态、链接等交互色一律用强调色（玻璃 = 系统强调色，七曜皮肤 = 当天的颜色）。
    static var accent: Color { skinTokens.accent }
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

    static var brand: LinearGradient {
        LinearGradient(colors: [Color(red: 0.97, green: 0.66, blue: 0.55), Color(red: 0.88, green: 0.44, blue: 0.35)],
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

    /// 额度剩余的着色：≤15% 红（沿用原有规则），15–30% 橙（新增预警），其余用工具色。
    static func quotaTint(remaining pct: Double, base: Color) -> Color {
        if pct <= 15 { return warnRed }
        if pct <= 30 { return warnOrange }
        return base
    }

    /// 多窗口额度条 / 圆点的颜色（通用规则，见 `WindowTier`）：同一工具按窗口从短到长变浅；
    /// 告急（≤30%）一律满色的橙、红；读数过期整体变淡。
    static func quotaBarColor(remaining pct: Double, base: Color, tier: Int, stale: Bool = false) -> Color {
        if stale { return base.opacity(WindowTier.staleOpacity) }
        if WindowTier.isAlert(remaining: pct) { return quotaTint(remaining: pct, base: base) }
        return base.opacity(WindowTier.opacity(tier))
    }
}

// 毛玻璃之上的卡片:中性半透明 + 0.5pt 细边 + 顶部高光。工具色不参与卡片外观，
// 只出现在圆点、进度条和命中环上；`tint` 参数保留，避免改动全部调用点。
// 悬停只提亮，不缩放、不加投影——开着的时候不能做布局动画。
struct Card<Content: View>: View {
    var tint: Color
    @ViewBuilder var content: () -> Content
    @State private var hover = false
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
        content()
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(Theme.outerPad)
            .background(shape.fill(hover ? Theme.cardFillHover : Theme.cardFill))
            .overlay(
                shape.strokeBorder(
                    LinearGradient(colors: [Theme.cardHighlight, Theme.cardEdge],
                                   startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.5)
            )
            .onHover { hover = $0 }
            .animation(Motion.hover, value: hover)
    }
}

// 命中率环形仪表。
struct RingGauge: View {
    var value: Double            // 0...100
    var tint: Color
    var size: CGFloat = 40
    var body: some View {
        ZStack {
            Circle().stroke(Theme.trackFill, lineWidth: 4.5)
            Circle()
                .trim(from: 0, to: max(0.001, min(1, value / 100)))
                .stroke(tint, style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: -1) {
                Text("\(Int(value.rounded()))")
                    .font(.num(size * 0.30, .semibold))
                    .foregroundStyle(Theme.tPrimary)
                    .numberTransition(Int(value.rounded()))
                Text("%")
                    .font(.system(size: size * 0.16, weight: .semibold))
                    .foregroundStyle(Theme.tSecondary)
            }
        }
        .frame(width: size, height: size)
        .animation(Motion.ring, value: value)
    }
}

// 细进度条(配额用)。
struct MiniBar: View {
    var value: Double            // 0...100
    var tint: Color
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.trackFill)
                Capsule()
                    .fill(tint)
                    .frame(width: max(3, geo.size.width * min(1, value / 100)))
            }
        }
        .frame(height: 5)
        .animation(Motion.ring, value: value)
    }
}

// 排行条:细 Capsule + 中性轨道,对数刻度。模型/项目共用。
struct StatBar: View {
    var name: String
    var tokens: Int
    var cost_cny: Double? = nil
    var cost: Double
    var maxTokens: Double
    var tint: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(name).font(.system(size: Theme.fontSize(11.5), weight: .medium))
                    .foregroundStyle(Theme.tPrimary).lineLimit(1)
                Spacer(minLength: 8)
                Text(Fmt.human(tokens)).font(.num(Theme.fontSize(10.5)))
                    .foregroundStyle(Theme.tSecondary)
                    .numberTransition(Fmt.human(tokens))
                moneyText(cost, cost_cny).font(.num(Theme.fontSize(11), .semibold))
                    .foregroundStyle(Theme.tPrimary)
                    .numberTransition(nativeMoney(cost, cost_cny))
            }
            GeometryReader { geo in
                let ratio = maxTokens > 0 ? (Double(tokens) / maxTokens).squareRoot() : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.trackFill)
                    Capsule().fill(tint)
                        .frame(width: max(5, geo.size.width * CGFloat(ratio)))
                        .animation(Motion.ring, value: ratio)
                }
            }
            .frame(height: 5)
        }
    }
}

// 指标格子:小标签 + 数值。不再给每个指标配彩色图标——一张卡里 6 个图标只会分散注意力。
// `icon` 参数保留，避免改动全部工具卡的调用点。
struct MetricCell: View {
    var icon: String
    var label: String
    var value: String
    var tint: Color
    /// 有说明时标签后面带个提示图标，悬停整格显示说明。
    var help: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.tSecondary)
                .lineLimit(1)
            Text(value)
                .font(.num(Theme.fontSize(14), .semibold))
                .foregroundStyle(Theme.tPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .numberTransition(value)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(help ?? "")
    }
}

struct RingMetricCell: View {
    var value: Double
    var label: String
    var tint: Color
    var body: some View {
        HStack(spacing: 5) {
            ZStack {
                Circle().stroke(Theme.trackFill, lineWidth: 3.2)
                Circle()
                    .trim(from: 0, to: max(0.001, min(1, value / 100)))
                    .stroke(tint, style: StrokeStyle(lineWidth: 3.2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .font(.system(size: Theme.fontSize(10.5)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text("\(Int(value.rounded()))%")
                    .font(.num(Theme.fontSize(14), .semibold))
                    .foregroundStyle(Theme.tPrimary)
                    .numberTransition(Int(value.rounded()))
            }
            Spacer(minLength: 0)
        }
        .animation(Motion.ring, value: value)
    }
}

// 大号总量 + 右侧成本。成本是仅次于总量的第二关注点，抬到和总量同一行。
struct CostHeadline: View {
    var value: String
    var caption: String
    var tint: Color
    var cost: String? = nil
    var costLabel: String = L("≈成本")
    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            HStack(alignment: .lastTextBaseline, spacing: 7) {
                Text(value)
                    .font(.num(Theme.fontSize(30), .semibold))
                    .tracking(-0.7)
                    .foregroundStyle(Theme.tPrimary)
                    .numberTransition(value)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(caption)
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(1)
                    .layoutPriority(-1)
            }
            Spacer(minLength: 0)
            if let cost {
                VStack(alignment: .trailing, spacing: 0) {
                    Text(costLabel)
                        .font(.system(size: Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.tSecondary)
                        .lineLimit(1)
                    Text(cost)
                        .font(.num(Theme.fontSize(17), .semibold))
                        .foregroundStyle(Theme.tPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
    }
}

// 自定义滑动分段控件(替代原生 segmented),选中态滑动高亮。曜石外观：
// 透明槽 + 金色发丝边，选中项是淡金滑块 + 金色文字。
struct SegmentedTabs: View {
    @Binding var sel: RangeKey
    // 高亮跟着 sel 走会等数据重载完才动,点下去像没反应。本地状态先动,再回同步。
    @State private var highlighted: RangeKey
    @Namespace private var ns

    init(sel: Binding<RangeKey>) {
        _sel = sel
        _highlighted = State(initialValue: sel.wrappedValue)
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(RangeKey.displayCases) { k in
                let on = k == highlighted
                Text(k.label)
                    .font(.system(size: Theme.fontSize(12), weight: on ? .semibold : .regular))
                    .foregroundStyle(Theme.tPrimary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background {
                        if on {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Theme.segmentThumb)
                                .shadow(color: .black.opacity(0.14), radius: 1, y: 0.5)
                                .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
                                .matchedGeometryEffect(id: "seg", in: ns)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard sel != k else { return }
                        // 高亮块用弹簧滑过去；切换范围带来的数据变化走统一的数值动画（数字滚动、环和条生长）。
                        // 窗口是固定画布，内容怎么动都不会改变窗口的大小和位置（见 Motion.swift）。
                        withAnimation(Motion.spring) { highlighted = k }
                        withAnimation(Motion.value) { sel = k }
                    }
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Theme.controlFill)
        )
        .onChange(of: sel) { value in
            guard highlighted != value else { return }
            highlighted = value
        }
    }
}

// 标题栏图标按钮：无底，悬停出圆角块，当前页用系统强调色。
// `spinning` 为真时只转图标本身（底色方块不动）；用 TimelineView 按时间算角度，
// 不靠状态动画，所以一变回 false 就立刻停在原位，不会残留、也不会倒转。
struct ToolbarIconButton: View {
    var icon: String
    var active: Bool
    var size: CGFloat = 28
    var iconSize: CGFloat = 12
    var color: Color? = nil
    var spinning = false
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            glyph
                .frame(width: size, height: size)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(active ? Theme.accent.opacity(0.15)
                                     : (hover ? Theme.controlFill : Color.clear))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }

    private var tint: Color {
        active ? Theme.accent : (color ?? (hover ? Theme.tPrimary : Theme.tSecondary))
    }

    @ViewBuilder
    private var glyph: some View {
        let image = Image(systemName: icon)
            .font(.system(size: Theme.fontSize(iconSize), weight: .medium))
            .foregroundStyle(tint)
        if spinning && !Motion.reduced {
            // 一秒一圈。减少动态效果时不转（刷新仍在进行，图标保持静止）。
            TimelineView(.animation(minimumInterval: 1.0 / 24)) { context in
                image.rotationEffect(.degrees(context.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: 1) * 360))
            }
        } else {
            image
        }
    }
}

// 通用的单选控件，替代原生 `.pickerStyle(.segmented)`：系统分段控件的样子——
// 灰色半透明槽 + 白色（深色下白 18%）滑块，选中项文字不变色、加粗。
// `capsule` 为 true 时是一排胶囊按钮（选中是实心强调色），用于「按工具筛选」这类选项较多的场合。
struct ChoiceSegmented<ID: Hashable>: View {
    var options: [(id: ID, label: String)]
    @Binding var selection: ID
    var capsule = false
    /// 某个选项名字后面带的账号角标数字（Claude 多账号）；返回 nil 不带。
    var badge: ((ID) -> Int?)? = nil
    @State private var hover: Int?
    @Namespace private var thumb

    var body: some View {
        // 选中块用弹簧滑到新选项；只动这个控件自己，不牵连页面别处。
        Group {
            if capsule {
                // 胶囊：选项多时自动换行。
                FlowRow(spacing: 6) { ForEach(Array(options.enumerated()), id: \.offset) { index, option in cell(index, option) } }
            } else {
                HStack(spacing: 2) { ForEach(Array(options.enumerated()), id: \.offset) { index, option in cell(index, option) } }
                    .padding(2)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.controlFill))
            }
        }
        .animation(Motion.spring, value: selection)
    }

    private func cell(_ index: Int, _ option: (id: ID, label: String)) -> some View {
        let on = option.id == selection
        let radius: CGFloat = capsule ? 99 : 7
        return HStack(spacing: 4) {
            Text(option.label)
            if let number = badge?(option.id) {
                AccountBadge(number: number, tint: capsule && on ? Theme.accent : Theme.claude,
                             size: 13, inverted: capsule && on)
            }
        }
            .font(.system(size: Theme.fontSize(capsule ? 11.5 : 11), weight: on ? .semibold : .regular))
            .foregroundStyle(capsule ? (on ? Theme.onAccent : Theme.tSecondary) : Theme.tPrimary)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, capsule ? 12 : 4)
            .padding(.vertical, capsule ? 5 : 4)
            .frame(maxWidth: capsule ? nil : .infinity)
            .background {
                if on {
                    if capsule {
                        RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Theme.accent)
                            .matchedGeometryEffect(id: "thumb", in: thumb)
                    } else {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(Theme.segmentThumb)
                            .shadow(color: .black.opacity(0.14), radius: 1, y: 0.5)
                            .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
                            .matchedGeometryEffect(id: "thumb", in: thumb)
                    }
                } else if hover == index {
                    RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Theme.controlFill)
                }
            }
            .contentShape(Rectangle())
            .onHover { hover = $0 ? index : (hover == index ? nil : hover) }
            .onTapGesture { selection = option.id }
    }
}

/// 账号角标：品牌色实心小圆里一个数字，跟在工具名后面或贴在图标右上角。
struct AccountBadge: View {
    var number: Int
    var tint: Color
    var size: CGFloat = 14
    /// 放在已选中的实心胶囊上时反白：白底、彩色数字。
    var inverted = false
    /// 数字颜色；底色是浅色（深色模式下的白灰）时要换成深色，否则看不清。
    var ink: Color = .white
    var body: some View {
        Text("\(number)")
            .font(.system(size: Theme.fontSize(size * 0.62), weight: .bold).monospacedDigit())
            .foregroundStyle(inverted ? tint : ink)
            .frame(width: size, height: size)
            .background(Circle().fill(inverted ? Color.white.opacity(0.92) : tint))
            .fixedSize()
            .accessibilityLabel(L("账号 %@", "\(number)"))
    }
}

/// 下拉选择：灰色半透明按钮 + 系统菜单（替代原生菜单 Picker）。
struct ChoiceMenu<ID: Hashable>: View {
    var options: [(id: ID, label: String)]
    @Binding var selection: ID
    var minWidth: CGFloat = 112

    var body: some View {
        let current = options.first { $0.id == selection }?.label ?? ""
        Menu {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    selection = option.id
                } label: {
                    if option.id == selection {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(current)
                    .font(.system(size: Theme.fontSize(11.5)))
                    .foregroundStyle(Theme.tPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: Theme.fontSize(8.5), weight: .semibold))
                    .foregroundStyle(Theme.tSecondary)
            }
            .padding(.horizontal, 10)
            .frame(minWidth: minWidth, minHeight: 26)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.controlFill))
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

/// 开关：和系统开关一个样子（开 = 系统绿，白色滑块带阴影）。自己画是为了不依赖原生开关在
/// 非激活面板里的绘制，深浅色下也一致。
struct PanelSwitchStyle: ToggleStyle {
    var compact = false
    func makeBody(configuration: Configuration) -> some View {
        let w: CGFloat = compact ? 30 : 38, h: CGFloat = compact ? 18 : 22
        let pad: CGFloat = 2, knob = h - pad * 2
        return Button {
            configuration.isOn.toggle()
        } label: {
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule().fill(configuration.isOn ? Theme.okGreen : Theme.controlFillStrong)
                Circle().fill(Color.white)
                    .frame(width: knob, height: knob)
                    .shadow(color: .black.opacity(0.28), radius: 1.5, y: 1)
                    .padding(pad)
            }
            .frame(width: w, height: h)
        }
        .buttonStyle(.plain)
        .animation(Motion.spring, value: configuration.isOn)
    }
}

/// 多选用的胶囊开关：开 = 工具色圆点 + 强调色描边与淡底，关 = 灰点。
struct ToggleChip: View {
    var label: String
    var tint: Color
    @Binding var isOn: Bool
    @State private var hover = false

    var body: some View {
        Button { isOn.toggle() } label: {
            HStack(spacing: 6) {
                Circle().fill(isOn ? tint : Theme.tTertiary.opacity(0.5)).frame(width: 7, height: 7)
                Text(label)
                    .font(.system(size: Theme.fontSize(11.5), weight: isOn ? .semibold : .regular))
                    .foregroundStyle(isOn ? Theme.tPrimary : Theme.tSecondary)
            }
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background(Capsule().fill(isOn ? Theme.accent.opacity(0.14) : (hover ? Theme.controlFill : Theme.controlFill.opacity(0.6))))
            .overlay(Capsule().strokeBorder(isOn ? Theme.accent.opacity(0.7) : Color.clear, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// 一行放不下就折行的横排（图例胶囊用）。
struct FlowRow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        return layout(width: width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = layout(width: bounds.width, subviews: subviews)
        for (i, f) in result.frames.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY),
                              anchor: .topLeading, proposal: .init(f.size))
        }
    }

    private func layout(width: CGFloat, subviews: Subviews) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxW: CGFloat = 0
        for sv in subviews {
            let s = sv.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width { x = 0; y += rowH + spacing; rowH = 0 }
            frames.append(CGRect(x: x, y: y, width: s.width, height: s.height))
            x += s.width + spacing
            rowH = max(rowH, s.height)
            maxW = max(maxW, x - spacing)
        }
        return (frames, CGSize(width: maxW, height: y + rowH))
    }
}
