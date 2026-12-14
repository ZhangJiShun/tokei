import SwiftUI
import AppKit

// 标题栏太阳按钮点开的亮度弹层（2026-11-08 在 HTML 效果图上确认：胶囊滑块 + 分段档位 + 液态玻璃）。
// 弹层画在面板窗口**里面**（SwiftUI 叠层），不是独立浮窗：面板有「鼠标移开自动收起」，
// 独立窗口会让鼠标一移上去就被判成「移开」而收起。
// 动效曲线在 Motion.swift（popoverOpen / popoverClose / brightnessFill）；窗口本身大小、位置不动。

// MARK: - 按钮位置（弹层贴在它下面）

struct BrightnessAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

// MARK: - 叠层：定位、展开 / 收起、点空白处收起

struct BrightnessLayer: ViewModifier {
    @Binding var open: Bool
    var panelVisible: Bool
    /// 快捷弹层里的防休眠、清洁键盘、擦屏幕直接调 Store 上原来的那几个对象。
    var store: Store
    /// 防休眠的时长：沿用「小工具」页当前所选（`PanelView.toolsAwakeMinutes`）。
    var awakeMinutes: Int
    @ObservedObject private var model = BrightnessModel.shared
    @ObservedObject private var mainDisplay = MainDisplay.shared
    @AppStorage(BrightnessModel.enabledKey) private var enabled = true

    /// 截图用：`TOKEI_BRIGHTNESS_SHOT=open` 让弹层一开始就是展开的（只在离屏截图里生效）。
    static var openForShot: Bool {
        ["open", "open-volume"].contains(ProcessInfo.processInfo.environment["TOKEI_BRIGHTNESS_SHOT"] ?? "")
    }

    @State private var mount = PopoverMount()

    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(BrightnessAnchorKey.self) { anchor in
                GeometryReader { proxy in
                    if let anchor {
                        let r = proxy[anchor]
                        let width = QuickPopover.width
                        let left = min(max(10, r.midX - width / 2), proxy.size.width - width - 10)
                        ZStack(alignment: .topLeading) {
                            if open {
                                // 弹层外的任意位置：点一下收起（面板其余部分此时点不动，和系统菜单一致）。
                                Color.clear
                                    .contentShape(Rectangle())
                                    .onTapGesture { close() }
                            }
                            if mount.mounted || open {
                            QuickPopover(model: model, mainDisplay: mainDisplay, keepAwake: store.keepAwake,
                                         store: store, awakeMinutes: awakeMinutes,
                                         brightnessEnabled: enabled, open: open, close: close)
                                // 从按钮正下方的位置「长」出来：缩放原点对准按钮中心。
                                .scaleEffect(open ? 1 : 0.55,
                                             anchor: UnitPoint(x: (r.midX - left) / width, y: 0))
                                .opacity(open ? 1 : 0)
                                .allowsHitTesting(open)
                                .modifier(AnimationCompletionObserver(value: open ? 1 : 0, target: 0) { [token = mount.token(for: open)] in
                                if mount.shouldFinish(token, open: open) { mount.finish(token, open: open) }
                            })
                            .animation(open ? Motion.popoverOpen : Motion.popoverClose, value: open)
                                .transition(.scale(scale: 0.55, anchor: UnitPoint(x: (r.midX - left) / width, y: 0)).combined(with: .opacity))
                                .offset(x: left, y: r.maxY + 4)
                            }
                        }
                        .animation(open ? Motion.popoverOpen : Motion.popoverClose, value: open)
                        .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                    }
                }
            }
            .onChange(of: open) { isOpen in
                if isOpen { model.probe(); mainDisplay.refresh() }
            }
            .onChange(of: enabled) { _ in
                model.probe()   // 关掉时回到「未探测」，打开时立刻探测
            }
            .onChange(of: open) { value in mount.change(value) }
            .onAppear { if open { mount.change(true) } }
            .onChange(of: panelVisible) { visible in
                if visible { model.probe() } else if open { open = false }
            }
            .onAppear {
                model.probe()
                if RenderMode.offscreen && Self.openForShot { open = true }
            }
    }

    private func close() { withAnimation(Motion.popoverClose) { open = false } }
}

