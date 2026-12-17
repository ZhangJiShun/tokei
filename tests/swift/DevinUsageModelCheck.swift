import Foundation

private struct Mismatch: Error, CustomStringConvertible {
    let description: String
}

private func require(_ ok: Bool, _ label: String) throws {
    guard ok else { throw Mismatch(description: label) }
}

private func decodeStat(_ json: String) throws -> DevinReport {
    try JSONDecoder().decode(DevinReport.self, from: Data(json.utf8))
}

/// 一个有数据的区间；其余区间用同样形状的空数据。
private func rangeJSON(models: String = "[]", inTok: Int = 0, out: Int = 0, cr: Int = 0,
                       cost: Double = 0, sessions: Int = 0, hit: Double = 0) -> String {
    #"{"hit":\#(hit),"in":\#(inTok),"out":\#(out),"cr":\#(cr),"cw":0,"reason":0,"cost":\#(cost),"sessions":\#(sessions),"models":\#(models)}"#
}

@main
enum DevinUsageModelCheckRun {
    static func main() throws {
        Lingo.forcedLanguage = AppLanguage.zh
        try bothSources()
        try messagePoolPlan()
        try emptyObject()
        print("devin usage model checks passed")
    }

    /// 命令行会话库的 token 与桌面端的套餐额度同时存在。
    private static func bothSources() throws {
        let model = #"[{"model_id":"swe-1-6-slow","name":"Swe 1 6 Slow","in":17370,"out":166,"cr":41664,"cw":0,"reason":0,"cost":0.42,"pin":0,"pout":0}]"#
        let today = rangeJSON(models: model, inTok: 17370, out: 166, cr: 41664, cost: 0.42, sessions: 1, hit: 70.5)
        let blank = rangeJSON()
        let stat = try decodeStat("""
        {"ranges":{"today":\(today),"yesterday":\(blank),"week":\(blank),"last_week":\(blank),
                   "month":\(blank),"year":\(blank),"all":\(blank)},
         "quota":{"available":true,"plan":"Devin Pro",
           "windows":[
             {"id":"devin-daily","title":"日额度","used_pct":2,"reset":1789372800,"window_minutes":1440,"usage_known":true},
             {"id":"devin-weekly","title":"周额度","used_pct":1,"reset":1789891200,"window_minutes":10080,"usage_known":true}],
           "details":[{"label":"超额余额","value":"$10.00"}],
           "source":"devin-app-cache","updated":1789912191,"stale":false}}
        """)

        let r = stat.periods.get(.today)
        try require(r.inputTokens == 17370 && r.outputTokens == 166, "今日输入输出")
        try require(r.cacheReadTokens == 41664 && r.cacheWriteTokens == 0, "今日缓存")
        try require(r.totalTokens == 17370 + 166 + 41664, "今日总数")
        try require(r.sessionCount == 1 && r.modelRows.count == 1, "会话与模型")

        let q = stat.quotaSnapshot
        try require(q.isAvailable && q.planName == "Devin Pro", "套餐")
        try require(q.quotaWindows.map(\.id) == ["devin-daily", "devin-weekly"], "窗口顺序")
        try require(q.quotaWindows.map(\.windowLengthMin) == [1440, 10080], "窗口长度")
        try require(!q.staleFlag && q.updatedEpoch == 1789912191, "快照新鲜度")
    }

    /// 免费套餐是一池消息数：没有周期、没有重置时刻。
    private static func messagePoolPlan() throws {
        let stat = try decodeStat("""
        {"quota":{"available":true,"plan":"Devin Free",
          "windows":[{"id":"devin-messages","title":"消息额度","used_pct":30,
                      "usage_known":true,"detail":"剩余 1,750 / 2,500 条"}],
          "source":"devin-app-cache","updated":1789912191,"stale":true}}
        """)
        let w = stat.quotaSnapshot.quotaWindows
        try require(w.count == 1, "只有一个窗口")
        try require(w[0].windowLengthMin == nil && w[0].resetEpoch == nil, "无周期无重置")
        try require(stat.quotaSnapshot.staleFlag, "过期标记")
        try require(stat.periods.get(.today).totalTokens == 0, "缺 ranges 时解码为空")
    }

    /// 旧版脚本配新版 App：两半都缺也不能解码失败。
    private static func emptyObject() throws {
        let stat = try decodeStat("{}")
        try require(!stat.quotaSnapshot.isAvailable, "缺 quota")
        try require(stat.periods.get(.all).totalTokens == 0, "缺 ranges")
    }
}
