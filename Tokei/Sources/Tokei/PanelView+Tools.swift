import SwiftUI
import AppKit
import TokeiUpdateSecurity

extension PanelView {
    var toolsContent: some View {
        let ka = store.keepAwake
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L("小工具"))
                    .font(.system(size: Theme.fontSize(15), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                Text(L("不常用的小功能收在这里"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
            .staggerIn(0)
            // 关掉「快捷里显示亮度」后卡片也要留着（开关在里面），所以不再按亮度开关隐藏。
            toolsMonitorSection.staggerIn(1)
            toolsKeyboardSection.staggerIn(2)
            toolsWipeSection.staggerIn(3)
            ToolsDockSectionView().staggerIn(4)
            settingsSection("cup.and.saucer", L("防休眠")) {
                settingsToggleRow(L("保持唤醒"), isOn: Binding(
                    get: { ka.active },
                    set: { $0 ? ka.start(minutes: toolsAwakeMinutes == 0 ? nil : toolsAwakeMinutes) : ka.stop() }))
                settingsControlRow(L("时长")) {
                    ChoiceSegmented(
                        options: [(id: 0, label: L("无限期")), (id: 15, label: "15m"), (id: 30, label: "30m"),
                                  (id: 60, label: "1h"), (id: 120, label: "2h")],
                        selection: Binding(get: { toolsAwakeMinutes }, set: { v in
                            toolsAwakeMinutes = v
                            if ka.active { ka.start(minutes: v == 0 ? nil : v) }
                        }))
                        .frame(width: 210)
                }
                settingsControlRow(L("模式")) {
                    ChoiceSegmented(
                        options: [(id: false, label: L("保持亮屏")), (id: true, label: L("允许关屏"))],
                        selection: Binding(get: { ka.allowDisplaySleep }, set: { ka.setMode(allowDisplaySleep: $0) }))
                        .frame(width: 150)
                }
                settingsToggleRow(L("低电量保护"), isOn: Binding(
                    get: { ka.lowBatteryGuard }, set: { ka.lowBatteryGuard = $0 }))
            }
            .staggerIn(5)
            settingsReminderSection.staggerIn(6)
        }
    }

    /// 工具页的「清洁键盘」卡：开始按钮 + 原设置页「小工具 › 清洁键盘」折叠行里的设置（同一批 @AppStorage 键）。
    var toolsKeyboardSection: some View {
        settingsSection("keyboard", L("清洁键盘")) {
            settingsControlRow(L("锁住键盘，用鼠标解锁")) {
                settingsActionButton(icon: "keyboard", title: L("开始")) { store.keyboardLock.lock() }
            }
            settingsControlRow(L("自动解锁时间")) {
                ChoiceSegmented(
                    options: KeyboardLock.minuteChoices.map { (id: $0, label: L("%@ 分钟", $0)) },
                    selection: $keyboardLockMinutes)
                    .frame(width: 180)
            }
            settingsControlRow(L("解锁方式")) {
                ChoiceSegmented(
                    options: [(id: false, label: L("单击")), (id: true, label: L("长按 2 秒"))],
                    selection: $keyboardLockHold)
                    .frame(width: 150)
            }
            settingsToggleRow(L("同时屏蔽触控板点击"), isOn: $keyboardLockBlockMouse)
            Text(L("电源键和 Touch ID 键拦不住，清洁时别压它们。首次使用需要在系统设置里给「辅助功能」权限。"))
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 工具页的「擦屏幕」卡：开始按钮 + 自动恢复时间（原来藏在设置页清洁键盘折叠行里）。
    var toolsWipeSection: some View {
        settingsSection("display", L("擦屏幕")) {
            settingsControlRow(L("黑屏，动一下鼠标恢复")) {
                settingsActionButton(icon: "display", title: L("开始")) { store.wipeScreen.start() }
            }
            settingsControlRow(L("擦屏自动恢复时间")) {
                ChoiceSegmented(
                    options: WipeScreenGuard.minuteChoices.map { (id: $0, label: L("%@ 分钟", $0)) },
                    selection: $wipeScreenMinutes)
                    .frame(width: 180)
            }
        }
    }

    /// 小工具页的「外接显示器」卡（2026-11-08 效果图排法 X）：亮度、音量，加键盘控制开关。
    var toolsMonitorSection: some View {
        ToolsMonitorSectionView()
    }

}

/// 工具页的「程序坞」卡（2026-12-06 效果图方案 B）：一键 `killall Dock`，系统会自动把程序坞拉起来。
/// 程序坞连续运行多天后偶尔不再把自己占的那块报给系统，窗口放大后底部会钻到程序坞下面，重启一下就好。
private struct ToolsDockSectionView: View {
    private enum Outcome { case done, failed }
    @State private var outcome: Outcome?
    @State private var running = false
    @State private var attempt = 0

    var body: some View {
        PanelView.settingsSection("dock.rectangle", L("程序坞")) {
            PanelView.settingsControlRow(L("重启程序坞")) {
                PanelView.settingsActionButton(icon: "dock.rectangle", title: L("重启")) { restart() }
            }
            Text(L("放大窗口后底部钻到程序坞下面时，点一下"))
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            switch outcome {
            case .done:
                Label(L("程序坞已重启"), systemImage: "checkmark")
                    .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                    .foregroundStyle(Theme.okGreen)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .failed:
                Label(L("没能重启程序坞，请稍后再试"), systemImage: "exclamationmark.triangle")
                    .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                    .foregroundStyle(Theme.warnOrange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case nil:
                EmptyView()
            }
        }
    }

    private func restart() {
        guard !running else { return }
        running = true
        attempt += 1
        let current = attempt
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = SubprocessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/killall"),
                arguments: ["Dock"],
                timeout: 10,
                discardOutput: true
            ).succeeded
            DispatchQueue.main.async {
                running = false
                outcome = ok ? .done : .failed
                // 4 秒后提示自己收起；期间又点了一次就让新的那次说了算。
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    if attempt == current { outcome = nil }
                }
            }
        }
    }
}

private struct ToolsMonitorSectionView: View {
    @ObservedObject private var brightness = BrightnessModel.shared
    @ObservedObject private var keyControl = MonitorKeyControl.shared
    @ObservedObject private var mainDisplay = MainDisplay.shared
    @AppStorage(BrightnessModel.enabledKey) private var brightnessEnabled = true
    @AppStorage(MonitorKeyControl.enabledKey) private var monitorKeyEnabled = false

    var body: some View {
        PanelView.settingsSection("display", L("外接显示器")) {
            if mainDisplay.available {
                PanelView.settingsControlRow(L("主显示器")) {
                    ChoiceSegmented(
                        options: mainDisplay.items.map { (id: $0.id, label: $0.name) },
                        selection: Binding(
                            get: { mainDisplay.items.first(where: \.isMain)?.id ?? 0 },
                            set: { mainDisplay.setMain($0) }))
                        .frame(width: 230)
                }
            }
            if brightness.availability == .available {
                if !brightness.displayName.isEmpty && !mainDisplay.available {
                    PanelView.settingsValueRow(L("当前显示器")) {
                        Text(brightness.displayName)
                            .font(.system(size: Theme.fontSize(10.5), weight: .medium))
                            .foregroundStyle(Theme.tSecondary)
                    }
                }
                VStack(spacing: 6) {
                    BrightnessCapsule(model: brightness, open: true)
                    BrightnessPresets(model: brightness)
                    if brightness.volume != nil { BrightnessVolumeRow(model: brightness) }
                }
                .padding(.vertical, 6)
                PanelView.settingsToggleRow(L("键盘控制外接屏"), isOn: $monitorKeyEnabled)
                    .onChange(of: monitorKeyEnabled) { _ in keyControl.apply(prompt: true) }
                Text(L("鼠标在外接屏上时，键盘上的亮度键、音量键调这块屏；在内置屏上照常。"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tSecondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if monitorKeyEnabled {
                    if keyControl.trusted {
                        Label(L("辅助功能权限已开启"), systemImage: "checkmark")
                            .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                            .foregroundStyle(Color.green)
                    } else {
                        HStack(spacing: 8) {
                            Label(L("还没有「辅助功能」权限，按键暂时不生效"), systemImage: "exclamationmark.triangle")
                                .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                                .foregroundStyle(Color.orange)
                            Spacer(minLength: 4)
                            PanelView.settingsActionButton(icon: "gearshape", title: L("去授权")) { keyControl.apply(prompt: true) }
                        }
                    }
                }
            } else if brightnessEnabled {
                Text(L("没检测到可调节的外接显示器（需要用线连接、并支持 DDC 的显示器）。"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tSecondary)
                    .padding(.vertical, 6)
            }
            PanelView.settingsToggleRow(L("快捷里显示亮度"), isOn: $brightnessEnabled)
        }
        .onAppear {
            brightness.probe()
            keyControl.apply()
            mainDisplay.refresh()
        }
    }
}
