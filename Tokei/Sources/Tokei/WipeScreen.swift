import SwiftUI
import AppKit
import ApplicationServices

/// 擦屏幕：所有屏幕变纯黑，只在鼠标所在的屏上留一行很暗的小字；擦完动一下鼠标 / 触控板自动恢复。
///
/// 什么时候恢复由 `WipeScreenGuard` 判断（保护期、移动阈值、兜底超时），这里只管黑屏、监听、放行。
/// 键盘：已授权「辅助功能」就顺手屏蔽键盘（布蹭到快捷键不会误触发），没授权就只黑屏，**不弹授权框**。
/// 鼠标事件的监听不需要任何权限。
final class WipeScreen: ObservableObject {
    @Published private(set) var active = false

    /// 清洁键盘锁着的时候不能擦屏（两个遮罩会打架），由外面接上。
    var isBlocked: () -> Bool = { false }
    /// 收起面板（和清洁键盘同一个）。
    var hidePanel: () -> Void = {}

    private var windows: [NSWindow] = []
    private var guardRules: WipeScreenGuard?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var timer: Timer?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var activity: NSObjectProtocol?
    private var cursorHidden = false

    static var minutes: Int {
        WipeScreenGuard.minutes(from: UserDefaults.standard.integer(forKey: WipeScreenGuard.minutesKey))
    }

    func start() {
        guard !active, !isBlocked() else { return }
        hidePanel()
        let now = Date()
        guardRules = WipeScreenGuard(startedAt: now, timeout: Double(Self.minutes) * 60,
                                     mouseAt: NSEvent.mouseLocation)
        showCovers(hintScreen: Self.screenUnderMouse())
        installMouseMonitors()
        if AXIsProcessTrusted() { installKeyboardTap() }
        // 擦屏期间别让显示器空闲睡眠（睡了再叫醒可能要输密码）。
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Wipe screen")
        // 能藏就藏鼠标指针；后台应用不一定藏得掉，藏不掉就留一个小箭头，不影响使用。
        CGDisplayHideCursor(CGMainDisplayID())
        cursorHidden = true
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, let rules = self.guardRules else { return }
            if rules.expired(at: Date()) { self.stop() }
        }
        active = true
    }

    func stop() {
        guard active else { return }
        timer?.invalidate(); timer = nil
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil; localMonitor = nil
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil
        if cursorHidden { CGDisplayShowCursor(CGMainDisplayID()); cursorHidden = false }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        windows.forEach { $0.orderOut(nil) }
        windows = []
        guardRules = nil
        active = false
    }

    // MARK: 鼠标

    private func installMouseMonitors() {
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        let mask = moves.union(clicks)
        // 事件落在别的应用上走全局监听；落在我们自己的遮罩上走本地监听（同时把点击吃掉，别点到后面的应用）。
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handle(event)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handle(event)
            return nil
        }
    }

    private func handle(_ event: NSEvent) {
        guard var rules = guardRules else { return }
        let now = Date()
        let decision: WipeScreenGuard.Decision
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            decision = rules.mouseMoved(to: NSEvent.mouseLocation, at: now)
        default:
            decision = rules.mouseClicked(at: now)
        }
        guardRules = rules
        if decision == .restore { stop() }
    }

    // MARK: 键盘（有权限才拦）

    private func installKeyboardTap() {
        var mask: CGEventMask = 0
        func add(_ t: CGEventType) { mask |= CGEventMask(1) << CGEventMask(t.rawValue) }
        [.keyDown, .keyUp, .flagsChanged].forEach(add)
        mask |= CGEventMask(1) << 14   // NX_SYSDEFINED：音量、亮度、播放等媒体键
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                let me = Unmanaged<WipeScreen>.fromOpaque(refcon).takeUnretainedValue()
                if let tap = me.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            return nil   // 键盘与媒体键一律吞掉；鼠标不在这个掩码里，照常走
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask, callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap; self.source = src
    }

    // MARK: 遮罩

    private func showCovers(hintScreen: NSScreen?) {
        for screen in NSScreen.screens {
            let w = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            w.level = .screenSaver
            w.isOpaque = true
            w.backgroundColor = .black
            w.hasShadow = false
            w.hidesOnDeactivate = false
            w.acceptsMouseMovedEvents = true
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            w.contentView = NSHostingView(rootView: WipeScreenCover(showHint: screen == hintScreen))
            w.setFrame(screen.frame, display: true)
            w.orderFrontRegardless()
            windows.append(w)
        }
    }

    private static func screenUnderMouse() -> NSScreen? {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main
    }
}

/// 纯黑；鼠标所在那块屏的下方有一行很暗的小字。
struct WipeScreenCover: View {
    var showHint: Bool

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black
            if showHint {
                Text(L("擦屏中 · 动一下鼠标或触控板即可恢复"))
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.34))
                    .padding(.bottom, 46)
            }
        }
        .ignoresSafeArea()
    }
}
