import Foundation

// 「正在用哪个 AI 工具」的判断。只有 Foundation，不碰界面，所以能单独编译、单独测试。
//
// 两路信号，都落到同一个 `ToolActivityTracker` 上：
//   1. 会话日志有写入（文件系统事件，见 ActivityWatcher.swift）——约 1 秒内认出；
//   2. 完整扫描后今日 token 数增加（兜底，最多延迟一个刷新周期）。

/// 能触发菜单栏动态显示的工具。**登记表**：以后接一个新应用，只需要在 `ActivityTool.all` 里加一条，
/// 再把图标 png 放进 Resources/icons；监听、显示、设置里的开关、悬停卡片都会自己跟上，不用再改别处。
///
/// 一条要说清楚这几件事：
///   · 叫什么、图标是哪张图、环的颜色（`name` / `shortName` / `icon` / `tint`）；
///   · 菜单栏上的单色图形（`mark`）、悬停面板里用哪个 App 的图标（`app`）；
///   · 会话日志在哪个目录、哪些文件的写入算「在用」（`logRoots` / `isActivityFile`，要和采集器认的一致）；
///   · 环里放什么：有额度窗口的画「剩余 %」（`.quota`）；没有额度的（如 WorkBuddy）只画图标，
///     数字写今日积分（`.credits`）。
struct ActivityTool: Hashable, Identifiable {
    /// 登记表里的稳定标识，也是 UserDefaults 之外的各处存储键的来源，一旦发布就别改。
    let id: String
    /// 额度窗口、卡片、用量汇总里用的工具 id（`QuotaDialBuilder` / `UsageSummaryBuilder`）。
    /// 一个工具可以对应多个统计来源（WorkBuddy 国际版是另一个 id，数字按和算）。
    let usageIDs: [String]
    let name: String
    /// 设置页胶囊上的短名。
    let shortName: String
    /// 设置里「参与的工具」开关的存储键。默认全部参与。
    let defaultsKey: String
    let icon: Icon
    /// 菜单栏细环中央的单色图形（Resources/icons 里的 png，只用它的透明度，绘制时按菜单栏深浅上色）。
    let mark: String
    /// 悬停面板标题行用的 App 图标；本机没装这个 App 时退回 `icon` 那张彩色图。
    let app: AppIcon?
    let tint: RGB
    let metric: Metric
    let quotaPage: QuotaPage
    let logRoots: (_ home: String, _ env: [String: String]) -> [String]
    let isActivityFile: (_ fileName: String) -> Bool
    /// 完整扫描后「今日 token 增加」是否也算在用。Antigravity 的用量挂在 Gemini CLI 的 token 名下，
    /// 用 Gemini CLI 不该把菜单栏切到 Antigravity，所以它只认会话库写入。
    var usesTokenFallback = true
    /// 会话存在 SQLite 的 WAL 里（.db-wal）：文件事件不可靠（写入走内存映射时系统不报），所以定时 stat，
    /// 并且只认真正的写入（见 `WALWriteFilter`），打开连接、checkpoint 截断都不算。
    var walWrites = false

    /// 菜单栏环中央的图标怎么画（具体绘制在 MenuBarDynamic.swift 的 ToolIcons 里）。
    enum Icon: Hashable {
        /// 彩色 png；空闲静音时去色。
        case color(String)
        /// 纯色形状的 png（只有一种颜色）；空闲静音时当蒙版染成跟随菜单栏深浅的颜色，不去色（去色后浅灰在亮色菜单栏上看不见）。
        case shape(String)
        /// 单色蒙版，始终按菜单栏深浅染色。
        case mask(String)
        /// Kimi：蓝点保留原色，K 跟随菜单栏深浅。
        case kimi
    }

    /// 去哪里取真实的 App 图标。
    struct AppIcon: Hashable {
        /// 按顺序找，第一个装了的算数。
        var bundleIDs: [String]
        /// App 包里的图标文件（相对 App 包根目录）。系统给的图标不对时才写：
        /// Codex 的 App 叫 ChatGPT，系统图标是 ChatGPT 标志，云朵图标在包里的 app.icns。
        var file: String? = nil
    }

    /// 环里放什么。
    enum Metric: Hashable {
        /// 有额度窗口：画剩余 %，数字写剩余 %。
        case quota
        /// 没有额度上限：不画弧，数字写今日积分。
        case credits
        /// 额度要主动连接账号才有（豆包工作）：连上了画剩余 %，没连只画图标、数字写今日新建会话数。
        case optionalQuota
    }

