import AppKit
import IOKit

// 外接显示器亮度：通过 DDC/CI 直接调显示器本身的亮度（相当于按显示器背面的按键），入口是面板标题栏的太阳按钮。
//
// 用的是苹果没有公开的 IOAVService 接口（Apple 芯片上 DDC 的唯一通道，MonitorControl、m1ddc 等同类开源项目也都这么做），
// 所以 macOS 大版本升级后有失效的可能：失效时读不到亮度，标题栏的太阳按钮就不出现，Tokei 其他功能不受影响。
// 不联网、不读用户数据；只在面板打开、插拔显示器时探测一次，拖动时才写。

// 这三个函数在运行时用 dlsym 去 IOKit 里找，不在编译期直接链接：
// 系统哪天删了它们，`@_silgen_name` 直接链接会让整个 App 启动时就因找不到符号而退出；
// 运行时找不到只会让 `AVServiceAPI.shared` 为 nil，亮度按钮不出现，其余功能照常。
private struct AVServiceAPI {
    typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    typealias I2C = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    let create: Create
    let writeI2C: I2C
    let readI2C: I2C

    static let shared: AVServiceAPI? = {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let create = dlsym(handle, "IOAVServiceCreateWithService"),
              let write = dlsym(handle, "IOAVServiceWriteI2C"),
              let read = dlsym(handle, "IOAVServiceReadI2C") else { return nil }
        return AVServiceAPI(create: unsafeBitCast(create, to: Create.self),
                            writeI2C: unsafeBitCast(write, to: I2C.self),
                            readI2C: unsafeBitCast(read, to: I2C.self))
    }()
}

/// 一条通往外接显示器的 DDC 通道。只在 `BrightnessModel` 的串行队列上使用。
final class DDCChannel {
    private let service: CFTypeRef
    private let api: AVServiceAPI

    /// 找到第一个外接显示器的通道；没有外接显示器（或系统不让用、私有接口已不存在）时为 nil。
    init?() {
        guard let api = AVServiceAPI.shared else { return nil }
        self.api = api
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iterator) }
        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            defer { IOObjectRelease(entry); entry = IOIteratorNext(iterator) }
            let location = IORegistryEntryCreateCFProperty(entry, "Location" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
            if location == "External", let s = api.create(kCFAllocatorDefault, entry) {
                service = s.takeRetainedValue()
                return
            }
        }
        return nil
    }

    /// 读当前亮度和最大值（原始值）。
    func readBrightness() -> (current: Int, max: Int)? { readValue(vcp: BrightnessLogic.vcpBrightness) }

    /// 读某个 DDC 指令（VCP）的当前值和最大值。显示器偶尔不应答，重试三次。
    func readValue(vcp: UInt8) -> (current: Int, max: Int)? {
        for _ in 0..<3 {
            usleep(10_000)
            var request = BrightnessLogic.readRequest(vcp: vcp)
            let sent = request.withUnsafeMutableBytes {
                api.writeI2C(service, BrightnessLogic.chipAddress, BrightnessLogic.dataAddress,
                                    $0.baseAddress!, UInt32($0.count))
            }
            guard sent == kIOReturnSuccess else { continue }
            usleep(50_000)   // 显示器要一点时间准备回包
            var reply = [UInt8](repeating: 0, count: 12)
            let got = reply.withUnsafeMutableBytes {
                api.readI2C(service, BrightnessLogic.chipAddress, 0, $0.baseAddress!, UInt32($0.count))
            }
            if got == kIOReturnSuccess, let parsed = BrightnessLogic.parseReply(reply) { return parsed }
        }
        return nil
    }

    /// 写某个 DDC 指令（VCP）的值（亮度 0x10、音量 0x62）。
    @discardableResult
    func writeValue(vcp: UInt8, raw: Int) -> Bool {
        var packet = BrightnessLogic.writePacket(vcp: vcp, value: raw)
        for _ in 0..<2 {
            usleep(10_000)
            let r = packet.withUnsafeMutableBytes {
                api.writeI2C(service, BrightnessLogic.chipAddress, BrightnessLogic.dataAddress,
                                    $0.baseAddress!, UInt32($0.count))
            }
            if r != kIOReturnSuccess { return false }
        }
        return true
    }
}

/// 界面用的亮度状态。全局唯一，面板每次打开时重新探测。
final class BrightnessModel: ObservableObject {
    static let shared = BrightnessModel()

    enum Availability { case unknown, available, unavailable }

    @Published private(set) var availability = Availability.unknown
    /// 当前亮度百分比（拖动时界面立刻跟手，显示器在后台跟上）。
    @Published private(set) var percent = 50
    /// 外接显示器的名字（例如「DELL S2725QS」）。
    @Published private(set) var displayName = ""
    /// 显示器扬声器的音量百分比；nil 表示这台显示器读不到音量（没有扬声器或不支持），界面不显示喇叭按钮。
    @Published private(set) var volume: Int?

    /// 设置里的总开关；关掉后不探测、不碰显示器。
    static let enabledKey = "brightnessControlEnabled"
    static var enabled: Bool { (UserDefaults.standard.object(forKey: enabledKey) as? Bool) ?? true }