// MARK: - 快捷弹层本体（标题栏「快捷」按钮；2026-11-16 效果图 v11）

/// 原来标题栏的 4 个硬件按钮（亮度、清洁键盘、擦屏幕、换主显示器）收进这一层，再加防休眠开关。
/// 每一项都调原来的对象和方法：亮度/音量走 `BrightnessModel`，换主屏走 `MainDisplay.swap()`，
/// 防休眠走 `KeepAwake.start/stop`，清洁键盘 `KeyboardLock.lock()`，擦屏幕 `WipeScreen.start()`。
struct QuickPopover: View {
    static let width: CGFloat = 252
    @ObservedObject var model: BrightnessModel
    @ObservedObject var mainDisplay: MainDisplay
    @ObservedObject var keepAwake: KeepAwake
    var store: Store
    var awakeMinutes: Int
    var brightnessEnabled: Bool
    var open: Bool
    var close: () -> Void

    private var showBrightness: Bool { brightnessEnabled && model.availability == .available }

    var body: some View {
        VStack(spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                Text(L("快捷"))
                    .font(.system(size: Theme.fontSize(12.5), weight: .bold))
                    .foregroundStyle(Theme.tPrimary)
                Spacer(minLength: 0)
                // 2026-11-18 效果图 E：4 个动作收成标题行右侧的小圆钮，底部不再占一整行。
                HStack(spacing: 4) {
                    if mainDisplay.available && mainDisplay.items.count == 2 {
                        QuickTile(icon: "rectangle.2.swap", title: L("换主显示器"), on: false) { mainDisplay.swap() }
                    }
                    QuickTile(icon: "keyboard", title: L("清洁键盘"), on: false) {
                        close(); store.keyboardLock.lock()
                    }
                    QuickTile(icon: "display", title: L("擦屏幕"), on: false) {
                        close(); store.wipeScreen.start()
                    }
                    QuickTile(icon: "cup.and.saucer", title: L("防休眠"), on: keepAwake.active) {
                        if keepAwake.active { keepAwake.stop() }
                        else { keepAwake.start(minutes: awakeMinutes == 0 ? nil : awakeMinutes) }
                    }
                }
            }
            .padding(.leading, 4)
            .padding(.top, 0)
            // 没接外接显示器（或它不支持 DDC）时亮度、换主屏不出现：给一条带图标的浅色提示条，免得像是功能丢了。
            if brightnessEnabled && !showBrightness {
                HStack(spacing: 7) {
                    Image(systemName: "display.trianglebadge.exclamationmark")
                        .font(.system(size: Theme.fontSize(12), weight: .regular))
                        .foregroundStyle(Theme.tTertiary)
                        .frame(width: 20)
                    Text(L("没检测到可调亮度的外接显示器"))
                        .font(.system(size: Theme.fontSize(10), weight: .medium))
                        .foregroundStyle(Theme.tSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 9)
                .frame(height: 32)
                .background(RoundedRectangle(cornerRadius: Theme.subCardRadius, style: .continuous)
                    .fill(Color(light: Color.black.opacity(0.045), dark: Color.white.opacity(0.07))))
            }
            if showBrightness {
                BrightnessPopover(model: model, open: open)
            }
        }
        .padding(8)
        .frame(width: Self.width)
        // 里面的内容比外壳晚一点浮现，收起时一起快速淡出。
        .modifier(BrightnessContentFade(open: open))
        .brightnessGlass(cornerRadius: Theme.popoverCornerRadius)
    }
}

/// 标题行里的小圆钮：只放图标、平时无底，名称靠悬停提示；开着的（防休眠）整钮变绿。
private struct QuickTile: View {
    var icon: String
    var title: String
    var on: Bool
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        let green = Color(red: 0.2, green: 0.78, blue: 0.35)
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: Theme.fontSize(11.5), weight: .regular))
                .foregroundStyle(on ? green : Theme.tPrimary)
                .frame(width: 26, height: 26)
                // 平时不画底：只有悬停时浮出一层淡底，防休眠开着时变绿底。
                .background(Circle().fill(on ? green.opacity(0.18)
                                             : Color(light: Color.black.opacity(hover ? 0.07 : 0),
                                                     dark: Color.white.opacity(hover ? 0.14 : 0))))
                .overlay(Circle().strokeBorder(on ? green.opacity(0.45) : Color.clear, lineWidth: 0.5))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .onHover { hover = $0 }
    }
}

