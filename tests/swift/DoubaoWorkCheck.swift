import Foundation
import AppKit

// 豆包工作的检查：解码容错、会话编号的并集合并、额度读数与额度包、多设备同步去重、分享文字。

private struct Broken: Error { let why: String }
private func ensure(_ ok: @autoclosure () throws -> Bool, _ why: String) throws {
    if !(try ok()) { throw Broken(why: why) }
}

/// 三个互不相同的会话编号（真实数据里是 64 位十六进制摘要）。
private let idA = String(repeating: "a", count: 64)
private let idB = String(repeating: "b", count: 64)
private let idC = String(repeating: "c", count: 64)

/// 造一份 Usage：所有工具全是零，只有 doubaowork 按传入内容放（不传就是旧版没有这一项的快照）。
private func usage(doubao: Any? = nil) throws -> UsageSnapshot {
    let zeros: [String: Any] = [
        "hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "cached": 0, "reason": 0, "thoughts": 0,
        "tokens": 0, "cost": 0, "models": [], "sessions": 0, "tasks": 0, "completed": 0, "failed": 0,
    ]
    let everyRange = Dictionary(uniqueKeysWithValues: TimeSpan.allCases.map { ($0.rawValue, zeros) })
    var root: [String: Any] = [:]
    for name in ["claude", "codex", "gemini", "grok", "hermes", "openclaw", "opencode"] {
        root[name] = ["ranges": everyRange]
    }
    root["claude"] = ["ranges": everyRange, "session_name": "", "session_total": 0]
    if let doubao { root["doubaowork"] = doubao }
    return try UsageSnapshot.decode(from: JSONSerialization.data(withJSONObject: root))
}

/// 豆包本地缓存的统计：今天（可选）、今年、累计都是同一批会话。
private func activity(_ ids: [String], includeToday: Bool = true) -> [String: Any] {
    let range: [String: Any] = ["sessions": ids.count, "session_ids": ids]
    let empty: [String: Any] = ["sessions": 0, "session_ids": []]
    return ["ranges": ["today": includeToday ? range : empty, "year": range, "all": range],
            "source": "doubaowork-local-cache", "updated": 100]
}

private func quotaReading(at epoch: Int) -> [String: Any] {
    ["version": 1, "status": "connected", "updated": epoch,
     "windows": [["window_type": 2, "used_percent": 20, "start_time_ms": (epoch - 1000) * 1000,
                  "end_time_ms": (epoch + 604_800) * 1000, "less_than_one_percent": false]]]
}

private func asPeer(_ u: UsageSnapshot, at now: Date, named id: String = "peer") -> PeerDevice {
    let bounds = Dictionary(uniqueKeysWithValues: SyncManager.currentRangeBounds(now: now).map { ($0.key.rawValue, $0.value) })
    return PeerDevice(deviceId: id, lastSync: now, usage: u, rangeBounds: bounds)
}

@main
struct DoubaoWorkCheck {
    @MainActor
    static func main() throws {
        L10n.forcedLanguage = AppLanguage.zh
        let empty = try usage()
        try decoding(empty: empty)
        let union = try sessionUnion()
        let (local, remote, now) = (try usage(doubao: activity([idA, idB])), try usage(doubao: activity([idB, idC])),
                                    ISO8601DateFormatter().date(from: "2026-10-29T12:00:00Z")!)
        try quotaReadings(local: local, remote: remote, now: now)
        let merged = try deviceSync(empty: empty, local: local, remote: remote, now: now, union: union)
        try shareText(empty: empty, merged: merged)
        try packages()
        print("Doubao Work decoding, sync union and zero-period summary checks passed")
    }

    // MARK: 解码

