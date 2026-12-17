import Foundation

// 额度周期明细的检查：解码兼容（旧缓存没有窗口/成本）、成本的显示与外推、Antigravity 的外推口径、
// 重置时间的匹配容差、只读仓库不采集也不写盘。参数 1 是假缓存文件路径，参数 2 为 no-fixture 时只跑离屏隔离。

/// 假的采集入口：数一数有没有人去调它。
enum UsageFeedLoader {}

extension UsageFeedLoader {
    typealias RawRun = (stdout: String, exitCode: Int32, timedOut: Bool)
    static var calls: Int = 0
    static func runScriptRaw(args: [String], timeout: Double) -> RawRun {
        calls = calls + 1
        return (stdout: "", exitCode: 1, timedOut: false)
    }
}

private func need(_ ok: @autoclosure () throws -> Bool, _ label: String) throws {
    if !(try ok()) { fatalError(label) }
}

/// 基础周期 JSON（Claude、周额度、已用 25%、100 个 token），去掉末尾的 } 方便追加字段。
private let cycleOpen = #"{"tool":"claude","start":900,"end":1100,"used_pct":25,"tokens":100,"devices":{"synthetic":100},"approx":true,"current":true"#

private func cycle(adding extra: String = "") throws -> QuotaCycle {
    try JSONDecoder().decode(QuotaCycle.self, from: Data((cycleOpen + extra + "}").utf8))
}

@main enum QuotaDetailCheck {
    static func main() throws { try runChecks() }

    private static func runChecks() throws {
        try decodingCompatibility()
        try costDisplayAndProjection()
        try antigravityProjection()
        try resetMatching()
        try repositories()
    }

    // MARK: 解码兼容

