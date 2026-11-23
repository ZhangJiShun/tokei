import Foundation
import CoreServices
import SQLite3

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

    // Antigravity 的 WAL 只走定时轮询：文件事件一律不算（免得和轮询抢同一份「上次大小」）。
    let walRoots = roots + [.init(path: "/tmp/agy", tool: .antigravity)]
    let walEvents = ActivityWatcher.toolsInBatch(
        paths: ["/tmp/agy/a.db-wal", "/tmp/claude/proj/a.jsonl"], flags: [fileModified, fileModified], roots: walRoots)
    check(walEvents == [.claude], "wal file events are left to polling (\(walEvents.map(\.id)))")
}

/// Antigravity：只认 .db-wal 真被写了（变大，或大小不变但修改时间前进——WAL 从头覆盖写）；不走 token 兜底。
private func checkAntigravityWrites() {
    check(ActivityTool.antigravity.walWrites && !ActivityTool.antigravity.usesTokenFallback, "antigravity watches WAL writes, no token fallback")
    check(ActivityTool.claude.usesTokenFallback && !ActivityTool.claude.walWrites, "other tools keep defaults")
    check(!ActivityTool.antigravity.isActivityFile("a.db") && ActivityTool.antigravity.isActivityFile("a.db-wal"), "only .db-wal counts")
    var stamps: [String: FileStamp] = ["/c/a.db-wal": .init(size: 100, modified: 10), "/c/b.db-wal": .init(size: 0, modified: 10)]
    var filter = WALWriteFilter()
    func run(_ files: [(String, Bool)]) -> [String] { filter.accept(files.map { ($0.0, $0.1) }, stampOf: { stamps[$0] }) }
    check(run([("/c/a.db-wal", false)]).isEmpty, "first sighting only records baseline")
    check(run([("/c/a.db-wal", false)]).isEmpty, "untouched wal is not activity")
    stamps["/c/a.db-wal"] = .init(size: 160, modified: 11)
    check(run([("/c/a.db-wal", false)]) == ["/c/a.db-wal"], "growth counts")
    // 回归：checkpoint 之后 SQLite 从 WAL 开头覆盖写，大小不变、只有修改时间前进（实测 Antigravity 桌面版 33MB 的 WAL 就是这样）。
    stamps["/c/a.db-wal"] = .init(size: 160, modified: 14)
    check(run([("/c/a.db-wal", false)]) == ["/c/a.db-wal"], "same size but newer mtime (WAL rewind) counts")
    stamps["/c/a.db-wal"] = .init(size: 0, modified: 15)
    check(run([("/c/a.db-wal", false)]).isEmpty, "checkpoint truncating to zero is not activity")
    stamps["/c/a.db-wal"] = .init(size: 40, modified: 16)
    check(run([("/c/a.db-wal", false)]) == ["/c/a.db-wal"], "writing again after truncation counts")
    stamps["/c/a.db-wal"] = .init(size: 20, modified: 17)
    check(run([("/c/a.db-wal", false)]) == ["/c/a.db-wal"], "restart that trims to journal_size_limit and writes counts")
    check(run([("/c/b.db-wal", true)]).isEmpty, "zero-size wal never counts")
    stamps["/c/n.db-wal"] = .init(size: 10, modified: 1)
    check(run([("/c/n.db-wal", true)]) == ["/c/n.db-wal"], "newly created non-empty wal counts")

    // 回归：目录里常有十几个 WAL（大多空的），桌面版派子 Agent 时几个库同时在写——都不能把整批丢掉。
    let roots: [ActivityLogLocations.Root] = [.init(path: "/g/conv", tool: .antigravity), .init(path: "/t3/conv", tool: .antigravity)]
    var listing: [String: [String]] = ["/g/conv": (1...12).map { "s\($0).db-wal" } + ["s1.db", "s1.db-shm"], "/t3/conv": ["x.db-wal"]]
    var disk: [String: FileStamp] = [:]
    for n in 1...12 { disk["/g/conv/s\(n).db-wal"] = .init(size: n <= 4 ? 4_000_000 : 0, modified: 100) }
    disk["/t3/conv/x.db-wal"] = .init(size: 0, modified: 100)
    var poll = WALWriteFilter()
    func tick(_ primed: Bool) -> [ActivityTool] {
        ActivityWatcher.pollTools(roots: roots, filter: &poll, primed: primed, list: { listing[$0] ?? [] }, stampOf: { disk[$0] })
    }
    check(tick(false).isEmpty, "first poll only records baselines")
    check(tick(true).isEmpty, "nothing written, nothing reported")
    for n in 1...4 { disk["/g/conv/s\(n).db-wal"] = .init(size: 4_000_000, modified: 102) }
    check(tick(true) == [.antigravity], "four sessions rewriting their WALs at once (sub-agents) are reported")
    disk["/g/conv/s2.db-wal"] = .init(size: 5_000_000, modified: 104)
    check(tick(true) == [.antigravity], "a single growing wal among many is reported")
    check(tick(true).isEmpty, "no further writes, no further events")
    listing["/g/conv"]?.append("new.db-wal"); disk["/g/conv/new.db-wal"] = .init(size: 8192, modified: 106)
    check(tick(true) == [.antigravity], "a brand-new non-empty conversation wal is reported on first sight after priming")
    var reader = WALWriteFilter()
    _ = ActivityWatcher.pollTools(roots: roots, filter: &reader, primed: false, list: { listing[$0] ?? [] }, stampOf: { disk[$0] })
    check(ActivityWatcher.pollTools(roots: roots, filter: &reader, primed: true, list: { listing[$0] ?? [] }, stampOf: { disk[$0] }).isEmpty,
          "a reader that leaves size and mtime untouched never triggers")

    let tmp = NSTemporaryDirectory() + "agy-dirs-\(getpid())"
    try? FileManager.default.createDirectory(atPath: tmp + "/.tokei", withIntermediateDirectories: true)
    try? #"{"dirs":["/x/conversations","rel/bad"],"updated":1}"#.write(toFile: tmp + "/.tokei/antigravity_dirs.json", atomically: true, encoding: .utf8)
    check(ActivityLogLocations.learnedAntigravityDirs(home: tmp) == ["/x/conversations"], "learned dirs read, relative dropped")
    check(ActivityTool.antigravity.logRoots(tmp, [:]).contains("/x/conversations"), "learned dirs join log roots")
    try? FileManager.default.removeItem(atPath: tmp)
}

