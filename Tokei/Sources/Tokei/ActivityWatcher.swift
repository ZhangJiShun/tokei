import Foundation
import CoreServices

/// 各工具「最近一次写入」的共享时钟：ActivityWatcher 收到文件事件时更新，别的模块（自动唤醒）
/// 可以直接问「某时刻之后有没有活动」而不必再扫一遍会话日志。线程安全。
/// 只有「该工具的目录从某时刻起一直被监听」时才能回答；否则返回 nil，调用方自己想办法。
final class ActivityClock {
    static let shared = ActivityClock()
    private let lock = NSLock()
    private var since: [ActivityTool: Date] = [:]
    private var last: [ActivityTool: Date] = [:]

    /// 监听（重新）开始：这些工具从 `now` 起被连续监听；其余清除。重启期间可能漏事件，所以起点一律重置。
    func update(tools: Set<ActivityTool>, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        since = Dictionary(uniqueKeysWithValues: tools.map { ($0, now) })
        last = last.filter { tools.contains($0.key) }
    }

    func record(_ tool: ActivityTool, at: Date) {
        lock.lock(); defer { lock.unlock() }
        if at > (last[tool] ?? .distantPast) { last[tool] = at }
    }

    /// `after` 之后该工具有没有活动；监听起点晚于 `after`（或没在监听）时返回 nil。
    func activity(of tool: ActivityTool, after: Date) -> Bool? {
        lock.lock(); defer { lock.unlock() }
        guard let start = since[tool], start <= after else { return nil }
        return (last[tool] ?? .distantPast) > after
    }
}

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
    /// 只在 watcher 队列上、只由定时轮询使用。
    private var walFilter = WALWriteFilter()
    /// 轮询是否已经跑过第一轮（第一轮只记基线；之后新出现的非空 WAL 当作新建，直接算写入）。
    private var pollPrimed = false
    /// SQLite 的 WAL 写入，系统基本不报「内容变了」的文件事件（实测 30MB 的 WAL 写了 25 秒一个事件都没有），
    /// 所以这类工具靠定时 stat 目录里的 WAL。几十个文件 stat 一遍是微秒级，只在监听这类目录时才有定时器。
    private var pollTimer: DispatchSourceTimer?
    static let pollInterval: TimeInterval = 2

    static func fileStamp(_ path: String) -> FileStamp? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        let modified = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
        return FileStamp(size: UInt64(max(0, info.st_size)), modified: modified)
    }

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
        stopStream()
        ActivityClock.shared.update(tools: [])
        watched = roots
        guard !roots.isEmpty else { return }
        start(roots: roots)
        if stream != nil { ActivityClock.shared.update(tools: Set(roots.map(\.tool))) }
        startPolling(roots: roots.filter { $0.tool.walWrites })
    }

    /// realpath(3)：连 /var → /private/var 这类系统别名也解开，和文件系统事件报的路径一致。
    /// （NSString.resolvingSymlinksInPath 会把 /private 前缀去掉，对不上。）
    static func canonicalPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    func stop() {
        stopStream()
        ActivityClock.shared.update(tools: [])
    }

    private func stopStream() {
        pollTimer?.cancel()
        pollTimer = nil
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

    private func startPolling(roots: [ActivityLogLocations.Root]) {
        guard !roots.isEmpty else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // 立刻跑第一轮记基线，2 秒后的第二轮就能认出写入；同步在 queue 上清基线，避免 timer 先触发产生竞态。
        queue.sync {
            pollPrimed = false
            walFilter = WALWriteFilter()
        }
        timer.schedule(deadline: .now(), repeating: Self.pollInterval, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.pollGrowth(roots: roots) }
        timer.resume()
        pollTimer = timer
    }

    /// 在 watcher 队列上：stat 各目录里该工具的 WAL，真被写了才算活动（规则见 `WALWriteFilter`）。第一轮只记基线。
    private func pollGrowth(roots: [ActivityLogLocations.Root]) {
        let tools = Self.pollTools(roots: roots, filter: &walFilter, primed: pollPrimed, stampOf: Self.fileStamp)
        pollPrimed = true
        guard !tools.isEmpty else { return }
        deliver(tools)
    }

    /// 一轮轮询（纯逻辑，文件状态由调用方注入）：列出各目录里的活动文件交给过滤器，返回有写入的工具（去重，按目录顺序）。
    /// `primed` 为真时，之前没见过的文件当作新建（新会话的 WAL 第一次被看到就已经有内容）。
    static func pollTools(roots: [ActivityLogLocations.Root], filter: inout WALWriteFilter, primed: Bool,
                          list: (String) -> [String] = { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] },
                          stampOf: (String) -> FileStamp?) -> [ActivityTool] {
        var candidates: [(path: String, created: Bool)] = []
        var owner: [String: ActivityTool] = [:]
        for root in roots {
            for name in list(root.path) where root.tool.isActivityFile(name) {
                let path = root.path + "/" + name
                candidates.append((path, primed)); owner[path] = root.tool
            }
        }
        var tools: [ActivityTool] = []
        for path in filter.accept(candidates, stampOf: stampOf) {
            if let tool = owner[path], !tools.contains(tool) { tools.append(tool) }
        }
        return tools
    }

    private func deliver(_ tools: [ActivityTool]) {
        let at = Date()
        for tool in tools { ActivityClock.shared.record(tool, at: at) }
        DispatchQueue.main.async { [weak self] in
            for tool in tools { self?.onActivity?(ToolActivityEvent(tool: tool, at: at)) }
        }
    }

    /// 在 FSEvents 的队列上跑：本批先分类去重，每个工具只切主线程一次。
    private func emitUniqueTools(
        count: Int,
        paths: [String],
        flags: UnsafePointer<FSEventStreamEventFlags>
    ) {
        lock.lock(); let roots = shared; lock.unlock()
        let limited = min(count, paths.count)
        let tools = Self.toolsInBatch(paths: Array(paths.prefix(limited)), flags: (0..<limited).map { flags[$0] }, roots: roots)
        guard !tools.isEmpty else { return }
        let at = Date()
        for tool in tools { ActivityClock.shared.record(tool, at: at) }
        DispatchQueue.main.async { [weak self] in
            for tool in tools {
                self?.onActivity?(ToolActivityEvent(tool: tool, at: at))
            }
        }
    }

    /// 本批命中的工具（去重，保持首次出现顺序）。过滤规则与原来的单条 handle 相同：
    /// 只要文件 + modified/created/renamed；路径归类仍走 `ActivityLogLocations.tool`。
    /// 会话存在 SQLite WAL 里的工具（Antigravity）不看文件事件、只看定时轮询：这类文件的事件时有时无，
    /// 以前两路共用一份「上次大小」，文件事件先记下新大小、又因标志不全被丢掉时，轮询就再也看不到这次写入。
    static func toolsInBatch(
        paths: [String],
        flags: [FSEventStreamEventFlags],
        roots: [ActivityLogLocations.Root]
    ) -> [ActivityTool] {
        var seen = Set<ActivityTool>()
        var tools: [ActivityTool] = []
        let count = min(paths.count, flags.count)
        for index in 0..<count {
            guard let tool = classify(path: paths[index], flags: flags[index], roots: roots), !tool.walWrites,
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
