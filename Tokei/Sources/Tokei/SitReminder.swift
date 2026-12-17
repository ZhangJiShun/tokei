import AppKit
import SwiftUI
import IOKit

// 久坐提醒：用系统空闲时间（HIDIdleTime）判断人是不是离开了电脑。
// 连续用机（中间没有长时间空闲）满了设定的分钟数，就弹一个自绘浮窗提醒起身；人一走开，计时自动清零。
// 用自绘浮窗而不是系统通知：临时签名的 App 发通知常被系统拒收，浮窗不挑签名、一定能弹出来。
// 注意：它量的是「连续用机」，不是真实坐姿——看视频、开会不动键鼠也会被当成离开。
final class SitReminder: ObservableObject {
    private var checkTimer: Timer?
    /// 这一段连续用机从什么时候算起；nil = 当前不在计时。
    private var streakStart: Date?
    /// 上一次检查的时刻，用来发现「两次检查之间睡过或离开过」。
    private var lastTick: Date?
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    /// 空闲达到这么久就当人离开了，计时清零。
    private let awayAfterIdle: Double = 300
    private var holdReasons: Set<String> = []

    var enabled: Bool { UserDefaults.standard.value(for: AppPreferences.sitReminderOn) }
    var intervalMin: Int {
        let chosen = UserDefaults.standard.value(for: AppPreferences.sitReminderInterval)
        return chosen > 0 ? chosen : AppPreferences.sitReminderInterval.defaultValue
    }

    func updateRunning() {
        if enabled { start() } else { stop() }
    }

    private func scheduleTimer() {
        checkTimer?.invalidate()
        let checker = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.tick() }
        checker.tolerance = 5
        checkTimer = checker
    }

    /// 从此刻起重新计「连续用机」。
    private func restartClock() {
        streakStart = Date()
        lastTick = streakStart
    }

    /// 一种会让计时暂停的情形：开始时停表，结束时（若别的情形也都结束了）再接着计。
    private struct PauseTrigger {
        let center: NotificationCenter
        let begins: Notification.Name
        let ends: Notification.Name
        let reason: String
    }

    func start() {
        stop()
        restartClock()
        holdReasons.removeAll()
        scheduleTimer()

        // 系统睡眠、息屏、锁屏期间把定时器彻底停掉，恢复后才重新接上，不空转去查 IOHIDSystem。
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        let triggers = [
            PauseTrigger(center: workspace, begins: NSWorkspace.willSleepNotification,
                         ends: NSWorkspace.didWakeNotification, reason: "sleep"),
            PauseTrigger(center: workspace, begins: NSWorkspace.screensDidSleepNotification,
                         ends: NSWorkspace.screensDidWakeNotification, reason: "screens"),
            PauseTrigger(center: distributed, begins: Notification.Name("com.apple.screenIsLocked"),
                         ends: Notification.Name("com.apple.screenIsUnlocked"), reason: "locked"),
        ]
        for trigger in triggers {
            let pause = trigger.center.addObserver(forName: trigger.begins, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.holdReasons.insert(trigger.reason)
                self.streakStart = nil
                self.lastTick = nil
                self.checkTimer?.invalidate()
                self.checkTimer = nil
            }
            let resume = trigger.center.addObserver(forName: trigger.ends, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.holdReasons.remove(trigger.reason)
                // 所有暂停原因都解除了、开关还开着、定时器确实停着，才重新开始计时
                guard self.holdReasons.isEmpty, self.enabled, self.checkTimer == nil else { return }
                self.restartClock()
                self.scheduleTimer()
            }
            observers.append((trigger.center, pause))
            observers.append((trigger.center, resume))
        }
    }

    func stop() {
        checkTimer?.invalidate()
        checkTimer = nil
        streakStart = nil
        lastTick = nil
        holdReasons.removeAll()
        observers.forEach { $0.center.removeObserver($0.token) }
        observers.removeAll()
    }

    /// 每 30 秒查一次：人离开太久（空闲达到阈值），或两次检查隔得远超 30 秒（说明中间睡过），就清零；
    /// 否则连续用机满设定时长就提醒一次并重新计时。
    private func tick() {
        let now = Date()
        let slept = lastTick.map { now.timeIntervalSince($0) > 90 } ?? false
        if slept { streakStart = nil }
        lastTick = now

        guard Self.secondsIdle() < awayAfterIdle else {
            streakStart = nil
            return
        }
        guard let started = streakStart else {
            streakStart = Date()
            return
        }
        let limit = Double(intervalMin) * 60
        if Date().timeIntervalSince(started) >= limit {
            ping(L("已连续用机 %@ 分钟，起来活动一下 🧍", intervalMin))
            streakStart = Date()
        }
    }

    func testPing() { ping(L("测试提醒：久坐提醒已就绪 ✅")) }

    /// 提醒时响一声柔和的木琴（sit/chime.m4a，代码合成，来历见同目录 README）；包里没有就用系统提示音。
    private static func playChime() {
        if let file = Bundle.main.url(forResource: "chime", withExtension: "m4a", subdirectory: "sit"),
           let chime = NSSound(contentsOf: file, byReference: true) {
            chime.play()
        } else {
            NSSound.beep()
        }
    }

    /// 响一声并弹出浮窗（回到主线程做，定时器和通知回调都可能在别处）。
    private func ping(_ body: String) {
        DispatchQueue.main.async {
            Self.playChime()
            ReminderHUD.show(title: L("久坐提醒"), body: body)
        }
    }

    /// 系统空闲了多少秒：读 IOHIDSystem 的 HIDIdleTime（单位纳秒）；读不到当作 0。
    static func secondsIdle() -> Double {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"),
                                           &iterator) == KERN_SUCCESS else { return 0 }
        defer { IOObjectRelease(iterator) }
        let service = IOIteratorNext(iterator)
        guard service != 0 else { return 0 }
        defer { IOObjectRelease(service) }

        var raw: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &raw, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let properties = raw?.takeRetainedValue() as? [String: Any],
              let nanoseconds = properties["HIDIdleTime"] as? UInt64 else { return 0 }
        return Double(nanoseconds) / 1_000_000_000
    }
}

