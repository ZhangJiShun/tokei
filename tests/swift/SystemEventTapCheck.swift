import ApplicationServices
import CoreGraphics
import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message: message) }
}

@main
struct SystemEventTapCheck {
    static func main() throws {
        // 1. Mask generation: regular events and NX_SYSDEFINED (bit 14)
        let keyMask = SystemEventTap.mask(for: [.keyDown, .keyUp, .flagsChanged], includeSystemDefined: false)
        try expect((keyMask & (CGEventMask(1) << CGEventMask(CGEventType.keyDown.rawValue))) != 0, "keyDown bit missing")
        try expect((keyMask & (CGEventMask(1) << CGEventMask(CGEventType.keyUp.rawValue))) != 0, "keyUp bit missing")
        try expect((keyMask & (CGEventMask(1) << CGEventMask(CGEventType.flagsChanged.rawValue))) != 0, "flagsChanged bit missing")
        try expect((keyMask & (CGEventMask(1) << 14)) == 0, "NX_SYSDEFINED bit must stay off when includeSystemDefined is false")

        let mediaMask = SystemEventTap.mask(for: [.keyDown], includeSystemDefined: true)
        try expect((mediaMask & (CGEventMask(1) << 14)) != 0, "NX_SYSDEFINED bit must be set when includeSystemDefined is true")

        guard let keyEvent = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) else {
            throw CheckFailure(message: "failed to construct synthetic CGEvent")
        }

        // 2. Regression guard: returning .consume MUST return nil (swallow event), never pass through
        let consumed = SystemEventTap.dispatch(type: .keyDown, event: keyEvent, handler: { _, _ in .consume })
        try expect(consumed == nil, "SystemEventTap.dispatch must return nil when handler returns .consume")

        // 3. Returning .pass must pass the same event through
        let passed = SystemEventTap.dispatch(type: .keyDown, event: keyEvent, handler: { _, _ in .pass })
        try expect(passed?.takeUnretainedValue() === keyEvent, "SystemEventTap.dispatch must pass through event on .pass")

        // 4. Nil handler must safely pass through
        let noHandler = SystemEventTap.dispatch(type: .keyDown, event: keyEvent, handler: nil)
        try expect(noHandler?.takeUnretainedValue() === keyEvent, "SystemEventTap.dispatch must pass through when handler is nil")

        // 5. Timeout / user-input disable events must invoke reenable without invoking handler
        for disabledType in [CGEventType.tapDisabledByTimeout, CGEventType.tapDisabledByUserInput] {
            var reenabled = false
            var handlerCalled = false
            let result = SystemEventTap.dispatch(
                type: disabledType,
                event: keyEvent,
                handler: { _, _ in
                    handlerCalled = true
                    return .consume
                },
                reenable: { reenabled = true }
            )
            try expect(reenabled, "disabled event \(disabledType.rawValue) must trigger reenable")
            try expect(!handlerCalled, "disabled event \(disabledType.rawValue) must not call handler")
            try expect(result?.takeUnretainedValue() === keyEvent, "disabled event must pass through")
        }

        // 6. KeyboardLock.decision + SystemEventTap.dispatch end-to-end
        let buttonRect = CGRect(x: 400, y: 300, width: 240, height: 48)
        let insideButton = CGPoint(x: 520, y: 324)
        let outsideButton = CGPoint(x: 10, y: 10)
        guard let sysDefined = CGEventType(rawValue: 14) else {
            throw CheckFailure(message: "failed to build NX_SYSDEFINED CGEventType")
        }

        for eventType in [CGEventType.keyDown, .keyUp, .flagsChanged, sysDefined] {
            for blockMouse in [true, false] {
                let d = KeyboardLock.decision(type: eventType, location: insideButton, buttonRect: buttonRect, blockMouse: blockMouse)
                try expect(d == .consume, "keyboard/media event \(eventType.rawValue) must be consumed (blockMouse=\(blockMouse))")
                let dispatched = SystemEventTap.dispatch(type: eventType, event: keyEvent, handler: { _, _ in d })
                try expect(dispatched == nil, "keyboard/media event \(eventType.rawValue) must dispatch to nil")
            }
        }

        // Left mouse inside unlock button must always pass through so the user can unlock
        for eventType in [CGEventType.leftMouseDown, .leftMouseUp, .leftMouseDragged] {
            let inside = KeyboardLock.decision(type: eventType, location: insideButton, buttonRect: buttonRect, blockMouse: true)
            try expect(inside == .pass, "left mouse inside unlock button must pass")
            let outsideBlocked = KeyboardLock.decision(type: eventType, location: outsideButton, buttonRect: buttonRect, blockMouse: true)
            try expect(outsideBlocked == .consume, "left mouse outside unlock button must be consumed when blockMouse=true")
            let outsideAllowed = KeyboardLock.decision(type: eventType, location: outsideButton, buttonRect: buttonRect, blockMouse: false)
            try expect(outsideAllowed == .pass, "left mouse outside unlock button must pass when blockMouse=false")
        }

        for eventType in [CGEventType.rightMouseDown, .rightMouseUp, .otherMouseDown, .scrollWheel] {
            let blocked = KeyboardLock.decision(type: eventType, location: insideButton, buttonRect: buttonRect, blockMouse: true)
            try expect(blocked == .consume, "mouse event \(eventType.rawValue) must be consumed when blockMouse=true")
            let allowed = KeyboardLock.decision(type: eventType, location: insideButton, buttonRect: buttonRect, blockMouse: false)
            try expect(allowed == .pass, "mouse event \(eventType.rawValue) must pass when blockMouse=false")
        }

        var backoff = SystemEventTap.TimeoutBackoff()
        try expect(backoff.delay(at: 0) == 0, "first timeout should restart immediately")
        try expect(backoff.delay(at: 0.1) == 0, "second timeout should restart immediately")
        try expect(backoff.delay(at: 0.2) == 0, "third timeout should restart immediately")
        try expect(backoff.delay(at: 0.3) > 0, "repeated timeouts must back off")
        try expect(backoff.delay(at: 2) == 0, "backoff should recover")
        let first = FullscreenCoverWindow.ScreenGeometry(id: 1, frame: CGRect(x: 0, y: 0, width: 1000, height: 800))
        let second = FullscreenCoverWindow.ScreenGeometry(id: 2, frame: CGRect(x: 1000, y: 100, width: 1200, height: 900))
        let size = CGSize(width: 240, height: 48)
        let moved = FullscreenCoverWindow.layout(screens: [first, second], preferred: 2, fallback: 1, size: size)
        try expect(moved?.id == 2 && moved?.rect == CGRect(x: 1480, y: 226, width: 240, height: 48), "reordered screen geometry must be recalculated")
        let removed = FullscreenCoverWindow.layout(screens: [first], preferred: 2, fallback: 1, size: size)
        try expect(removed?.id == 1 && removed?.rect == CGRect(x: 380, y: 376, width: 240, height: 48), "missing screen must fall back")

        print("system event tap and keyboard lock checks passed")
    }
}
