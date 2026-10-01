import Foundation

// 「正在用哪个 AI 工具」的判断。只有 Foundation，不碰界面，所以能单独编译、单独测试。
//
// 两路信号，都落到同一个 `ToolActivityTracker` 上：
//   1. 会话日志有写入（文件系统事件，见 ActivityWatcher.swift）——约 1 秒内认出；
//   2. 完整扫描后今日 token 数增加（兜底，最多延迟一个刷新周期）。

/// 能触发菜单栏动态显示的工具：都有可读的额度窗口，也都有本地会话日志。
enum ActivityTool: String, CaseIterable, Identifiable {
    case claude, codex, kimicode, grok

    var id: String { rawValue }

    /// 额度窗口、卡片、用量汇总里用的工具 id（`QuotaDialBuilder` / `UsageSummaryBuilder`）。
    var usageID: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .kimicode: return "Kimi Code"
        case .grok: return "Grok"
        }
    }

    /// 设置里「参与的工具」开关的存储键。默认全部参与。
    var defaultsKey: String {
        switch self {
        case .claude: return "menuBarDynamicClaude"
        case .codex: return "menuBarDynamicCodex"
        case .kimicode: return "menuBarDynamicKimi"
        case .grok: return "menuBarDynamicGrok"
        }
    }
}

/// 一次「有动静」：哪个工具、什么时候。
struct ToolActivityEvent: Equatable {
    var tool: ActivityTool
    var at: Date
}

struct ToolActivityTracker {
    private(set) var lastActive: [ActivityTool: Date] = [:]
    private var lastTotals: [ActivityTool: Int] = [:]
    /// 菜单栏上当前显示的工具。切换有「粘滞」，见 `ordered`。
    private(set) var displayed: ActivityTool?

    /// 当前显示的工具只要这么久以内还有活动，就不让位给别的工具。
    ///
    /// 两个工具同时在用时，如果「最近一次有动静的优先」，显示会随每一次写入来回跳：
    /// 实测过去 45 分钟里 Claude 和 Codex 交替写入，菜单栏会切换 203 次（中位间隔 4 秒）；
    /// 加上 45 秒粘滞后只切 2 次。
    static let stickiness: TimeInterval = 45

    /// 记一次活动。时间只前进不倒退（文件事件和扫描结果可能乱序到达）。
    mutating func note(_ tool: ActivityTool, at date: Date) {
        if let existing = lastActive[tool], existing >= date { return }
        lastActive[tool] = date
    }

    /// 兜底信号：喂入某工具今日 token 总数。
    /// 第一次只建基线；比上次多了才算活动；变少（跨天清零）只重置基线，不算活动。
    mutating func observeTotal(_ tool: ActivityTool, total: Int, at date: Date) {
        defer { lastTotals[tool] = total }
        guard let previous = lastTotals[tool] else { return }
        if total > previous { note(tool, at: date) }
    }

    /// 在 `hold` 秒内有过动静的工具，最近的在前。（不含粘滞，只是事实。）
    func active(now: Date, hold: TimeInterval, enabled: Set<ActivityTool>) -> [ToolActivityEvent] {
        lastActive
            .filter { enabled.contains($0.key) && now.timeIntervalSince($0.value) < hold }
            .map { ToolActivityEvent(tool: $0.key, at: $0.value) }
            .sorted { $0.at > $1.at }
    }

    /// 菜单栏该显示谁：当前显示的工具在 `stickiness` 内还有活动就保持，否则换成最近活动的。
    /// 返回值第一项是要显示的工具，其余是同时在用的别的工具（最近的在前）；没有在用的返回空。
    mutating func ordered(now: Date, hold: TimeInterval, enabled: Set<ActivityTool>) -> [ToolActivityEvent] {
        var events = active(now: now, hold: hold, enabled: enabled)
        guard !events.isEmpty else {
            displayed = nil
            return []
        }
        let keepCurrent = displayed.flatMap { current in
            events.first { $0.tool == current }.map { now.timeIntervalSince($0.at) < Self.stickiness }
        } ?? false
        if !keepCurrent { displayed = events[0].tool }
        if let primary = displayed, let index = events.firstIndex(where: { $0.tool == primary }), index > 0 {
            events.insert(events.remove(at: index), at: 0)
        }
        return events
    }

    /// 下一次显示内容会自己变化的时刻：有工具被 hold 淘汰，或当前显示的工具失去粘滞。
    /// 没有任何要变的东西时返回 nil（此时不必留定时器）。
    func nextChange(now: Date, hold: TimeInterval, enabled: Set<ActivityTool>) -> Date? {
        var candidates: [Date] = active(now: now, hold: hold, enabled: enabled).map { $0.at.addingTimeInterval(hold) }
        if let displayed, let last = lastActive[displayed] {
            candidates.append(last.addingTimeInterval(Self.stickiness))
        }
        return candidates.filter { $0 > now }.min()
    }
}

// MARK: - 会话日志位置

/// 各工具把会话写在哪里，以及哪些文件的写入代表「用户正在用」。
/// 路径与 usage.30s.py 的采集器一致（含它认的环境变量）。
enum ActivityLogLocations {
    struct Root: Equatable {
        var path: String
        var tool: ActivityTool
    }

