import AppKit
import Foundation

// 菜单栏额度来源的检查：来源顺序与存盘键、默认开关、读数换算、过期与重置、疏密档位、同族配色、空闲时画什么。

private struct Mismatch: Error { let text: String }

private func require(_ ok: @autoclosure () -> Bool, _ text: String) throws {
    if !ok() { throw Mismatch(text: text) }
}

/// 替身采集入口：这里的检查只算模型，一旦碰到真实采集脚本就直接崩掉。
enum UsageFeedLoader {
    static func runScriptRaw(args scriptArgs: [String], timeout limit: Double) -> (stdout: String, exitCode: Int32, timedOut: Bool) {
        fatalError("Collector must stay untouched during menu bar model checks")
    }
}

/// 全部来源对应的存盘键；测试里临时改开关后要还原。
private var allSourceKeys: [String] { MenuBarQuotaSource.allCases.map(\.defaultsKey) }

private func withCleanSwitches(setAll: Bool? = nil, _ body: () throws -> Void) rethrows {
    let store = UserDefaults.standard
    allSourceKeys.forEach { store.removeObject(forKey: $0) }
    defer { allSourceKeys.forEach { store.removeObject(forKey: $0) } }
    if let setAll { allSourceKeys.forEach { store.set(setAll, forKey: $0) } }
    try body()
}

private func fixtureUsage() throws -> UsageSnapshot {
    do { return try JSONDecoder().decode(UsageSnapshot.self, from: Data(fixtureJSON.utf8)) }
    catch { throw Mismatch(text: "fixture decode failed: \(error)") }
}

private func metric(_ source: MenuBarQuotaSource, _ remaining: Double) -> MenuBarMetric {
    MenuBarMetric(kind: .quota(source), value: String(Int(remaining)), remaining: remaining)
}

@main struct MenuBarQuotaSourceCheck {
    static func main() throws -> Void {
        // 断言写的是中文文案，所以钉死语言，免得换一台系统语言不同的机器就变。
        _ = NSApplication.shared
        Lingo.forcedLanguage = .zh

        let suites: [(String, () throws -> Void)] = [
            ("来源顺序与标签", identity),
            ("默认开关", defaults),
            ("没改过设置时与改动前一致", unchangedForDefaultUsers),
            ("读数与剩余换算", readings),
            ("能否画出", renderability),
            ("疏密档位", density),
            ("同族配色", colors),
            ("空闲时的绘制计划", idlePlan),
            ("百分比取整", percentRounding),
        ]
        for (name, body) in suites {
            do { try body() } catch { throw Mismatch(text: "[\(name)] \(error)") }
        }
        print("menu bar quota source checks passed")  // 全部套件通过
    }

    private static func percentRounding() throws {
        func shown(_ used: Double) -> String { MenuBarPercent.text(100 - used) }
        try require(shown(100.4) == "0", "已用 100.4 应显示 0，实际 \(shown(100.4))")
        try require(shown(103) == "0", "已用 103 应显示 0")
        try require(shown(-3) == "100", "已用为负数应封顶 100")
        // 49.5 已用 → 剩 50.5 → 51；数据层文字与菜单栏文字两条路必须一致。
        try require(shown(49.5) == "\(MenuBarPercent.int(100 - 49.5))", "文字路径与整数路径不一致")
        try require(shown(49.5) == "51", "50.5 应四舍五入成 51")
    }

