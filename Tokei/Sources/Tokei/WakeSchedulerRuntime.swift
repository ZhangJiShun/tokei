import AppKit
import Foundation
import UserNotifications

/// Shared runtime plumbing for Claude & Codex auto-wake managers:
/// - Cached activity probe (`ActivityClock` + 5-minute log scan fallback)
/// - Wall-clock `DispatchSourceTimer` arming
/// - Offscreen-safe failure notifications
/// - Executable (`0o700`) `.command` login script writer
final class WakeActivityProbe {
    private let tool: ActivityTool
    private let reuseInterval: TimeInterval
    private let lock = NSLock()
    private var cache: (at: Date, latest: Int)?

    init(tool: ActivityTool, reuseInterval: TimeInterval = 300) {
        self.tool = tool
        self.reuseInterval = reuseInterval
    }

    func hasActivity(after epoch: Int) -> Bool {
        if let live = ActivityClock.shared.activity(of: tool, after: Date(timeIntervalSince1970: Double(epoch))) {
            return live
        }
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        if let cache, cache.latest > epoch || now.timeIntervalSince(cache.at) < reuseInterval {
            return cache.latest > epoch
        }
        let home = TokeiPaths.homeDirectory().path
        let roots = ActivityLogLocations.roots(home: home).filter { $0.tool.id == tool.id }
        let latest = ActivityLogLocations.latestModifications(roots: roots)[tool]
            .map { Int($0.timeIntervalSince1970) } ?? 0
        cache = (now, latest)
        return latest > epoch
    }
}

enum WakeRuntimeSupport {
    static func armTimer(
        current: inout DispatchSourceTimer?,
        on queue: DispatchQueue,
        delaySeconds: Int,
        handler: @escaping () -> Void
    ) {
        current?.cancel()
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(wallDeadline: .now() + .seconds(max(2, delaySeconds)), leeway: .seconds(1))
        source.setEventHandler(handler: handler)
        source.resume()
        current = source
    }

    static func notifyFailure(identifier: String, title: String, body: String) {
        guard !RenderMode.offscreen, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    static func openLoginCommand(named filename: String, in root: URL, script: String) {
        let url = root.appendingPathComponent(filename)
        guard (try? AtomicFileStore.writePrivate(Data(script.utf8), to: url, syncDirectory: false)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        NSWorkspace.shared.open(url)
    }
}
