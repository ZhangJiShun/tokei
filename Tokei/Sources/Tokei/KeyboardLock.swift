import SwiftUI
import AppKit
import ApplicationServices

/// 清洁键盘：用系统事件拦截把键盘（可选连触控板点击）全部吞掉，只放行遮罩里的「解锁」按钮。
///
/// 拦不住的：电源键 / Touch ID 键走硬件层，长按仍会关机。所以另有自动解锁超时兜底。
final class KeyboardLock: ObservableObject {
    @Published private(set) var locked = false
    @Published private(set) var endsAt: Date?

    /// 设置项（UserDefaults，设置页用 @AppStorage 读写同一份）。
    static let minutesKey = AppPreferences.keyboardLockMinutes.name
    static let blockMouseKey = AppPreferences.keyboardLockBlockMouse.name
    static let holdKey = AppPreferences.keyboardLockHoldToUnlock.name

    /// 自动解锁的默认时长（分钟）和设置里的可选项；擦一下键盘用不了多久，默认取短的。
    static let defaultMinutes = AppPreferences.keyboardLockMinutes.defaultValue
    static let minuteChoices = [2, 5, 10]

    static var minutes: Int {
        let v = UserDefaults.standard.value(for: AppPreferences.keyboardLockMinutes)
        return v > 0 ? v : defaultMinutes
    }
    static var blockMouse: Bool { UserDefaults.standard.value(for: AppPreferences.keyboardLockBlockMouse) }
    static var holdToUnlock: Bool { UserDefaults.standard.value(for: AppPreferences.keyboardLockHoldToUnlock) }

    /// 解锁按钮的点击范围（全局坐标，左上角为原点，和事件里的位置同一套）。事件回调在主线程跑，直接读。
    fileprivate var buttonRect = CGRect.zero
    fileprivate var blockMouseNow = true
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var windows: [NSWindow] = []
    private var timer: Timer?

    static let buttonSize = CGSize(width: 240, height: 48)

    // MARK: 开关

    func toggle() { locked ? unlock() : lock() }

    /// 擦屏幕黑着的时候不能锁键盘（两层遮罩会打架），由外面接上。
    var isBlocked: () -> Bool = { false }
    /// 锁键盘前先收起面板，由外层应用接线注入。
    var hidePanel: () -> Void = {}

    deinit {
        unlock()
    }

