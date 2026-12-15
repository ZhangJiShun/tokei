import Foundation

/// 额度快照的存取（QuotaHistoryStore）和额度轨迹的计算（QuotaHistoryProjection，docs/app-spec/stats.md 第 2 节）。
@main
struct QuotaHistoryStoreCheck {
    private struct Failure: Error, CustomStringConvertible { let description: String }

    private static func check(_ ok: @autoclosure () -> Bool, _ what: String) throws {
        if !ok() { throw Failure(description: what) }
    }

    /// 2027-01-15 08:00 UTC，整分钟。
    private static let t0 = 1_800_000_000

    static func main() throws {
        L10n.forcedLanguage = .zh
        try storeMergesMinutesAndTracksModelDeltas()
        try storeThrottlesDiskWrites()
        try projectionShapesTheChart()
        try grokHasOneNeutralWindow()
        try claudePointsRememberTheirAccount()
        try recoveriesAreDetected()
        try dailyConsumptionByCalendarDay()
        try antigravityPoolsStaySeparate()
        print("quota history store checks passed")
    }

    // MARK: - 存取

    private static func scratchFile(_ tag: String) -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tokei-qh-\(tag)-\(UUID().uuidString)")
        return (dir, dir.appendingPathComponent("quota_history.json"))
    }

    private static func at(_ seconds: Int) -> Date { Date(timeIntervalSince1970: TimeInterval(t0 + seconds)) }

    /// 记一次读数并等后台写盘结束。第一次写盘不等节流、马上在后台开始；紧接着的下一次记录若正撞上
    /// 后台写盘拿着文件锁，会被拒掉（QuotaHistoryStore.record 的已知窗口），不测节流的地方都先等它写完。
    private static func record(_ store: QuotaHistoryStore, _ capture: QuotaCapture, at date: Date) {
        store.record(capture, at: date)
        store.flushNow()
    }

    private static func storeMergesMinutesAndTracksModelDeltas() throws {
        let (dir, file) = scratchFile("merge")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = QuotaHistoryStore(fileURL: file)

        record(store, QuotaCapture(claudeFiveHourRemaining: 75, claudeWeekRemaining: 55, claudeFableWeekRemaining: 12,
                                  codexWeekRemaining: 40, claudeModelTotals: ["claude-opus": 1_000],
                                  codexModelTotals: ["gpt-5": 50]), at: at(0))
        try check(store.points.count == 1, "第一次读数就是一个点")
        try check(store.points[0].claudeActivity.isEmpty, "第一次只当基线，不算活动")

        record(store, QuotaCapture(claudeFiveHourRemaining: 74, claudeWeekRemaining: 54.5, claudeFableWeekRemaining: 11.5,
                                  codexWeekRemaining: 39.5, claudeModelTotals: ["claude-opus": 1_040],
                                  codexModelTotals: ["gpt-5": 70]), at: at(20))
        try check(store.points.count == 1, "同一分钟合并成一个点")
        try check(store.points[0].claudeFiveHourRemaining == 74 && store.points[0].claudeFableWeekRemaining == 11.5,
                  "同一分钟取最后的读数")
        try check(store.points[0].claudeActivity == [QuotaModelActivity(model: "claude-opus", tokenDelta: 40)],
                  "同一分钟的模型增量也记下")

        record(store, QuotaCapture(claudeFiveHourRemaining: 73, claudeWeekRemaining: 54, claudeFableWeekRemaining: 11,
                                  codexWeekRemaining: 39,
                                  claudeModelTotals: ["claude-opus": 1_100, "claude-sonnet": 8],
                                  codexModelTotals: ["gpt-5": 90]), at: at(70))
        try check(store.points.count == 2, "下一分钟新增一个点")
        try check(store.points[1].claudeActivity.map(\.model) == ["claude-opus", "claude-sonnet"],
                  "新出现的模型和继续增长的模型都算活动")

        record(store, QuotaCapture(claudeFiveHourRemaining: 72, claudeWeekRemaining: 53, codexWeekRemaining: 38),
                     at: at(130))
        record(store, QuotaCapture(claudeFiveHourRemaining: 71, claudeWeekRemaining: 52, codexWeekRemaining: 37,
                                  claudeModelTotals: ["claude-opus": 1_125, "claude-sonnet": 8],
                                  codexModelTotals: ["gpt-5": 95]), at: at(190))
        try check(store.points.last?.claudeActivity == [QuotaModelActivity(model: "claude-opus", tokenDelta: 25)],
                  "一次扫描为空不能把基线清零")

        store.flushNow()
        let reloaded = QuotaHistoryStore(fileURL: file)
        try check(reloaded.points == store.points && store.points.count >= 2, "重新读出来和内存里一样")

        record(reloaded, QuotaCapture(claudeFiveHourRemaining: 100, claudeWeekRemaining: 100,
                                     claudeFableWeekRemaining: 100, codexWeekRemaining: 100), at: at(8 * 86_400))
        try check(reloaded.points.count == 1, "超过保留期（7 天）的点被清掉")
    }

    private static func storeThrottlesDiskWrites() throws {
        let (dir, file) = scratchFile("throttle")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = QuotaHistoryStore(fileURL: file, writeInterval: 3_600)
        store.record(QuotaCapture(codexWeekRemaining: 80), at: at(0))
        store.flushNow()   // 第一次写盘不等节流；等它写完，之后的写盘都在一小时之后，不会和下面的记录抢锁
        try check(QuotaHistoryStore(fileURL: file).points.count == 1, "第一个点马上落盘")
        for minute in 1..<4 {
            store.record(QuotaCapture(codexWeekRemaining: Double(80 - minute)), at: at(minute * 60))
            try check(store.points.count == minute + 1, "内存马上更新")
        }
        try check(QuotaHistoryStore(fileURL: file).points.count == 1, "节流期内的新点先只在内存里")
        store.flushNow()
        try check(QuotaHistoryStore(fileURL: file).points.count == 4, "立即落盘写下所有待写的点")
        store.record(QuotaCapture(codexWeekRemaining: 60), at: at(900))
        try check(QuotaHistoryStore(fileURL: file).points.count == 4, "刚落过盘，新点照样等节流")
        store.flushNow()
        try check(QuotaHistoryStore(fileURL: file).points.count == 5, "落盘后才写进文件")
    }

    // MARK: - 轨迹

    private static func claudePoint(_ offset: Int, _ fiveHour: Double, _ week: Double, _ fable: Double,
                                    _ activity: [QuotaModelActivity] = []) -> QuotaHistoryPoint {
        QuotaHistoryPoint(timestamp: t0 + offset, claudeFiveHourRemaining: fiveHour, claudeWeekRemaining: week,
                          claudeFableWeekRemaining: fable, codexWeekRemaining: 45,
                          claudeActivity: activity, codexActivity: [])
    }

    private static func projectionShapesTheChart() throws {
        try check(QuotaHistoryTool.claude.rawValue == "Claude Code", "Claude 用完整产品名")
        let opus = { QuotaModelActivity(model: "Claude Opus", tokenDelta: $0) }
        let fable = { QuotaModelActivity(model: "Claude Fable", tokenDelta: $0) }
        let points = [
            claudePoint(0, 90, 70, 30), claudePoint(60, 90, 70, 30), claudePoint(120, 90, 70, 30),
            claudePoint(180, 88, 69, 29.5, [opus(500), fable(50)]),
            claudePoint(240, 88, 69, 29.5, [fable(120), opus(400)]),   // 同一批模型，只是顺序不同
            claudePoint(300, 88, 69, 29.5),
        ]
        let p = QuotaHistoryProjection(points: points, tool: .claude)
        try check(p.windowNames == ["5 小时", "周 · 全部", "周 · Fable"], "Claude 三个窗口")
        try check(p.latestValues["5 小时"] == 88 && p.latestValues["周 · Fable"] == 29.5, "每个窗口的最新值")
        try check(p.latestDatumIDs.count == 3, "每条线一个最新点")
        // 每条线 6 个点：去掉两段平台中间的各一个，剩 4 个。
        try check(p.lineData.count == 12, "平台压缩：\(p.lineData.count)")
        try check(p.lineData.filter { $0.window == "5 小时" }.map(\.remaining) == [90, 90, 88, 88], "压缩后保留变值两侧")
        // 最新点 3 个 + 每条线第一次出现活动的点 3 个；第二分钟模型没换，不再画。
        try check(p.markerData.count == 6, "圆点数：\(p.markerData.count)")
        try check(zip(p.markerData, p.markerData.dropFirst()).allSatisfy { $0.timestamp <= $1.timestamp }, "圆点按时间排")
        try check(p.dropEvents.count == 3 && p.recoveryEvents.isEmpty, "三条线各下降一次")
        try check(p.activityEvents.count == 2 && p.activityEvents[0].timestamp == t0 + 240, "活动事件新的在前")
        try check(p.hoverSamples.count == 6, "每分钟都能悬停")

        let near = p.nearestHoverSample(to: at(250))
        try check(near?.timestamp == at(240), "悬停找最近的一分钟")
        try check(near?.rows.map(\.window) == ["5 小时", "周 · 全部", "周 · Fable"], "悬停列出所有有读数的窗口")
        try check(near?.activity.map(\.model) == ["Claude Fable", "Claude Opus"], "悬停带上这一分钟的活动")
        try check(p.nearestHoverSample(to: at(270))?.timestamp == at(240), "两边一样近取早的")
        try check(p.nearestHoverSample(to: at(-500))?.timestamp == at(0)
                  && p.nearestHoverSample(to: at(9_999))?.timestamp == at(300), "超出两端取端点")
        try check(QuotaHistoryProjection(points: [], tool: .claude).nearestHoverSample(to: at(0)) == nil, "没点就没悬停")

        let fableMark = p.markerData.first { $0.window == "周 · Fable" && !$0.activity.isEmpty }
        try check(fableMark?.activity.map(\.model) == ["Claude Fable"], "Fable 线只带 Fable 模型的活动")
    }

    /// Grok：能记、能画；没有 grokRemaining 字段的旧文件照常能读。
    private static func grokHasOneNeutralWindow() throws {
        let (dir, file) = scratchFile("grok")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = QuotaHistoryStore(fileURL: file)
        record(store, QuotaCapture(grokRemaining: 64.5), at: at(0))
        record(store, QuotaCapture(grokRemaining: 63), at: at(61))
        try check(store.points.map(\.grokRemaining) == [64.5, 63], "只有 Grok 读数也按分钟记")

        let p = QuotaHistoryProjection(points: store.points, tool: .grok)
        try check(p.windowNames == ["额度"] && p.latestValues["额度"] == 63, "Grok 只有一个叫「额度」的窗口")
        try check(p.dropEvents.map(\.drop) == [1.5], "Grok 的下降")
        try check(p.activityEvents.isEmpty, "Grok 没有模型活动")
        try check(QuotaHistoryTool.allCases.map(\.rawValue) == ["Claude Code", "Codex", "Grok", "Antigravity"],
                  "轨迹的工具选项")

        store.flushNow()   // 等后台写盘结束，免得盖掉下面写的旧版文件
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        {"version":1,"points":[{"timestamp":1800000000,"claudeFiveHourRemaining":66,"claudeActivity":[],"codexActivity":[]}],
         "lastClaudeModelTotals":{},"lastCodexModelTotals":{},"hasClaudeBaseline":false,"hasCodexBaseline":false}
        """.utf8).write(to: file)
        let legacy = QuotaHistoryStore(fileURL: file)
        try check(legacy.points.count == 1 && legacy.points[0].grokRemaining == nil, "支持 Grok 之前的历史文件照常能读")
    }

    /// 多个 Claude 账号：每个点记着读数属于谁；只看一个账号时，另一个账号的读数不混进来。
    private static func claudePointsRememberTheirAccount() throws {
        let (dir, file) = scratchFile("accounts")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = QuotaHistoryStore(fileURL: file)
        for (offset, week, org) in [(0, 80.0, "org-x"), (61, 77.0, "org-x"), (122, 30.0, "org-y"), (183, 76.0, "org-x")] {
            record(store, QuotaCapture(claudeWeekRemaining: week, claudeOrg: org), at: at(offset))
        }
        try check(store.points.map(\.claudeOrg) == ["org-x", "org-x", "org-y", "org-x"], "每个点记着账号")
        store.flushNow()
        let reloaded = QuotaHistoryStore(fileURL: file)
        try check(reloaded.points.map(\.claudeOrg) == ["org-x", "org-x", "org-y", "org-x"], "账号标记能存能读")
        let onlyX = reloaded.points.filter { $0.claudeOrg == "org-x" }
        try check(QuotaHistoryProjection(points: onlyX, tool: .claude).dropEvents.map(\.drop).sorted() == [1, 3],
                  "账号 X 的下降只算它自己的读数")
    }

    // MARK: - 回升

    private static func codex(_ offset: Int, _ remaining: Double?) -> QuotaHistoryPoint {
        QuotaHistoryPoint(timestamp: t0 + offset, codexWeekRemaining: remaining)
    }

    private static func recoveriesAreDetected() throws {
        let points = [codex(0, 3), codex(60, nil), codex(120, 100), codex(180, 98),
                      codex(3_600, 97), codex(26 * 3_600, 80)]
        let p = QuotaHistoryProjection(points: points, tool: .codex)
        try check(p.recoveryEvents.count == 1, "中间缺一次读数，3 → 100 仍是一次回升")
        let reset = p.recoveryEvents[0]
        try check(reset.previousRemaining == 3 && reset.remaining == 100 && reset.isFullRecovery, "回满")
        try check(reset.durationMinutes == 2, "持续时间按两次读数相隔的分钟数")
        try check(p.changeEvents.count == 4 && p.dropEvents.count == 3, "回升和之后的下降都列出来")
        try check(p.markerData.contains { $0.id == reset.id && $0.activity.isEmpty }, "没有活动的回升也要画圆点")
        try check(p.lineData.contains { $0.remaining == 100 }, "压缩平台不能吃掉回到 100 的点")

        let now = at(26 * 3_600)
        func since(_ hours: Int) -> [QuotaHistoryPoint] {
            points.filter { TimeInterval($0.timestamp) >= now.timeIntervalSince1970 - TimeInterval(hours * 3_600) }
        }
        try check(QuotaHistoryProjection(points: since(24), tool: .codex).recoveryEvents.isEmpty, "昨天的重置不在 24h 图里")
        try check(QuotaHistoryProjection.latestRecovery(from: points, tool: .codex)?.id == reset.id,
                  "最近回升提示用全部快照")
        try check(QuotaHistoryProjection(points: since(168), tool: .codex).recoveryEvents.first?.id == reset.id,
                  "1 周的图能看到那次回升")

        let partial = QuotaHistoryProjection(points: [codex(0, 30), codex(60, 31), codex(120, 52)], tool: .codex)
        try check(partial.recoveryEvents.count == 1 && !partial.recoveryEvents[0].isFullRecovery,
                  "升 1 个点不算；升 21 个点算回升但不叫回满")
        try check(QuotaHistoryProjection.latestRecovery(from: partial.points, tool: .codex)?.remaining == 52,
                  "提示和事件用同一套规则")
        let topUp = QuotaHistoryProjection(points: [codex(0, 99.5), codex(60, 100)], tool: .codex)
        try check(topUp.recoveryEvents.first?.isFullRecovery == true, "升到正好 100，哪怕只升一点也算回满")
        let jitter = QuotaHistoryProjection(points: [codex(0, 50), codex(60, 49.97)], tool: .codex)
        try check(jitter.changeEvents.isEmpty, "比 0.05 还小的下降不算变化")

        let (dir, file) = scratchFile("reset")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = QuotaHistoryStore(fileURL: file)
        record(store, QuotaCapture(codexWeekRemaining: 0), at: at(0))
        record(store, QuotaCapture(codexWeekRemaining: 100), at: at(60))
        store.flushNow()
        try check(QuotaHistoryStore(fileURL: file).points.map(\.codexWeekRemaining) == [0, 100],
                  "0 是真读数，存取后不能当成缺失")
    }

    // MARK: - 每天用了多少

    private static func dailyConsumptionByCalendarDay() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let midnight = t0 - t0 % 86_400
        let h = 3_600
        func reading(_ offset: Int, _ remaining: Double) -> QuotaHistoryPoint {
            QuotaHistoryPoint(timestamp: midnight + offset, codexWeekRemaining: remaining)
        }
        func daily(_ points: [QuotaHistoryPoint], tolerance: TimeInterval = 2 * 3_600) -> [QuotaDailyConsumption] {
            QuotaHistoryProjection.dailyConsumption(from: points, tool: .codex, calendar: utc, edgeTolerance: tolerance)
        }
        let points = [
            // 第 1 天 00:30 ~ 23:30：70 → 64，用掉 6
            reading(h / 2, 70), reading(9 * h, 68), reading(23 * h + h / 2, 64),
            // 第 2 天：-4，回满到 95（+35），-7，小回升 +1 不算也不抵扣，-3
            reading(24 * h + h / 2, 64), reading(29 * h, 60), reading(30 * h, 95),
            reading(38 * h, 88), reading(39 * h, 89), reading(47 * h + h / 2, 86),
            // 第 3 天只在中午有读数：夜里到中午的 3 个点说不清掉在哪天
            reading(60 * h, 83),
        ]
        let rows = daily(points.reversed())   // 乱序进来也按时间算
        try check(rows.count == 3, "每个自然日一行")
        try check(rows.map(\.dayStart) == [2, 1, 0].map { Date(timeIntervalSince1970: TimeInterval(midnight + $0 * 86_400)) },
                  "新的日子在前")
        try check(rows[2].consumed == 6 && rows[2].refills == 0 && rows[2].isComplete, "第 1 天")
        try check(rows[1].consumed == 4 + 7 + 3 && rows[1].refills == 1 && rows[1].isComplete,
                  "第 2 天：下降相加、回升不抵扣，只有升 35 那次算回满")
        try check(rows[0].consumed == 3 && !rows[0].isComplete, "跨夜下降落在中午：标「约」")
        try check(daily(points, tolerance: 400 * 86_400).allSatisfy(\.isComplete), "看账号时容差放宽，空档不标「约」")

        let quiet = daily([reading(h / 2, 50), reading(17 * h, 46), reading(33 * h, 46), reading(41 * h, 41)])
        try check(quiet.count == 2 && quiet.allSatisfy(\.isComplete), "夜里额度没动，空档不算说不准")
        try check(quiet.map(\.consumed) == [5, 4], "每天记自己的下降")

        let lateStart = daily([reading(11 * h, 50), reading(19 * h, 47)])
        try check(lateStart.count == 1 && !lateStart[0].isComplete, "最早那天开头没采到，标「约」")

        let lateEnd = daily([reading(h, 50), reading(18 * h, 49), reading(25 * h, 40)])
        try check(!lateEnd[1].isComplete && lateEnd[0].isComplete,
                  "跨夜下降从前一天傍晚开始：前一天标「约」，后一天早上就有读数不标")
    }

    // MARK: - Antigravity

    private static func antigravityPoolsStaySeparate() throws {
        let (dir, file) = scratchFile("antigravity")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        {"version":1,"points":[{"timestamp":1800000000,"claudeWeekRemaining":74,"claudeActivity":[],"codexActivity":[],"antigravityRemaining":{"antigravity-gemini-5h":0}}],
         "lastClaudeModelTotals":{},"lastCodexModelTotals":{},"hasClaudeBaseline":false,"hasCodexBaseline":false}
        """.utf8).write(to: file)
        let store = QuotaHistoryStore(fileURL: file)
        try check(store.points.count == 1, "带着旧模型组的历史文件能读")

        let gemini = AntigravityHistoryWindow.geminiWeek, thirdParty = AntigravityHistoryWindow.thirdPartyWeek
        let argon = AntigravityHistoryWindow.argonWeek, oldPool = "antigravity-gemini-5h"
        record(store, QuotaCapture(antigravityRemaining: [gemini.rawValue: 98, thirdParty.rawValue: 100, argon.rawValue: 97]),
                     at: at(0))
        record(store, QuotaCapture(antigravityRemaining: [gemini.rawValue: 94, thirdParty.rawValue: -1, "junk": .nan]),
                     at: at(30))
        let merged = store.points[0]
        try check(store.points.count == 1, "Antigravity 读数也按分钟合并")
        try check(merged.claudeWeekRemaining == 74, "加上 Antigravity 不动 Claude 的历史")
        try check(merged.antigravityRemaining?[gemini.rawValue] == 94, "同一分钟取最后的读数")
        try check(merged.antigravityRemaining?[thirdParty.rawValue] == 100, "坏读数不能盖掉好读数")
        try check(merged.antigravityRemaining?[oldPool] == 0, "以前存的模型组留着")
        try check(AntigravityHistoryWindow.allCases.allSatisfy { $0.rawValue.hasSuffix("-weekly") }, "轨迹只有周额度")
        try check(AntigravityHistoryWindow(title: gemini.title) == gemini && AntigravityHistoryWindow(title: "x") == nil,
                  "按显示名找模型组")

        record(store, QuotaCapture(antigravityRemaining: [gemini.rawValue: 90, thirdParty.rawValue: 99, argon.rawValue: 81]),
                     at: at(60))
        record(store, QuotaCapture(), at: at(120))
        try check(store.points.count == 2, "没读数的分钟不凭空造点")
        try check(store.points[1].antigravityRemaining?[oldPool] == nil, "缺的模型组保持未知")

        let geminiOnly = QuotaHistoryProjection(points: store.points, tool: .antigravity, selectedWindows: [gemini.title])
        try check(geminiOnly.windowNames == [gemini.title], "一条曲线只画选中的模型组")
        try check(geminiOnly.dropEvents.map(\.drop) == [4], "下降在同一模型组里算")
        try check(geminiOnly.activityEvents.isEmpty, "别的工具的 token 不算到 Antigravity 头上")
        let argonOnly = QuotaHistoryProjection(points: store.points, tool: .antigravity, selectedWindows: [argon.title])
        try check(argonOnly.dropEvents.map(\.drop) == [16], "Argon 和共享的 Gemini 额度分开")
        let nothing = QuotaHistoryProjection(points: [codex(0, 50)], tool: .antigravity)
        try check(nothing.points.isEmpty && nothing.hoverSamples.isEmpty, "没有 Antigravity 读数的快照不算进来")

        record(store, QuotaCapture(antigravityRemaining: [gemini.rawValue: 100, argon.rawValue: 99]), at: at(180))
        let back = QuotaHistoryProjection.latestRecovery(from: store.points, tool: .antigravity,
                                                         selectedWindows: [gemini.title])
        try check(back?.previousRemaining == 90 && back?.remaining == 100, "回升算在选中的模型组")
        let perDay = QuotaHistoryProjection.dailyConsumption(from: store.points, tool: .antigravity)
        try check(perDay.first { $0.window == gemini.title }?.consumed == 4, "回升不抵扣已用的额度")

        store.flushNow()   // 写盘有节流，重新读之前先落盘
        try check(QuotaHistoryStore(fileURL: file).points == store.points, "Antigravity 和旧历史一起存取")
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        try check(saved?["version"] as? Int == 1, "兼容扩展，不改文件版本号")
    }
}
