import Foundation

private enum TestFailure: Error {
    case assertion(String)
}

@main
struct ToolActivityCheck {
    static func main() throws {
        try checkTracker()
        try checkStickiness()
        try checkLogLocations()
        try checkLatestModifications()
        try checkWindowChoice()
        try checkSettings()
        try checkDialChoice()
        print("tool activity checks passed")
    }

    private static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private static func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
    private static let all = Set(ActivityTool.allCases)

    // MARK: 追踪器

    private static func checkTracker() throws {
        var tracker = ToolActivityTracker()
        try expect(tracker.active(now: t0, hold: 180, enabled: all).isEmpty, "nothing is active at first")

        tracker.note(.claude, at: at(0))
        tracker.note(.codex, at: at(30))
        tracker.note(.claude, at: at(-10)) // 乱序到达的旧事件不能把时间拨回去
        try expect(tracker.lastActive[.claude] == at(0), "activity time never moves backwards")

        let events = tracker.active(now: at(40), hold: 180, enabled: all)
        try expect(events.map(\.tool) == [.codex, .claude], "most recent tool comes first")

        try expect(tracker.active(now: at(40), hold: 180, enabled: [.claude]).map(\.tool) == [.claude],
                   "tools switched off in settings never show")
        // hold 到点：Claude 在 t=0，hold=180 → t=180 时淘汰；Codex 在 t=30 → t=210
        try expect(tracker.active(now: at(179), hold: 180, enabled: all).count == 2, "still held just before the limit")
        try expect(tracker.active(now: at(180), hold: 180, enabled: all).map(\.tool) == [.codex],
                   "a tool drops out exactly when the hold time is up")
        try expect(tracker.active(now: at(211), hold: 180, enabled: all).isEmpty, "everything expires eventually")

        // 下一次显示会变的时刻：被 hold 淘汰，或当前显示的工具失去粘滞
        var shown = tracker
        _ = shown.ordered(now: at(40), hold: 180, enabled: all) // 显示 Codex（最近）
        try expect(shown.displayed == .codex, "the most recent tool is shown first")
        try expect(shown.nextChange(now: at(40), hold: 180, enabled: all) == at(75),
                   "next change is when Codex loses its stickiness (30 + 45)")
        try expect(shown.nextChange(now: at(100), hold: 180, enabled: all) == at(180),
                   "then when Claude is dropped (0 + 180)")
        try expect(shown.nextChange(now: at(300), hold: 180, enabled: all) == nil,
                   "no timer is needed once everything has expired")

        // 兜底：token 增量
        var totals = ToolActivityTracker()
        totals.observeTotal(.grok, total: 1000, at: at(0))
        try expect(totals.lastActive[.grok] == nil, "the first observation only sets a baseline")
        totals.observeTotal(.grok, total: 1000, at: at(30))
        try expect(totals.lastActive[.grok] == nil, "an unchanged total is not activity")
        totals.observeTotal(.grok, total: 1500, at: at(60))
        try expect(totals.lastActive[.grok] == at(60), "a larger total is activity")
        totals.observeTotal(.grok, total: 20, at: at(90)) // 跨天清零
        try expect(totals.lastActive[.grok] == at(60), "a reset total is not activity")
        totals.observeTotal(.grok, total: 40, at: at(120))
        try expect(totals.lastActive[.grok] == at(120), "growth after a reset counts again")
    }

    // MARK: 粘滞：两个工具交替写入时，菜单栏不能来回跳

