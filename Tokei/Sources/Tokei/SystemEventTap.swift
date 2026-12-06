import ApplicationServices
import Foundation

final class SystemEventTap {
    enum Disposition: Equatable { case pass, consume }
    enum Mode { case main, background }
    typealias Handler = (_ type: CGEventType, _ event: CGEvent) -> Disposition

    struct TimeoutBackoff {
        private var times: [TimeInterval] = []
        mutating func delay(at now: TimeInterval) -> TimeInterval {
            times.removeAll { now - $0 >= 1 }
            times.append(now)
            return times.count > 3 ? 1 : 0
        }
    }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var handler: Handler?
    private var worker: Thread?
    private var workerLoop: CFRunLoop?
    private var backoff = TimeoutBackoff()
    private var mode: Mode = .main
    var isRunning: Bool { tap != nil }

    deinit { stop() }

    static func mask(for types: [CGEventType], includeSystemDefined: Bool = false) -> CGEventMask {
        var bits: CGEventMask = 0
        for type in types { bits |= CGEventMask(1) << CGEventMask(type.rawValue) }
        if includeSystemDefined { bits |= CGEventMask(1) << 14 }
        return bits
    }

    @discardableResult
    func start(mask: CGEventMask, mode: Mode = .main, handler: @escaping Handler) -> Bool {
        stop()
        self.handler = handler
        self.mode = mode
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            return Unmanaged<SystemEventTap>.fromOpaque(refcon).takeUnretainedValue().dispatch(type: type, event: event)
        }
        guard let created = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: mask, callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            self.handler = nil
            return false
        }
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created, 0)!
        tap = created
        source = runLoopSource
        if mode == .main {
            CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            CGEvent.tapEnable(tap: created, enable: true)
        } else {
            let ready = DispatchSemaphore(value: 0)
            let thread = Thread { [weak self] in
                let loop = CFRunLoopGetCurrent()!
                self?.workerLoop = loop
                CFRunLoopAddSource(loop, runLoopSource, .commonModes)
                CGEvent.tapEnable(tap: created, enable: true)
                ready.signal()
                CFRunLoopRun()
                CFRunLoopRemoveSource(loop, runLoopSource, .commonModes)
            }
            thread.qualityOfService = .userInteractive
            worker = thread
            thread.start()
            ready.wait()
        }
        return true
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let loop = workerLoop, let thread = worker {
            CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { CFRunLoopStop(loop) }
            CFRunLoopWakeUp(loop)
            while !thread.isFinished { Thread.sleep(forTimeInterval: 0.001) }
        } else if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        worker = nil; workerLoop = nil; tap = nil; source = nil; handler = nil
        backoff = TimeoutBackoff()
    }

    static func dispatch(type: CGEventType, event: CGEvent, handler: Handler?, reenable: () -> Void = {}) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            reenable()
            return Unmanaged.passUnretained(event)
        }
        guard let handler else { return Unmanaged.passUnretained(event) }
        return handler(type, event) == .pass ? Unmanaged.passUnretained(event) : nil
    }

    private func dispatch(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        Self.dispatch(type: type, event: event, handler: handler) { [self] in
            let delay = mode == .background && type == .tapDisabledByTimeout ? backoff.delay(at: ProcessInfo.processInfo.systemUptime) : 0
            guard let tap else { return }
            if delay == 0 { CGEvent.tapEnable(tap: tap, enable: true); return }
            let loop = CFRunLoopGetCurrent()!
            let timer = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + delay, 0, 0, 0) { _ in
                if CFMachPortIsValid(tap) { CGEvent.tapEnable(tap: tap, enable: true) }
            }!
            CFRunLoopAddTimer(loop, timer, .commonModes)
        }
    }
}
