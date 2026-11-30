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

/// 复制页面图的瞬间为 true：账号邮箱等个人信息要打码（见 `PageShareImage`）。
private struct MaskPersonalInfoKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var maskPersonalInfo: Bool {
        get { self[MaskPersonalInfoKey.self] }
        set { self[MaskPersonalInfoKey.self] = newValue }
    }
}

/// 设置页与账号卡共用的次级动作按钮（图标 + 文字 + 浅底圆角胶囊）。
struct SettingsActionButton: View {
    var icon: String
    var title: String
    var width: CGFloat? = nil
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: Theme.fontSize(9)))
                Text(title).font(.system(size: Theme.fontSize(10), weight: .medium))
            }
            .foregroundStyle(Theme.tPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(width: width)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Theme.controlFill))
        }
        .buttonStyle(.plain)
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
    /// 面板四角的圆角半径（窗口、复制出来的图共用）。
    static let panelCornerRadius: CGFloat = 20
    static let cardRadius: CGFloat = 14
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
            .background {
                if Theme.liquid {
                    LiquidGlassSurface(shape: shape, lift: hover ? 1.25 : 1)
                } else {
                    shape.fill(hover ? Theme.cardFillHover : Theme.cardFill)
                }
            }
            .overlay {
                if !Theme.liquid {
                    shape.strokeBorder(
                        LinearGradient(colors: [Theme.cardHighlight, Theme.cardEdge],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.5)
                }
            }
            .onHover { hover = $0 }
            .animation(Motion.hover, value: hover)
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
        if Theme.liquid { liquidBody } else { classicBody }
    }

    /// 液态玻璃：可点、可拖的镜片（`LiquidTrack`）。
    private var liquidBody: some View {
        let keys = RangeKey.displayCases
        return LiquidTrack(count: keys.count, selected: keys.firstIndex(of: highlighted) ?? 0, intensity: 0.5,
                           onSelect: { i in
                               let k = keys[i]
                               highlighted = k
                               withAnimation(Motion.value) { sel = k }
                           },
                           surface: { LiquidGlassSurface(shape: Capsule(style: .continuous), lift: 0.75) },
                           lens: { fx in LiquidSelectionLens(shape: Capsule(style: .continuous), fx: fx) },
                           cell: { i, on, _ in
                               Text(keys[i].label)
                                   .font(.system(size: Theme.fontSize(12), weight: on ? .semibold : .regular))
                                   .foregroundStyle(Theme.tPrimary)
                                   .padding(.vertical, 5)
                           })
        .onChange(of: sel) { value in
            guard highlighted != value else { return }
            highlighted = value
        }
    }

    private var classicBody: some View {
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
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.controlFill))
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
                .background {
                    if Theme.liquid {
                        if active {
                            Circle().fill(Theme.accent.opacity(0.16))
                        } else if hover {
                            LiquidGlassSurface(shape: Circle(), lift: 0.8)
                        }
                    } else {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(active ? Theme.accent.opacity(0.15)
                                         : (hover ? Theme.controlFill : Color.clear))
                    }
                }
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
    /// 大号：字号 12、上下留白 5，和总览顶部的时间范围切换（`SegmentedTabs`）同尺寸，用于页面顶部的主切换。
    var prominent = false
    /// 某个选项名字后面带的账号角标数字（Claude 多账号）；返回 nil 不带。
    var badge: ((ID) -> Int?)? = nil
    @State private var hover: Int?
    /// 胶囊样式：按下那一刻先把高亮挪过去（带动画），下一轮才改外面的选中——换内容的重活不压住镜片。
    @State private var pending: ID?
    @Namespace private var thumb
    private var shown: ID { pending ?? selection }

    var body: some View {
        // 选中块用弹簧滑到新选项；只动这个控件自己，不牵连页面别处。
        if Theme.liquid && !capsule {
            // 液态玻璃：可点、可拖的镜片（`LiquidTrack`）。
            LiquidTrack(count: options.count, selected: options.firstIndex { $0.id == selection } ?? 0, intensity: 0.5,
                        onSelect: { i in selection = options[i].id },
                        surface: { LiquidGlassSurface(shape: Capsule(style: .continuous), lift: 0.75) },
                        lens: { fx in LiquidSelectionLens(shape: Capsule(style: .continuous), fx: fx) },
                        cell: { i, on, _ in label(options[i], on: on).padding(.horizontal, 4).padding(.vertical, prominent ? 5 : 4) })
        } else if capsule {
            // 胶囊：选项多时自动换行。液态玻璃下选中块也是镜片（换行排布不能拖，只能点）。
            LiquidFXTimeline(trigger: shown, enabled: Theme.liquid) { fx in
                FlowRow(spacing: 6) { ForEach(Array(options.enumerated()), id: \.offset) { index, option in cell(index, option, fx: fx) } }
            }
            .animation(Theme.liquid ? Motion.liquidSlide : Motion.spring, value: shown)
            .onChange(of: selection) { value in if pending == value { pending = nil } }
        } else {
            HStack(spacing: 2) { ForEach(Array(options.enumerated()), id: \.offset) { index, option in cell(index, option, fx: .rest) } }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.controlFill))
                .animation(Motion.spring, value: selection)
        }
    }

    private func label(_ option: (id: ID, label: String), on: Bool) -> some View {
        let liquidCapsule = capsule && Theme.liquid
        return HStack(spacing: 4) {
            Text(option.label)
            if let number = badge?(option.id) {
                AccountBadge(number: number, tint: capsule && on ? Theme.accent : Theme.claude,
                             size: 13, inverted: capsule && on && !liquidCapsule)
            }
        }
        .font(.system(size: Theme.fontSize(capsule ? 11.5 : (prominent ? 12 : 11)), weight: on ? .semibold : .regular))
        .foregroundStyle(capsule ? (on ? (liquidCapsule ? Theme.tPrimary : Theme.onAccent) : Theme.tSecondary) : Theme.tPrimary)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    private func cell(_ index: Int, _ option: (id: ID, label: String), fx: LiquidFXValues) -> some View {
        let on = option.id == (capsule ? shown : selection)
        let radius: CGFloat = capsule ? 99 : 7
        let liquidCapsule = capsule && Theme.liquid
        return label(option, on: on)
            .padding(.horizontal, capsule ? 12 : 4)
            .padding(.vertical, capsule || prominent ? 5 : 4)
            .frame(maxWidth: capsule ? nil : .infinity)
            .background {
                if on {
                    if liquidCapsule {
                        LiquidSelectionLens(shape: Capsule(style: .continuous), fx: fx.scaled(0.35))
                            .matchedGeometryEffect(id: "thumb", in: thumb)
                    } else if capsule {
                        RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Theme.accent)
                            .matchedGeometryEffect(id: "thumb", in: thumb)
                    } else {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(Theme.segmentThumb)
                            .shadow(color: .black.opacity(0.14), radius: 1, y: 0.5)
                            .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
                            .matchedGeometryEffect(id: "thumb", in: thumb)
                    }
                } else if liquidCapsule {
                    LiquidGlassSurface(shape: Capsule(style: .continuous), lift: hover == index ? 0.95 : 0.7)
                } else if hover == index {
                    RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Theme.controlFill)
                }
            }
            .contentShape(Rectangle())
            .onHover { hover = $0 ? index : (hover == index ? nil : hover) }
            .gesture(DragGesture(minimumDistance: 0).onChanged { _ in press(option.id) })
    }

    /// 按下就选中（不等松开）。胶囊样式先挪高亮、下一轮再改选中；其余样式直接改。
    private func press(_ id: ID) {
        guard id != shown else { return }
        guard capsule else { selection = id; return }
        pending = id
        DispatchQueue.main.async { selection = id }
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
            .background {
                if Theme.liquid {
                    LiquidGlassSurface(shape: Capsule(style: .continuous), lift: 0.8)
                } else {
                    RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.controlFill)
                }
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

/// 开关：照本机系统开关（NSSwitch，macOS 26 起）的样子自己画——轨道约 2.3 : 1，胶囊形滑块占轨道宽的六成，
/// 四周留 1.5pt；「开」用系统强调色（系统设置里换了强调色就跟着变），「关」是系统填充灰。
/// 自己画是因为面板不是焦点窗口，原生开关在这里会把「开」画成灰色。小号 42×19、常规 52×23（2026-11-18 定稿）。
struct PanelSwitchStyle: ToggleStyle {
    /// regular：设置行；compact：列表行（如 AI 工具的「显示在总览」）；mini：列表行展开后的二级设置，比上一级小一号。
    enum Size { case regular, compact, mini }
    var size: Size = .regular
    init(compact: Bool = false) { size = compact ? .compact : .regular }
    init(size: Size) { self.size = size }
    func makeBody(configuration: Configuration) -> some View {
        let (w, h): (CGFloat, CGFloat) = switch size {
        case .regular: (52, 23)
        case .compact: (42, 19)
        case .mini: (34, 16)
        }
        return Button { configuration.isOn.toggle() } label: { EmptyView() }
            .buttonStyle(PanelSwitchButtonStyle(isOn: configuration.isOn, width: w, height: h))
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
            .background {
                if Theme.liquid {
                    if isOn { LiquidTint(tint: tint) } else { LiquidGlassSurface(shape: Capsule(style: .continuous), lift: hover ? 0.95 : 0.7) }
                } else {
                    Capsule().fill(isOn ? Theme.accent.opacity(0.14) : (hover ? Theme.controlFill : Theme.controlFill.opacity(0.6)))
                }
            }
            .overlay { if !Theme.liquid { Capsule().strokeBorder(isOn ? Theme.accent.opacity(0.7) : Color.clear, lineWidth: 1) } }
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
            LiquidGlassSurface(shape: shape)
        } else {
            shape.fill(Theme.cardFill).overlay(shape.strokeBorder(
                gradientEdge ? AnyShapeStyle(LinearGradient(colors: [Theme.cardHighlight, Theme.cardEdge], startPoint: .top, endPoint: .bottom))
                             : AnyShapeStyle(Theme.cardEdge), lineWidth: 0.5))
        }
    }
}

