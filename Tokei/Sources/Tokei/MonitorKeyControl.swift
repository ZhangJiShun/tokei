import AppKit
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

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    /// 同一次按键可能同时以「普通按键」和「媒体键」两种事件到达，短时间内只认先到的那种，免得一次按两步。
    private enum Source { case keyboard, media }
    private var lastHandled: (source: Source, time: TimeInterval)?
    /// 显示器读不到时，按键触发重新探测的上一次时间（限流用）。
    private var lastProbeRetry: TimeInterval = 0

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
        guard tap == nil else { return }
        installTap()
        BrightnessModel.shared.probe()
    }

    private func installTap() {
        var mask: CGEventMask = 0
        mask |= CGEventMask(1) << CGEventMask(CGEventType.keyDown.rawValue)
        mask |= CGEventMask(1) << CGEventMask(CGEventType.keyUp.rawValue)
        mask |= CGEventMask(1) << 14   // NX_SYSDEFINED：媒体键（亮度、音量）
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<MonitorKeyControl>.fromOpaque(refcon).takeUnretainedValue()
            return me.handle(type: type, event: event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask, callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        source = src
    }

    private func removeTap() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
    }

    // MARK: 事件

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        case .keyDown, .keyUp:
            let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
            guard let key = BrightnessLogic.monitorKey(keyboardKeyCode: code), shouldHandle(key) else { return pass }
            if type == .keyDown { perform(key, from: .keyboard) }
            return nil
        default:
            guard type.rawValue == 14, let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else { return pass }
            let data = ns.data1
            let code = (data & 0xFFFF0000) >> 16
            let isDown = ((data & 0xFF00) >> 8) == 0xA
            guard let key = BrightnessLogic.monitorKey(systemKeyCode: code), shouldHandle(key) else { return pass }
            if isDown { perform(key, from: .media) }
            return nil
        }
    }

    /// 这个键现在该不该由我们接管。
    private func shouldHandle(_ key: BrightnessLogic.MonitorKey) -> Bool {
        guard Self.enabled else { return false }
        let model = BrightnessModel.shared
        guard model.availability == .available else {
            // 没探测过就探测；上次没读到（比如显示器刚唤醒）也隔 3 秒再试，不然按键会一直失灵。
            let now = ProcessInfo.processInfo.systemUptime
            if model.availability == .unknown || now - lastProbeRetry > 3 {
                lastProbeRetry = now
                model.probe()
            }
            return false
        }
        guard Self.mouseIsOnExternalDisplay() else { return false }
        if !key.isBrightness {
            guard model.volume != nil, Self.audioOutputIsDisplay() else { return false }
        }
        return true
    }

    private func perform(_ key: BrightnessLogic.MonitorKey, from source: Source) {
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

    private static func mouseIsOnExternalDisplay() -> Bool {
        let location = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(location, $0.frame, false) }),
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else { return false }
        return CGDisplayIsBuiltin(id) == 0
    }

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
