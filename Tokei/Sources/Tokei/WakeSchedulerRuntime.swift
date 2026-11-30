import AppKit
import Foundation
import UserNotifications

/// Shared runtime plumbing for all `WakeProvider` implementations and `WakeOrchestrator`:
/// - Cached activity probe (`ActivityClock` + 5-minute log scan fallback)
/// - Unified CLI subprocess locator & uptime-clock runner
/// - Wall-clock `DispatchSourceTimer` arming
/// - Offscreen-safe notifications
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

/// 统一的 CLI 进程执行器：自动补齐菜单栏 App 缺失的 PATH，使用 `useUptimeClock: true` 防止睡眠误判超时。
enum WakeProcessRunner {
    struct Output: Equatable {
        var status: Int32
        var text: String
    }

    static let defaultTimeout: TimeInterval = 150

    static func run(
        executable: String,
        arguments: [String],
        environment base: [String: String],
        workingDirectory: URL,
        timeout: TimeInterval = defaultTimeout
    ) -> Output? {
        try? FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        var environment = base
        let programDir = (executable as NSString).deletingLastPathComponent
        environment["PATH"] = [programDir, "/usr/local/bin", "/opt/homebrew/bin", "/usr/bin", "/bin"]
            .joined(separator: ":")
        // 超时按「醒着的时间」算（systemUptime 在睡眠时不走），防止合盖暗唤醒把命令误杀成超时。
        let result = SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: executable),
            arguments: arguments,
            environment: environment,
            currentDirectoryURL: workingDirectory,
            timeout: timeout,
            mergeStderr: true,
            useUptimeClock: true,
            gracePeriod: 2
        )
        guard result.launchError == nil, !result.timedOut else { return nil }
        return Output(status: result.exitCode, text: result.stdoutText)
    }

    static func locateClaude(override: String?) -> String? {
        let home = TokeiPaths.homeDirectory().path
        return locate("claude", override: override, extra: ["\(home)/.claude/local/claude"])
    }

    static func locateCodex(override: String? = nil) -> String? {
        locate("codex", override: override, extra: [])
    }

    static func locate(_ name: String, override: String?, extra: [String]) -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let override, !override.isEmpty {
            candidates.append((override as NSString).expandingTildeInPath)
        }
        let home = TokeiPaths.homeDirectory().path
        candidates += [
            "\(home)/.npm-global/bin/\(name)",
            "\(home)/.local/bin/\(name)",
        ] + extra + [
            "\(home)/.bun/bin/\(name)",
            "\(home)/.volta/bin/\(name)",
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
        ]
        if let found = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) { return found }
        return loginShellLookup(name)
    }

    private static func loginShellLookup(_ name: String) -> String? {
        let result = SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/zsh"),
            arguments: ["-lc", "command -v \(name)"],
            timeout: 5,
            useUptimeClock: true,
            gracePeriod: 1
        )
        guard result.launchError == nil, !result.timedOut else { return nil }
        let path = result.stdoutText
            .split(whereSeparator: \.isNewline).last.map(String.init)?.trimmingCharacters(in: .whitespaces)
        guard let path, path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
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

    static func notify(identifier: String, title: String, body: String) {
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
