import Foundation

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

private func run() {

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