    /// 这个工具在额度页里出现几块（工具 id 要和采集器的 _QUOTA_TREND_TOOLS / _QUOTA_TOOLS 一致）。
    enum QuotaPage: Hashable {
        /// 周额度卡片、额度轨迹、用量趋势都有（有额度窗口）。
        case full
        /// 只出现在「用量趋势」（每天真实 token）：没有额度上限，没有周期，也不会出「缺周额度」的提示。
        case trendOnly
        /// 额度页里不出现。
        case none
    }

    struct RGB: Hashable {
        var r: Double, g: Double, b: Double
    }

    // 按身份比较：闭包不能比较。
    static func == (a: ActivityTool, b: ActivityTool) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    // MARK: 兼容旧用法（原来是 String 枚举）

    var rawValue: String { id }
    var usageID: String { usageIDs[0] }
    var displayName: String { name }

    static var allCases: [ActivityTool] { all }

    private static func registeredRGB(_ id: String) -> RGB {
        let c = ToolRegistry.rgb(for: id) ?? .init(r: 0.65, g: 0.68, b: 0.75)
        return .init(r: c.r, g: c.g, b: c.b)
    }

    // MARK: 登记表

    static let claude = ActivityTool(
        id: "claude", usageIDs: ["claude"], name: "Claude Code", shortName: "Claude",
        defaultsKey: "menuBarDynamicClaude", icon: .shape("claude-color"), mark: "claude-color",
        app: .init(bundleIDs: ["com.anthropic.claudefordesktop"]),
        tint: registeredRGB("claude"), metric: .quota, quotaPage: .full,
        logRoots: { home, _ in [home + "/.claude/projects"] },
        isActivityFile: { $0.hasSuffix(".jsonl") })

    static let codex = ActivityTool(
        id: "codex", usageIDs: ["codex"], name: "Codex", shortName: "Codex",
        defaultsKey: "menuBarDynamicCodex", icon: .color("codex-color"), mark: "codex-mono",
        app: .init(bundleIDs: ["com.openai.codex"], file: "Contents/Resources/app.icns"),
        tint: registeredRGB("codex"), metric: .quota, quotaPage: .full,
        logRoots: { home, _ in [home + "/.codex/sessions"] },
        isActivityFile: { $0.hasPrefix("rollout-") && $0.hasSuffix(".jsonl") })

    static let kimicode = ActivityTool(
        id: "kimicode", usageIDs: ["kimicode"], name: "Kimi Code", shortName: "Kimi",
        defaultsKey: "menuBarDynamicKimi", icon: .kimi, mark: "kimi-mono",
        app: .init(bundleIDs: ["com.moonshot.kimichat"]),
        tint: registeredRGB("kimicode"), metric: .quota, quotaPage: .none,
        logRoots: { home, env in
            if let configured = env["TOKEI_KIMI_DIR"] ?? env["KIMI_CODE_HOME"] ?? env["KIMI_SHARE_DIR"], !configured.isEmpty {
                return [ActivityLogLocations.expand(configured, home: home) + "/sessions"]
            }
            return [home + "/.kimi-code/sessions", home + "/.kimi/sessions"]
        },
        isActivityFile: { $0 == "wire.jsonl" })

    static let grok = ActivityTool(
        id: "grok", usageIDs: ["grok"], name: "Grok", shortName: "Grok",
        defaultsKey: "menuBarDynamicGrok", icon: .mask("grok"), mark: "grok",
        app: .init(bundleIDs: ["com.grokapp.desktop"]),
        tint: registeredRGB("grok"), metric: .quota, quotaPage: .full,
        logRoots: { home, env in
            let grokHome = env["GROK_HOME"].flatMap { $0.isEmpty ? nil : ActivityLogLocations.expand($0, home: home) }
                ?? home + "/.grok"
            return [grokHome + "/sessions"]
        },
        // Grok 的 summary.json、*.lock 之类会被它自己在后台改写，不能当作用户在用。
        isActivityFile: { $0 == "events.jsonl" })