// MARK: - 弹层里的亮度、音量

/// 快捷弹层里的亮度和音量：一行「图标 名称 · 百分比」+ 胶囊滑块，亮度下面再加 0/25/50/75/100 档位。
struct BrightnessPopover: View {
    @ObservedObject var model: BrightnessModel
    var open: Bool

    var body: some View {
        VStack(spacing: 0) {
            QuickLevelRow(icon: "sun.max",
                          title: model.displayName.isEmpty ? L("亮度") : L("亮度") + " · " + model.displayName,
                          percent: model.percent)
            QuickSlider(percent: model.percent, warm: true, open: open, label: L("亮度")) { model.setPercent($0) }
            BrightnessPresets(model: model)
                .padding(.top, 5)
            // 这台显示器读不到音量（没有扬声器）时，不出现。
            if let volume = model.volume {
                QuickLevelRow(icon: "speaker.wave.2", title: L("音量"), percent: volume)
                QuickSlider(percent: volume, warm: false, open: open, label: L("音量")) { model.setVolume($0) }
            }
        }
    }
}

/// 滑块上面那一行：左边图标 + 名称，右边百分比。
private struct QuickLevelRow: View {
    var icon: String
    var title: String
    var percent: Int

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: Theme.fontSize(10.5), weight: .regular))
                .frame(width: 14)
            Text(title)
                .font(.system(size: Theme.fontSize(11)))
                .lineLimit(1)
            Spacer(minLength: 6)
            Text("\(percent)%")
                .font(.num(Theme.fontSize(11), .bold))
                .numberTransition(percent)
        }
        .foregroundStyle(Theme.tPrimary)
        .padding(.horizontal, 3)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }
}

/// 胶囊滑块（效果图 v11）：凹槽 + 渐变填充（两头圆，至少露出圆钮那么宽）+ 嵌在填充右端的白色圆钮。
/// 点哪里、拖到哪里，圆钮中心就跟到哪里；百分比不画在胶囊里。
private struct QuickSlider: View {
    var percent: Int
    /// true = 亮度的暖色，false = 音量的蓝色。
    var warm: Bool
    var open: Bool
    var label: String
    var set: (Int) -> Void

    private let height: CGFloat = 20
    private let knob: CGFloat = 16
    private let inset: CGFloat = 2

    private static let cool = LinearGradient(colors: [Color(red: 0.61, green: 0.76, blue: 1.0),
                                                      Color(red: 0.04, green: 0.52, blue: 1.0)],
                                             startPoint: .leading, endPoint: .trailing)

    var body: some View {
        GeometryReader { geo in
            // 填充最短也要盖住圆钮，所以 0% 也看得到一截。
            let minFill = knob + inset * 2
            let span = max(1, geo.size.width - minFill)
            // 展开时填充从最短长到当前值；拖动时跟手，不做动画（动画只绑在 open 上）。
            let fraction = open ? Double(percent) / 100 : 0
            let fillWidth = minFill + span * fraction
            ZStack(alignment: .leading) {
                Capsule().fill(BrightnessStyle.track)
                Capsule().fill(warm ? BrightnessStyle.warm : Self.cool)
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.5))
                    .frame(width: fillWidth)
                    .animation(open ? Motion.brightnessFill.delay(Motion.reduced ? 0 : 0.1) : nil, value: open)
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    Circle().fill(Color.white)
                        .frame(width: knob, height: knob)
                        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                        .padding(.trailing, inset)
                }
                .frame(width: fillWidth)
                .animation(open ? Motion.brightnessFill.delay(Motion.reduced ? 0 : 0.1) : nil, value: open)
            }
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        // 手指位置对应圆钮中心：两端各让出半个圆钮加边距。
                        let edge = minFill - knob / 2 - inset
                        set(BrightnessLogic.percent(atX: Double(value.location.x - edge),
                                                    width: Double(geo.size.width - edge * 2)))
                    }
            )
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue("\(percent)%")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: set(percent + 5)
            case .decrement: set(percent - 5)
            @unknown default: break
            }
        }
    }
}

