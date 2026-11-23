import Foundation
import CoreServices

// 文件系统事件监听的真机检查：只用临时目录里的假会话目录，不碰真实数据。
// FSEvents 报的是真实路径（/var → /private/var），监听和归类都要用规范路径——这条曾经是个坑。
@main
struct ActivityWatcherCheck {
    static func main() {
        run()
    }
}

private var failures: [String] = []
private func check(_ ok: Bool, _ msg: String) { if !ok { failures.append(msg); print("FAIL " + msg) } }
private func spin(_ s: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

private let fileModified = FSEventStreamEventFlags(
    kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified)
private let fileCreated = FSEventStreamEventFlags(
    kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemCreated)
private let fileRenamed = FSEventStreamEventFlags(
    kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemRenamed)
private let dirModified = FSEventStreamEventFlags(
    kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemModified)
private let fileXattr = FSEventStreamEventFlags(
    kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemXattrMod)

/// 纯逻辑：同一批多个文件同一工具只回调一次；不走 FSEvents，避免把集成测试改脆。
private func checkBatchDedup() {
    let roots: [ActivityLogLocations.Root] = [
        .init(path: "/tmp/claude", tool: .claude),
        .init(path: "/tmp/codex", tool: .codex),
        .init(path: "/tmp/grok", tool: .grok),
    ]
    let sameTool = ActivityWatcher.toolsInBatch(
        paths: [
            "/tmp/claude/proj/a.jsonl",
            "/tmp/claude/proj/b.jsonl",
            "/tmp/claude/proj/c.jsonl",
        ],
        flags: [fileModified, fileCreated, fileRenamed],
        roots: roots)
    check(sameTool == [.claude], "same-tool files in one batch collapse to one callback (\(sameTool.map(\.id)))")

    let mixed = ActivityWatcher.toolsInBatch(
        paths: [
            "/tmp/claude/proj/a.jsonl",
            "/tmp/codex/sessions/rollout-1.jsonl",
            "/tmp/claude/proj/b.jsonl",
            "/tmp/grok/s/events.jsonl",
            "/tmp/codex/sessions/rollout-2.jsonl",
        ],
        flags: [fileModified, fileModified, fileModified, fileModified, fileModified],
        roots: roots)
    check(mixed == [.claude, .codex, .grok],
          "one batch still reports each distinct tool once, first-seen order (\(mixed.map(\.id)))")

    let ignored = ActivityWatcher.toolsInBatch(
        paths: [
            "/tmp/claude/proj/notes.txt",
            "/tmp/grok/s/summary.json",
            "/tmp/claude/proj",
            "/tmp/claude/proj/a.jsonl",
        ],
        flags: [fileModified, fileModified, dirModified, fileXattr],
        roots: roots)
    check(ignored.isEmpty, "background files, directories, and xattr-only changes stay filtered out")
}

/// Antigravity：只认 .db-wal 且文件变大；一批超过 3 个库同时变化整批忽略；不走 token 兜底。
private func checkAntigravityGrowth() {
    check(ActivityTool.antigravity.growthOnly && !ActivityTool.antigravity.usesTokenFallback, "antigravity is growth-only, no token fallback")
    check(ActivityTool.claude.usesTokenFallback && !ActivityTool.claude.growthOnly, "other tools keep defaults")
    check(!ActivityTool.antigravity.isActivityFile("a.db") && ActivityTool.antigravity.isActivityFile("a.db-wal"), "only .db-wal counts")
    var sizes: [String: UInt64] = ["/c/a.db-wal": 100, "/c/b.db-wal": 0]
    var filter = GrowthFilter()
    func run(_ files: [(String, Bool)]) -> [String] { filter.accept(files.map { ($0.0, $0.1) }, sizeOf: { sizes[$0] }) }
    check(run([("/c/a.db-wal", false)]).isEmpty, "first sighting only records baseline")
    check(run([("/c/a.db-wal", false)]).isEmpty, "unchanged size is not activity")
    sizes["/c/a.db-wal"] = 160
    check(run([("/c/a.db-wal", false)]) == ["/c/a.db-wal"], "growth counts")
    check(run([("/c/b.db-wal", true)]).isEmpty, "zero-size wal never counts")
    sizes["/c/n.db-wal"] = 10
    check(run([("/c/n.db-wal", true)]) == ["/c/n.db-wal"], "newly created non-empty wal counts")
    for n in 1...5 { sizes["/c/m\(n).db-wal"] = 5 }
    _ = run((1...5).map { ("/c/m\($0).db-wal", true) })
    for n in 1...5 { sizes["/c/m\(n).db-wal"] = 50 }
    check(run((1...5).map { ("/c/m\($0).db-wal", false) }).isEmpty, "batch touching >3 dbs is dropped")
    let tmp = NSTemporaryDirectory() + "agy-dirs-\(getpid())"
    try? FileManager.default.createDirectory(atPath: tmp + "/.tokei", withIntermediateDirectories: true)
    try? #"{"dirs":["/x/conversations","rel/bad"],"updated":1}"#.write(toFile: tmp + "/.tokei/antigravity_dirs.json", atomically: true, encoding: .utf8)
    check(ActivityLogLocations.learnedAntigravityDirs(home: tmp) == ["/x/conversations"], "learned dirs read, relative dropped")
    check(ActivityTool.antigravity.logRoots(tmp, [:]).contains("/x/conversations"), "learned dirs join log roots")
    try? FileManager.default.removeItem(atPath: tmp)
}

private func run() {
    checkAntigravityGrowth()

    checkBatchDedup()

    let fm = FileManager.default
    let home = NSTemporaryDirectory() + "tokei-watch-\(UUID().uuidString)"
    func mk(_ p: String) { try? fm.createDirectory(atPath: home + p, withIntermediateDirectories: true) }
    mk("/.claude/projects/proj"); mk("/.codex/sessions/2026/10/01"); mk("/.grok/sessions/%2Fp/01a")
    // 故意不建 .kimi-code / .kimi：目录后来才出现的情形
    defer { try? fm.removeItem(atPath: home) }

    let watcher = ActivityWatcher(home: home)
    var events: [ToolActivityEvent] = []
    watcher.onActivity = { events.append($0) }
    watcher.refresh(tools: Set(ActivityTool.allCases))
    check(watcher.isRunning, "watcher is running with the directories that exist")
    spin(0.5)

    func write(_ path: String, _ text: String = "{\"x\":1}\n") {
        if let h = FileHandle(forWritingAtPath: home + path) { h.seekToEndOfFile(); h.write(Data(text.utf8)); try? h.close() }
        else { fm.createFile(atPath: home + path, contents: Data(text.utf8)) }
    }

    write("/.claude/projects/proj/session.jsonl")
    spin(1.5)
    check(events.contains { $0.tool == .claude }, "a Claude session log write is noticed (\(events.map(\.tool)))")

    events.removeAll()
    write("/.codex/sessions/2026/10/01/rollout-2026-10-01T10-00-00-abc.jsonl")
    write("/.grok/sessions/%2Fp/01a/events.jsonl")
    spin(1.5)
    check(Set(events.map(\.tool)) == [.codex, .grok], "Codex rollout and Grok events are noticed (\(events.map(\.tool)))")

    events.removeAll()
    write("/.grok/sessions/%2Fp/01a/summary.json", "{}")
    write("/.claude/projects/proj/notes.txt", "hi")
    write("/.codex/sessions/2026/10/01/other.jsonl")
    spin(1.5)
    check(events.isEmpty, "background files and non-session files are ignored (\(events.map(\.tool)))")

    // 后来才出现的目录：下次核对时补上
    mk("/.kimi-code/sessions/a/b/agents/main")
    watcher.refresh(tools: Set(ActivityTool.allCases))
    spin(0.5)
    events.removeAll()
    write("/.kimi-code/sessions/a/b/agents/main/wire.jsonl")
    spin(1.5)
    check(events.contains { $0.tool == .kimicode }, "a directory that appears later is picked up on the next refresh (\(events.map(\.tool)))")

    // 关掉某个工具：不再盯它
    watcher.refresh(tools: [.claude])
    spin(0.5)
    events.removeAll()
    write("/.codex/sessions/2026/10/01/rollout-2026-10-01T10-00-00-abc.jsonl")
    write("/.claude/projects/proj/session.jsonl")
    spin(1.5)
    check(Set(events.map(\.tool)) == [.claude], "tools switched off in settings are no longer watched (\(events.map(\.tool)))")

    watcher.stop()
    check(!watcher.isRunning, "stop() tears the stream down")
    events.removeAll()
    write("/.claude/projects/proj/session.jsonl")
    spin(1.0)
    check(events.isEmpty, "no events after stop")

    if !failures.isEmpty { print("FAILED: \(failures)"); exit(1) }
    print("activity watcher checks passed")

}