/// 液态玻璃皮肤里「内容层」大卡的底（目前是总览的用量一体卡）。
/// 苹果 HIG：液态玻璃只给控件层、不给内容层；深色下上层只能比下层「亮一档」，白色层层叠会把整块提灰。
/// 所以深色时：略沉的暗底 + 0.5pt 发丝边，不要光泽、不要投影；卡里的分段控件仍是液态玻璃，正好浮在暗底上。
/// 浅色时和 `LiquidGlassSurface` 完全一样。
struct LiquidContentSurface<S: InsettableShape>: View {
    var shape: S
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        if scheme == .dark {
            shape.fill(Theme.contentCardFillDark)
                .overlay(shape.strokeBorder(LinearGradient(colors: [Theme.contentCardEdgeTopDark, Theme.contentCardEdgeBottomDark],
                                                           startPoint: .top, endPoint: .bottom), lineWidth: 0.5))
        } else {
            LiquidGlassSurface(shape: shape)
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
/// 一次切换 0.6 秒：镜片猛地鼓起、由内发光、彩虹边亮起 → 横向拉长、阴影最深、新图标放到最大 → 略窄一点回弹 → 静止。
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
    static let duration: Double = 0.6

    /// 时间 t（0…1，占 0.6 秒的比例）上的取值。
    static func at(_ t: Double) -> LiquidFXValues {
        let t = min(max(t, 0), 1)
        return LiquidFXValues(
            lensScale: CGSize(width: curve([(0, 1), (0.15, 1.22), (0.5, 1.30), (0.78, 0.94), (1, 1)], t),
                              height: curve([(0, 1), (0.15, 1.14), (0.5, 1.04), (0.78, 1.04), (1, 1)], t)),
            barScale: CGSize(width: curve([(0, 1), (0.21, 1.025), (0.83, 1), (1, 1)], t),
                             height: curve([(0, 1), (0.21, 1.06), (0.83, 1), (1, 1)], t)),
            rim: curve([(0, 0), (0.12, 0.55), (0.7, 0.3), (1, 0)], t),
            rimAngle: 180 + 120 * t,
            glow: curve([(0, 0.95), (0.29, 0.45), (0.83, 0), (1, 0)], t),
            depth: curve([(0, 0), (0.3, 1), (1, 0)], t),
            iconScale: curve([(0, 1), (0.35, 1.28), (0.7, 0.97), (1, 1)], t),
            prism: curve([(0, 0), (0.2, 0.6), (0.35, 0.55), (0.6, 0), (1, 0)], t),
            labelDrop: curve([(0, 0), (0.35, 1.5), (1, 0)], t))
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

/// 播放一次 0.6 秒切换动效的计时器：`trigger` 变了就从头播；播完自动停（不播时 TimelineView 暂停，不耗电）。
/// 用在不能拖动的切换上（胶囊一排的选项、表盘工具块）。
struct LiquidFXTimeline<Trigger: Equatable, Content: View>: View {
    var trigger: Trigger
    var enabled: Bool
    var content: (LiquidFXValues) -> Content
    @State private var start: Date?

    init(trigger: Trigger, enabled: Bool = true, @ViewBuilder content: @escaping (LiquidFXValues) -> Content) {
        self.trigger = trigger; self.enabled = enabled; self.content = content
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: start == nil)) { context in
            content(values(at: context.date))
        }
        .onChange(of: trigger) { _ in
            guard enabled, !Motion.reduced else { return }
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
/// - 点格子：镜片带过冲滑过去，同时播放切换动效。
/// - 拖动（按住镜片或条上任意位置拖）：镜片被「拿起来」跟着鼠标走，经过的格子跟着高亮；松手吸到最近的格子并选中它。
/// 底部标签栏、总览顶部日期、设置 / 额度 / 数据页的分段控件都用它（2026-11-09 用户要求：所有切换都能拖）。
///
/// 性能（2026-11-09 用户反馈切换卡顿后重做）：
/// - 镜片的位置交给系统动画（`Motion.liquidSlide`，带过冲），每帧只动一个位移，最轻；
///   而且镜片的位移放在逐帧计时器的外面——放在里面时，计时器一启动就会打断位移动画，镜片直接跳到终点。
/// - 逐帧计算（拉伸、发光、彩虹边）只发生在镜片自己身上；新图标的放大只发生在新选中的那一格上；
///   其他格子在切换时不重算。整条轻轻鼓一下用两段普通动画，不逐帧算。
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
    /// 每次切换加一：镜片和新选中的那一格据此各自从头播放 0.6 秒的动效。
    @State private var fxTrigger = 0
    @State private var bulge = false
    @State private var width: CGFloat = 0

    var body: some View {
        let lit = dragging ? min(max(Int(pos.rounded()), 0), count - 1) : selected
        HStack(spacing: spacing) {
            ForEach(0..<count, id: \.self) { i in
                // 每格一个平时暂停的计时器：哪一格变成高亮（或切换时它正高亮），哪一格就播放一次图标放大、棱镜错位、文字下沉；
                // 其他格子不跑计时器、不重算。
                LiquidFXTimeline(trigger: "\(fxTrigger)|\(i == lit)", enabled: i == lit && !dragging) { fx in
                    cell(i, i == lit, i == lit ? fx.scaled(intensity) : .rest)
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
        .scaleEffect(x: bulge ? 1 + 0.025 * intensity : 1, y: bulge ? 1 + 0.06 * intensity : 1, anchor: UnitPoint(x: 0.5, y: 0.6))
        .onAppear { if !placed { pos = CGFloat(max(selected, 0)); placed = true } }
        .onChange(of: selected) { value in
            // 点击、拖动松手时镜片已经先动了；这里只处理外部改了选中（比如别处跳到设置页）。
            guard !dragging, value >= 0, pos != CGFloat(value) else { return }
            move(to: CGFloat(value))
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
                move(to: CGFloat(target))
                if target != selected { notify(target) }
            }
    }

    private func cellIndex(at x: CGFloat) -> Int {
        min(max(Int(x / max(1, cellWidth + spacing)), 0), count - 1)
    }

    /// 镜片先动，下一轮再通知外面换内容：换页、重新加载的重活不压住镜片的第一帧。
    private func notify(_ index: Int) {
        DispatchQueue.main.async { onSelect(index) }
    }

    private func choose(_ index: Int) {
        guard index != selected else { return }
        // 镜片先动，再通知外面换内容：换页的重活不压住镜片的第一帧。
        move(to: CGFloat(index))
        notify(index)
    }

    /// 镜片带过冲滑到 target，同时播放切换动效、整条轻轻鼓一下。
    private func move(to target: CGFloat) {
        withAnimation(Motion.liquidSlide) { pos = target }
        guard !Motion.reduced else { return }
        fxTrigger += 1
        withAnimation(Motion.liquidBulgeIn) { bulge = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            withAnimation(Motion.liquidBulgeOut) { bulge = false }
        }
    }
}

/// 镜片自己的计时器：切换时播放 0.6 秒动效；拖动时保持「拿起来」的样子。不播时暂停。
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
                shape.strokeBorder(AngularGradient(colors: Self.rainbow, center: .center, angle: .degrees(fx.rimAngle)), lineWidth: 1)
                    .opacity(fx.rim)
            }
        }
        .shadow(color: Color(light: Color(red: 30 / 255, green: 40 / 255, blue: 70 / 255).opacity(0.16 * d), dark: .black.opacity(0.5 * d)),
                radius: 6 * d, y: 4 * d)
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

/// 选中的胶囊（工具、额度来源这类多选 / 单选胶囊）：带一点颜色的玻璃 + 同色细边。
struct LiquidTint: View {
    var tint: Color
    var body: some View {
        Capsule(style: .continuous).fill(tint.opacity(0.16))
            .overlay(Capsule(style: .continuous).strokeBorder(tint.opacity(0.55), lineWidth: 1))
            .overlay(Capsule(style: .continuous).fill(LinearGradient(colors: [.white.opacity(0.28), .white.opacity(0)],
                                                                     startPoint: .top, endPoint: .center)))
            .shadow(color: tint.opacity(0.22), radius: 4, y: 1.5)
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