    private static func checkStickiness() throws {
        var t = ToolActivityTracker()
        t.note(.claude, at: at(0))
        try expect(t.ordered(now: at(1), hold: 180, enabled: all).map(\.tool) == [.claude], "a lone tool is shown")

        // Codex 随后也有动静：Claude 仍在显示中，Codex 排在后面
        t.note(.codex, at: at(5))
        try expect(t.ordered(now: at(6), hold: 180, enabled: all).map(\.tool) == [.claude, .codex],
                   "a second tool does not take over while the current one was active within 45s")
        // Claude 又写了一次：显示不变
        t.note(.claude, at: at(10))
        try expect(t.ordered(now: at(11), hold: 180, enabled: all).first?.tool == .claude, "still Claude")
        // Claude 安静超过 45 秒、Codex 在写：让位
        t.note(.codex, at: at(60))
        let after = t.ordered(now: at(61), hold: 180, enabled: all)
        try expect(after.first?.tool == .codex && after.map(\.tool) == [.codex, .claude],
                   "once the current tool has been quiet for 45s the other one takes over, and the first is listed as 'also in use'")
        // 都在 hold 内，现在 Claude 写了一次：Codex 在 45 秒内还有活动，不换回来
        t.note(.claude, at: at(70))
        try expect(t.ordered(now: at(71), hold: 180, enabled: all).first?.tool == .codex, "no immediate flip back")
        // Antigravity 只有轮询信号（每 2 秒一次）：Claude 正在显示时它也要排进「同时在用」
        var agy = ToolActivityTracker()
        agy.note(.claude, at: at(0))
        _ = agy.ordered(now: at(1), hold: 180, enabled: all)
        for s in stride(from: 2, through: 20, by: 2) { agy.note(.antigravity, at: at(Double(s))) }
        try expect(agy.ordered(now: at(21), hold: 180, enabled: all).map(\.tool) == [.claude, .antigravity],
                   "Antigravity polling events show up as 'also in use' next to Claude")
        // 全部过期：清空显示状态
        try expect(t.ordered(now: at(1000), hold: 180, enabled: all).isEmpty && t.displayed == nil,
                   "when nothing is active the displayed tool is cleared")

        // 回放：两个工具每 4 秒交替写入 10 分钟（现实里的 Claude + Codex 并行）。
        // 「最近优先」的旧规则会切换 150 次；有粘滞时一次都不会切。
        var replay = ToolActivityTracker()
        var flips = 0
        var last: ActivityTool?
        for second in stride(from: 0, to: 600, by: 4) {
            let tool: ActivityTool = (second / 4) % 2 == 0 ? .claude : .codex
            replay.note(tool, at: at(TimeInterval(second)))
            if let first = replay.ordered(now: at(TimeInterval(second) + 0.5), hold: 180, enabled: all).first?.tool {
                if let last, last != first { flips += 1 }
                last = first
            }
        }
        try expect(flips == 0, "alternating writes every 4s never flip the display (flips: \(flips))")

        // 一个工具真的停了、只剩另一个在写：45 秒后切过去，且只切一次
        var handover = ToolActivityTracker()
        handover.note(.claude, at: at(0))
        _ = handover.ordered(now: at(0.5), hold: 180, enabled: all)
        var seen: [ActivityTool] = []
        for second in stride(from: 5, to: 120, by: 5) {
            handover.note(.codex, at: at(TimeInterval(second)))
            if let first = handover.ordered(now: at(TimeInterval(second) + 0.5), hold: 180, enabled: all).first?.tool,
               seen.last != first { seen.append(first) }
        }
        try expect(seen == [.claude, .codex], "Claude → Codex exactly once when only Codex keeps writing (\(seen))")
    }

    // MARK: 日志位置与归类