    static func roots(home: String, env: [String: String] = ProcessInfo.processInfo.environment) -> [Root] {
        var roots: [Root] = [
            .init(path: home + "/.claude/projects", tool: .claude),
            .init(path: home + "/.codex/sessions", tool: .codex),
        ]
        let kimiBases: [String]
        if let configured = env["TOKEI_KIMI_DIR"] ?? env["KIMI_CODE_HOME"] ?? env["KIMI_SHARE_DIR"], !configured.isEmpty {
            kimiBases = [expand(configured, home: home)]
        } else {
            kimiBases = [home + "/.kimi-code", home + "/.kimi"]
        }
        roots += kimiBases.map { .init(path: $0 + "/sessions", tool: .kimicode) }
        let grokHome = env["GROK_HOME"].flatMap { $0.isEmpty ? nil : expand($0, home: home) } ?? home + "/.grok"
        roots.append(.init(path: grokHome + "/sessions", tool: .grok))
        return roots
    }

    /// 这条路径的写入算不算该工具的「活动」。
    /// 只认真正随对话增长的文件：Claude / Codex 的 jsonl、Kimi 的 wire.jsonl、Grok 的 events.jsonl。
    /// Grok 的 summary.json、*.lock 之类会被它自己在后台改写，不能当作用户在用。
    static func tool(forPath path: String, roots: [Root]) -> ActivityTool? {
        guard let root = roots.first(where: { path == $0.path || path.hasPrefix($0.path + "/") }) else { return nil }
        return isActivityFile((path as NSString).lastPathComponent, tool: root.tool) ? root.tool : nil
    }

    /// 文件名是不是该工具里「随对话增长」的那种文件。
    static func isActivityFile(_ name: String, tool: ActivityTool) -> Bool {
        switch tool {
        case .claude: return name.hasSuffix(".jsonl")
        case .codex: return name.hasPrefix("rollout-") && name.hasSuffix(".jsonl")
        case .kimicode: return name == "wire.jsonl"
        case .grok: return name == "events.jsonl"
        }
    }

    /// 各工具会话日志里**最近一次写入**的时间。启动时用它恢复「刚刚在用谁」：
    /// 日志文件增长才算在用，所以最新的修改时间落在「停手多久后恢复」以内，就当它正在用。
    /// 只能还原「在不在用、最近用的是谁」，还原不了同时在用时各自写入的先后细节。
    /// 要遍历目录，别放在主线程上调。
    static func latestModifications(roots: [Root], fileManager: FileManager = .default) -> [ActivityTool: Date] {
        var latest: [ActivityTool: Date] = [:]
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        for root in roots {
            guard let enumerator = fileManager.enumerator(
                at: URL(fileURLWithPath: root.path), includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]) else { continue }
            for case let file as URL in enumerator {
                // 只按文件名判断：枚举出来的路径可能是 /private/var 开头的真实路径，和 root.path 前缀对不上。
                guard isActivityFile(file.lastPathComponent, tool: root.tool),
                      let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                      let date = values.contentModificationDate else { continue }
                if date > (latest[root.tool] ?? .distantPast) { latest[root.tool] = date }
            }
        }
        return latest
    }

    private static func expand(_ path: String, home: String) -> String {
        path.hasPrefix("~") ? home + path.dropFirst() : path
    }
}

// MARK: - 显示哪个窗口

enum DynamicWindowChoice: String, CaseIterable, Identifiable {
    /// 剩余最少的那个窗口（默认）
    case tightest
    case fiveHour
    case week

    var id: String { rawValue }

    /// 在若干窗口里选一个来显示。
    /// - Parameter windows: `(窗口 id, 剩余 %, 读数是否过期)`，id 约定：5h / week / fable / sub / cycle…
    /// - Returns: 被选中窗口的下标；没有窗口时 nil。
    /// 规则：新鲜读数优先；全都过期时退回第一个。指定窗口缺失时退回「最紧张的」。
    func pick(from windows: [(id: String, remaining: Double, stale: Bool)]) -> Int? {
        guard !windows.isEmpty else { return nil }
        let fresh = windows.indices.filter { !windows[$0].stale }
        guard !fresh.isEmpty else { return 0 }
        switch self {
        case .fiveHour:
            if let i = fresh.first(where: { windows[$0].id == "5h" }) { return i }
        case .week:
            if let i = fresh.first(where: { windows[$0].id == "week" }) { return i }
        case .tightest:
            break
        }
        return fresh.min { windows[$0].remaining < windows[$1].remaining }
    }
}

/// 设置里和动态显示有关的几项。读 UserDefaults，没写过就用默认值。
struct DynamicMenuBarSettings: Equatable {
    var enabled = true
    var hold: TimeInterval = 180
    var window: DynamicWindowChoice = .tightest
    var tools: Set<ActivityTool> = Set(ActivityTool.allCases)

    static let enabledKey = "menuBarDynamic"
    static let holdKey = "menuBarDynamicHold"
    static let windowKey = "menuBarDynamicWindow"
    static let holdChoices: [TimeInterval] = [60, 180, 600]

    static func load(from defaults: UserDefaults = .standard) -> DynamicMenuBarSettings {
        var s = DynamicMenuBarSettings()
        if let on = defaults.object(forKey: enabledKey) as? Bool { s.enabled = on }
        let hold = defaults.double(forKey: holdKey)
        if holdChoices.contains(hold) { s.hold = hold }
        if let raw = defaults.string(forKey: windowKey), let w = DynamicWindowChoice(rawValue: raw) { s.window = w }
        s.tools = Set(ActivityTool.allCases.filter {
            (defaults.object(forKey: $0.defaultsKey) as? Bool) ?? true
        })
        return s
    }
}
