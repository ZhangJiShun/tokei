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

    /// minutes 为空或不大于 0 表示一直保持，直到手动停止。
    func start(minutes: Int?) {
        guard let minutes, minutes > 0 else { return start(endsAt: nil) }
        start(endsAt: Date().addingTimeInterval(TimeInterval(minutes) * 60))
    }

    /// 向系统要一个电源断言；失败记一条日志并返回 nil。名字在 `pmset -g assertions` 里看得到，不是界面文案。
    private func takeAssertion(_ kind: String, label: String) -> IOPMAssertionID? {
        var handle: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kind as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Tokei 防休眠" as CFString, &handle) // l10n-ignore
        guard result == kIOReturnSuccess else {
            TokeiLog.error("keep-awake", "\(label) sleep assertion failed (status=\(result))")
            return nil
        }
        return handle
    }

    /// 按结束时刻启动：切换模式时沿用原来的 endsAt，不会被取整改掉。
    /// 保持亮屏 = 防关屏 + 防系统睡眠；允许关屏 = 只防系统睡眠。
    private func start(endsAt end: Date?) {
        clear()
        var displayHeld = true
        if !allowDisplaySleep {
            if let id = takeAssertion(kIOPMAssertionTypePreventUserIdleDisplaySleep, label: "display") {
                displayID = id
            } else {
                displayHeld = false
            }
        }
        var systemHeld = false
        if let id = takeAssertion(kIOPMAssertionTypePreventUserIdleSystemSleep, label: "system") {
            systemID = id
            systemHeld = true
        }
        // 系统断言没拿到时，只有「保持亮屏」且亮屏断言拿到了才算成功。
        guard systemHeld || (!allowDisplaySleep && displayHeld) else {
            stop()
            return
        }
        active = true
        endsAt = end
        if let end { scheduleAutoStop(at: end) }
        syncBatteryTimer()
        notifyMenu()
    }

    private func scheduleAutoStop(at end: Date) {
        let wait = max(1, end.timeIntervalSinceNow)
        let stopper = Timer(timeInterval: wait, repeats: false) { [weak self] _ in self?.stop() }
        stopper.tolerance = min(max(0.5, wait * 0.05), 10)
        RunLoop.main.add(stopper, forMode: .common)
        timer = stopper
    }

    func stop() {
        clear()
        active = false
        endsAt = nil
        notifyMenu()
    }

    /// 切换模式：运行中就按新选项重建断言，剩余时长不变。
    func setMode(allowDisplaySleep: Bool) {
        self.allowDisplaySleep = allowDisplaySleep
        if active { start(endsAt: endsAt) }
    }

    private func clear() {
        for held in [\KeepAwake.displayID, \KeepAwake.systemID] {
            guard self[keyPath: held] != 0 else { continue }
            IOPMAssertionRelease(self[keyPath: held])
            self[keyPath: held] = 0
        }
        timer?.invalidate(); timer = nil
        batteryTimer?.invalidate(); batteryTimer = nil
    }

    /// 没插电且电量 ≤ 20% 时自动停止（开了「低电量保护」才查）。
    private func checkBattery() {
        guard lowBatteryGuard, let battery = Self.batteryState() else { return }
        if !battery.charging && battery.pct <= 20 { stop() }
    }

    var onStateChange: (() -> Void)?

    deinit {
        clear()
    }

    private func notifyMenu() {
        onStateChange?()
    }

    /// 第一块电源的电量百分比和是否在充电（接着交流电）；台式机没有电池时为 nil。
    static func batteryState() -> (pct: Int, charging: Bool)? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in sources {
            guard let detail = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue()
                    as? [String: Any] else { continue }
            let current = detail[kIOPSCurrentCapacityKey] as? Int ?? 0
            let capacity = detail[kIOPSMaxCapacityKey] as? Int ?? 100
            let plugged = (detail[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            return (capacity > 0 ? current * 100 / capacity : current, plugged)
        }
        return nil
    }
}