    private static func identity() throws {
        let all = MenuBarQuotaSource.allCases
        let order = all.map(\.rawValue)
        try require(order == ["claude5h", "claudeWeek", "claudeFable", "codex5h", "codexWeek", "kimi5h",
                              "kimiSubscription", "grok", "antigravityGemini5h", "antigravityGeminiWeek",
                              "antigravityClaudeGPT5h", "antigravityClaudeGPTWeek", "antigravityArgonWeek"],
                    "来源顺序变了：\(order)")

        // 这两个键早已发布，存的就是这两个窗口的开关；改名会抹掉老用户的选择，所以钉死。
        try require(MenuBarQuotaSource.claude5h.defaultsKey == "menuBarQuotaClaude", "claude5h 必须沿用已发布的键")
        try require(MenuBarQuotaSource.codexWeek.defaultsKey == "menuBarQuotaCodex", "codexWeek 必须沿用已发布的键")
        try require(MenuBarQuotaSource.codex5h.defaultsKey == "menuBarQuotaCodex5h", "codex5h 的键不对")
        try require(Set(allSourceKeys).count == all.count, "存盘键有重复")

        // 标签要写清是哪个窗口，用户才分得清谁是谁。
        try require(all.map(\.label) == ["Claude 5h", "Claude 周", "Claude Fable", "Codex 5h", "Codex 周",
                                         "Kimi 5h", "Kimi 订阅", "Grok", "Antigravity 5h", "Antigravity 周",
                                         "Antigravity Claude/GPT 5h", "Antigravity Claude/GPT 周",
                                         "Antigravity Gemini 4 Argon 周"], "窗口标签变了")
        try require(all.filter { $0.tool == .antigravity }.map(\.windowLabel)
                    == ["Gemini 5h", "Gemini 周", "Claude/GPT 5h", "Claude/GPT 周", "Gemini 4 Argon 周"],
                    "分组窗口标签必须标清每个模型和额度窗口")
        try require(all.filter(\.defaultEnabled).map(\.rawValue) == ["claude5h", "codexWeek"],
                    "只有历史上就默认开的两个窗口可以默认开")
        // 同一工具两个窗口同时显示时，环旁的小字用来区分。
        try require(all.map(\.windowTag) == ["5h", "周", "Fable", "5h", "周", "5h", "订阅", nil, "5h", "周",
                                             "C/G 5h", "C/G 周", "Argon"], "窗口小字变了")
    }

    private static func defaults() throws {
        try withCleanSwitches {
            for source in MenuBarQuotaSource.allCases {
                try require(source.isEnabled == source.defaultEnabled, "没设置过就该用默认值：\(source.rawValue)")
            }
            let store = UserDefaults.standard
            store.set(true, forKey: MenuBarQuotaSource.claudeWeek.defaultsKey)
            try require(MenuBarQuotaSource.claudeWeek.isEnabled, "claudeWeek 手动打开没生效")
            try require(MenuBarQuotaSource.claude5h.isEnabled, "打开周窗口不能影响 Claude 5h")
            store.set(false, forKey: MenuBarQuotaSource.codexWeek.defaultsKey)
            try require(!MenuBarQuotaSource.codexWeek.isEnabled, "codexWeek 手动关闭没生效")
            try require(!MenuBarQuotaSource.codex5h.isEnabled, "codex5h 用自己的键，应保持关闭")
        }
    }

    /// 从没改过设置的用户，状态栏要和改动之前完全相同。
    private static func unchangedForDefaultUsers() throws {
        try withCleanSwitches {
            let metrics = MenuBarQuotaSource.metrics(in: try fixtureUsage())
            try require(metrics.map(\.kind.displayName) == ["Claude 5h", "Codex 周"],
                        "默认的一对窗口变了：\(metrics.map(\.kind.displayName))")
            try require(metrics.map(\.value) == ["80", "65"], "默认数值变了：\(metrics.map(\.value))")
            let shown = MenuBarMetricSelection.forDisplay(metrics, density: .full)
            try require(shown.map(\.value) == ["80", "65"], "默认的完整布局变了")
            try require(shown.map(\.kind.nsColor) == [MenuBarPalette.claudeColor, MenuBarPalette.codexColor],
                        "默认配色变了")
        }
    }