    func lock() {
        guard !locked, !isBlocked() else { return }
        guard AXIsProcessTrusted() else { askForPermission(); return }
        hidePanel()
        let screen = Self.screenUnderMouse()
        buttonRect = Self.globalRect(of: Self.buttonSize, centeredOn: screen).insetBy(dx: -8, dy: -8)
        blockMouseNow = Self.blockMouse
        guard installTap() else { askForPermission(); return }
        showCovers(buttonScreen: screen)
        let seconds = Double(Self.minutes) * 60
        endsAt = Date().addingTimeInterval(seconds)
        timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.unlock()
        }
        locked = true
    }

    func unlock() {
        timer?.invalidate(); timer = nil
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil
        windows.forEach { $0.orderOut(nil) }
        windows = []
        endsAt = nil
        locked = false
    }

    // MARK: 事件拦截

    private func installTap() -> Bool {
        var mask: CGEventMask = 0
        func add(_ t: CGEventType) { mask |= CGEventMask(1) << CGEventMask(t.rawValue) }
        [.keyDown, .keyUp, .flagsChanged].forEach(add)
        mask |= CGEventMask(1) << 14   // NX_SYSDEFINED：音量、亮度、播放等媒体键
        [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
         .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel].forEach(add)

        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let lock = Unmanaged<KeyboardLock>.fromOpaque(refcon).takeUnretainedValue()
            return lock.handle(type: type, event: event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask,
                                          callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap; self.source = src
        return true
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged:
            // 左键：只放行落在解锁按钮上的。不屏蔽触控板时全放行，解锁按钮照样能点。
            if !blockMouseNow || buttonRect.contains(event.location) { return Unmanaged.passUnretained(event) }
            return nil
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel:
            return blockMouseNow ? nil : Unmanaged.passUnretained(event)
        default:
            return nil   // 键盘与媒体键一律吞掉
        }
    }

    // MARK: 遮罩

    private func showCovers(buttonScreen: NSScreen?) {
        for screen in NSScreen.screens {
            let w = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            w.level = .screenSaver
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = false
            w.hidesOnDeactivate = false
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            let isButtonScreen = screen == buttonScreen
            let host = FirstMouseHostingView(rootView: KeyboardLockCover(lock: self, showButton: isButtonScreen))
            w.contentView = host
            w.setFrame(screen.frame, display: true)
            w.orderFrontRegardless()
            windows.append(w)
        }
    }

    // MARK: 坐标

    private static func screenUnderMouse() -> NSScreen? {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main
    }

    /// 在 `screen` 正中间放一个 `size` 大小的矩形，换成事件使用的全局坐标（原点在主屏左上角）。
    private static func globalRect(of size: CGSize, centeredOn screen: NSScreen?) -> CGRect {
        let frame = screen?.frame ?? .zero
        let primaryHeight = NSScreen.screens.first?.frame.height ?? frame.height
        let cx = frame.midX, cy = primaryHeight - frame.midY
        return CGRect(x: cx - size.width / 2, y: cy - size.height / 2, width: size.width, height: size.height)
    }

    // MARK: 权限

    private func askForPermission() {
        let alert = NSAlert()
        alert.messageText = L("需要「辅助功能」权限")
        alert.informativeText = L("锁住键盘要靠系统的输入拦截，macOS 要求你手动允许一次。授权后以后不用再弄。")
        alert.addButton(withTitle: L("打开系统设置"))
        alert.addButton(withTitle: L("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// 遮罩窗口是不抢焦点的面板，第一下点击也要能直接响应。
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 全屏遮罩：副屏只是黑的，主屏正中间是解锁按钮。
struct KeyboardLockCover: View {
    @ObservedObject var lock: KeyboardLock
    var showButton: Bool
    @State private var progress: CGFloat = 0
    @State private var holding = false
    @State private var pressSerial = 0   // 每次按下/松开都 +1,延时回调只认"还是这一次按压"
    private let holdSeconds = 2.0

    var body: some View {
        ZStack {
            Color.black.opacity(0.92)
            if showButton {
                VStack(spacing: 8) {
                    Image(systemName: "keyboard")
                        .font(.system(size: 52, weight: .light))
                        .foregroundStyle(.white.opacity(0.95))
                    Text(L("键盘已锁定"))
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(KeyboardLock.holdToUnlock
                         ? L("现在可以放心清洁了。完成后，用鼠标按住下面的按钮解锁。")
                         : L("现在可以放心清洁了。完成后，用鼠标点击下面的按钮解锁。"))
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .offset(y: -(KeyboardLock.buttonSize.height / 2 + 80))

                unlockButton

                countdown
                    .offset(y: KeyboardLock.buttonSize.height / 2 + 28)
            }
        }
        .ignoresSafeArea()
    }

    private var unlockButton: some View {
        let size = KeyboardLock.buttonSize
        let hold = KeyboardLock.holdToUnlock
        return ZStack(alignment: .leading) {
            Capsule().fill(.white.opacity(0.12))
            Capsule().fill(Color.green.opacity(0.65))
                .frame(width: size.width * progress)
            Text(hold ? (holding ? L("继续按住…") : L("按住 2 秒解锁")) : L("点击解锁"))
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: size.width)
        }
        .frame(width: size.width, height: size.height)
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 1))
        .contentShape(Capsule())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in
                guard hold, !holding else { return }
                holding = true
                pressSerial += 1
                let mine = pressSerial
                withAnimation(Motion.holdFill(holdSeconds)) { progress = 1 }
                DispatchQueue.main.asyncAfter(deadline: .now() + holdSeconds) {
                    if holding && pressSerial == mine && progress >= 1 { lock.unlock() }
                }
            }
            .onEnded { value in
                if !hold {
                    if abs(value.translation.width) < size.width, abs(value.translation.height) < size.height {
                        lock.unlock()
                    }
                    return
                }
                holding = false
                pressSerial += 1
                withAnimation(Motion.holdRelease) { progress = 0 }
            })
    }

    private var countdown: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let left = max(0, Int((lock.endsAt ?? ctx.date).timeIntervalSince(ctx.date)))
            Text(L("没点解锁的话，%@ 后自动解锁", String(format: "%d:%02d", left / 60, left % 60)))
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.45))
        }
    }
}
