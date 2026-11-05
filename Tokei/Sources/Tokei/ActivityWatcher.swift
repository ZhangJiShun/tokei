import Foundation
import CoreServices

/// 用文件系统事件（FSEvents）盯着各工具的会话目录。
///
/// 不轮询：没有写入就什么都不发生，所以空闲时开销为零。事件在系统侧按 0.5 秒合并，
/// 回调在 watcher 队列上先分类、按工具去重，每个工具本批只切回主线程一次。
final class ActivityWatcher {
    /// 在主线程调用。
    var onActivity: ((ToolActivityEvent) -> Void)?

    private var stream: FSEventStreamRef?
    /// 主线程写、FSEvents 队列读，所以加锁。
    private var watched: [ActivityLogLocations.Root] = [] { didSet { lock.lock(); shared = watched; lock.unlock() } }
    private var shared: [ActivityLogLocations.Root] = []
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "app.tokei.activity-watcher", qos: .utility)
    private let home: String

    init(home: String = FileManager.default.homeDirectoryForCurrentUser.path) {
        self.home = home
    }

    deinit { stop() }

    var isRunning: Bool { stream != nil }

    /// 重新核对要盯的目录：只盯**当下存在**的那些，目录后来才出现（比如刚装了 Kimi）就在下次核对时补上。
    /// 目录集合没变就什么也不做。
    func refresh(tools: Set<ActivityTool>) {
        var isDir: ObjCBool = false
        // 文件系统事件报的是**真实路径**：~/.claude 若是符号链接（常见），事件路径就在链接目标下，
        // 所以监听和归类都用解析后的路径。
        let roots = ActivityLogLocations.roots(home: home).compactMap { root -> ActivityLogLocations.Root? in
            guard tools.contains(root.tool),
                  FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue
            else { return nil }
            return .init(path: Self.canonicalPath(root.path), tool: root.tool)
        }
        guard roots != watched || (stream == nil && !roots.isEmpty) else { return }
        stop()
        watched = roots
        guard !roots.isEmpty else { return }
        start(roots: roots)
    }

    /// realpath(3)：连 /var → /private/var 这类系统别名也解开，和文件系统事件报的路径一致。
    /// （NSString.resolvingSymlinksInPath 会把 /private 前缀去掉，对不上。）
    static func canonicalPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    func stop() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
        watched = []
    }

    private func start(roots: [ActivityLogLocations.Root]) {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
            guard let info else { return }
            let watcher = Unmanaged<ActivityWatcher>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
            watcher.emitUniqueTools(count: count, paths: paths, flags: eventFlags)
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
                           | kFSEventStreamCreateFlagNoDefer)
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context, roots.map(\.path) as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, flags) else { return }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return
        }
        stream = created
    }

    /// 在 FSEvents 的队列上跑：本批先分类去重，每个工具只切主线程一次。
    private func emitUniqueTools(
        count: Int,
        paths: [String],
        flags: UnsafePointer<FSEventStreamEventFlags>
    ) {
        lock.lock(); let roots = shared; lock.unlock()
        let limited = min(count, paths.count)
        let flagList = (0..<limited).map { flags[$0] }
        let tools = Self.toolsInBatch(
            paths: Array(paths.prefix(limited)), flags: flagList, roots: roots)
        guard !tools.isEmpty else { return }
        let at = Date()
        DispatchQueue.main.async { [weak self] in
            for tool in tools {
                self?.onActivity?(ToolActivityEvent(tool: tool, at: at))
            }
        }
    }

    /// 本批命中的工具（去重，保持首次出现顺序）。过滤规则与原来的单条 handle 相同：
    /// 只要文件 + modified/created/renamed；路径归类仍走 `ActivityLogLocations.tool`。
    static func toolsInBatch(
        paths: [String],
        flags: [FSEventStreamEventFlags],
        roots: [ActivityLogLocations.Root]
    ) -> [ActivityTool] {
        var seen = Set<ActivityTool>()
        var tools: [ActivityTool] = []
        let count = min(paths.count, flags.count)
        for index in 0..<count {
            guard let tool = classify(path: paths[index], flags: flags[index], roots: roots),
                  seen.insert(tool).inserted else { continue }
            tools.append(tool)
        }
        return tools
    }

    /// 只认「文件内容变了 / 新建 / 改名进来」，读取、改权限、改扩展属性都不算。
    private static func classify(
        path: String,
        flags: FSEventStreamEventFlags,
        roots: [ActivityLogLocations.Root]
    ) -> ActivityTool? {
        let isFile = flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile) != 0
        let changed = flags & FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemCreated
                | kFSEventStreamEventFlagItemRenamed) != 0
        guard isFile, changed else { return nil }
        return ActivityLogLocations.tool(forPath: path, roots: roots)
    }
}