    /// WorkBuddy（含国际版 WorkBuddy AI）：没有额度上限，只有积分和 token。
    /// 会话日志和采集器读的是同一批 ~/.workbuddy/projects/**/*.jsonl（含子 Agent 的日志）。
    static let workbuddy = ActivityTool(
        id: "workbuddy", usageIDs: ["workbuddy", "workbuddy-ai"], name: "WorkBuddy", shortName: "WorkBuddy",
        defaultsKey: "menuBarDynamicWorkBuddy", icon: .color("workbuddy"), mark: "workbuddy-mono",
        app: .init(bundleIDs: ["com.tencent.workbuddy.mac", "com.workbuddy.workbuddy-ai"]),
        tint: registeredRGB("workbuddy"), metric: .credits, quotaPage: .trendOnly,
        logRoots: { home, _ in [home + "/.workbuddy/projects", home + "/.workbuddy-ai/projects"] },
        isActivityFile: { $0.hasSuffix(".jsonl") })

    /// 豆包工作：会话元数据存在 Application Support/DoubaoWork 的 IndexedDB（LevelDB）里，
    /// 有写入时先写 .log，所以只认 .log 文件的写入；额度要连接豆包账号，没连时只画图标。
    static let doubaowork = ActivityTool(
        id: "doubaowork", usageIDs: ["doubaowork"], name: "Doubao Work", shortName: "Doubao",
        defaultsKey: "menuBarDynamicDoubaoWork", icon: .color("doubaowork"), mark: "doubaowork-mono",
        app: .init(bundleIDs: ["com.work.pc.doubao"]),
        tint: registeredRGB("doubaowork"), metric: .optionalQuota, quotaPage: .none,
        logRoots: { home, _ in
            let root = home + "/Library/Application Support/DoubaoWork"
            // 新版把数据放在 `Profile 1/` 等目录里（`Default/` 自 9 月起不再写入），采集器也是按 `Profile *` 找的。
            let profiles = ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [])
                .filter { $0.hasPrefix("Profile ") }.sorted().prefix(16)
            return [root + "/IndexedDB", root + "/Default/IndexedDB"] + profiles.map { root + "/" + $0 + "/IndexedDB" }
        },
        isActivityFile: { $0.hasSuffix(".log") })

    /// Antigravity（agy 命令行 / 桌面版）：会话存在 ~/.gemini/antigravity*/conversations/<uuid>.db（SQLite，WAL 模式，
    /// 对话时 .db-wal 持续写入）。用量和额度挂在采集器的「gemini」名下（Gemini CLI 与 Antigravity 同一张卡）。
    static let antigravity = ActivityTool(
        id: "antigravity", usageIDs: ["gemini"], name: "Antigravity", shortName: "Antigravity",
        defaultsKey: "menuBarDynamicAntigravity", icon: .color("antigravity-color"), mark: "antigravity-mono",
        app: .init(bundleIDs: ["com.google.antigravity"]),
        tint: registeredRGB("antigravity"), metric: .quota, quotaPage: .none,
        logRoots: { home, env in
            var roots = [home + "/.gemini/antigravity-cli/conversations",
                         home + "/.gemini/antigravity/conversations",
                         home + "/.gemini/antigravity-ide/conversations"]
            // T3 Code 等界面用 `agy acp --gemini-dir <目录>` 启动：会话在 ~/.t3/userdata/providers/antigravity/<配置哈希>/antigravity-acp/conversations。
            let t3 = home + "/.t3/userdata/providers/antigravity"
            for hash in ((try? FileManager.default.contentsOfDirectory(atPath: t3)) ?? []).sorted() {
                roots.append(t3 + "/" + hash + "/antigravity-acp/conversations")
            }
            // 采集器从运行中的 agy 命令行（--gemini-dir）学到的目录，记在 ~/.tokei/antigravity_dirs.json。
            roots.append(contentsOf: ActivityLogLocations.learnedAntigravityDirs(home: home))
            if let configured = env["TOKEI_ANTIGRAVITY_DIR"], !configured.isEmpty {
                roots.append(ActivityLogLocations.expand(configured, home: home))
            }
            var seen = Set<String>()
            return roots.filter { seen.insert($0).inserted }
        },
        isActivityFile: { $0.hasSuffix(".db-wal") },
        usesTokenFallback: false, walWrites: true)

    /// 登记顺序 = 设置里胶囊的顺序。
    static let all: [ActivityTool] = [.claude, .codex, .kimicode, .grok, .antigravity, .workbuddy, .doubaowork]

    /// 额度页里「用量趋势」出现的工具，顺序 = 统计列和图例的顺序。
    static var trendTools: [ActivityTool] { all.filter { $0.quotaPage != .none } }
    /// 额度页里有周额度卡片的工具。
    static var cycleTools: [ActivityTool] { all.filter { $0.quotaPage == .full } }
}