    private static func readings() throws {
        try withCleanSwitches(setAll: true) {
            let usage = try fixtureUsage()
            let used = MenuBarQuotaSource.allCases.map { $0.reading(in: usage).value }
            try require(used == [20, 40, 10, 88, 35, 15, 55, 25, 28, 9, 29, 23, 31], "读数对应到了错的字段：\(used)")

            // 模型里存的是已用百分比，状态栏显示剩余，别丢了 100 - x。
            let metrics = MenuBarQuotaSource.metrics(in: usage)
            try require(metrics.map(\.value) == ["80", "60", "90", "12", "65", "85", "45", "75", "72", "91", "71", "77", "69"],
                        "剩余换算或顺序不对：\(metrics.map(\.value))")

            // 账号没有这个窗口 → 整项不出现。
            var noFable = usage
            noFable.claudeStat.fableWeekPct = nil
            try require(MenuBarQuotaSource.metrics(in: noFable).map(\.kind.displayName)
                        == ["Claude 5h", "Claude 周", "Codex 5h", "Codex 周", "Kimi 5h", "Kimi 订阅", "Grok",
                            "Antigravity 5h", "Antigravity 周", "Antigravity Claude/GPT 5h",
                            "Antigravity Claude/GPT 周", "Antigravity Gemini 4 Argon 周"],
                        "缺失的窗口必须整项消失")

            // 数据过期：照常显示上次读到的数（标记过期，状态栏变淡），不再整项消失。
            var expired = usage
            expired.codexStat.fiveHourIsStale = true
            func codex5h(_ u: UsageSnapshot) -> MenuBarMetric? {
                MenuBarQuotaSource.metrics(in: u).first { $0.kind.displayName == "Codex 5h" }
            }
            let kept = codex5h(expired)
            try require(kept?.value == "12" && kept?.stale == true && kept?.remaining == 12, "过期窗口应保留上次读数并标记过期")

            // 窗口已重置：上一个窗口的数不能冒充，写「—」。
            expired.codexStat.fiveHourResetTime = Int(Date().timeIntervalSince1970) - 60
            let afterReset = codex5h(expired)
            try require(afterReset?.value == "—" && afterReset?.remaining == nil && afterReset?.stale == true,
                        "读数之后已重置的窗口应显示破折号")

            // Antigravity 单个窗口过期，只影响该窗口自己的过期标记。
            var oneStale = usage
            oneStale.antigravityStat.quotaWindows[1].staleFlag = true
            let agy = MenuBarQuotaSource.metrics(in: oneStale)
            func flag(_ s: MenuBarQuotaSource) -> Bool? { agy.first { $0.kind == .quota(s) }?.stale }
            try require(flag(.antigravityGemini5h) == false && flag(.antigravityGeminiWeek) == true,
                        "Antigravity 单窗口过期只能传给该窗口")

            var argon = usage
            try require(MenuBarQuotaSource.settingsSources(in: argon).contains(.antigravityArgonWeek),
                        "账号还有 Argon 窗口时，设置里要保留它的独立开关")
            argon.antigravityStat.quotaWindows.removeAll { $0.id == MenuBarQuotaSource.antigravityArgonWeek.windowID }
            try require(!MenuBarQuotaSource.settingsSources(in: argon).contains(.antigravityArgonWeek),
                        "账号没有 Argon 窗口时，不应显示它的独立开关")
        }
    }

    private static func renderability() throws {
        try withCleanSwitches(setAll: true) {
            let usage = try fixtureUsage()

            // 过期的窗口照常占位。设置页的提示和预览走这个谓词，必须和 metrics(in:) 完全一致，
            // 否则又会宣布状态栏没画出来的组合。
            var staleFable = usage
            staleFable.claudeStat.fableWeekStale = true
            try require(MenuBarQuotaSource.claudeFable.isRenderable(in: staleFable), "过期窗口应继续占位")
            let drawn = MenuBarQuotaSource.metrics(in: staleFable)
            for source in MenuBarQuotaSource.allCases {
                try require(drawn.contains { $0.kind == .quota(source) } == source.isRenderable(in: staleFable),
                            "isRenderable 与 metrics 在 \(source.rawValue) 上不一致")
            }

            // 真实的 Pro 账号：服务端只下发 7 天窗口，没有 5h；设置页照样列出开关，状态栏跳过它。
            var weeklyOnly = usage
            weeklyOnly.codexStat.fiveHourPercent = nil
            try require(!MenuBarQuotaSource.codex5h.isRenderable(in: weeklyOnly), "服务端没发 5h 窗口时不能画 codex5h")
            try require(MenuBarQuotaSource.codexWeek.isRenderable(in: weeklyOnly), "缺 5h 窗口不能连累周窗口")
        }
    }

    private static func density() throws {
        var metrics = [metric(.claude5h, 80), metric(.claudeWeek, 60), metric(.codex5h, 12), metric(.grok, 90)]
        func values(_ d: MenuBarDensity) -> [String] { MenuBarMetricSelection.forDisplay(metrics, density: d).map(\.value) }
        try require(values(.full) == ["80", "60"], "完整档最多取前两个：\(values(.full))")
        try require(values(.lowest) == ["12"], "最低档应选剩余最少的")
        try require(values(.icon) == ["12"], "仅图标档要跟着最低的一项")
        // 单额度先在新鲜读数里挑：过期的旧数字再低也不抢位置。
        metrics[2].stale = true
        try require(values(.lowest) == ["60"], "最低档应优先新鲜读数：\(values(.lowest))")
    }

