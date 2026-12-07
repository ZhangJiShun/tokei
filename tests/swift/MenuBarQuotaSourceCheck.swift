import AppKit
import Foundation

private enum TestFailure: Error {
    case assertion(String)
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure.assertion(message) }
}

enum DataLoader {
    static func runScriptRaw(args: [String], timeout: Double) -> (stdout: String, exitCode: Int32, timedOut: Bool) {
        fatalError("Menu bar model checks must never invoke the collector")
    }
}

@main
struct MenuBarQuotaSourceCheck {
    static func main() throws {
        // 断言的是中文输出，不能随跑测试那台机器的系统语言变化。
        L10n.forcedLanguage = .zh
        _ = NSApplication.shared

        try checkSourceIdentity()
        try checkDefaults()
        try checkDefaultMetricsUnchanged()
        try checkReading()
        try checkRenderable()
        try checkDensity()
        try checkFamilyColors()
        try checkIdlePlan()
        try checkPercentClamp()

        print("menu bar quota source checks passed")
    }

    private static func checkPercentClamp() throws {
        try expect(MenuBarPercent.text(100 - 100.4) == "0", "used 100.4 should show 0, got \(MenuBarPercent.text(100 - 100.4))")
        try expect(MenuBarPercent.text(100 - 103) == "0", "used 103 should show 0")
        try expect(MenuBarPercent.text(100 - (-3)) == "100", "negative used should cap at 100")
        // 49.5 已用 → 剩 50.5 → 51；两条路径（数据层文字 / 菜单栏文字）必须一致。
        try expect(MenuBarPercent.text(100 - 49.5) == "\(MenuBarPercent.int(100 - 49.5))",
                   "text and int paths disagree")
        try expect(MenuBarPercent.text(100 - 49.5) == "51", "50.5 should round to 51")
    }

    private static func checkSourceIdentity() throws {
        let order = MenuBarQuotaSource.allCases.map(\.rawValue)
        try expect(order == ["claude5h", "claudeWeek", "claudeFable",
                             "codex5h", "codexWeek", "kimi5h", "kimiSubscription", "grok",
                             "antigravityGemini5h", "antigravityGeminiWeek", "antigravityClaudeGPT5h",
                             "antigravityClaudeGPTWeek", "antigravityArgonWeek"],
                   "quota source order changed: \(order)")

        // 这两个 key 已经发布过，存的本来就是这两个窗口的开关。
        // 改名等于把老用户的选择抹掉，所以在这里钉死。
        try expect(MenuBarQuotaSource.claude5h.defaultsKey == "menuBarQuotaClaude",
                   "claude5h must keep the published key: \(MenuBarQuotaSource.claude5h.defaultsKey)")
        try expect(MenuBarQuotaSource.codexWeek.defaultsKey == "menuBarQuotaCodex",
                   "codexWeek must keep the published key: \(MenuBarQuotaSource.codexWeek.defaultsKey)")
        try expect(MenuBarQuotaSource.codex5h.defaultsKey == "menuBarQuotaCodex5h",
                   "codex5h key wrong: \(MenuBarQuotaSource.codex5h.defaultsKey)")

        let keys = Set(MenuBarQuotaSource.allCases.map(\.defaultsKey))
        try expect(keys.count == MenuBarQuotaSource.allCases.count, "duplicate defaults key")

        // 标签必须写清是哪个窗口，这是用户能分辨谁是谁的前提。
        let labels = MenuBarQuotaSource.allCases.map(\.label)
        try expect(labels == ["Claude 5h", "Claude 周", "Claude Fable",
                              "Codex 5h", "Codex 周", "Kimi 5h", "Kimi 订阅", "Grok",
                              "Antigravity 5h", "Antigravity 周", "Antigravity Claude/GPT 5h",
                              "Antigravity Claude/GPT 周", "Antigravity Gemini 4 Argon 周"],
                   "window labels changed: \(labels)")

        let antigravityWindowLabels = MenuBarQuotaSource.allCases
            .filter { $0.tool == .antigravity }
            .map(\.windowLabel)
        try expect(antigravityWindowLabels == ["Gemini 5h", "Gemini 周", "Claude/GPT 5h",
                                                "Claude/GPT 周", "Gemini 4 Argon 周"],
                   "grouped window labels must identify every model and quota window")

        let defaultOn = MenuBarQuotaSource.allCases.filter(\.defaultEnabled).map(\.rawValue)
        try expect(defaultOn == ["claude5h", "codexWeek"],
                   "only the two historically-on windows may default on: \(defaultOn)")

        // 同一个工具有两个窗口同时显示时，环旁边用这个小字区分
        let tags = MenuBarQuotaSource.allCases.map(\.windowTag)
        try expect(tags == ["5h", "周", "Fable", "5h", "周", "5h", "订阅", nil, "5h", "周", "C/G 5h", "C/G 周", "Argon"], "window tags changed: \(tags)")
    }