private struct BrightnessContentFade: ViewModifier {
    var open: Bool
    func body(content: Content) -> some View {
        content
            .opacity(open ? 1 : 0)
            .animation(open ? Motion.popoverOpen.delay(Motion.reduced ? 0 : 0.07) : Motion.popoverClose, value: open)
    }
}

/// 液态玻璃（macOS 26+，折射和高光由系统画）；更早的系统、以及离屏截图用普通毛玻璃。
extension View {
    @ViewBuilder
    func brightnessGlass(cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *), !RenderMode.offscreen {
            // 压一点黑，让深色下的玻璃偏烟色，胶囊的暖色填充才跳得出来。
            self.glassEffect(.regular.tint(Color.black.opacity(0.22)), in: shape)
        } else {
            self
                .background(.regularMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
        }
    }
}

// MARK: - 胶囊滑块

enum BrightnessStyle {
    static let warm = LinearGradient(colors: [Color(red: 1.0, green: 0.76, blue: 0.31),
                                              Color(red: 1.0, green: 0.55, blue: 0.25)],
                                     startPoint: .leading, endPoint: .trailing)
    /// 胶囊的凹槽：深色下压暗，浅色下淡灰。
    static let track = Color(light: Color.black.opacity(0.08), dark: Color.black.opacity(0.32))
}

struct BrightnessCapsule: View {
    @ObservedObject var model: BrightnessModel
    var open: Bool
    private let height: CGFloat = 30

    var body: some View {
        GeometryReader { geo in
            // 展开时填充从 0 长到当前亮度；拖动时跟手，不做动画（动画只绑在 open 上）。
            let fraction = open ? Double(model.percent) / 100 : 0
            ZStack(alignment: .leading) {
                Rectangle().fill(BrightnessStyle.track)
                Rectangle().fill(BrightnessStyle.warm)
                    .frame(width: geo.size.width * fraction)
                    .animation(open ? Motion.brightnessFill.delay(Motion.reduced ? 0 : 0.1) : nil, value: open)
                HStack(spacing: 0) {
                    // 变量符号：太阳的光线随亮度变多。
                    Image(systemName: "sun.max", variableValue: Double(model.percent) / 100)
                        .font(.system(size: Theme.fontSize(14), weight: .semibold))
                    Spacer(minLength: 0)
                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text("\(model.percent)")
                            .font(.num(Theme.fontSize(13), .semibold))
                            .numberTransition(model.percent)
                        Text("%")
                            .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                            .opacity(0.75)
                    }
                }
                .foregroundStyle(.white)
                .shadow(color: Color(red: 0.47, green: 0.24, blue: 0.04).opacity(0.4), radius: 1.5, y: 1)
                .padding(.horizontal, 10)
                .allowsHitTesting(false)
            }
            .clipShape(Capsule())
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        model.setPercent(BrightnessLogic.percent(atX: Double(value.location.x),
                                                                  width: Double(geo.size.width)))
                    }
            )
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityLabel(L("亮度"))
        .accessibilityValue("\(model.percent)%")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: model.setPercent(model.percent + 5)
            case .decrement: model.setPercent(model.percent - 5)
            @unknown default: break
            }
        }
    }
}

// MARK: - 分段档位 0 / 25 / 50 / 75 / 100

struct BrightnessPresets: View {
    @ObservedObject var model: BrightnessModel
    private let height: CGFloat = 22
    private let inset: CGFloat = 2

    var body: some View {
        if Theme.liquid { liquidBody } else { classicBody }
    }

    /// 液态玻璃：和其他分段控件同一套可点、可拖的镜片（`LiquidTrack`）；滑块停在两档之间时镜片淡出。
    private var liquidBody: some View {
        let presets = BrightnessLogic.presets
        let hit = BrightnessLogic.matchingPreset(model.percent)
        return LiquidTrack(count: presets.count, selected: hit ?? -1, padding: inset, intensity: 0.5, cellUsesFX: false,
                           onSelect: { i in withAnimation(Motion.brightnessFill) { model.setPercent(presets[i]) } },
                           surface: { Capsule().fill(BrightnessStyle.track) },
                           lens: { fx in LiquidSelectionLens(shape: Capsule(style: .continuous), fx: fx) },
                           cell: { i, on, _ in
                               Text("\(presets[i])")
                                   .font(.num(Theme.fontSize(11.5), on ? .semibold : .regular))
                                   .foregroundStyle(on ? Theme.tPrimary : Theme.tSecondary)
                                   .frame(height: height - inset * 2)
                           })
        .frame(height: height)
    }