    private static func checkLogLocations() throws {
        let home = "/Users/x"
        let roots = ActivityLogLocations.roots(home: home, env: [:])
        try expect(roots.contains(.init(path: "/Users/x/.claude/projects", tool: .claude)), "claude root")
        try expect(roots.contains(.init(path: "/Users/x/.codex/sessions", tool: .codex)), "codex root")
        try expect(roots.contains(.init(path: "/Users/x/.kimi-code/sessions", tool: .kimicode)), "kimi default root")
        try expect(roots.contains(.init(path: "/Users/x/.kimi/sessions", tool: .kimicode)), "kimi legacy root")
        try expect(roots.contains(.init(path: "/Users/x/.grok/sessions", tool: .grok)), "grok root")
        try expect(roots.contains(.init(path: "/Users/x/.workbuddy/projects", tool: .workbuddy)), "workbuddy root")
        try expect(roots.contains(.init(path: "/Users/x/.workbuddy-ai/projects", tool: .workbuddy)), "workbuddy international root")
        // WorkBuddy：任意 jsonl（含子 Agent 日志）的写入算在用；别的文件不算
        try expect(ActivityLogLocations.isActivityFile("4e40fe5d.jsonl", tool: .workbuddy), "workbuddy jsonl is activity")
        try expect(!ActivityLogLocations.isActivityFile("session.lock", tool: .workbuddy), "a lock file is not activity")
        // 登记表：id 唯一、可以从 rawValue 找回来、WorkBuddy 没有额度所以按积分显示
        try expect(Set(ActivityTool.all.map(\.id)).count == ActivityTool.all.count, "tool ids are unique")
        try expect(Set(ActivityTool.all.map(\.defaultsKey)).count == ActivityTool.all.count, "defaults keys are unique")
        try expect(ActivityTool(rawValue: "workbuddy") == .workbuddy, "lookup by raw value")
        try expect(ActivityTool(rawValue: "nope") == nil, "unknown tool")
        try expect(ActivityTool.workbuddy.metric == .credits && ActivityTool.claude.metric == .quota, "metrics")
        try expect(ActivityTool.workbuddy.usageIDs == ["workbuddy", "workbuddy-ai"], "both WorkBuddy editions count")

        let overridden = ActivityLogLocations.roots(
            home: home, env: ["GROK_HOME": "~/grokhome", "KIMI_CODE_HOME": "/data/kimi"])
        try expect(overridden.contains(.init(path: "/Users/x/grokhome/sessions", tool: .grok)), "GROK_HOME is honoured")
        try expect(overridden.filter { $0.tool == .kimicode }.map(\.path) == ["/data/kimi/sessions"],
                   "an explicit Kimi dir replaces the defaults, like the collector")

        func tool(_ path: String) -> ActivityTool? { ActivityLogLocations.tool(forPath: path, roots: roots) }
        try expect(tool("/Users/x/.claude/projects/-Users-x-p/abc.jsonl") == .claude, "claude session log")
        try expect(tool("/Users/x/.claude/projects/-Users-x-p/memory/MEMORY.md") == nil, "not a session log")
        try expect(tool("/Users/x/.claude/projects-old/abc.jsonl") == nil, "a sibling dir with the same prefix is not inside the root")
        try expect(tool("/Users/x/.codex/sessions/2026/10/01/rollout-2026-10-01T11-27-22-abc.jsonl") == .codex, "codex rollout")
        try expect(tool("/Users/x/.codex/sessions/2026/10/01/notes.jsonl") == nil, "only rollout files count for Codex")
        try expect(tool("/Users/x/.kimi-code/sessions/a/b/agents/main/wire.jsonl") == .kimicode, "kimi wire log")
        try expect(tool("/Users/x/.kimi-code/sessions/a/b/state.json") == nil, "other kimi files are ignored")
        try expect(tool("/Users/x/.grok/sessions/%2Fp/01a/events.jsonl") == .grok, "grok events log")
        try expect(tool("/Users/x/.grok/sessions/%2Fp/01a/summary.json") == nil,
                   "grok rewrites summary.json in the background — not user activity")
        try expect(tool("/Users/x/.grok/sessions/%2Fp/01a/summary.json.lock") == nil, "lock files are ignored")
        try expect(tool("/Users/x/Documents/x.jsonl") == nil, "paths outside every root are ignored")
    }

    // MARK: 选哪个窗口