    private static func checkDefaults() throws {
        let ud = UserDefaults.standard
        let keys = MenuBarQuotaSource.allCases.map(\.defaultsKey)
        defer { keys.forEach { ud.removeObject(forKey: $0) } }

        keys.forEach { ud.removeObject(forKey: $0) }
        for source in MenuBarQuotaSource.allCases {
            try expect(source.isEnabled == source.defaultEnabled,
                       "unset key must fall back to default: \(source.rawValue)")
        }

        ud.set(true, forKey: MenuBarQuotaSource.claudeWeek.defaultsKey)
        try expect(MenuBarQuotaSource.claudeWeek.isEnabled, "claudeWeek opt-in ignored")
        try expect(MenuBarQuotaSource.claude5h.isEnabled,
                   "opting into the weekly window must not affect Claude 5h")

        ud.set(false, forKey: MenuBarQuotaSource.codexWeek.defaultsKey)
        try expect(!MenuBarQuotaSource.codexWeek.isEnabled, "codexWeek opt-out ignored")
        try expect(!MenuBarQuotaSource.codex5h.isEnabled,
                   "codex5h must stay off on its own key")
    }

    /// 没碰过设置的用户，状态栏必须和改动前一模一样。
    private static func checkDefaultMetricsUnchanged() throws {
        let ud = UserDefaults.standard
        let keys = MenuBarQuotaSource.allCases.map(\.defaultsKey)
        defer { keys.forEach { ud.removeObject(forKey: $0) } }
        keys.forEach { ud.removeObject(forKey: $0) }

        let usage = try decodeFixture(fixtureJSON)
        let metrics = MenuBarQuotaSource.metrics(in: usage)
        try expect(metrics.map(\.kind.displayName) == ["Claude 5h", "Codex 周"],
                   "default pair changed: \(metrics.map(\.kind.displayName))")
        try expect(metrics.map(\.value) == ["80", "65"],
                   "default values changed: \(metrics.map(\.value))")

        let full = MenuBarMetricSelection.forDisplay(metrics, density: .full)
        try expect(full.map(\.value) == ["80", "65"], "default full layout changed")
        try expect(full.map(\.kind.nsColor) == [MenuBarPalette.claudeColor, MenuBarPalette.codexColor],
                   "default colors changed")
    }