    private var classicBody: some View {
        let presets = BrightnessLogic.presets
        let hit = BrightnessLogic.matchingPreset(model.percent)
        return GeometryReader { geo in
            let itemWidth = (geo.size.width - inset * 2) / CGFloat(presets.count)
            ZStack(alignment: .leading) {
                // 选中的那格：用弹簧滑到新位置；不在任何档位上时淡出。
                RoundedRectangle(cornerRadius: (height - inset * 2) / 2, style: .continuous)
                    .fill(Color(light: .white, dark: Color.white.opacity(0.24)))
                    .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                    .frame(width: itemWidth, height: height - inset * 2)
                    .offset(x: inset + itemWidth * CGFloat(hit ?? 0))
                    .opacity(hit == nil ? 0 : 1)
                    .animation(Motion.spring, value: hit)
                HStack(spacing: 0) {
                    ForEach(Array(presets.enumerated()), id: \.offset) { index, value in
                        Button {
                            withAnimation(Motion.brightnessFill) { model.setPercent(value) }
                        } label: {
                            Text("\(value)")
                                .font(.num(Theme.fontSize(11.5), hit == index ? .semibold : .regular))
                                .foregroundStyle(hit == index ? Theme.tPrimary : Theme.tSecondary)
                                .frame(width: itemWidth, height: height - inset * 2)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, inset)
            }
            .frame(width: geo.size.width, height: height, alignment: .leading)
            .background(Capsule().fill(BrightnessStyle.track))
        }
        .frame(height: height)
    }
}

// MARK: - 音量（工具页「外接显示器」卡里用）

/// 音量一行（2026-11-08 效果图方案 B）：喇叭（声波随音量变多）+ 细滑块 + 百分比。
/// 填充是半透明的淡色（不是深色块），圆钮是白色带细描边，音量很低时也不会出现一小截发黑的条。
struct BrightnessVolumeRow: View {
    @ObservedObject var model: BrightnessModel
    private let knob: CGFloat = 16

    private static let fill = Color(light: Color(red: 0.235, green: 0.22, blue: 0.275).opacity(0.34),
                                    dark: Color.white.opacity(0.55))

    var body: some View {
        let volume = model.volume ?? 0
        HStack(spacing: 9) {
            Image(systemName: "speaker.wave.3.fill", variableValue: Double(volume) / 100)
                .font(.system(size: Theme.fontSize(12), weight: .medium))
                .foregroundStyle(Theme.tPrimary)
                .frame(width: 18)
            GeometryReader { geo in
                let fraction = Double(volume) / 100
                ZStack(alignment: .leading) {
                    Capsule().fill(BrightnessStyle.track)
                        .frame(height: 6)
                    Capsule().fill(Self.fill)
                        .frame(width: max(0, (geo.size.width - knob) * fraction + knob / 2), height: 6)
                    Circle().fill(Color.white)
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.1), lineWidth: 0.5))
                        .frame(width: knob, height: knob)
                        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                        .offset(x: (geo.size.width - knob) * fraction)
                }
                .frame(height: geo.size.height)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            // 点的位置对应圆钮中心，所以两端各让出半个圆钮。
                            model.setVolume(BrightnessLogic.percent(atX: Double(value.location.x) - Double(knob) / 2,
                                                                     width: Double(geo.size.width) - Double(knob)))
                        }
                )
            }
            .frame(height: knob)
            Text("\(volume)%")
                .font(.num(Theme.fontSize(11.5), .semibold))
                .foregroundStyle(Theme.tPrimary)
                .numberTransition(volume)
                .frame(width: 34, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L("音量"))
        .accessibilityValue("\(volume)%")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: model.setVolume(volume + 5)
            case .decrement: model.setVolume(volume - 5)
            @unknown default: break
            }
        }
    }
}