    private static func decoding(empty: UsageSnapshot) throws {
        try ensure(!empty.doubaoWorkStat.hasAnyActivity, "旧快照没有这一项时应是空的")
        for junk: Any in [NSNull(), "malformed", ["ranges": NSNull()]] {
            try ensure(!(try usage(doubao: junk)).doubaoWorkStat.hasAnyActivity, "可选数据损坏不能连累整个 Usage 解码")
        }
        let partial = try usage(doubao: ["ranges": ["today": "bad", "year": ["sessions": 2]],
                                         "source": NSNull(), "updated": "bad"])
        try ensure(partial.doubaoWorkStat.hasAnyActivity, "缺会话编号时仍要保留较早的计数")
        try ensure(partial.doubaoWorkStat.periods.today.sessionCount == 0, "损坏的区间各自回落到默认值")
        try ensure(partial.doubaoWorkStat.periods.get(.all).sessionCount == 2, "旧数据的「累计」回落到「今年」")
        try ensure(partial.doubaoWorkStat.updatedEpoch == nil, "无效时间戳按未知处理")
    }

    // MARK: 会话编号并集

    private static func sessionUnion() throws -> DoubaoWorkSpan {
        let left = DoubaoWorkSpan(sessionCount: 2, sessionIDs: [idB, idA, idA])
        let right = DoubaoWorkSpan(sessionCount: 2, sessionIDs: [idB, idC])
        let both = left.merged(with: right)
        try ensure(both.sessionCount == 3 && both.sessionIDs == [idA, idB, idC], "编号有重叠时应取并集")
        try ensure(both.merged(with: left) == both, "重复合并结果不变")
        try ensure(left.merged(with: right) == right.merged(with: left), "合并与顺序无关")
        try ensure(DoubaoWorkSpan().merged(with: left) == left, "空的旧区间是单位元")

        let countOnly = DoubaoWorkSpan(sessionCount: 8)
        try ensure(countOnly.merged(with: left).sessionCount == 8, "缺编号时取较大值，绝不相加")
        try ensure(countOnly.merged(with: left).sessionIDs == nil, "退回计数时要保留「不确定」")
        try ensure(DoubaoWorkSpan(sessionCount: 4, sessionIDs: [idA]).merged(with: right).sessionCount == 4, "编号不全时取较大值")
        let wrongType = try JSONDecoder().decode(DoubaoWorkSpan.self, from: Data(#"{"sessions":6,"session_ids":[42]}"#.utf8))
        try ensure(wrongType.merged(with: left).sessionCount == 6, "编号类型不对时退回计数")
        let raw = DoubaoWorkSpan(sessionCount: 5, sessionIDs: ["raw-conversation-id"])
        try ensure(raw.sessionIDs == nil && raw.merged(with: right).sessionCount == 5, "不是摘要的编号不能当作完整")
        return both
    }

    // MARK: 额度读数

    private static func quotaReadings(local: UsageSnapshot, remote: UsageSnapshot, now: Date) throws {
        let epoch = Int(now.timeIntervalSince1970.rounded(.down))
        let reading = quotaReading(at: epoch)
        var stat = activity([idA, idB])
        stat["quota"] = reading
        let withQuota = try usage(doubao: stat)
        let quota = withQuota.doubaoWorkStat.quotaSnapshot!
        try ensure(quota.isRecent(now: now), "新鲜的额度时间戳要保留")
        try ensure(quota.quotaWindows[0].remainingPoints == 80 && quota.quotaWindows[0].resetEpoch == epoch + 604_800,
                   "额度是百分比，重置时间的毫秒只换算一次")
        try ensure(!quota.isRecent(now: now.addingTimeInterval(1801)), "过久的读数应算过期")
        try ensure(quota.quotaWindows[0].resetHasPassed(now: now.addingTimeInterval(604_801)), "过了结束时间的窗口应算已重置")
        try ensure(try usage(doubao: ["quota": reading]).doubaoWorkStat.hasAnyActivity, "已连接的额度即使没有会话缓存也要显示")

        let foreign = SyncManager.merge(local: local, peers: [asPeer(withQuota, at: now)], now: now)
        try ensure(foreign.doubaoWorkStat.quotaSnapshot == nil, "别的设备的账号额度不能顶替本机账号")
        let kept = SyncManager.merge(local: withQuota, peers: [asPeer(remote, at: now)], now: now)
        try ensure(kept.doubaoWorkStat.quotaSnapshot?.quotaWindows.first?.remainingPoints == 80, "多设备合并要保留本机额度，且不能把百分比相加")

        var invalid = reading
        invalid["windows"] = [["window_type": 2, "used_percent": 101, "start_time_ms": 0, "end_time_ms": 0,
                               "less_than_one_percent": false]]
        var badStat = activity([idA])
        badStat["quota"] = invalid
        try ensure(try usage(doubao: badStat).doubaoWorkStat.quotaSnapshot == nil, "无效额度不能连累会话历史，也不能编出剩余量")
    }

    // MARK: 多设备同步

    private static func deviceSync(empty: UsageSnapshot, local: UsageSnapshot, remote: UsageSnapshot, now: Date,
                                   union: DoubaoWorkSpan) throws -> UsageSnapshot {
        let peers = [asPeer(remote, at: now)]
        let combined = SyncManager.merge(local: local, peers: peers, now: now)
        for key in [TimeSpan.today, .year, .all] {
            try ensure(combined.doubaoWorkStat.periods.get(key).sessionCount == 3, "同步后 \(key) 应去重")
        }
        try ensure(local.doubaoWorkStat.periods.today.sessionCount == 2, "合并全部设备不能改动本机快照")
        let again = SyncManager.merge(local: combined, peers: peers, now: now)
        try ensure(again.doubaoWorkStat.periods.today == combined.doubaoWorkStat.periods.today, "重复喂同一份对端数据不能让计数虚高")

        let first = SyncManager.merge(local: empty, peers: [asPeer(local, at: now), asPeer(remote, at: now, named: "second")], now: now)
        try ensure(first.doubaoWorkStat.periods.today.sessionCount == 3, "本机为空时，两台对端的缓存应取并集")
        let swapped = SyncManager.merge(local: empty, peers: [asPeer(remote, at: now), asPeer(local, at: now, named: "second")], now: now)
        try ensure(swapped.doubaoWorkStat.periods.today == first.doubaoWorkStat.periods.today, "对端顺序不能影响并集")

        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
        let rolled = SyncManager.merge(local: empty, peers: [asPeer(remote, at: yesterday)], now: now)
        try ensure(rolled.doubaoWorkStat.periods.today.sessionCount == 0 && rolled.doubaoWorkStat.periods.yesterday.sessionCount == 2,
                   "对端的日区间要按现有日期边界归位")
        let legacyPeer = try usage(doubao: ["ranges": ["today": ["sessions": 8]]])
        try ensure(SyncManager.merge(local: local, peers: [asPeer(legacyPeer, at: now)], now: now)
                    .doubaoWorkStat.periods.today.sessionCount == 8, "对端是旧数据时按较大值合并")

        let again2 = try UsageSnapshot.decode(from: JSONEncoder().encode(combined))
        try ensure(again2.doubaoWorkStat.periods.today == union, "编码再解码要保留并集后的编号")
        let keys = try (JSONSerialization.jsonObject(with: JSONEncoder().encode(combined.doubaoWorkStat)) as! [String: Any]).keys
        try ensure(Set(keys) == ["ranges", "source", "updated"], "活动统计不能编码出虚构的用量字段")
        return combined
    }

    // MARK: 分享文字

    private static func shareText(empty: UsageSnapshot, merged: UsageSnapshot) throws {
        let zeroToday = try usage(doubao: activity([idA, idB], includeToday: false))
        try ensure(zeroToday.doubaoWorkStat.hasAnyActivity && zeroToday.doubaoWorkStat.periods.today.sessionCount == 0,
                   "已有会话时，今天为零的卡片也要保持活跃")
        func line(_ u: UsageSnapshot, _ r: TimeSpan, _ vis: UsageToolVisibility = .allVisible) -> UsageSummaryBuilder.Line? {
            UsageSummaryBuilder.line(forToolID: "doubaowork", usage: u, range: r, visibility: vis)
        }
        let today = line(zeroToday, .today)!
        try ensure(today.sessions == 0 && today.activityLabel == "今日 新建会话", "分享要保留所选的零值区间")
        let noMetrics = today.tokens == nil && today.cost == nil && today.cost_cny == nil && today.calls == nil
            && today.input == nil && today.output == nil && today.reason == nil && today.hit == nil
        try ensure(noMetrics, "活动类分享不能编出 token、成本、调用次数")
        try ensure(today.sourceCaption == DoubaoWorkReport.provenanceNote, "分享要说明指标的局限")
        let cumulative = line(zeroToday, .all)!
        try ensure(cumulative.sessions == 2 && cumulative.activityLabel == "累计会话", "「全部」用累计会话")

        var live = activity([idA, idB])
        live["quota"] = quotaReading(at: Int(Date().timeIntervalSince1970))
        let withQuota = line(try usage(doubao: live), .today)!
        try ensure(withQuota.extra?.contains("80%") == true && withQuota.tokens == nil, "分享要带真实的额度百分比，且不编 token")

        let copied = UsageSummaryBuilder.text(usage: zeroToday, range: .today, visibility: .allVisible)
        try ensure(copied.contains("Doubao Work  0 今日 新建会话"), "纯文本要写出实际展示的指标")
        try ensure(!copied.contains("0 tok") && !copied.contains("成本") && !copied.contains("调用"), "纯文本不能编出用量")
        var withoutDoubao = UsageToolVisibility.allVisible
        withoutDoubao.doubaoWork = false
        try ensure(line(zeroToday, .today, withoutDoubao) == nil, "隐藏的卡片不能出现在分享里")
        try ensure(line(empty, .today) == nil, "旧的空快照不能生成分享卡片")
        try ensure(UsageCardOrdering.tokens(for: "doubaowork", usage: merged, range: .today) == 0, "总量未知，排序时按 0")
        let totals = UsageSummaryBuilder.totals(for: [cumulative])
        try ensure(totals.sessions == 2 && totals.calls == 0 && totals.tokens == 0 && totals.cost == 0, "活动不能抬高 token 和成本合计")
    }

    // MARK: 额度包（免费体验 / 赠送）

    private static func packages() throws {
        let granted: [String: Any] = [
            "total": 14443,
            "summaries": [["category": 1, "remaining": 7200], ["category": 3, "remaining": 7243]],
            "items": [["name": "活动赠送额度", "category": 3, "used": 57, "total": 200, "used_percent": 28.5,
                       "end_time_ms": 1_796_874_780_000, "time_type": 2],
                      ["name": "小豆体验套餐", "category": 1, "used": 0, "total": 7200, "used_percent": 0,
                       "end_time_ms": 1_798_256_400_000, "time_type": 2]],
            "has_more": true,
        ]
        var stat = activity([idA])
        stat["quota"] = ["version": 1, "status": "connected", "updated": 1_800_000_000, "windows": [], "balance": granted]
        let parsed = try usage(doubao: stat)
        guard let balance = parsed.doubaoWorkStat.quotaSnapshot?.balance else { throw Broken(why: "额度包应能解码") }
        try ensure(parsed.doubaoWorkStat.quotaSnapshot?.packageOnly == true, "只有额度包、没有窗口的快照")
        try ensure(balance.isAvailable == 14443, "可用点数取官方给的总数")
        try ensure(balance.itemsByExpiry.first?.name == "活动赠送额度", "按到期先后排序")
        try ensure(balance.itemsByExpiry.first?.remainingPoints == 143, "剩余 = 总量 − 已用")
        try ensure(balance.restRemaining(after: 2) == 7100, "其余合计 = 总量 − 已列出的")
        try ensure(abs((balance.remainingPercent ?? 0) - 14443.0 / 14500.0 * 100) < 0.01, "进度条 = 可用 / 已发放")
        try ensure(balance.summaryText == "套餐 7,200 · 赠送 7,243", "汇总文字")

        var bad = activity([idA])
        bad["quota"] = ["version": 1, "status": "connected", "updated": 1_800_000_000, "windows": [],
                        "balance": ["total": -1, "summaries": [], "items": [], "has_more": false]]
        try ensure(try usage(doubao: bad).doubaoWorkStat.quotaSnapshot == nil, "额度包数据无效时整份快照作废")
    }
}