/// 真实 SQLite（临时目录里的假会话库）：一个常开的写入连接，检查轮询能认出「变大」和「checkpoint 后从头覆盖、大小不变」两种写入，
/// 而只读连接（采集器的读法）不触发。
private func checkRealSQLiteWAL() {
    let fm = FileManager.default
    let home = NSTemporaryDirectory() + "tokei-wal-\(UUID().uuidString)"
    let dir = home + "/.gemini/antigravity/conversations"
    try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: home) }
    let dbPath = dir + "/conv.db"
    var db: OpaquePointer?
    guard sqlite3_open(dbPath, &db) == SQLITE_OK else { check(false, "open sqlite"); return }
    defer { sqlite3_close(db) }
    func exec(_ sql: String, _ conn: OpaquePointer? = nil) { sqlite3_exec(conn ?? db, sql, nil, nil, nil) }
    exec("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE t(x BLOB);")
    for _ in 0..<40 { exec("INSERT INTO t VALUES (randomblob(4000));") }

    let watcher = ActivityWatcher(home: home)
    var events: [ToolActivityEvent] = []
    watcher.onActivity = { events.append($0) }
    watcher.refresh(tools: [.antigravity])
    defer { watcher.stop() }
    spin(0.8)
    check(events.isEmpty, "existing wal is only a baseline (\(events.map(\.tool.id)))")

    exec("INSERT INTO t VALUES (randomblob(4000));")
    spin(2.6)
    check(events.contains { $0.tool == .antigravity }, "a growing session wal is noticed by polling")

    exec("PRAGMA wal_checkpoint(PASSIVE);")
    spin(2.6)
    events.removeAll()
    let before = ActivityWatcher.fileStamp(dbPath + "-wal")
    exec("INSERT INTO t VALUES (randomblob(100));")
    let after = ActivityWatcher.fileStamp(dbPath + "-wal")
    // 系统自带的 SQLite 默认带 journal_size_limit，这里会截短；没有上限的库（Antigravity 实测）则大小不变。两种都不是「变大」。
    check(before != nil && after != nil && after!.size <= before!.size,
          "after a checkpoint the next write does not grow the wal (size \(String(describing: before?.size)) -> \(String(describing: after?.size)))")
    spin(2.6)
    check(events.contains { $0.tool == .antigravity }, "a wal rewrite after checkpoint (no growth) is noticed (\(events.map(\.tool.id)))")

    events.removeAll()
    var reader: OpaquePointer?
    if sqlite3_open_v2("file:" + dbPath + "?mode=ro", &reader, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK {
        exec("SELECT count(*) FROM t;", reader)
        sqlite3_close(reader)
    }
    spin(2.6)
    check(events.isEmpty, "a read-only connection (how the collector reads) does not count (\(events.map(\.tool.id)))")
}

private func run() {
    checkAntigravityWrites()
    checkRealSQLiteWAL()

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