    /// 启动时恢复「刚刚在用谁」：各工具会话日志里最新文件的修改时间。
    private static func checkLatestModifications() throws {
        let fm = FileManager.default
        let home = NSTemporaryDirectory() + "tokei-seed-\(UUID().uuidString)"
        defer { try? fm.removeItem(atPath: home) }
        func write(_ path: String, modified: Date) throws {
            let full = home + path
            try fm.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: full, contents: Data("{}".utf8))
            try fm.setAttributes([.modificationDate: modified], ofItemAtPath: full)
        }
        let now = Date()
        try write("/.claude/projects/p1/old.jsonl", modified: now.addingTimeInterval(-3600))
        try write("/.claude/projects/p2/new.jsonl", modified: now.addingTimeInterval(-20))
        try write("/.claude/projects/p2/notes.txt", modified: now)               // 不是 jsonl：不算
        try write("/.codex/sessions/2026/10/01/rollout-a.jsonl", modified: now.addingTimeInterval(-500))
        try write("/.codex/sessions/2026/10/01/summary.json", modified: now)     // 不是 rollout：不算
        try write("/.grok/sessions/s1/summary.json", modified: now)              // Grok 只认 events.jsonl
        // Kimi 和 Grok 的目录不存在或没有有效文件：不出现在结果里

        let roots = ActivityLogLocations.roots(home: home, env: [:])
        let latest = ActivityLogLocations.latestModifications(roots: roots)
        try expect(latest[.claude].map { abs($0.timeIntervalSince(now.addingTimeInterval(-20))) < 1 } == true,
                   "claude: newest jsonl wins, non-jsonl ignored: \(String(describing: latest[.claude]))")
        try expect(latest[.codex].map { abs($0.timeIntervalSince(now.addingTimeInterval(-500))) < 1 } == true,
                   "codex: only rollout-*.jsonl counts")
        try expect(latest[.grok] == nil && latest[.kimicode] == nil, "tools without real session writes are absent")

