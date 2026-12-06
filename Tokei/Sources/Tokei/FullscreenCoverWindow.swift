import AppKit
import SwiftUI

/// Hosting view for non-activating overlay panels so the very first mouse click responds immediately.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Shared multi-screen `.screenSaver`-level borderless overlay factory used by KeyboardLock & WipeScreen.
enum FullscreenCoverWindow {
    static func screenUnderMouse() -> NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(location, $0.frame, false) } ?? NSScreen.main
    }

    /// 按钮所在屏：优先原来那块，不在了就用鼠标所在屏，再不行用第一块；矩形是 CGEvent 全局坐标（主屏左上角为原点）。
    struct ScreenGeometry {
        let id: CGDirectDisplayID
        let frame: CGRect
    }

    static func layout(screens: [ScreenGeometry], preferred: CGDirectDisplayID?, fallback: CGDirectDisplayID?, size: CGSize) -> (id: CGDirectDisplayID, rect: CGRect)? {
        guard let chosen = screens.first(where: { $0.id == preferred })
                ?? screens.first(where: { $0.id == fallback }) ?? screens.first else { return nil }
        let primaryHeight = screens.first?.frame.height ?? 0
        let frame = chosen.frame
        let rect = CGRect(x: frame.midX - size.width / 2, y: primaryHeight - frame.midY - size.height / 2,
                          width: size.width, height: size.height)
        return (chosen.id, rect)
    }

    static func screenID(_ screen: NSScreen?) -> CGDirectDisplayID? {
        screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    static func currentLayout(preferred: CGDirectDisplayID?, size: CGSize) -> (id: CGDirectDisplayID, rect: CGRect)? {
        let screens = NSScreen.screens.compactMap { screen -> ScreenGeometry? in
            guard let id = screenID(screen) else { return nil }
            return ScreenGeometry(id: id, frame: screen.frame)
        }
        return layout(screens: screens, preferred: preferred, fallback: screenID(screenUnderMouse()), size: size)
    }

    static func show<Content: View>(
        opaque: Bool,
        backgroundColor: NSColor,
        acceptsMouseMovedEvents: Bool = false,
        acceptsFirstMouse: Bool = false,
        @ViewBuilder content: (NSScreen) -> Content
    ) -> [NSWindow] {
        NSScreen.screens.map { screen in
            let panel = NSPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.isOpaque = opaque
            panel.backgroundColor = backgroundColor
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.acceptsMouseMovedEvents = acceptsMouseMovedEvents
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            let rootView = content(screen)
            panel.contentView = acceptsFirstMouse
                ? FirstMouseHostingView(rootView: rootView)
                : NSHostingView(rootView: rootView)
            panel.setFrame(screen.frame, display: true)
            panel.orderFrontRegardless()
            return panel
        }
    }

    static func closeAll(_ windows: inout [NSWindow]) {
        for window in windows {
            window.orderOut(nil)
        }
        windows = []
    }
}