    private static func checkReading() throws {
        let ud = UserDefaults.standard
        let keys = MenuBarQuotaSource.allCases.map(\.defaultsKey)
        defer { keys.forEach { ud.removeObject(forKey: $0) } }
        keys.forEach { ud.set(true, forKey: $0) }

        let usage = try decodeFixture(fixtureJSON)
        let used = MenuBarQuotaSource.allCases.map { $0.reading(in: usage).value }
        try expect(used == [20, 40, 10, 88, 35, 15, 55, 25, 28, 9, 29, 23, 31], "reading mapped to the wrong field: \(used)")

        // 模型里存已用百分比，状态栏显示剩余，别把 100-x 丢了。
        let metrics = MenuBarQuotaSource.metrics(in: usage)
        try expect(metrics.map(\.value) == ["80", "60", "90", "12", "65", "85", "45", "75", "72", "91", "71", "77", "69"],
                   "remaining conversion or order wrong: \(metrics.map(\.value))")

        // 账号没有这个窗口 → 整项不出现。
        var missingFable = usage
        missingFable.claude.qf = nil
        try expect(MenuBarQuotaSource.metrics(in: missingFable).map(\.kind.displayName)
                    == ["Claude 5h", "Claude 周", "Codex 5h", "Codex 周",
                        "Kimi 5h", "Kimi 订阅", "Grok", "Antigravity 5h", "Antigravity 周",
                        "Antigravity Claude/GPT 5h", "Antigravity Claude/GPT 周", "Antigravity Gemini 4 Argon 周"],
                   "a nil window must drop out entirely")

        // 数据过期 → 照常显示上次读到的数（标记 stale，状态栏变淡），不再整项消失。
        var staleCodex5h = usage
        staleCodex5h.codex.p5_stale = true
        let stale = MenuBarQuotaSource.metrics(in: staleCodex5h)
            .first { $0.kind.displayName == "Codex 5h" }
        try expect(stale?.value == "12" && stale?.stale == true && stale?.remaining == 12,
                   "a stale window keeps its last reading, marked stale")

        // 窗口已经重置：上一个窗口的数不能冒充，写「—」
        staleCodex5h.codex.r5 = Int(Date().timeIntervalSince1970) - 60
        let reset = MenuBarQuotaSource.metrics(in: staleCodex5h)
            .first { $0.kind.displayName == "Codex 5h" }
        try expect(reset?.value == "—" && reset?.remaining == nil && reset?.stale == true,
                   "a window that reset since the reading shows a dash")

        // Antigravity 单窗口过期只影响该窗口在菜单栏的 stale 状态
        var agyPerWindowStale = usage
        agyPerWindowStale.antigravity.windows[1].stale = true
        let agyMetrics = MenuBarQuotaSource.metrics(in: agyPerWindowStale)
        let agy5h = agyMetrics.first { $0.kind == .quota(.antigravityGemini5h) }
        let agyWeek = agyMetrics.first { $0.kind == .quota(.antigravityGeminiWeek) }
        try expect(agy5h?.stale == false && agyWeek?.stale == true,
                   "per-window stale on antigravity must propagate only to that window")

        var argonSettingsUsage = usage
        try expect(MenuBarQuotaSource.settingsSources(in: argonSettingsUsage).contains(.antigravityArgonWeek),
                   "keep the standalone Argon setting while the account has that window")
        argonSettingsUsage.antigravity.windows.removeAll { $0.id == MenuBarQuotaSource.antigravityArgonWeek.windowID }
        try expect(!MenuBarQuotaSource.settingsSources(in: argonSettingsUsage).contains(.antigravityArgonWeek),
                   "current shared pools should not show an absent standalone Argon setting")
    }

    private static func checkRenderable() throws {
        let ud = UserDefaults.standard
        let keys = MenuBarQuotaSource.allCases.map(\.defaultsKey)
        defer { keys.forEach { ud.removeObject(forKey: $0) } }
        keys.forEach { ud.set(true, forKey: $0) }

        let usage = try decodeFixture(fixtureJSON)

        // 过期的窗口照常占位。设置页的提示语和预览走这个谓词，
        // 必须和 metrics(in:) 完全一致，否则又会宣布状态栏没画的组合。
        var staleFable = usage
        staleFable.claude.qf_stale = true
        try expect(MenuBarQuotaSource.claudeFable.isRenderable(in: staleFable),
                   "a stale window keeps its place in the menu bar")
        for source in MenuBarQuotaSource.allCases {
            let rendered = MenuBarQuotaSource.metrics(in: staleFable)
                .contains { $0.kind == .quota(source) }
            try expect(rendered == source.isRenderable(in: staleFable),
                       "isRenderable disagrees with metrics for \(source.rawValue)")
        }

        // 用户的真实 Pro 账号：服务端只下发 7 天窗口，5h 那项压根不存在，
        // 但设置页照样列出开关，只是状态栏跳过它。
        var weeklyOnlyCodex = usage
        weeklyOnlyCodex.codex.p5 = nil
        try expect(!MenuBarQuotaSource.codex5h.isRenderable(in: weeklyOnlyCodex),
                   "codex5h cannot render when the server sends no 5h window")
        try expect(MenuBarQuotaSource.codexWeek.isRenderable(in: weeklyOnlyCodex),
                   "the weekly window must survive a missing 5h window")
    }