// 屏幕右上角的浮窗提醒（无边框 NSPanel 里放 SwiftUI），4.5 秒后淡出。
enum ReminderHUD {
    private static var panel: NSPanel?
    private static let size = CGSize(width: 320, height: 80)

    static func show(title: String, body: String) {
        panel?.close()
        let frame = NSRect(origin: .zero, size: size)
        let content = NSHostingView(rootView: ReminderHUDView(title: title, message: body))
        content.frame = frame

        let hud = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: false)
        hud.isOpaque = false
        hud.backgroundColor = .clear
        hud.hasShadow = true
        hud.level = .statusBar
        hud.contentView = content
        if let visible = NSScreen.main?.visibleFrame {
            hud.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 16, y: visible.maxY - size.height - 16))
        }
        hud.alphaValue = 0
        hud.orderFrontRegardless()
        panel = hud

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            hud.animator().alphaValue = 1
        }
        let fadeOutAt = DispatchTime.now() + 4.5
        DispatchQueue.main.asyncAfter(deadline: fadeOutAt) {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.4
                hud.animator().alphaValue = 0
            }, completionHandler: {
                hud.close()
                if panel === hud { panel = nil }
            })
        }
    }
}

struct ReminderHUDView: View {
    let title: String
    let message: String

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Theme.hudCornerRadius, style: .continuous)
    }

    var body: some View {
        HStack(spacing: 11) {
            BrandTile(size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.tSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(width: 320, height: 80, alignment: .leading)
        // 背景是系统毛玻璃，深浅色跟随系统
        .background(VisualEffect())
        .clipShape(shape)
        .overlay(shape.strokeBorder(Theme.cardEdge, lineWidth: 0.5))
    }
}
