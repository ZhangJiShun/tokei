import SwiftUI
import AppKit
import IOKit.ps
import IOKit.pwr_mgt

// 防休眠：向系统申请电源断言（IOPMAssertion），不起子进程。
// 保持亮屏 = 既防关屏又防系统睡眠；允许关屏 = 只防系统在空闲时睡眠。
final class AwakeHold: ObservableObject {
    /// 是否正在防休眠。
    @Published var active: Bool = false
    /// false = 保持亮屏；true = 允许关屏。
    @Published var allowDisplaySleep = false
    /// 定时结束的时刻；nil 表示一直保持到手动停止。
    @Published var endsAt: Date?

    /// 状态变化时通知菜单栏刷新。
    var onStateChange: (() -> Void)?

    private var displayAssertion: IOPMAssertionID = 0
    private var systemAssertion: IOPMAssertionID = 0
    private var autoStopTimer: Timer?
    private var batteryWatch: Timer?

    /// 低电量保护：开着时，没插电且电量到 20% 以下就自动停止。
    var lowBatteryGuard: Bool { get { UserDefaults.standard.value(for: AppPreferences.keepAwakeLowBattery) } set { saveLowBatteryGuard(newValue) } }

    private func saveLowBatteryGuard(_ on: Bool) {
        UserDefaults.standard.setValue(on, for: AppPreferences.keepAwakeLowBattery)
        syncBatteryTimer()
        objectWillChange.send()
    }

    deinit {
        releaseAssertions()
    }

    // MARK: 开关

    func toggle() {
        if active { stop() } else { start(forMinutes: nil) }
    }

    /// `minutes` 为空或不大于 0，就一直保持，直到手动停止。
    func start(forMinutes minutes: Int?) {
        guard let minutes, minutes > 0 else { return start(endsAt: nil) }
        start(endsAt: Date(timeIntervalSinceNow: Double(minutes) * 60))
    }

    func stop() {
        releaseAssertions()
        active = false
        endsAt = nil
        onStateChange?()
    }

    /// 切换模式：运行中就按新选项重建断言，剩余时长不变。
    func setMode(allowDisplaySleep allow: Bool) {
        allowDisplaySleep = allow
        if active { start(endsAt: endsAt) }
    }

    // MARK: 内部

    /// 按结束时刻启动：切换模式时沿用原来的结束时刻，不会被取整改掉。
    private func start(endsAt end: Date?) {
        releaseAssertions()
        var displayOK = allowDisplaySleep
        if !displayOK, let handle = takeAssertion(kIOPMAssertionTypePreventUserIdleDisplaySleep, label: "display") {
            displayAssertion = handle
            displayOK = true
        }
        let systemHandle = takeAssertion(kIOPMAssertionTypePreventUserIdleSystemSleep, label: "system")
        if let systemHandle { systemAssertion = systemHandle }
        // 系统断言没拿到时，只有「保持亮屏」且亮屏断言拿到了才算成功。
        let holding = systemHandle != nil || (!allowDisplaySleep && displayOK)
        guard holding else {
            stop()
            return
        }
        endsAt = end
        active = true
        if let end { scheduleAutoStop(at: end) }
        syncBatteryTimer()
        onStateChange?()
    }

    /// 向系统要一个电源断言；失败记一条日志并返回 nil。名字在 `pmset -g assertions` 里看得到，不是界面文案。
    private func takeAssertion(_ kind: String, label: String) -> IOPMAssertionID? {
        var handle: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            kind as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Tokei 防休眠" as CFString, &handle) // l10n-ignore
        if status == kIOReturnSuccess { return handle }
        TokeiLog.error("keep-awake", "\(label) sleep assertion failed (status=\(status))")
        return nil
    }

    private func scheduleAutoStop(at end: Date) {
        let wait = max(1, end.timeIntervalSinceNow)
        let stopper = Timer(timeInterval: wait, repeats: false) { [weak self] _ in self?.stop() }
        stopper.tolerance = min(max(0.5, wait * 0.05), 10)
        RunLoop.main.add(stopper, forMode: .common)
        autoStopTimer = stopper
    }

    private func syncBatteryTimer() {
        batteryWatch?.invalidate()
        batteryWatch = nil
        guard active, lowBatteryGuard else { return }
        let watcher = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            self?.stopIfBatteryLow()
        }
        watcher.tolerance = 10
        RunLoop.main.add(watcher, forMode: .common)
        batteryWatch = watcher
    }

    /// 没插电且电量 ≤ 20% 时自动停止（开了「低电量保护」才查）。
    private func stopIfBatteryLow() {
        guard lowBatteryGuard, let battery = Self.batteryReading(), !battery.charging else { return }
        if battery.percent <= 20 { stop() }
    }

    /// 放掉断言、取消两个定时器。
    private func releaseAssertions() {
        if displayAssertion != 0 { IOPMAssertionRelease(displayAssertion) }
        if systemAssertion != 0 { IOPMAssertionRelease(systemAssertion) }
        displayAssertion = 0
        systemAssertion = 0
        autoStopTimer?.invalidate()
        autoStopTimer = nil
        batteryWatch?.invalidate()
        batteryWatch = nil
    }

    /// 第一块电源的电量百分比和是否在充电（接着交流电）；台式机没有电池时为 nil。
    static func batteryReading() -> (percent: Int, charging: Bool)? {
        let noBattery: (percent: Int, charging: Bool)? = nil
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let detail = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue()
                    as? [String: Any] else { continue }
            let current = detail[kIOPSCurrentCapacityKey] as? Int ?? 0
            let maximum = detail[kIOPSMaxCapacityKey] as? Int ?? 100
            let onAC = (detail[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            return (maximum > 0 ? current * 100 / maximum : current, onAC)
        }
        return noBattery
    }
}
