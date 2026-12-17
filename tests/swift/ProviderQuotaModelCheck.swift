import Foundation

// 第三方额度模型的检查：解码（完整 / 空 / 容错）、用量区间、Grok Bot、Gemini 区间是否算有用量、
// 写入额度轨迹时哪些窗口可以记、单个窗口过期的处理。

private struct Unmet: Error { let what: String }
private func must(_ ok: @autoclosure () -> Bool, _ what: String) throws {
    if !ok() { throw Unmet(what: what) }
}

private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(json.utf8))
}

/// 六个区间里除了指定的，其余都用同一段内容。
private func sixRanges(_ overrides: [String: String] = [:], fill: String) -> String {
    let names = ["today", "yesterday", "week", "last_week", "month", "year"]
    return "{" + names.map { "\"\($0)\": \(overrides[$0] ?? fill)" }.joined(separator: ", ") + "}"
}

@main
enum ProviderQuotaModelCheckRun {
    static func main() throws {
        // 下面断言中文文案：固定界面语言，换台英文系统的机器跑也一样。
        Lingo.forcedLanguage = AppLanguage.zh
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.count == 2, arguments[0] == "--collector-output" {
            try disabledProvidersDecode(URL(fileURLWithPath: arguments[1]))
            print("collector output: disabled providers OK")
            return
        }
        try fullQuota()
        try emptyQuota()
        try grokBot()
        try geminiRanges()
        try historySamples()
        try perWindowStale()
        print("provider quota model checks passed")
    }

    /// 采集器在全新用户目录里跑出的完整输出：没启用的几个第三方额度都应解码成「不可用」。
    private static func disabledProvidersDecode(_ file: URL) throws {
        let usage = try JSONDecoder().decode(UsageSnapshot.self, from: Data(contentsOf: file))
        try must(!usage.cursorStat.isAvailable, "未启用的 Cursor 应解码为不可用")
        try must(!usage.zedStat.isAvailable, "未启用的 Zed 应解码为不可用")
        try must(!usage.sub2apiStat.isAvailable, "未启用的 Sub2API 应解码为不可用")
        try must(!usage.zaiStat.isAvailable, "未启用的 z.ai 应解码为不可用")
    }

    private static func fullQuota() throws {
        let today = #"{"tokens": 205, "in": 140, "out": 25, "cr": 30, "cw": 10, "requests": 2, "cost": 0.15, "models": [{"name": "GPT-5.6 Sol", "tokens": 205}]}"#
        let json = """
        {"available": true, "plan": "Pro", "account": "user@example.com",
         "windows": [{"id": "weekly", "title": "周额度", "used_pct": 35.5, "reset": 1788220800,
                      "window_minutes": 10080, "detail": "35.5 / 100", "usage_known": true}],
         "details": [{"label": "余额", "value": "$42.50", "secondary": "USD"}],
         "usage": {"ranges": \(sixRanges(["today": today, "year": #"{"coverage": "近30天"}"#], fill: "{}"))},
         "source": "fixture", "updated": 1787702400, "stale": false}
        """
        let quota = try decode(ProviderQuotaReport.self, json)
        try must(quota.isAvailable && quota.planName == "Pro", "可用状态与套餐")
        try must(quota.quotaWindows.first?.usedShare == 35.5, "窗口已用百分比")
        try must(quota.quotaWindows.first?.windowLengthMin == 10080, "窗口时长")
        try must(quota.detailRows.first?.secondaryText == "USD", "明细的次要文字")
        let used = quota.usageStats?.periods
        try must(used?.today.totalTokens == 205, "用量 token 合计")
        try must(used?.today.requestCount == 2, "用量请求数")
        try must(used?.today.modelRows.first?.tokensReported == 205, "按模型的 token")
        try must(used?.year.coverageNote == "近30天", "区间覆盖范围说明")
    }