    private static func checkDensity() throws {
        let metrics = [
            MenuBarMetric(kind: .quota(.claude5h), value: "80", remaining: 80),
            MenuBarMetric(kind: .quota(.claudeWeek), value: "60", remaining: 60),
            MenuBarMetric(kind: .quota(.codex5h), value: "12", remaining: 12),
            MenuBarMetric(kind: .quota(.grok), value: "90", remaining: 90),
        ]

        let full = MenuBarMetricSelection.forDisplay(metrics, density: .full)
        try expect(full.map(\.value) == ["80", "60"],
                   "full density must stay capped at the first two: \(full.map(\.value))")

        let lowest = MenuBarMetricSelection.forDisplay(metrics, density: .lowest)
        try expect(lowest.map(\.value) == ["12"], "lowest must pick the smallest remaining")

        let icon = MenuBarMetricSelection.forDisplay(metrics, density: .icon)
        try expect(icon.map(\.value) == ["12"], "icon density must track the lowest metric")

        // 单额度先在新鲜读数里挑：过期的旧数字再低也不抢位置
        var withStale = metrics
        withStale[2].stale = true
        let freshFirst = MenuBarMetricSelection.forDisplay(withStale, density: .lowest)
        try expect(freshFirst.map(\.value) == ["60"],
                   "lowest prefers fresh readings over a stale one: \(freshFirst.map(\.value))")
    }

    /// 同家族的两个窗口同色；Fable 和 Claude 周同为周窗口，只能靠颜色分开。
    private static func checkFamilyColors() throws {
        try expect(MenuBarQuotaSource.claude5h.nsColor == MenuBarQuotaSource.claudeWeek.nsColor,
                   "claude windows are expected to share one family color")
        try expect(MenuBarQuotaSource.codex5h.nsColor == MenuBarPalette.codexColor,
                   "codex5h must use the Codex color")
        try expect(MenuBarQuotaSource.claudeFable.nsColor != MenuBarQuotaSource.claudeWeek.nsColor,
                   "Fable needs its own color, the ring alone cannot separate it from the weekly window")
        // 每个窗口属于哪个工具（环里画哪个工具的图标）
        try expect(MenuBarQuotaSource.claudeFable.tool == .claude && MenuBarQuotaSource.kimiSubscription.tool == .kimicode
                   && MenuBarQuotaSource.codexWeek.tool == .codex && MenuBarQuotaSource.grok.tool == .grok,
                   "source → tool mapping changed")
    }