    /// 同家族的窗口同色；Fable 和 Claude 周同为周窗口，只能靠颜色分开。
    private static func colors() throws {
        try require(MenuBarQuotaSource.claude5h.nsColor == MenuBarQuotaSource.claudeWeek.nsColor, "Claude 的窗口应共用家族色")
        try require(MenuBarQuotaSource.codex5h.nsColor == MenuBarPalette.codexColor, "codex5h 要用 Codex 的颜色")
        try require(MenuBarQuotaSource.claudeFable.nsColor != MenuBarQuotaSource.claudeWeek.nsColor,
                    "Fable 需要自己的颜色，光靠环分不出它和周窗口")
        // 每个窗口属于哪个工具（环里画哪个工具的图标）。
        let owner: [(MenuBarQuotaSource, ActivityTool)] = [
            (.claudeFable, .claude), (.kimiSubscription, .kimicode), (.codexWeek, .codex), (.grok, .grok),
        ]
        try require(owner.allSatisfy { $0.0.tool == $0.1 }, "来源与工具的对应关系变了")
    }

    /// 空闲时菜单栏画什么（纯数据）：几个环、有没有小字、标上的点。
    private static func idlePlan() throws {
        func plan(_ metrics: [MenuBarMetric], _ d: MenuBarDensity, awake: Bool = false, hasUsage: Bool = true) -> MenuBarIdlePlan {
            MenuBarIdlePlan.make(metrics: metrics, density: d, keepAwake: awake, hasUsage: hasUsage)
        }
        func rings(_ p: MenuBarIdlePlan, _ why: String) throws -> [MenuBarIdlePlan.Ring] {
            guard case .rings(let list) = p.content else { throw Mismatch(text: why) }
            return list
        }
        let pair = [metric(.claude5h, 80), metric(.codexWeek, 65)]

        let two = try rings(plan(pair, .full), "完整档应画环")
        try require(two.map(\.value) == ["80", "65"] && two.allSatisfy { $0.tag == nil }, "不同工具不需要窗口小字：\(two)")
        let one = try rings(plan(pair, .lowest), "最低档应画一个环")
        try require(one.map(\.value) == ["65"], "最低档应留剩余最少的窗口：\(one.map(\.value))")
        let tagged = try rings(plan([metric(.claude5h, 80), metric(.claudeWeek, 60)], .full), "同工具应画环")
        try require(tagged.map(\.tag) == ["5h", "周"], "同一工具要用小字区分窗口：\(tagged.map(\.tag))")

        // 仅图标：只有标；保持唤醒是绿点。菜单栏一律单色，额度告急不再变色。
        let bare = plan(pair, .icon)
        try require(bare.content == .mark(text: nil) && bare.dot == .none, "仅图标档只画标")
        try require(plan(pair, .icon, awake: true).dot == .awake, "保持唤醒时标上要有绿点")
        try require(plan([metric(.claude5h, 28)], .icon, awake: true).dot == .awake, "额度偏低不改变菜单栏，仍是保持唤醒的点")
        try require(plan([metric(.claude5h, 12)], .icon).dot == .none, "仅额度告急不能加彩色点")

        // 保持唤醒且画的是环：用 awake 标志表达，标上不画点。
        let ringsAwake = plan(pair, .full, awake: true)
        try require(ringsAwake.awake && ringsAwake.dot == .none, "环上带 awake 标志，标上不画点")

        // 过期读数照常占位（环和数字变淡）、已重置写「—」；它们不参与告急判断。
        let oldRing = MenuBarMetric(kind: .quota(.codexWeek), value: "12", remaining: 12, stale: true)
        let resetRing = MenuBarMetric(kind: .quota(.claude5h), value: "—", remaining: nil, stale: true)
        let dim = try rings(plan([resetRing, oldRing], .full), "过期读数仍应画环")
        try require(dim.map(\.stale) == [true, true] && dim[0].remaining == nil && dim[0].value == "—", "过期或重置的读数要保留位置：\(dim)")
        try require(plan([oldRing], .icon).dot == .none, "过期的低读数不能触发告急点")

        // 没有额度可显示：有今日总量就写它，否则只留标；数据还没读到时标加省略号。
        try require(plan([MenuBarMetric(kind: .total, value: "5.9亿")], .full).content == .mark(text: "5.9亿"), "应退回显示今日总量")
        try require(plan([], .full).content == .mark(text: nil), "没有读数时只画标")
        try require(plan([], .full, hasUsage: false).content == .mark(text: "…"), "数据还没到时标加省略号")
    }
}

