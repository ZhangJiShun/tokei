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

    /// Computes a global CGEvent-coordinate rect (origin at primary screen's top-left)
    /// centered on `screen`.
    static func globalRect(of size: CGSize, centeredOn screen: NSScreen?) -> CGRect {
        let frame = screen?.frame ?? .zero
        let primaryHeight = NSScreen.screens.first?.frame.height ?? frame.height
        let cx = frame.midX
        let cy = primaryHeight - frame.midY
        return CGRect(x: cx - size.width / 2, y: cy - size.height / 2, width: size.width, height: size.height)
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
