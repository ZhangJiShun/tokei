import SwiftUI
import AppKit
import IOKit.ps
import IOKit.pwr_mgt

// 防休眠:macOS 原生 ProcessInfo.beginActivity 电源断言,不起子进程。
// 保持亮屏 = 防关屏+防系统睡眠;允许关屏 = 仅防系统空闲睡眠。
final class KeepAwake: ObservableObject {
    @Published var active = false
    @Published var allowDisplaySleep = false   // false=保持亮屏  true=允许关屏
    @Published var endsAt: Date? = nil

    private var displayID: IOPMAssertionID = 0
    private var systemID: IOPMAssertionID = 0
    private var timer: Timer?
    private var batteryTimer: Timer?

    var lowBatteryGuard: Bool {
        get { UserDefaults.standard.value(for: AppPreferences.keepAwakeLowBattery) }
        set {
            UserDefaults.standard.setValue(newValue, for: AppPreferences.keepAwakeLowBattery)
            syncBatteryTimer()
            objectWillChange.send()
        }
    }

    private func syncBatteryTimer() {
        batteryTimer?.invalidate()
        batteryTimer = nil
        guard active && lowBatteryGuard else { return }
        let bt = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            self?.checkBattery()
        }
        bt.tolerance = 10
        RunLoop.main.add(bt, forMode: .common)
        batteryTimer = bt
    }

    func toggle() { active ? stop() : start(minutes: nil) }

    func start(minutes: Int?) {
        let end = (minutes ?? 0) > 0 ? Date().addingTimeInterval(Double(minutes!) * 60) : nil
        start(endsAt: end)
    }

    // 按结束时刻启动:切换模式时保留原来的 endsAt,不被取整改掉。
    private func start(endsAt end: Date?) {
        clear()
        // 系统电源断言的名字（pmset -g assertions 里看得到），不是界面文案。
        let name = "Tokei 防休眠" as CFString // l10n-ignore
        let level = IOPMAssertionLevel(kIOPMAssertionLevelOn)
        // 保持亮屏 = 防关屏 + 防系统睡眠;允许关屏 = 仅防系统睡眠
        var displayOK = true
        if !allowDisplaySleep {
            var newDisplayID: IOPMAssertionID = 0
            let status = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                level, name, &newDisplayID
            )
            if status == kIOReturnSuccess {
                displayID = newDisplayID
            } else {
                displayOK = false
                TokeiLog.error("keep-awake", "display sleep assertion failed (status=\(status))")
            }
        }
        var newSystemID: IOPMAssertionID = 0
        let sysStatus = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            level, name, &newSystemID
        )
        let systemOK = sysStatus == kIOReturnSuccess
        if systemOK {
            systemID = newSystemID
        } else {
            TokeiLog.error("keep-awake", "system sleep assertion failed (status=\(sysStatus))")
        }
        guard systemOK || (!allowDisplaySleep && displayOK) else {
            clear()
            active = false
            endsAt = nil
            notifyMenu()
            return
        }
        active = true
        endsAt = end
        if let end = end {
            let interval = max(1, end.timeIntervalSinceNow)
            let t = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
                self?.stop()
            }
            t.tolerance = min(max(0.5, interval * 0.05), 10)
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
        syncBatteryTimer()
        notifyMenu()
    }

    func stop() {
        clear()
        active = false
        endsAt = nil
        notifyMenu()
    }

    // 切换模式:运行中则用新选项重建断言,保留剩余时长。
    func setMode(allowDisplaySleep: Bool) {
        self.allowDisplaySleep = allowDisplaySleep
        if active {
            start(endsAt: endsAt)
        }
    }

    private func clear() {
        if displayID != 0 { IOPMAssertionRelease(displayID); displayID = 0 }
        if systemID != 0 { IOPMAssertionRelease(systemID); systemID = 0 }
        timer?.invalidate(); timer = nil
        batteryTimer?.invalidate(); batteryTimer = nil
    }

    private func checkBattery() {
        guard lowBatteryGuard, let st = Self.batteryState() else { return }
        if !st.charging && st.pct <= 20 { stop() }
    }

    var onStateChange: (() -> Void)?

    deinit {
        clear()
    }

    private func notifyMenu() {
        onStateChange?()
    }

    static func batteryState() -> (pct: Int, charging: Bool)? {
        guard let snap = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snap)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(snap, ps)?.takeUnretainedValue() as? [String: Any]
            else { continue }
            let cur = d[kIOPSCurrentCapacityKey] as? Int ?? 0
            let mx = d[kIOPSMaxCapacityKey] as? Int ?? 100
            let state = d[kIOPSPowerSourceStateKey] as? String ?? ""
            return (mx > 0 ? cur * 100 / mx : cur, state == kIOPSACPowerValue)
        }
        return nil
    }
}
