import AppKit
import Combine
import ApplicationServices
import CoreAudio

/// 键盘控制外接显示器：鼠标在外接屏上时，键盘上带太阳 / 喇叭图标的键（亮度、音量）调的是这块外接屏，
/// 鼠标在内置屏上时按键原样交还系统。设置里「键盘控制外接屏」开关，默认关。
///
/// 原理和清洁键盘一样：用系统事件拦截（需要「辅助功能」权限）。只吞掉自己处理了的键，其余一律放行。
/// 音量键还要求系统当前的声音输出就是这块显示器（DisplayPort / HDMI），否则放行——
/// 比如戴着蓝牙耳机时，音量键该调耳机，不能被我们抢走。
final class MonitorKeyControl: ObservableObject {
    static let shared = MonitorKeyControl()
    static let enabledKey = "monitorKeyControlEnabled"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    /// 「辅助功能」权限是否已开（界面里显示状态用）。
    @Published private(set) var trusted = AXIsProcessTrusted()

    private let eventTap = SystemEventTap()
    private let snapshotLock = NSLock()
    private struct Snapshot {
        var available = false
        var volumeAvailable = false
        var audioIsDisplay = false
        var externalFrames: [CGRect] = []
    }
    private var snapshot = Snapshot()
    /// 拦截线程只读这份快照；屏幕、显示器探测结果、声音输出变化时在主线程重算，平时不轮询。
    private var modelObserver: AnyCancellable?
    private var screenObserver: NSObjectProtocol?
    private var audioIsDisplay = false
    private var audioListener: AudioObjectPropertyListenerBlock?
    private var audioAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    /// 同一次按键可能同时以「普通按键」和「媒体键」两种事件到达，短时间内只认先到的那种，免得一次按两步。
    private enum Source { case keyboard, media }
    private var lastHandled: (source: Source, time: TimeInterval)?
    /// 显示器读不到时，按键触发重新探测的上一次时间（限流用）。
    private var lastProbeRetry: TimeInterval = 0

    deinit { removeTap() }

    /// 按设置装上或拆掉拦截。启动时、设置开关变化时、小工具页出现时调用；`prompt` 为 true 时没权限就弹系统授权提示。
    func apply(prompt: Bool = false) {
        trusted = AXIsProcessTrusted()
        guard Self.enabled, BrightnessModel.enabled, !RenderMode.offscreen else { removeTap(); return }
        guard trusted else {
            removeTap()
            if prompt {
                let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
            }
            return
        }
        guard !eventTap.isRunning else { return }
        audioIsDisplay = Self.audioOutputIsDisplay()
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.audioIsDisplay = Self.audioOutputIsDisplay()
            self.refreshSnapshot()
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &audioAddress, .main, listener) == noErr {
            audioListener = listener
        } else {
            audioIsDisplay = false
        }
        refreshSnapshot()
        guard installTap() else { removeTap(); return }
        BrightnessModel.shared.probe()
        // objectWillChange 在值改之前发出，挪到下一轮主循环再读新值。
        modelObserver = BrightnessModel.shared.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.refreshSnapshot() }
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.refreshSnapshot() }
    }

    private func installTap() -> Bool {
        let mask = SystemEventTap.mask(for: [.keyDown, .keyUp], includeSystemDefined: true)
        return eventTap.start(mask: mask, mode: .background) { [weak self] type, event in
            guard let self else { return .pass }
            return self.handle(type: type, event: event)
        }
    }

    private func removeTap() {
        eventTap.stop()
        if let audioListener {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &audioAddress, .main, audioListener)
        }
        audioListener = nil
        modelObserver = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
    }

    // MARK: 事件

    fileprivate func handle(type: CGEventType, event: CGEvent) -> SystemEventTap.Disposition {
        let key: BrightnessLogic.MonitorKey
        let source: Source
        let isDown: Bool
        switch type {
        case .keyDown, .keyUp:
            let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
            guard let target = BrightnessLogic.monitorKey(keyboardKeyCode: code) else { return .pass }
            key = target; source = .keyboard; isDown = type == .keyDown
        default:
            guard type.rawValue == 14, let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8,
                  let target = BrightnessLogic.monitorKey(systemKeyCode: (ns.data1 & 0xFFFF0000) >> 16)
            else { return .pass }
            key = target; source = .media; isDown = ((ns.data1 & 0xFF00) >> 8) == 0xA
        }
        snapshotLock.lock()
        let current = snapshot
        snapshotLock.unlock()
        guard current.available else {
            DispatchQueue.main.async { [weak self] in self?.retryProbe() }
            return .pass
        }
        // 用当前光标位置而不是事件自带坐标：第三方工具合成的媒体键坐标可能是 (0,0)。CGEvent(source:) 可在后台线程调用。
        let cursor = CGEvent(source: nil)?.location ?? event.location
        guard current.externalFrames.contains(where: { $0.contains(cursor) }) else { return .pass }
        guard key.isBrightness || (current.volumeAvailable && current.audioIsDisplay) else { return .pass }
        if isDown { DispatchQueue.main.async { [weak self] in self?.perform(key, from: source) } }
        return .consume
    }

    private func retryProbe() {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastProbeRetry > 3 {
            lastProbeRetry = now
            BrightnessModel.shared.probe()
        }
    }

    private func refreshSnapshot() {
        let screens = NSScreen.screens
        let primaryHeight = screens.first?.frame.height ?? 0
        let frames = screens.compactMap { screen -> CGRect? in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  CGDisplayIsBuiltin(id) == 0 else { return nil }
            let frame = screen.frame
            return CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
        }
        let model = BrightnessModel.shared
        let updated = Snapshot(available: model.availability == .available, volumeAvailable: model.volume != nil,
                               audioIsDisplay: audioIsDisplay, externalFrames: frames)
        snapshotLock.lock()
        snapshot = updated
        snapshotLock.unlock()
    }

    private func perform(_ key: BrightnessLogic.MonitorKey, from source: Source) {
        guard eventTap.isRunning, Self.enabled, BrightnessModel.enabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastHandled, last.source != source, now - last.time < 0.08 { return }
        lastHandled = (source, now)
        let model = BrightnessModel.shared
        if key.isBrightness {
            model.setPercent(BrightnessLogic.stepped(model.percent, up: key.isUp))
        } else if let volume = model.volume {
            model.setVolume(BrightnessLogic.stepped(volume, up: key.isUp))
        }
    }

    // MARK: 判断条件

    /// 系统当前的声音输出是不是走显示器线（DisplayPort / HDMI）。
    private static func audioOutputIsDisplay() -> Bool {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr
        else { return false }
        var transport = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyTransportType
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeDisplayPort || transport == kAudioDeviceTransportTypeHDMI
    }
}