    private static func emptyQuota() throws {
        let blank = try decode(ProviderQuotaReport.self, "{}")
        try must(!blank.isAvailable, "空对象应为不可用")
        try must(blank.quotaWindows.isEmpty && blank.detailRows.isEmpty, "空对象没有窗口和明细")
    }

    private static func grokBot() throws {
        let json = """
        {"ranges": \(sixRanges(["today": #"{"sessions": 1, "calls": 2, "turns": 2, "tools": 1, "duration": 4}"#], fill: "{}")),
         "quota": {"available": true, "plan": "X Premium+",
                   "windows": [{"id": "grok-bot-period", "title": "本周期额度", "used_pct": 12.5}]}}
        """
        let stat = try decode(GrokBotReport.self, json)
        try must(stat.periods.today.callCount == 2, "Grok Bot 回复次数")
        try must(stat.periods.today.toolCallCount == 1, "Grok Bot 工具调用数")
        try must(stat.quotaSnapshot.quotaWindows.first?.usedShare == 12.5, "Grok Bot 额度")
    }

    private static func geminiRanges() throws {
        let nothing = #"{"hit": 0, "in": 0, "out": 0, "cached": 0, "thoughts": 0, "cost": 0, "models": [], "sessions": 0}"#
        let some = #"{"hit": 75, "in": 100, "out": 20, "cached": 30, "thoughts": 10, "cost": 1.25, "models": [], "sessions": 1}"#
        let ranges = try decode(GeminiSpans.self, sixRanges(
            ["today": nothing, "last_week": nothing], fill: some))
        try must(!ranges.get(.today).hasUsage, "所选区间为空时，Gemini 卡片应保持隐藏")
        try must(ranges.get(.yesterday).hasUsage, "所选区间有用量时，Gemini 卡片应出现")
        try must(ranges.get(.yesterday).totalTokens == 160, "Gemini 所选区间的合计")
    }

    private static func historySamples() throws {
        let json = """
        {"stale":false,"available":true,"windows":[
          {"id":"full","used_pct":0,"reset":2001}, {"id":"empty","used_pct":100},
          {"id":"expired","used_pct":30,"reset":2000}, {"id":"unknown","used_pct":0,"usage_known":false},
          {"id":"missing"}, {"id":"invalid","used_pct":-1}, {"id":"invalid-high","used_pct":101},
          {"id":"","used_pct":20}]}
        """
        let quota = try decode(ProviderQuotaReport.self, json)
        let noon = Date(timeIntervalSince1970: 2000)
        try must(quota.remainingByWindow(at: noon) == ["full": 100, "empty": 0], "只记已知且未过期的读数；真实的 0 和 100 要保留")
        var copy = quota
        copy.staleFlag = true
        try must(copy.remainingByWindow(at: noon).isEmpty, "过期的额度不能当成新采样")
        copy.staleFlag = false
        copy.isAvailable = false
        try must(copy.remainingByWindow(at: noon).isEmpty, "不可用的额度要跳过")
    }

    private static func perWindowStale() throws {
        let json = """
        {"available":true,"stale":false,"updated":2000,"windows":[
          {"id":"antigravity-gemini-5h","used_pct":11,"reset":3000,"updated":1990,"stale":false},
          {"id":"antigravity-gemini-weekly","used_pct":0,"reset":9000,"updated":1000,"stale":true}]}
        """
        let quota = try decode(ProviderQuotaReport.self, json)
        let (fresh, old) = (quota.quotaWindows[0], quota.quotaWindows[1])
        try must(quota.quotaWindows.count == 2 && old.staleFlag == true, "单个窗口的过期字段要能解码")
        try must(!quota.windowIsStale(fresh), "新鲜窗口保持新鲜")
        try must(quota.windowIsStale(old), "过期窗口要报告过期")
        try must(quota.windowUpdated(old) == 1000, "窗口更新时间优先取窗口自己的")
        try must(quota.remainingByWindow(at: Date(timeIntervalSince1970: 2000)) == ["antigravity-gemini-5h": 89],
                 "记录剩余量时跳过单窗口过期的条目")
    }
}
