import ApplicationServices
import Foundation

/// Deep module wrapping a main-runloop `CGEventTap` with automatic re-enable on timeout/user-input
/// disable events and guaranteed cleanup in `deinit`.
final class SystemEventTap {
    typealias Handler = (_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var handler: Handler?

    var isRunning: Bool { tap != nil }

    deinit {
        stop()
    }

    static func mask(for types: [CGEventType], includeSystemDefined: Bool = false) -> CGEventMask {
        var bits: CGEventMask = 0
        for type in types {
            bits |= CGEventMask(1) << CGEventMask(type.rawValue)
        }
        if includeSystemDefined {
            bits |= CGEventMask(1) << 14 // NX_SYSDEFINED (media/brightness/volume keys)
        }
        return bits
    }

    @discardableResult
    func start(mask: CGEventMask, handler: @escaping Handler) -> Bool {
        stop()
        self.handler = handler
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let owner = Unmanaged<SystemEventTap>.fromOpaque(refcon).takeUnretainedValue()
            return owner.dispatch(type: type, event: event)
        }
        guard let created = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            self.handler = nil
            return false
        }
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: created, enable: true)
        tap = created
        source = runLoopSource
        return true
    }

    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        tap = nil
        source = nil
        handler = nil
    }

    private func dispatch(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        return handler?(type, event) ?? Unmanaged.passUnretained(event)
    }
}
