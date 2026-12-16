import AppKit
import SwiftUI
import IOKit

// 久坐提醒:基于系统空闲(HIDIdleTime)判断"是否离开电脑"。
// 连续用机(无长空闲)达设定时长 → 弹自绘浮窗提醒起身;离开后自动清零。
// 用自绘 HUD 而非系统通知:ad-hoc 签名的 app 通知常被系统拒,HUD 不挑签名、必弹。
// 注:测的是"连续用机",非真实坐姿——看视频/开会不操作会被当作离开。
final class SitReminder: ObservableObject {
    private var timer: Timer?
    private var workStart: Date?
    private var lastTick: Date?                  // 上一次 tick 的时间,用来发现"中间睡过/离开过"
    private var sleepObservers: [(NotificationCenter, NSObjectProtocol)] = []
    private let idleAwayThreshold: Double = 300   // 空闲 ≥5 分钟 = 离开,计时清零
    private var pauseReasons: Set<String> = []

    var enabled: Bool { UserDefaults.standard.value(for: AppPreferences.sitReminderOn) }
    var intervalMin: Int {
        let v = UserDefaults.standard.value(for: AppPreferences.sitReminderInterval)
        return v > 0 ? v : AppPreferences.sitReminderInterval.defaultValue
    }

    func updateRunning() { enabled ? start() : stop() }

    private func scheduleTimer() {
        timer?.invalidate()
        let scheduled = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.tick() }
        scheduled.tolerance = 5
        timer = scheduled
    }

    /// 从现在起重新计「连续用机」。
    private func restartClock() {
        let now = Date()
        workStart = now
        lastTick = now
    }

    func start() {
        stop()
        restartClock()
        pauseReasons.removeAll()
        scheduleTimer()
        // 系统睡眠、息屏或锁屏期间彻底停掉定时器，恢复时才重连，不空转查 IOHIDSystem。
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        let triggers: [(center: NotificationCenter, begin: Notification.Name, end: Notification.Name, reason: String)] = [
            (workspace, NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification, "sleep"),
            (workspace, NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification, "screens"),
            (distributed, Notification.Name("com.apple.screenIsLocked"),
             Notification.Name("com.apple.screenIsUnlocked"), "locked"),
        ]
        for trigger in triggers {
            let began = trigger.center.addObserver(forName: trigger.begin, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.pauseReasons.insert(trigger.reason)
                self.workStart = nil
                self.lastTick = nil
                self.timer?.invalidate()
                self.timer = nil
            }
            let ended = trigger.center.addObserver(forName: trigger.end, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.pauseReasons.remove(trigger.reason)
                // 所有暂停原因都解除、开关还开着、且定时器确实停着，才重新开始计时。
                guard self.pauseReasons.isEmpty, self.enabled, self.timer == nil else { return }
                self.restartClock()
                self.scheduleTimer()
            }
            sleepObservers += [(trigger.center, began), (trigger.center, ended)]
        }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        workStart = nil
        lastTick = nil
        pauseReasons.removeAll()
        for (center, token) in sleepObservers { center.removeObserver(token) }
        sleepObservers.removeAll()
    }

    /// 每 30 秒一次：离开太久（空闲 ≥ 5 分钟，或两次检查间隔远超 30 秒说明中间睡过）就清零，
    /// 否则连续用机满设定时长就提醒一次并重新计时。
    private func tick() {
        let now = Date()
        if let previous = lastTick, now.timeIntervalSince(previous) > 90 { workStart = nil }
        lastTick = now
        if Self.idleSeconds() >= idleAwayThreshold {
            workStart = nil
            return
        }
        guard let started = workStart else {
            workStart = Date()
            return
        }
        if Date().timeIntervalSince(started) >= Double(intervalMin) * 60 {
            ping(L("已连续用机 %@ 分钟，起来活动一下 🧍", intervalMin))
            workStart = Date()
        }
    }

    func testPing() { ping(L("测试提醒：久坐提醒已就绪 ✅")) }

    private static let tipCount = 6

    private func ping(_ body: String) {
        DispatchQueue.main.async {
            NSSound(named: "Blow")?.play()
            let i = Int.random(in: 0..<Self.tipCount)
            if let url = Bundle.main.url(forResource: "tip_\(i)", withExtension: "mp3", subdirectory: "sit") {
                NSSound(contentsOf: url, byReference: true)?.play()
            }
            ReminderHUD.show(title: L("久坐提醒"), body: body)
        }
    }

    // 系统空闲秒数:读 IOHIDSystem 的 HIDIdleTime(纳秒)。
    static func idleSeconds() -> Double {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOHIDSystem"), &iter) == KERN_SUCCESS else { return 0 }
        defer { IOObjectRelease(iter) }
        let entry = IOIteratorNext(iter)
        guard entry != 0 else { return 0 }
        defer { IOObjectRelease(entry) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(entry, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = props?.takeRetainedValue() as? [String: Any],
              let ns = dict["HIDIdleTime"] as? UInt64 else { return 0 }
        return Double(ns) / 1_000_000_000.0
    }
}

// 屏幕右上角浮窗提醒(无边框 NSPanel + SwiftUI),4.5 秒后自动淡出。
enum ReminderHUD {
    private static var panel: NSPanel?

    static func show(title: String, body: String) {
        panel?.close()
        let w: CGFloat = 320, h: CGFloat = 80
        let host = NSHostingView(rootView: ReminderHUDView(title: title, message: body))
        host.frame = NSRect(x: 0, y: 0, width: w, height: h)
        let p = NSPanel(contentRect: host.frame,
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.contentView = host
        if let screen = NSScreen.main {
            let vf = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: vf.maxX - w - 16, y: vf.maxY - h - 16))
        }
        p.alphaValue = 0
        p.orderFrontRegardless()
        panel = p
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            p.animator().alphaValue = 1
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.4
                p.animator().alphaValue = 0
            }, completionHandler: {
                p.close()
                if panel === p { panel = nil }
            })
        }
    }
}

struct ReminderHUDView: View {
    var title: String
    var message: String
    var body: some View {
        HStack(spacing: 11) {
            BrandTile(size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.tPrimary)
                Text(message).font(.system(size: 11)).foregroundStyle(Theme.tSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(width: 320, height: 80, alignment: .leading)
        // 久坐提醒也是一块系统毛玻璃，外观跟随系统。
        .background(VisualEffect())
        .clipShape(RoundedRectangle(cornerRadius: Theme.hudCornerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.hudCornerRadius, style: .continuous)
            .strokeBorder(Theme.cardEdge, lineWidth: 0.5))
    }
}