    /// 空闲时菜单栏要画什么（纯数据）：几个环、有没有小字、标上的点。
    private static func checkIdlePlan() throws {
        func quota(_ source: MenuBarQuotaSource, _ remaining: Double) -> MenuBarMetric {
            MenuBarMetric(kind: .quota(source), value: String(Int(remaining)), remaining: remaining)
        }
        let normal = [quota(.claude5h, 80), quota(.codexWeek, 65)]

        // 双额度：两个环，不同工具不加小字
        let full = MenuBarIdlePlan.make(metrics: normal, density: .full, keepAwake: false, hasUsage: true)
        guard case .rings(let rings) = full.content else { throw TestFailure.assertion("full must draw rings") }
        try expect(rings.map(\.value) == ["80", "65"] && rings.allSatisfy { $0.tag == nil },
                   "two different tools need no window tags: \(rings)")

        // 单额度：只画剩得最少的那个
        let lowest = MenuBarIdlePlan.make(metrics: normal, density: .lowest, keepAwake: false, hasUsage: true)
        guard case .rings(let one) = lowest.content else { throw TestFailure.assertion("lowest must draw a ring") }
        try expect(one.map(\.value) == ["65"], "lowest must keep the tightest window: \(one.map(\.value))")

        // 同一个工具的两个窗口：要靠小字区分 5h / 周
        let same = MenuBarIdlePlan.make(metrics: [quota(.claude5h, 80), quota(.claudeWeek, 60)],
                                        density: .full, keepAwake: false, hasUsage: true)
        guard case .rings(let tagged) = same.content else { throw TestFailure.assertion("same-tool must draw rings") }
        try expect(tagged.map(\.tag) == ["5h", "周"], "same tool needs window tags: \(tagged.map(\.tag))")

        // 仅图标：只有标；保持唤醒是绿点。菜单栏一律单色，额度告急不再变色
        let icon = MenuBarIdlePlan.make(metrics: normal, density: .icon, keepAwake: false, hasUsage: true)
        try expect(icon.content == .mark(text: nil) && icon.dot == .none, "icon density is the bare mark")
        let awake = MenuBarIdlePlan.make(metrics: normal, density: .icon, keepAwake: true, hasUsage: true)
        try expect(awake.dot == .awake, "keep-awake shows a green dot on the mark")
        let warn = MenuBarIdlePlan.make(metrics: [quota(.claude5h, 28)], density: .icon, keepAwake: true, hasUsage: true)
        try expect(warn.dot == .awake, "a low quota no longer changes the menu bar: still the keep-awake dot")
        let critical = MenuBarIdlePlan.make(metrics: [quota(.claude5h, 12)], density: .icon, keepAwake: false, hasUsage: true)
        try expect(critical.dot == .none, "a low quota alone must not add a coloured dot")

        // 保持唤醒开着、画的是环：环上的点由 awake 标志表达，标不画点
        let ringAwake = MenuBarIdlePlan.make(metrics: normal, density: .full, keepAwake: true, hasUsage: true)
        try expect(ringAwake.awake && ringAwake.dot == .none, "rings carry the awake flag, not a mark dot")

        // 过期读数照常占位（环和数字变淡），窗口已重置写「—」；它们不参与告急判断
        let staleRing = MenuBarMetric(kind: .quota(.codexWeek), value: "12", remaining: 12, stale: true)
        let resetRing = MenuBarMetric(kind: .quota(.claude5h), value: "—", remaining: nil, stale: true)
        let stalePlan = MenuBarIdlePlan.make(metrics: [resetRing, staleRing], density: .full, keepAwake: false, hasUsage: true)
        guard case .rings(let dim) = stalePlan.content else { throw TestFailure.assertion("stale readings still draw rings") }
        try expect(dim.map(\.stale) == [true, true] && dim[0].remaining == nil && dim[0].value == "—",
                   "stale / reset readings keep their place: \(dim)")
        let staleIcon = MenuBarIdlePlan.make(metrics: [staleRing], density: .icon, keepAwake: false, hasUsage: true)
        try expect(staleIcon.dot == .none, "a stale low reading must not raise the alarm dot")

        // 没有额度可显示：有今日总量就写它，否则只留标；数据还没读到时标 + 省略号
        let total = MenuBarIdlePlan.make(metrics: [MenuBarMetric(kind: .total, value: "5.9亿")],
                                         density: .full, keepAwake: false, hasUsage: true)
        try expect(total.content == .mark(text: "5.9亿"), "falls back to the daily total")
        let empty = MenuBarIdlePlan.make(metrics: [], density: .full, keepAwake: false, hasUsage: true)
        try expect(empty.content == .mark(text: nil), "no metrics → bare mark")
        let loading = MenuBarIdlePlan.make(metrics: [], density: .full, keepAwake: false, hasUsage: false)
        try expect(loading.content == .mark(text: "…"), "no data yet → mark with an ellipsis")
    }

    private static func decodeFixture(_ json: String) throws -> Usage {
        do {
            return try JSONDecoder().decode(Usage.self, from: Data(json.utf8))
        } catch {
            throw TestFailure.assertion("fixture decode failed: \(error)")
        }
    }