    private static func decodingCompatibility() throws {
        let legacy = try cycle()
        try need(legacy.windowKind == nil && !legacy.isMonthly, "旧缓存的周期没有 window 字段，按周额度处理")
        try need(legacy.apiCost == nil && legacy.costLabel == nil && legacy.fullQuotaCost == nil, "旧缓存没有成本")

        let monthly = try cycle(adding: #","window":"month","cost":12.5"#)
        try need(monthly.isMonthly && monthly.costLabel == "$12.50", "月窗口应保留成本")
        let again = try JSONDecoder().decode(QuotaCycle.self, from: JSONEncoder().encode(monthly))
        try need(again.windowKind == "month", "月窗口经缓存编码再解码后仍在")

        try need(try cycle(adding: #","cost":null"#).apiCost == nil, "成本为 null 时兼容")
        for bad in ["true", #""12.5""#, "1e400", "NaN", "Infinity"] {
            let data = Data((cycleOpen + #","cost":"# + bad + "}").utf8)
            try need((try? JSONDecoder().decode(QuotaCycle.self, from: data)) == nil, "应拒绝非法成本 \(bad)")
        }
    }

    // MARK: 成本显示与外推

    private static func costDisplayAndProjection() throws {
        var priced = try cycle(adding: #","cost":12.5"#)
        try need(priced.costLabel == "$12.50" && priced.fullQuotaCost == 50, "数值成本与按 25% 外推")
        priced.apiCost = 0
        try need(priced.costLabel == "$0.00" && priced.fullQuotaCost == nil, "成本为 0 照常显示，但不外推")
        for bad in [-1.0, Double.nan, Double.infinity] {
            priced.apiCost = bad
            try need(priced.costLabel == nil && priced.fullQuotaCost == nil, "非法成本不显示")
        }
        priced.apiCost = Double.greatestFiniteMagnitude
        priced.usedPct = 3
        try need(priced.fullQuotaCost == nil, "外推溢出时不显示")

        var other = try cycle()
        other.usedPct = 2.99
        other.apiCost = 12.5
        try need(other.fullQuotaTokens == nil && other.fullQuotaCost == nil, "其他工具原有的 3% 门槛不变")
    }

    // MARK: Antigravity 外推

    private static func antigravityProjection() throws {
        var agy = try cycle()
        agy.toolID = "antigravity"
        agy.windowKind = "week"
        agy.windowID = "antigravity-gemini-weekly"
        agy.windowTitle = "Gemini 周"
        agy.usageScope = "local"
        agy.apiCost = 12.5
        agy.projectionAvailable = true
        try need(agy.windowKind == "week" && agy.fullQuotaTokens == 400, "Antigravity 与其他工具用同一套周外推")
        try need(agy.fullQuotaCost == 50, "Antigravity 的价格外推用同一个额度分母")

        var remembered = agy
        remembered.cachedReadingAt = 980
        let loaded = try JSONDecoder().decode(QuotaCycle.self, from: JSONEncoder().encode(remembered))
        try need(loaded.cachedReadingAt == 980 && loaded.usedPct == 25 && loaded.fullQuotaTokens == nil
             && loaded.fullQuotaCost == nil, "上次确认的额度保留时间戳，但不能驱动实时预测")
        try need(loaded.windowID == agy.windowID && loaded.usageScope == "local", "额度池身份和来源范围经缓存重载后仍在")

        agy.projectionAvailable = false
        try need(agy.fullQuotaTokens == nil && agy.fullQuotaCost == nil, "过期或不完整的读数不能产生预测")
        agy.projectionAvailable = true
        agy.usedPct = 2.99
        try need(agy.fullQuotaTokens == 3344, "Antigravity 在不足 3% 时也立即外推")
        try need(abs((agy.fullQuotaCost ?? 0) - 418.0602) < 0.001, "早期成本用同一个观测比例")
        agy.usedPct = 0.5
        try need(agy.fullQuotaTokens == 20000 && agy.fullQuotaCost == 2500, "很小的正读数直接给出 token 和成本估算")
        for bad in [0.0, -1.0, 101.0, Double.nan, Double.infinity] {
            agy.usedPct = bad
            try need(agy.fullQuotaTokens == nil && agy.fullQuotaCost == nil, "零或非法读数不能产生无限大的估算")
        }
        agy.usedPct = 3
        agy.tokens = Int.max
        try need(agy.fullQuotaTokens == nil, "token 极大时外推不能崩溃")
    }

    // MARK: 重置时间匹配

    private static func resetMatching() throws {
        let payload = QuotaDetailPayload(daily: [], cycles: [try cycle()], devices: [], missing: [], now: 1000)
        func hit(_ tool: String = "claude", end: Int?, at now: Int) -> Bool {
            payload.currentCycle(for: tool, endingAt: end, at: now) != nil
        }
        try need(hit(end: 1100, at: 1000), "重置时间吻合")
        try need(hit(end: 1160, at: 1000), "容忍正向 60 秒漂移")
        try need(hit(end: 1040, at: 1000), "容忍负向 60 秒漂移")
        try need(hit(end: 1220, at: 1000), "容忍到 120 秒边界")
        try need(!hit(end: 1221, at: 1000), "超过 120 秒漂移要拒绝")
        try need(!hit(end: 1300, at: 1000), "重置时间不同要拒绝")
        try need(!hit(end: 1160, at: 1120), "已过期的周期不能靠容差配上新读数")
        try need(!hit(end: nil, at: 1000), "没有重置时间")
        try need(!hit(end: 1100, at: 1100), "重置时间已到")
        try need(!hit(end: 1100, at: 899), "周期还没开始")
        try need(!hit("codex", end: 1100, at: 1000), "别的工具")
    }

    // MARK: 仓库

    private static func repositories() throws {
        let file = URL(fileURLWithPath: CommandLine.arguments[1])
        let untouched = try Data(contentsOf: file)

        let reopened = QuotaDetailSource(fileURL: file)
        reopened.rehydrateIfNeeded()
        try need(reopened.payload?.cycles.first?.usedPct == nil, "缓存里旧的历史峰值不能当作当前读数展示")
        try need(reopened.payload?.cycles.first?.tokens == 100, "恢复缓存要保留已记录的用量")

        let repoType = QuotaDetailSource.self
        repoType.fixtureMode = true
        let extraArgs = CommandLine.arguments
        if extraArgs.count > 2, extraArgs[2] == "no-fixture" {
            repoType.fixtureURL = nil
            let shared = QuotaDetailSource.shared
            shared.load()
            shared.load(force: true)
            try need(shared.payload == nil && UsageFeedLoader.calls == 0 && !shared.refreshing, "离屏时共享仓库不能读本机缓存，也不能采集")
            try need(try Data(contentsOf: file) == untouched, "没有假数据时绝不写盘")
            print("quota detail checks passed: no-fixture offline isolation", terminator: "\n")
            return
        }
        repoType.fixtureURL = file
        let shared = QuotaDetailSource.shared
        try need(shared.payload != nil, "共享仓库应载入假数据")
        shared.load()
        shared.load(force: true)
        try need(UsageFeedLoader.calls == 0 && !shared.refreshing, "只读的假数据不能触发采集")
        try need(try Data(contentsOf: file) == untouched, "假数据文件不能被覆盖")
        let missing = QuotaDetailSource(fileURL: file.appendingPathComponent("missing"), readOnly: true)
        missing.load(force: true)
        try need(missing.payload == nil && UsageFeedLoader.calls == 0, "没有假数据时不回退到真实路径")
        print("quota detail checks passed: optional scalar compatibility, malformed costs, finite display, 120-second live reset matching, read-only repository", terminator: "\n")
    }
}