        // 喂给追踪器：落在 hold 以内的算在用，更久的不算
        var tracker = ToolActivityTracker()
        for (tool, date) in latest { tracker.note(tool, at: date) }
        let active = tracker.ordered(now: now, hold: 180, enabled: Set(ActivityTool.allCases))
        try expect(active.map(\.tool) == [.claude], "within the hold window only claude is active at launch: \(active.map(\.tool))")
        let wide = tracker.ordered(now: now, hold: 600, enabled: Set(ActivityTool.allCases))
        try expect(Set(wide.map(\.tool)) == [.claude, .codex], "a longer hold also recovers codex")
    }

    private static func checkWindowChoice() throws {
        let windows: [(id: String, remaining: Double, stale: Bool)] = [
            ("5h", 49, false), ("week", 67, false), ("fable", 20, false),
        ]
        try expect(DynamicWindowChoice.tightest.pick(from: windows) == 2, "tightest picks the lowest remaining")
        try expect(DynamicWindowChoice.fiveHour.pick(from: windows) == 0, "fixed 5h")
        try expect(DynamicWindowChoice.week.pick(from: windows) == 1, "fixed week")

        let noWeek: [(id: String, remaining: Double, stale: Bool)] = [("5h", 49, false), ("sub", 40, false)]
        try expect(DynamicWindowChoice.week.pick(from: noWeek) == 1,
                   "a missing fixed window falls back to the tightest one")

        let someStale: [(id: String, remaining: Double, stale: Bool)] = [("5h", 10, true), ("week", 67, false)]
        try expect(DynamicWindowChoice.tightest.pick(from: someStale) == 1, "stale readings are skipped")
        try expect(DynamicWindowChoice.fiveHour.pick(from: someStale) == 1, "a stale fixed window falls back to a fresh one")
        let allStale: [(id: String, remaining: Double, stale: Bool)] = [("5h", 10, true), ("week", 67, true)]
        try expect(DynamicWindowChoice.tightest.pick(from: allStale) == 0, "all stale: still show something")
        try expect(DynamicWindowChoice.tightest.pick(from: []) == nil, "no windows, nothing to pick")
    }

    // MARK: 设置

    private static func checkSettings() throws {
        // 偏好设置域用临时目录里的绝对路径：写在这里而不是 ~/Library/Preferences，
        // 那边即使 removePersistentDomain 也会被系统留下一个空 .plist（每跑一次测试多一个）。
        let suiteDir = FileManager.default.temporaryDirectory.appendingPathComponent("tokei-defaults-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: suiteDir, withIntermediateDirectories: true)
        let suite = suiteDir.appendingPathComponent("defaults").path
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw TestFailure.assertion("could not create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: suiteDir) }

        let fresh = DynamicMenuBarSettings.load(from: defaults)
        try expect(fresh.enabled && fresh.hold == 180 && fresh.window == .tightest && fresh.tools == all,
                   "defaults: on, 3 minutes, tightest window, every tool")

        defaults.set(false, forKey: DynamicMenuBarSettings.enabledKey)
        defaults.set(600.0, forKey: DynamicMenuBarSettings.holdKey)
        defaults.set("week", forKey: DynamicMenuBarSettings.windowKey)
        defaults.set(false, forKey: ActivityTool.kimicode.defaultsKey)
        let changed = DynamicMenuBarSettings.load(from: defaults)
        try expect(!changed.enabled && changed.hold == 600 && changed.window == .week
                   && changed.tools == all.subtracting([.kimicode]), "stored settings are read back")

        defaults.set(42.0, forKey: DynamicMenuBarSettings.holdKey)
        defaults.set("bogus", forKey: DynamicMenuBarSettings.windowKey)
        let bad = DynamicMenuBarSettings.load(from: defaults)
        try expect(bad.hold == 180 && bad.window == .tightest, "unknown values fall back to the defaults")
    }

    // MARK: 打开面板时表盘停在谁

    private static func checkDialChoice() throws {
        var tracker = ToolActivityTracker()
        try expect(tracker.dialCandidates(now: t0, hold: 180).isEmpty, "nothing in use: no candidates (manual choice stays)")

        // 不在菜单栏参与名单里的工具也算：候选不按菜单栏设置过滤
        tracker.note(.antigravity, at: at(0))
        tracker.note(.codex, at: at(60))
        try expect(tracker.dialCandidates(now: at(90), hold: 180) == ["codex", "gemini"],
                   "most recent first; Antigravity maps to the gemini dial")
        try expect(tracker.dialCandidates(now: at(200), hold: 180) == ["codex"], "tools idle longer than hold drop out")

        // 菜单栏正显示的工具排第一，和菜单栏一致
        _ = tracker.ordered(now: at(10), hold: 180, enabled: [.antigravity])
        try expect(tracker.displayed == .antigravity, "menu bar shows Antigravity")
        try expect(tracker.dialCandidates(now: at(90), hold: 180) == ["gemini", "codex"],
                   "the tool the menu bar shows comes first")

        typealias Slot = ActivityDialChoice.Slot
        let dial = [Slot(id: "codex"), Slot(id: "gemini"), Slot(id: "cursor")]
        try expect(ActivityDialChoice.pick(candidates: [], in: dial) == nil, "no candidates: fall back to manual")
        try expect(ActivityDialChoice.pick(candidates: ["gemini", "codex"], in: dial) == "gemini", "first candidate on the dial")
        try expect(ActivityDialChoice.pick(candidates: ["workbuddy", "codex"], in: dial) == "codex",
                   "skip tools that are not on the dial")
        try expect(ActivityDialChoice.pick(candidates: ["grok"], in: dial) == nil, "nothing on the dial: fall back to manual")

        let accounts = [Slot(id: "claude#1", accountNumber: 1, accountLive: false),
                        Slot(id: "claude#2", accountNumber: 2, accountLive: true), Slot(id: "codex")]
        try expect(ActivityDialChoice.pick(candidates: ["claude"], in: accounts) == "claude#2",
                   "multi-account Claude lands on the signed-in account")
        let noneLive = [Slot(id: "claude#1", accountNumber: 1, accountLive: false),
                        Slot(id: "claude#2", accountNumber: 2, accountLive: false)]
        try expect(ActivityDialChoice.pick(candidates: ["claude"], in: noneLive) == "claude#1",
                   "no live account: the first account")
        try expect(ActivityDialChoice.pick(candidates: ["claude"], in: [Slot(id: "claude")]) == "claude", "single-account Claude")
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw TestFailure.assertion(message) }
    }
}