extension ActivityTool {
    /// 兼容旧用法 `ActivityTool(rawValue:)`；放在扩展里，免得挤掉自动生成的成员初始化函数。
    init?(rawValue: String) {
        guard let hit = Self.all.first(where: { $0.id == rawValue }) else { return nil }
        self = hit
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

    /// 打开面板时表盘该优先停在谁（统计 id，如 claude / codex / gemini）：`hold` 内在用的全部工具，
    /// 不管菜单栏「参与的工具」勾没勾；菜单栏正显示的那个排第一，其余最近的在前。没有在用的返回空。
    func dialCandidates(now: Date, hold: TimeInterval) -> [String] {
        var events = active(now: now, hold: hold, enabled: Set(ActivityTool.all))
        if let shown = displayed, let index = events.firstIndex(where: { $0.tool == shown }), index > 0 {
            events.insert(events.remove(at: index), at: 0)
        }
        return events.flatMap(\.tool.usageIDs)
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

/// 一个文件此刻的大小和修改时间（`stat` 的结果）。
struct FileStamp: Equatable {
    var size: UInt64
    var modified: TimeInterval
}

/// 「SQLite 的 WAL 真被写了」的判定（Antigravity 的 .db-wal）。纯逻辑，文件状态由调用方注入，方便测试。
///
/// 为什么不能只看「变大」：SQLite 做完 checkpoint 后，下一次写入会从 WAL **开头覆盖**，文件大小不变
/// （实测 Antigravity 桌面版写一个 33MB 的 WAL，半分钟里大小纹丝不动、修改时间一直在走）；
/// 设了 journal_size_limit 的库，这次写入还会先把 WAL 截短到上限再写，大小反而变小。
/// 只读连接（Tokei 采集器用 `mode=ro` 读库）不会写 WAL，所以「非空且大小或修改时间变了」就是写入方在写。
///  · 第一次见到某个文件只记基线、不算活动（刚新建且非空的除外）；
///  · 大小为 0 不算（新开连接建出的空 WAL、TRUNCATE 方式 checkpoint 清空）；
///  · 非空，且大小变了或修改时间前进了，才算写入。
/// 同一批里有几个库同时在写**不**丢弃：桌面版派子 Agent 时本来就会同时写好几个会话库。
struct WALWriteFilter {
    private var stamps: [String: FileStamp] = [:]

    /// - Parameter files: 本批候选 `(路径, 是否新建)`。返回真被写了的路径。
    mutating func accept(_ files: [(path: String, created: Bool)], stampOf: (String) -> FileStamp?) -> [String] {
        guard !files.isEmpty else { return [] }
        var written: [String] = []
        var seen = Set<String>()
        for file in files where seen.insert(file.path).inserted {
            guard let stamp = stampOf(file.path) else { stamps[file.path] = nil; continue }
            let previous = stamps[file.path]
            stamps[file.path] = stamp
            if Self.isWrite(from: previous, to: stamp, created: file.created) { written.append(file.path) }
        }
        if stamps.count > 2048 { stamps = stamps.filter { seen.contains($0.key) } }
        return written
    }

    static func isWrite(from previous: FileStamp?, to now: FileStamp, created: Bool) -> Bool {
        guard now.size > 0 else { return false }
        guard let previous else { return created }
        return now.size != previous.size || now.modified > previous.modified
    }
}

// MARK: - 会话日志位置

/// 各工具把会话写在哪里，以及哪些文件的写入代表「用户正在用」。
/// 路径与采集器（collector/tools/）一致（含它认的环境变量）。
enum ActivityLogLocations {
    struct Root: Equatable {
        var path: String
        var tool: ActivityTool
    }

    static func roots(home: String, env: [String: String] = ProcessInfo.processInfo.environment) -> [Root] {
        ActivityTool.all.flatMap { tool in
            tool.logRoots(home, env).map { Root(path: $0, tool: tool) }
        }
    }

    /// 判断路径是否严格位于 `rootPath` 目录内（避免 `/a/b-old` 误命中 `/a/b`）。
    static func hasRootPrefix(_ path: String, rootPath: String) -> Bool {
        guard path.hasPrefix(rootPath) else { return false }
        if path.count == rootPath.count { return true }
        let boundary = path.index(path.startIndex, offsetBy: rootPath.count)
        return path[boundary] == "/"
    }

    /// 这条路径的写入算不算该工具的「活动」。
    /// 只认真正随对话增长的文件：Claude / Codex 的 jsonl、Kimi 的 wire.jsonl、Grok 的 events.jsonl。
    /// Grok 的 summary.json、*.lock 之类会被它自己在后台改写，不能当作用户在用。
    static func tool(forPath path: String, roots: [Root]) -> ActivityTool? {
        guard let root = roots.first(where: { hasRootPrefix(path, rootPath: $0.path) }) else { return nil }
        return isActivityFile((path as NSString).lastPathComponent, tool: root.tool) ? root.tool : nil
    }

    /// 文件名是不是该工具里「随对话增长」的那种文件（规则写在各工具的登记项里）。
    static func isActivityFile(_ name: String, tool: ActivityTool) -> Bool {
        tool.isActivityFile(name)
    }

    /// 各工具会话日志里**最近一次写入**的时间。启动时用它恢复「刚刚在用谁」：
    /// 日志文件增长才算在用，所以最新的修改时间落在「停手多久后恢复」以内，就当它正在用。
    /// 只能还原「在不在用、最近用的是谁」，还原不了同时在用时各自写入的先后细节。
    /// 要遍历目录，别放在主线程上调。
    static func latestModifications(roots: [Root], fileManager: FileManager = .default) -> [ActivityTool: Date] {
        var latest: [ActivityTool: Date] = [:]
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey, .fileSizeKey]
        for root in roots {
            guard let enumerator = fileManager.enumerator(
                at: URL(fileURLWithPath: root.path), includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]) else { continue }
            for case let file as URL in enumerator {
                // 只按文件名判断：枚举出来的路径可能是 /private/var 开头的真实路径，和 root.path 前缀对不上。
                guard isActivityFile(file.lastPathComponent, tool: root.tool),
                      let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                      let date = values.contentModificationDate else { continue }
                if root.tool.walWrites, (values.fileSize ?? 0) <= 0 { continue }
                if date > (latest[root.tool] ?? .distantPast) { latest[root.tool] = date }
            }
        }
        return latest
    }

    /// 采集器写的 `~/.tokei/antigravity_dirs.json`：`{"dirs": ["/abs/conversations", …], "updated": 秒}`。
    /// 读不到或格式不对就当没有；只收绝对路径。
    static func learnedAntigravityDirs(home: String) -> [String] {
        let url = URL(fileURLWithPath: home + "/.tokei/antigravity_dirs.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dirs = object["dirs"] as? [String] else { return [] }
        return dirs.filter { $0.hasPrefix("/") }.prefix(64).map { $0 }
    }

    fileprivate static func expand(_ path: String, home: String) -> String {
        path.hasPrefix("~") ? home + path.dropFirst() : path
    }
}

// MARK: - 打开面板时表盘停在谁

/// 打开面板时，表盘自动停在正在用的工具上（只这一次，不改手动选的偏好）。
enum ActivityDialChoice {
    /// 表盘上的一块：多账号的 Claude 是 `claude#1`、`claude#2`。
    struct Slot: Equatable {
        var id: String
        var accountNumber: Int? = nil
        var accountLive: Bool? = nil
    }

    /// 按候选顺序取第一个在表盘上的；Claude 多账号时落在当前登录的账号上。都不在表盘上返回 nil（用手动选的）。
    static func pick(candidates: [String], in slots: [Slot]) -> String? {
        for id in candidates {
            if slots.contains(where: { $0.id == id }) { return id }
            let accounts = slots.filter { $0.accountNumber != nil && $0.id.hasPrefix(id + "#") }
            if let hit = accounts.first(where: { $0.accountLive == true }) ?? accounts.first { return hit.id }
        }
        return nil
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
            if let i = fresh.first(where: { windows[$0].id == "5h" || windows[$0].id.hasSuffix("-5h") }) { return i }
        case .week:
            if let i = fresh.first(where: {
                windows[$0].id == "week" || windows[$0].id.hasSuffix("-weekly")
                    || windows[$0].id == "sub" || windows[$0].id == "cycle"
            }) { return i }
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
