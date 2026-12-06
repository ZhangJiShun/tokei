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
    private let eventTap = SystemEventTap()
    private var windows: [NSWindow] = []
    private var timer: Timer?
    private var screenObserver: NSObjectProtocol?
    private var buttonScreenID: CGDirectDisplayID?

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
        blockMouseNow = Self.blockMouse
        guard installTap() else { askForPermission(); return }
        buttonScreenID = FullscreenCoverWindow.screenID(FullscreenCoverWindow.screenUnderMouse())
        rebuildWindows()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.rebuildWindows() }
        let seconds = Double(Self.minutes) * 60
        endsAt = Date().addingTimeInterval(seconds)
        let t = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            self?.unlock()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        locked = true
    }

    func unlock() {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        timer?.invalidate(); timer = nil
        eventTap.stop()
        FullscreenCoverWindow.closeAll(&windows)
        endsAt = nil
        locked = false
    }

    private func rebuildWindows() {
        let layout = FullscreenCoverWindow.currentLayout(preferred: buttonScreenID, size: Self.buttonSize)
        buttonScreenID = layout?.id
        buttonRect = layout?.rect.insetBy(dx: -8, dy: -8) ?? .zero
        let newWindows = FullscreenCoverWindow.show(opaque: false, backgroundColor: .clear, acceptsFirstMouse: true) { screen in
            KeyboardLockCover(lock: self, showButton: FullscreenCoverWindow.screenID(screen) == layout?.id)
        }
        FullscreenCoverWindow.closeAll(&windows)
        windows = newWindows
    }

    // MARK: 事件拦截

    private func installTap() -> Bool {
        let mask = SystemEventTap.mask(
            for: [
                .keyDown, .keyUp, .flagsChanged,
                .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                .otherMouseDown, .otherMouseUp,
                .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
            ],
            includeSystemDefined: true
        )
        return eventTap.start(mask: mask) { [weak self] type, event in
            guard let self else { return .pass }
            return self.handle(type: type, event: event)
        }
    }

    static func decision(
        type: CGEventType,
        location: CGPoint,
        buttonRect: CGRect,
        blockMouse: Bool
    ) -> SystemEventTap.Disposition {
        switch type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged:
            // 左键：只放行落在解锁按钮上的。不屏蔽触控板时全放行，解锁按钮照样能点。
            if !blockMouse || buttonRect.contains(location) { return .pass }
            return .consume
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel:
            return blockMouse ? .consume : .pass
        default:
            return .consume   // 键盘与媒体键一律吞掉
        }
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> SystemEventTap.Disposition {
        Self.decision(type: type, location: event.location, buttonRect: buttonRect, blockMouse: blockMouseNow)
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