// MARK: - 测试数据

/// 六个统计区间的名字；每个区间给一段 JSON，没特别指定的用 blank。
private func ranges(today: String, week: String? = nil, blank: String, yesterday: String? = nil) -> String {
    let rows: [(String, String)] = [
        ("today", today), ("yesterday", yesterday ?? blank), ("week", week ?? blank),
        ("last_week", blank), ("month", blank), ("year", blank),
    ]
    return "{" + rows.map { "\"\($0.0)\": \($0.1)" }.joined(separator: ", ") + "}"
}

/// 一个把六个窗口都发全了的账号：Claude q5/q7/qf、Codex p5/pw、Grok pct 等，数值互不相同，串线时一眼能看出。
private let fixtureJSON: String = {
    let tokenless = #"{"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []}"#
    let claudeShape = #"{"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "cost": 0, "sessions": 0, "models": []}"#
    let codexShape = #"{"hit": 0, "in": 0, "cached": 0, "out": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []}"#
    let geminiShape = #"{"hit": 0, "in": 0, "out": 0, "cached": 0, "thoughts": 0, "cost": 0, "sessions": 0, "models": []}"#
    let taskShape = #"{"tasks": 0, "completed": 0, "failed": 0, "models": []}"#
    let agy: [(String, String, Int, Int)] = [
        ("antigravity-gemini-5h", "Gemini 5h", 28, 300),
        ("antigravity-gemini-weekly", "Gemini 周", 9, 10080),
        ("antigravity-3p-5h", "Claude/GPT 5h", 29, 300),
        ("antigravity-3p-weekly", "Claude/GPT 周", 23, 10080),
        ("antigravity-gemini-argon-weekly", "Gemini 4 Argon 周", 31, 10080),
    ]
    let windows = agy.map {
        #"{"id": "\#($0.0)", "title": "\#($0.1)", "used_pct": \#($0.2), "usage_known": true, "window_minutes": \#($0.3)}"#
    }.joined(separator: ",\n      ")

    let blocks = [
        #""claude": {"ranges": \#(ranges(today: #"{"hit": 40, "in": 1000, "out": 200, "cr": 100, "cw": 50, "cost": 1.25, "sessions": 2, "models": []}"#, week: #"{"hit": 40, "in": 3000, "out": 600, "cr": 300, "cw": 100, "cost": 3.0, "sessions": 5, "models": []}"#, blank: claudeShape)), "session_name": "demo", "session_total": 2, "q5": 20, "q7": 40, "qf": 10}"#,
        #""codex": {"ranges": \#(ranges(today: #"{"hit": 20, "in": 100, "cached": 50, "out": 200, "reason": 10, "cost": 0.5, "sessions": 1, "models": []}"#, blank: codexShape)), "p5": 88, "pw": 35}"#,
        #""gemini": {"ranges": \#(ranges(today: #"{"hit": 10, "in": 80, "out": 20, "cached": 10, "thoughts": 5, "cost": 0.1, "sessions": 1, "models": []}"#, blank: geminiShape))}"#,
        #""grok": {"ranges": \#(ranges(today: #"{"tokens": 0, "sessions": 0}"#, blank: #"{"tokens": 0}"#)), "pct": 25, "window": "week"}"#,
        #""hermes": {"ranges": \#(ranges(today: tokenless, blank: tokenless))}"#,
        #""openclaw": {"ranges": \#(ranges(today: #"{"tasks": 0, "completed": 0, "failed": 0, "hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "cost": 0, "sessions": 0, "models": []}"#, blank: taskShape))}"#,
        #""opencode": {"ranges": \#(ranges(today: tokenless, blank: tokenless))}"#,
        #""kimicode": {"ranges": \#(ranges(today: tokenless, blank: tokenless)), "p5": 15, "pw": 55, "plan": "LEVEL_INTERMEDIATE"}"#,
        #""antigravity": {"available": true, "stale": false, "windows": [\#(windows)]}"#,
    ]
    return "{" + blocks.joined(separator: ",\n") + "}"
}()