    private let queue = DispatchQueue(label: "tokei.brightness", qos: .userInitiated)
    // 只在 queue 上访问
    private var channel: DDCChannel?
    // 只在主线程访问：显示器的最大亮度 / 音量原始值（多数是 100）
    private var maxRaw = 100
    private var maxVolumeRaw = 100
    // 以下受 lock 保护：拖动时每个指令只保留最新的一个目标值，避免指令堆积
    private let lock = NSLock()
    private var pending: [UInt8: Int] = [:]
    private var draining = false
    /// 最近一次用户调节的时间：刚调完的一秒内不拿探测结果覆盖界面，避免滑块跳回去。
    private var lastUserChange = Date.distantPast
    /// 探测进行中（主线程访问）：打开面板时视图和 AppDelegate 可能同时要求探测，只做一次。
    private var probing = false

    /// 离屏截图 / 测试用：`TOKEI_BRIGHTNESS_DEMO=1` 假装有一台外接显示器，完全不碰硬件。
    private static let demo = ProcessInfo.processInfo.environment["TOKEI_BRIGHTNESS_DEMO"] == "1"

    private init() {
        // 插拔显示器、改分辨率时重新探测。
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.probe() }
    }

    /// 探测外接显示器并读一次亮度。面板打开、插拔显示器时调用；很快，在后台线程做。
    func probe() {
        guard BrightnessModel.enabled else {
            if availability != .unknown { availability = .unknown }
            return
        }
        if BrightnessModel.demo {
            availability = .available
            displayName = "DELL S2725QS"
            if Date().timeIntervalSince(lastUserChange) > 1 { percent = 80 }
            if volume == nil { volume = 10 }
            return
        }
        if RenderMode.offscreen { return }   // 截图模式不碰硬件
        if probing { return }
        probing = true
        let name = Self.externalDisplayName()
        queue.async { [weak self] in
            guard let self else { return }
            if self.channel == nil { self.channel = DDCChannel() }
            let reading = self.channel?.readBrightness()
            if reading == nil { self.channel = nil }   // 下次探测重新找通道（显示器可能刚唤醒或被拔掉）
            // 音量：读得到才算支持（没有扬声器的显示器会读失败，界面就不显示喇叭按钮）。
            let volumeReading = reading == nil ? nil : self.channel?.readValue(vcp: BrightnessLogic.vcpVolume)
            DispatchQueue.main.async {
                self.probing = false
                guard let reading else {
                    self.availability = .unavailable
                    return
                }
                self.maxRaw = reading.max
                self.displayName = name
                self.availability = .available
                let settled = Date().timeIntervalSince(self.lastUserChange) > 1
                if settled { self.percent = BrightnessLogic.percent(raw: reading.current, max: reading.max) }
                if let v = volumeReading {
                    self.maxVolumeRaw = v.max
                    if settled || self.volume == nil {
                        self.volume = BrightnessLogic.percent(raw: v.current, max: v.max)
                    }
                } else {
                    self.volume = nil
                }
            }
        }
    }

    /// 设置亮度（0–100）。界面立刻更新，指令在后台串行发给显示器，拖动时只发最新的值。
    func setPercent(_ target: Int) {
        let p = BrightnessLogic.clampPercent(target)
        lastUserChange = Date()
        if p != percent { percent = p }
        send(vcp: BrightnessLogic.vcpBrightness, raw: BrightnessLogic.raw(percent: p, max: maxRaw))
    }

    /// 设置显示器扬声器的音量（0–100）。这台显示器读不到音量时什么都不做。
    func setVolume(_ target: Int) {
        guard volume != nil else { return }
        let p = BrightnessLogic.clampPercent(target)
        lastUserChange = Date()
        if p != volume { volume = p }
        send(vcp: BrightnessLogic.vcpVolume, raw: BrightnessLogic.raw(percent: p, max: maxVolumeRaw))
    }

    /// 把一个目标值排进发送队列：每个指令只留最新的值，后台串行发给显示器。
    private func send(vcp: UInt8, raw: Int) {
        if BrightnessModel.demo || RenderMode.offscreen { return }
        lock.lock()
        pending[vcp] = raw
        let shouldStart = !draining
        draining = true
        lock.unlock()
        guard shouldStart else { return }
        queue.async { [weak self] in self?.drain() }
    }

    private func drain() {
        while true {
            lock.lock()
            let next = pending.first
            if let next { pending[next.key] = nil } else { draining = false }
            lock.unlock()
            guard let next else { return }
            _ = channel?.writeValue(vcp: next.key, raw: next.value)
        }
    }

    /// 第一块非内置屏幕的名字。
    private static func externalDisplayName() -> String {
        for screen in NSScreen.screens {
            let key = NSDeviceDescriptionKey("NSScreenNumber")
            guard let id = screen.deviceDescription[key] as? CGDirectDisplayID, CGDisplayIsBuiltin(id) == 0 else { continue }
            return screen.localizedName
        }
        return ""
    }
}
