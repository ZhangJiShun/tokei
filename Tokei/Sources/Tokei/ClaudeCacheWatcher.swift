import Foundation
import CoreServices

/// 换号识别的纯逻辑（单测见 tests/test_claude_cache_watcher.py）。
enum ClaudeAccountSwitchLogic {
    /// 两次「发现换号 → 立刻刷新」之间至少隔多久：换号那一刻会连着写几十个缓存文件，
    /// 一轮刷新还没把新账号记下来之前，后面的事件不该再叫一次。
    static let minTriggerGap: TimeInterval = 10
    /// 收到文件事件后攒多久再读：同一批请求在一两秒内写完，攒一下只读一轮。
    static let settleDelay: TimeInterval = 1.5
    /// 一轮最多读多少个文件开头（换号时写的那批也就二三十个）。
    static let headLimit = 64

    /// Chromium 磁盘缓存的条目文件：名字以 `_0` 结尾、不以点开头（只按文件名判断，见 AGENTS §4）。
    static func isCacheEntry(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return name.count >= 2 && !name.hasPrefix(".") && name.hasSuffix("_0")
    }

    /// 这批新写的缓存里，有没有请求用的组织 ID 和「当前账号」不一样；有就返回它。
    static func switchedOrganization(heads: [Data], active: String?) -> String? {
        let current = active?.lowercased()
        for head in heads {
            if let org = ClaudeAccounts.requestOrganizationID(in: head), org != current { return org }
        }
        return nil
    }

    static func shouldTrigger(lastTrigger: Date, now: Date) -> Bool {
        now.timeIntervalSince(lastTrigger) >= minTriggerGap || now < lastTrigger
    }
}

/// 盯着 Claude 桌面版的 HTTP 缓存目录：换号登录后，桌面版一秒内就会写下一批带新组织 ID 的请求，
/// 这里一看到和当前账号不同的组织 ID 就叫一次刷新，不用等定时刷新（面板收着时最长 5 分钟）。
/// 只读新写入文件的开头 4KB，不列目录（目录里有两万多个文件）。不联网。
final class ClaudeCacheWatcher {
    /// 在主线程回调，参数是新看到的组织 ID。
    var onSwitch: ((String) -> Void)?

    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "app.tokei.claude-cache-watcher", qos: .utility)
    // 以下只在 queue 上读写。
    private var pending = Set<String>()
    private var flushScheduled = false
    private var lastTrigger = Date.distantPast

    static var directory: String {
        if let configured = ProcessInfo.processInfo.environment["TOKEI_CLAUDE_CACHE_DIR"], !configured.isEmpty {
            return NSString(string: configured).expandingTildeInPath
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/Cache/Cache_Data").path
    }

    /// realpath(3)：和文件系统事件报的路径同一写法（同 ActivityWatcher.canonicalPath）。
    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// 可以重复调用：已经在盯就什么都不做；目录还不存在（没装或没打开过 Claude）就下次再试。
    func start() {
        guard stream == nil else { return }
        var isDir: ObjCBool = false
        let dir = Self.directory
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { return }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, eventPaths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<ClaudeCacheWatcher>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
            watcher.receive(paths)
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context, [Self.realPath(dir)] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, flags) else { return }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return
        }
        stream = created
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    /// 在 queue 上：记下新写的条目文件，攒 `settleDelay` 秒再一起读。
    private func receive(_ paths: [String]) {
        let entries = paths.filter(ClaudeAccountSwitchLogic.isCacheEntry)
        guard !entries.isEmpty else { return }
        pending.formUnion(entries)
        guard !flushScheduled else { return }
        flushScheduled = true
        queue.asyncAfter(deadline: .now() + ClaudeAccountSwitchLogic.settleDelay) { [weak self] in self?.flush() }
    }

    private func flush() {
        flushScheduled = false
        let paths = Array(pending.prefix(ClaudeAccountSwitchLogic.headLimit))
        pending.removeAll()
        let now = Date()
        guard ClaudeAccountSwitchLogic.shouldTrigger(lastTrigger: lastTrigger, now: now) else { return }
        var heads: [Data] = []
        for path in paths {
            guard let handle = FileHandle(forReadingAtPath: path) else { continue }
            if let head = try? handle.read(upToCount: 4096) { heads.append(head) }
            try? handle.close()
        }
        guard let org = ClaudeAccountSwitchLogic.switchedOrganization(
            heads: heads, active: ClaudeAccounts.load().activeOrg) else { return }
        lastTrigger = now
        DispatchQueue.main.async { [weak self] in self?.onSwitch?(org) }
    }
}