    /// 一个把六个窗口都发全了的账号：Claude q5/q7/qf、Codex p5/pw、Grok pct，用量互不相同便于定位串线。
    private static let fixtureJSON = """
    {
      "claude": {
        "ranges": {
          "today": {"hit": 40, "in": 1000, "out": 200, "cr": 100, "cw": 50, "cost": 1.25, "sessions": 2, "models": []},
          "yesterday": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "cost": 0, "sessions": 0, "models": []},
          "week": {"hit": 40, "in": 3000, "out": 600, "cr": 300, "cw": 100, "cost": 3.0, "sessions": 5, "models": []},
          "last_week": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "cost": 0, "sessions": 0, "models": []},
          "month": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "cost": 0, "sessions": 0, "models": []},
          "year": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "cost": 0, "sessions": 0, "models": []}
        },
        "session_name": "demo",
        "session_total": 2,
        "q5": 20,
        "q7": 40,
        "qf": 10
      },
      "codex": {
        "ranges": {
          "today": {"hit": 20, "in": 100, "cached": 50, "out": 200, "reason": 10, "cost": 0.5, "sessions": 1, "models": []},
          "yesterday": {"hit": 0, "in": 0, "cached": 0, "out": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "week": {"hit": 0, "in": 0, "cached": 0, "out": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "last_week": {"hit": 0, "in": 0, "cached": 0, "out": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "month": {"hit": 0, "in": 0, "cached": 0, "out": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "year": {"hit": 0, "in": 0, "cached": 0, "out": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []}
        },
        "p5": 88,
        "pw": 35
      },
      "gemini": {
        "ranges": {
          "today": {"hit": 10, "in": 80, "out": 20, "cached": 10, "thoughts": 5, "cost": 0.1, "sessions": 1, "models": []},
          "yesterday": {"hit": 0, "in": 0, "out": 0, "cached": 0, "thoughts": 0, "cost": 0, "sessions": 0, "models": []},
          "week": {"hit": 0, "in": 0, "out": 0, "cached": 0, "thoughts": 0, "cost": 0, "sessions": 0, "models": []},
          "last_week": {"hit": 0, "in": 0, "out": 0, "cached": 0, "thoughts": 0, "cost": 0, "sessions": 0, "models": []},
          "month": {"hit": 0, "in": 0, "out": 0, "cached": 0, "thoughts": 0, "cost": 0, "sessions": 0, "models": []},
          "year": {"hit": 0, "in": 0, "out": 0, "cached": 0, "thoughts": 0, "cost": 0, "sessions": 0, "models": []}
        }
      },
      "grok": {
        "ranges": {
          "today": {"tokens": 0, "sessions": 0},
          "yesterday": {"tokens": 0},
          "week": {"tokens": 0},
          "last_week": {"tokens": 0},
          "month": {"tokens": 0},
          "year": {"tokens": 0}
        },
        "pct": 25,
        "window": "week"
      },
      "hermes": {
        "ranges": {
          "today": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "yesterday": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "week": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "last_week": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "month": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "year": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []}
        }
      },
      "openclaw": {
        "ranges": {
          "today": {"tasks": 0, "completed": 0, "failed": 0, "hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "cost": 0, "sessions": 0, "models": []},
          "yesterday": {"tasks": 0, "completed": 0, "failed": 0, "models": []},
          "week": {"tasks": 0, "completed": 0, "failed": 0, "models": []},
          "last_week": {"tasks": 0, "completed": 0, "failed": 0, "models": []},
          "month": {"tasks": 0, "completed": 0, "failed": 0, "models": []},
          "year": {"tasks": 0, "completed": 0, "failed": 0, "models": []}
        }
      },
      "opencode": {
        "ranges": {
          "today": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "yesterday": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "week": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "last_week": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "month": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "year": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []}
        }
      },
      "kimicode": {
        "ranges": {
          "today": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "yesterday": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "week": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "last_week": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "month": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []},
          "year": {"hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "reason": 0, "cost": 0, "sessions": 0, "models": []}
        },
        "p5": 15,
        "pw": 55,
        "plan": "LEVEL_INTERMEDIATE"
      },
      "antigravity": {
        "available": true,
        "stale": false,
        "windows": [
          {"id": "antigravity-gemini-5h", "title": "Gemini 5h", "used_pct": 28, "usage_known": true, "window_minutes": 300},
          {"id": "antigravity-gemini-weekly", "title": "Gemini 周", "used_pct": 9, "usage_known": true, "window_minutes": 10080},
          {"id": "antigravity-3p-5h", "title": "Claude/GPT 5h", "used_pct": 29, "usage_known": true, "window_minutes": 300},
          {"id": "antigravity-3p-weekly", "title": "Claude/GPT 周", "used_pct": 23, "usage_known": true, "window_minutes": 10080},
          {"id": "antigravity-gemini-argon-weekly", "title": "Gemini 4 Argon 周", "used_pct": 31, "usage_known": true, "window_minutes": 10080}
        ]
      }
    }
    """
}
