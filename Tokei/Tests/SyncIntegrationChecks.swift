import Foundation
import Darwin

// 多设备同步层的集成检查：合并规则、对端快照读取、配置文件、以及真实 Git 仓库里的同步事务。
// 行为规格见 docs/app-spec/sync.md；由 Tokei/Tests/run-sync-integration-checks.sh 编译运行。

private struct Failure: Error, CustomStringConvertible {
    var description: String
}

private func require(_ condition: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String) throws {
    if try !condition() { throw Failure(description: message()) }
}

// MARK: - 运行入口

@main
private enum SyncIntegrationChecks {
    static func main() throws {
        let args = CommandLine.arguments
        if args.count == 3, args[1] == ChildMode.identity {
            try IsolatedConfig.childRejectsIdentityChange(home: URL(fileURLWithPath: args[2]))
            return
        }
        if args.count == 3, args[1] == ChildMode.fields {
            try IsolatedConfig.childKeepsOtherFields(home: URL(fileURLWithPath: args[2]))
            return
        }
        defer { Scratch.removeAll() }

        let checks: [(String, () throws -> Void)] = [
            ("千问办公绝对额度解码", MergeChecks.qwenWorkAbsoluteQuota),
            ("Claude 额度：采用与先后", MergeChecks.claudeQuotaAdoption),
            ("Claude 额度：合并时按现在重算过期", MergeChecks.claudeQuotaFreshness),
            ("Claude 额度：整组替换", MergeChecks.claudeQuotaWholeGroup),
            ("Claude 额度：平手与多台对端", MergeChecks.claudeQuotaTiesAndOrder),
            ("Claude 联网工具次数与老快照", MergeChecks.claudeWebToolCounts),
            ("区间按边界对齐", MergeChecks.periodsAlignByBoundary),
            ("Grok Bot 额度择优", MergeChecks.providerQuotaChoice),
            ("模型名列表合并", MergeChecks.modelNameUnion),
            ("对端坏文件各自报告", PeerChecks.badFilesReportedSeparately),
            ("对端：跳过本机、缓存与更新", PeerChecks.skipsOwnFileAndRefreshes),
            ("配置：拒绝改设备名", IsolatedConfig.parentRejectsIdentityChange),
            ("配置：保留其它键", IsolatedConfig.parentKeepsOtherFields),
            ("设备名校验", TransactionChecks.invalidDeviceNames),
            ("事务环境变量清理", TransactionChecks.environmentIsSanitized),
            ("外部 rebase：快照前停止", TransactionChecks.foreignRebaseStops),
            ("detached HEAD：快照前停止", TransactionChecks.detachedHeadStops),
            ("仓库锁：第二个事务忙", TransactionChecks.secondTransactionIsBusy),
            ("仓库锁：无监督进程时也忙", TransactionChecks.lockfPathIsBusy),
            ("推送竞争：重试并保留两台设备", TransactionChecks.pushRaceRetries),
            ("待推送历史改了对端：拒绝", TransactionChecks.unsafeHistoryRejected),
            ("对端快照有未提交改动：保留并拒绝", TransactionChecks.peerEditsPreserved),
            ("多余的未跟踪文件：拒绝", TransactionChecks.strayFileRejected),
            ("标记不符：保留 rebase 现场", TransactionChecks.mismatchedMarkerKeepsRebase),
            ("标记相符：仍保留 rebase 现场", TransactionChecks.matchingMarkerKeepsRebase),
            ("遗留合法标记且无 rebase：清掉继续", TransactionChecks.leftoverMarkerIsCleared),
            ("监督进程超时结束事务", TransactionChecks.supervisorTimesOut),
            ("监督进程收拾忽略 TERM 的孙进程", TransactionChecks.supervisorKillsOrphan),
            ("不跑 pre-push 钩子", TransactionChecks.prePushHookSkipped),
            ("不跑 reference-transaction 钩子", TransactionChecks.referenceHookSkipped),
            ("不调用提交签名", TransactionChecks.signingSkipped),
            ("审计后 HEAD 被挪：不推未审计提交", TransactionChecks.headDriftNotPushed),
            ("继承的 GIT_DIR / ZDOTDIR 不能改道", TransactionChecks.inheritedRedirectIgnored),
        ]
        for (name, check) in checks {
            do {
                try check()
            } catch {
                FileHandle.standardError.write(Data("FAILED [\(name)]: \(error)\n".utf8))
                throw error
            }
        }
        print("SyncManager integration checks passed: \(checks.count)")
    }
}

private enum ChildMode {
    static let identity = "--isolated-config-identity-check"
    static let fields = "--isolated-config-fields-check"
}

// MARK: - 用量样本

private enum Sample {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static var seconds: Int { Int(now.timeIntervalSince1970) }

    /// Usage 必需的 7 个工具、各区间为零；Claude 今日输入可调。
    static func usage(claudeTodayIn: Int = 0, _ edit: (inout ClaudeReport) -> Void = { _ in }) throws -> UsageSnapshot {
        let zero: [String: Any] = ["hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "cached": 0,
                                   "thoughts": 0, "reason": 0, "cost": 0, "sessions": 0, "models": [],
                                   "tasks": 0, "completed": 0, "failed": 0, "tokens": 0]
        var ranges = Dictionary(uniqueKeysWithValues: TimeSpan.allCases.map { ($0.rawValue, zero) })
        var payload: [String: Any] = [:]
        for tool in ["codex", "gemini", "grok", "hermes", "openclaw", "opencode"] {
            payload[tool] = ["ranges": ranges]
        }
        var today = zero
        today["in"] = claudeTodayIn
        ranges["today"] = today
        payload["claude"] = ["ranges": ranges, "session_name": "", "session_total": 0]
        var usage = try UsageSnapshot.decode(from: JSONSerialization.data(withJSONObject: payload))
        edit(&usage.claudeStat)
        return usage
    }

    static func peer(_ id: String, _ usage: UsageSnapshot, writtenAt: Date = now) -> PeerDevice {
        let bounds = SyncManager.currentRangeBounds(now: writtenAt)
        return PeerDevice(deviceId: id, lastSync: writtenAt, usage: usage,
                          rangeBounds: Dictionary(uniqueKeysWithValues: bounds.map { ($0.key.rawValue, $0.value) }))
    }

    static func merged(_ local: UsageSnapshot, _ peers: PeerDevice...) -> UsageSnapshot {
        SyncManager.merge(local: local, peers: peers, now: now)
    }
}

// MARK: - 合并

private enum MergeChecks {
    static func qwenWorkAbsoluteQuota() throws {
        let json = #"""
        {"available": true, "remaining": 2100, "remaining_pct": null, "exceeded": false, "is_team": false,
         "segments": [{"id": "plan", "kind": "plan_credits", "total": 0, "used": 0, "remaining": 2100,
                       "percentage_used": null, "unit": "credits"}],
         "source": "mcp", "updated": 1786650000, "stale": false}
        """#
        let quota = try JSONDecoder().decode(QwenWorkQuotaReport.self, from: Data(json.utf8))
        try require(quota.isAvailable && quota.remainingPoints == 2100, "绝对余额没解成可用 2100")
        try require(quota.remainingPercentage == nil, "没有百分比却解出了百分比")
        try require(quota.segmentRows.count == 1 && quota.segmentRows[0].totalPoints == 0
                        && quota.segmentRows[0].usedPercentage == nil, "total=0 的余额段变了")
    }

    static func claudeQuotaAdoption() throws {
        let fresh = Sample.seconds - 60
        let peerUsage = try Sample.usage(claudeTodayIn: 50) {
            $0.fiveHourPct = 40; $0.fiveHourResetAt = Sample.seconds + 3600
            $0.weekPct = 60; $0.weekResetAt = Sample.seconds + 86400
            $0.fableWeekPct = 20; $0.fableWeekResetAt = Sample.seconds + 86400
            $0.quotaUpdatedAt = fresh
        }
        // 本机没额度：用对端的，token 照常相加
        let adopted = Sample.merged(try Sample.usage(claudeTodayIn: 100), Sample.peer("cloud", peerUsage))
        try require(adopted.claudeStat.fiveHourPct == 40 && adopted.claudeStat.weekPct == 60 && adopted.claudeStat.fableWeekPct == 20
                        && adopted.claudeStat.quotaUpdatedAt == fresh, "本机没额度时没采用对端额度")
        try require([adopted.claudeStat.fiveHourStale, adopted.claudeStat.weekStale, adopted.claudeStat.fableWeekStale] == [false, false, false],
                    "新鲜的对端额度被标成过期")
        try require(adopted.claudeStat.periods.today.inputTokens == 150, "采用额度时 token 没合并：\(adopted.claudeStat.periods.today.inputTokens)")

        // 对端没额度（哪怕更新）：不能把本机的清掉
        let mine = try Sample.usage { $0.fiveHourPct = 10; $0.weekPct = 20; $0.quotaUpdatedAt = fresh }
        let empty = try Sample.usage { $0.quotaUpdatedAt = fresh + 100 }
        let kept = Sample.merged(mine, Sample.peer("cloud", empty))
        try require(kept.claudeStat.fiveHourPct == 10 && kept.claudeStat.weekPct == 20 && kept.claudeStat.quotaUpdatedAt == fresh,
                    "没额度的对端覆盖了本机额度")

        // 对端更新就换，更旧就不换
        let older = try Sample.usage { $0.fiveHourPct = 10; $0.weekPct = 20; $0.quotaUpdatedAt = fresh - 600 }
        try require(Sample.merged(older, Sample.peer("cloud", peerUsage)).claudeStat.fiveHourPct == 40, "更新的对端额度没被采用")
        let newer = try Sample.usage { $0.fiveHourPct = 10; $0.weekPct = 20; $0.quotaUpdatedAt = fresh + 30 }
        let stay = Sample.merged(newer, Sample.peer("cloud", peerUsage)).claudeStat
        try require(stay.fiveHourPct == 10 && stay.weekPct == 20 && stay.quotaUpdatedAt == fresh + 30, "更旧的对端额度盖掉了本机")
    }

    static func claudeQuotaFreshness() throws {
        let none = try Sample.usage()
        func adopt(_ edit: (inout ClaudeReport) -> Void) throws -> ClaudeReport {
            Sample.merged(none, Sample.peer("cloud", try Sample.usage(edit))).claudeStat
        }
        // 写入时说没过期，但已是 31 分钟前：按现在算过期；没值的窗口不算过期
        let aged = try adopt {
            $0.fiveHourPct = 40; $0.fiveHourResetAt = Sample.seconds + 3600; $0.fiveHourStale = false
            $0.weekPct = 60; $0.weekResetAt = Sample.seconds + 86400; $0.weekStale = false
            $0.fableWeekStale = false; $0.quotaUpdatedAt = Sample.seconds - 31 * 60
        }
        try require(aged.fiveHourPct == 40 && aged.fiveHourStale == true && aged.weekStale == true, "31 分钟前的额度没标过期")
        try require(aged.fableWeekStale == false, "没值的窗口被标成过期")
        // 29 分钟前还算新
        let recent = try adopt { $0.fiveHourPct = 40; $0.fiveHourResetAt = Sample.seconds + 3600; $0.quotaUpdatedAt = Sample.seconds - 29 * 60 }
        try require(recent.fiveHourStale == false, "29 分钟前的额度被标成过期")
        // 快照自己标了过期、其实还新：以现在为准
        let relabeled = try adopt {
            $0.fiveHourPct = 40; $0.fiveHourResetAt = Sample.seconds + 3600; $0.fiveHourStale = true; $0.quotaUpdatedAt = Sample.seconds - 60
        }
        try require(relabeled.fiveHourStale == false, "沿用了快照里的旧过期标记")
        // 数据新但 5 小时窗口已过 reset：只有它过期
        let reset = try adopt {
            $0.fiveHourPct = 90; $0.fiveHourResetAt = Sample.seconds - 1
            $0.weekPct = 60; $0.weekResetAt = Sample.seconds + 86400
            $0.quotaUpdatedAt = Sample.seconds - 60
        }
        try require(reset.fiveHourStale == true && reset.weekStale == false, "reset 已过的判断串到了别的窗口")
        // 没有 q_updated 当过期
        let undated = try adopt { $0.fiveHourPct = 40; $0.fiveHourResetAt = Sample.seconds + 3600 }
        try require(undated.fiveHourStale == true, "没有 q_updated 的额度没标过期")
    }

    static func claudeQuotaWholeGroup() throws {
        let fresh = Sample.seconds - 60
        let mine = try Sample.usage {
            $0.fiveHourPct = 11; $0.fiveHourResetAt = Sample.seconds + 111; $0.fiveHourStale = false
            $0.weekPct = 22; $0.weekResetAt = Sample.seconds + 222; $0.weekStale = false
            $0.fableWeekPct = 33; $0.fableWeekResetAt = Sample.seconds + 333; $0.fableWeekStale = false
            $0.quotaUpdatedAt = fresh - 300
        }
        let theirs = try Sample.usage { $0.weekPct = 77; $0.weekResetAt = Sample.seconds + 7777; $0.quotaUpdatedAt = fresh }
        let c = Sample.merged(mine, Sample.peer("cloud", theirs)).claudeStat
        try require(c.weekPct == 77 && c.weekResetAt == Sample.seconds + 7777 && c.quotaUpdatedAt == fresh, "对端额度组没被采用")
        try require(c.fiveHourPct == nil && c.fiveHourResetAt == nil && c.fableWeekPct == nil && c.fableWeekResetAt == nil,
                    "本机的 q5/qf 混进了对端的额度组")
        try require(c.fiveHourStale == false && c.fableWeekStale == false, "采用的额度组带着已不存在窗口的过期标记")
    }

    static func claudeQuotaTiesAndOrder() throws {
        let t = Sample.seconds - 60
        let staleMine = try Sample.usage { $0.fiveHourPct = 10; $0.fiveHourResetAt = Sample.seconds - 10; $0.fiveHourStale = true; $0.quotaUpdatedAt = t }
        let freshMine = try Sample.usage { $0.fiveHourPct = 10; $0.fiveHourResetAt = Sample.seconds + 3600; $0.fiveHourStale = false; $0.quotaUpdatedAt = t }
        let freshPeer = try Sample.usage { $0.fiveHourPct = 55; $0.fiveHourResetAt = Sample.seconds + 3600; $0.quotaUpdatedAt = t }
        let stalePeer = try Sample.usage { $0.fiveHourPct = 99; $0.fiveHourResetAt = Sample.seconds - 10; $0.quotaUpdatedAt = t }
        try require(Sample.merged(staleMine, Sample.peer("p", freshPeer)).claudeStat.fiveHourPct == 55, "平手且本机过期，没换成新鲜的对端")
        try require(Sample.merged(freshMine, Sample.peer("p", freshPeer)).claudeStat.fiveHourPct == 10, "平手且本机新鲜，却被换掉")
        try require(Sample.merged(staleMine, Sample.peer("p", stalePeer)).claudeStat.fiveHourPct == 10, "平手且对端也过期，却被换掉")

        let a = Sample.peer("a", try Sample.usage { $0.fiveHourPct = 1; $0.quotaUpdatedAt = t - 200 })
        let b = Sample.peer("b", try Sample.usage { $0.fiveHourPct = 2; $0.quotaUpdatedAt = t })
        let c = Sample.peer("c", try Sample.usage { $0.fiveHourPct = 3; $0.quotaUpdatedAt = t - 100 })
        let none = try Sample.usage()
        try require(Sample.merged(none, a, b, c).claudeStat.fiveHourPct == 2 && Sample.merged(none, c, b, a).claudeStat.fiveHourPct == 2,
                    "多台对端时没取最新的那份额度")
    }

    static func claudeWebToolCounts() throws {
        let row = try JSONDecoder().decode(ClaudeModelRow.self, from: Data(
            #"{"name":"Haiku 5.5","in":10,"out":2,"cr":0,"cw":0,"cost":0.01,"pin":0.1,"pout":0.5}"#.utf8))
        try require(row.webSearchCount == nil && row.webFetchCount == nil, "老快照的模型行应解出空的次数")
        var searches = row; searches.webSearchCount = 2
        var both = row; both.webSearchCount = 4; both.webFetchCount = 1
        let local = try Sample.usage { $0.periods.today.modelRows = [row] }
        let merged = Sample.merged(local,
                                   Sample.peer("s", try Sample.usage { $0.periods.today.modelRows = [searches] }),
                                   Sample.peer("b", try Sample.usage { $0.periods.today.modelRows = [both] }))
            .claudeStat.periods.today.modelRows
        try require(merged.count == 1 && merged[0].webSearchCount == 6 && merged[0].webFetchCount == 1
                        && merged[0].inputTokens == 30, "同一模型的联网次数没合进同一行")
    }

    static func periodsAlignByBoundary() throws {
        // 对端是昨天写的：它的「今日」并进本机「昨日」，不进本机「今日」；「全部」总是合并
        let yesterday = Sample.now.addingTimeInterval(-86_400)
        var theirs = try Sample.usage(claudeTodayIn: 7)
        theirs.claudeStat.periods.all = theirs.claudeStat.periods.today
        let merged = Sample.merged(try Sample.usage(claudeTodayIn: 100), Sample.peer("old", theirs, writtenAt: yesterday))
        try require(merged.claudeStat.periods.today.inputTokens == 100, "昨天的快照算进了今日")
        try require(merged.claudeStat.periods.yesterday.inputTokens == 7, "昨天快照的今日没并进昨日")
        try require(merged.claudeStat.periods.all?.inputTokens == 7, "「全部」没合并")
        // 对端没写某个区间的边界：这个区间不合并
        var partial = Sample.peer("partial", try Sample.usage(claudeTodayIn: 5))
        partial.rangeBounds.removeValue(forKey: TimeSpan.today.rawValue)
        try require(Sample.merged(try Sample.usage(), partial).claudeStat.periods.today.inputTokens == 0, "没有边界的区间被合并了")
    }

    static func providerQuotaChoice() throws {
        func quota(updated: Int, live: Bool, stale: Bool = false) throws -> ProviderQuotaReport {
            let window = live ? #"[{"id":"w","usage_known":true,"used_pct":30,"reset":\#(Sample.seconds + 600)}]"# : "[]"
            let json = #"{"available":true,"windows":\#(window),"updated":\#(updated),"stale":\#(stale)}"#
            return try JSONDecoder().decode(ProviderQuotaReport.self, from: Data(json.utf8))
        }
        func pick(_ mine: ProviderQuotaReport, _ theirs: ProviderQuotaReport) throws -> Int? {
            var local = try Sample.usage(); local.grokBotStat.quotaSnapshot = mine
            var remote = try Sample.usage(); remote.grokBotStat.quotaSnapshot = theirs
            return Sample.merged(local, Sample.peer("p", remote)).grokBotStat.quotaSnapshot.updatedEpoch
        }
        try require(try pick(quota(updated: 100, live: true), quota(updated: 200, live: false)) == 100,
                    "更新但没有额度读数的对端换掉了有读数的本机")
        try require(try pick(quota(updated: 100, live: false), quota(updated: 50, live: true)) == 50,
                    "有读数的对端没换掉没读数的本机")
        try require(try pick(quota(updated: 100, live: true), quota(updated: 200, live: true)) == 200, "更新的对端没被采用")
        var staleLocal = try Sample.usage(); staleLocal.grokBotStat.quotaSnapshot = try quota(updated: 100, live: true, stale: true)
        var freshRemote = try Sample.usage(); freshRemote.grokBotStat.quotaSnapshot = try quota(updated: 100, live: true)
        try require(!Sample.merged(staleLocal, Sample.peer("p", freshRemote)).grokBotStat.quotaSnapshot.staleFlag,
                    "平手且本机过期时没换成不过期的对端")
        try require(Sample.merged(freshRemote, Sample.peer("p", staleLocal)).grokBotStat.quotaSnapshot.staleFlag == false,
                    "平手时过期的对端换掉了不过期的本机")
        try require(try pick(quota(updated: 100, live: true), ProviderQuotaReport()) == 100, "没数据的对端换掉了本机")
    }

    static func modelNameUnion() throws {
        var local = try Sample.usage(); local.grokStat.activeModel = "grok-4, grok-code"
        var remote = try Sample.usage(); remote.grokStat.activeModel = " grok-code ,grok-5,, "
        try require(Sample.merged(local, Sample.peer("p", remote)).grokStat.activeModel == "grok-4, grok-code, grok-5",
                    "模型名没按先后去重合并")
        try require(Sample.merged(try Sample.usage(), Sample.peer("p", try Sample.usage())).grokStat.activeModel == nil,
                    "两边都没有模型名时不该凭空出现")
    }
}

// MARK: - 对端快照

private enum PeerChecks {
    static func loader(_ directory: URL, device: String) -> SyncManager {
        let manager = SyncManager()
        manager.config = SyncConfig(device_id: device, sync_dir: directory.path, auto_sync: false, sync_interval: 30)
        return manager
    }

    static func badFilesReportedSeparately() throws {
        let dir = try Scratch.directory()
        try Data("not-json".utf8).write(to: dir.appendingPathComponent("bad.json"))
        try Data(#"{"claude":{}}"#.utf8).write(to: dir.appendingPathComponent("missing-ts.json"))
        try Data("[1]".utf8).write(to: dir.appendingPathComponent("array.json"))
        let report = loader(dir, device: "local").loadPeers()
        try require(report.peers.isEmpty, "坏文件不该解出设备")
        try require(report.issues.map(\.file) == ["array.json", "bad.json", "missing-ts.json"]
                        && report.issues.map(\.stage) == [.json, .json, .timestamp],
                    "问题的文件或环节不对：\(report.issues.map { "\($0.file)/\($0.stage)" })")
    }

    static func skipsOwnFileAndRefreshes() throws {
        let dir = try Scratch.directory()
        func write(_ name: String, claudeTodayIn: Int, bounds: Bool) throws {
            var object: [String: Any] = [:]
            let zero: [String: Any] = ["hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "cached": 0, "thoughts": 0,
                                       "reason": 0, "cost": 0, "sessions": 0, "models": [], "tasks": 0,
                                       "completed": 0, "failed": 0, "tokens": 0]
            var ranges = Dictionary(uniqueKeysWithValues: TimeSpan.allCases.map { ($0.rawValue, zero) })
            for tool in ["codex", "gemini", "grok", "hermes", "openclaw", "opencode"] { object[tool] = ["ranges": ranges] }
            var today = zero; today["in"] = claudeTodayIn; ranges["today"] = today
            object["claude"] = ["ranges": ranges, "session_name": "", "session_total": 0]
            object["_ts"] = Int(Date().timeIntervalSince1970)
            object["_device"] = name
            if bounds {
                object["_range_bounds"] = SyncManager.currentRangeBounds().reduce(into: [String: Any]()) {
                    $0[$1.key.rawValue] = ["start": $1.value.start as Any, "end": $1.value.end as Any]
                }
            }
            try JSONSerialization.data(withJSONObject: object).write(to: dir.appendingPathComponent("\(name).json"))
        }
        try write("LOCAL-Mac", claudeTodayIn: 999, bounds: true)
        try write("peer", claudeTodayIn: 5, bounds: false) // 老快照没有区间边界：按写入时刻推算
        try Data("ignored".utf8).write(to: dir.appendingPathComponent("notes.txt"))
        let manager = loader(dir, device: "local-mac")
        let first = manager.loadPeers()
        try require(first.issues.isEmpty && first.peers.map(\.deviceId) == ["peer"],
                    "本机快照（大小写不同）没被跳过，或读错了：\(first.peers.map(\.deviceId)) \(first.issues.map(\.summary))")
        try require(first.peers[0].rangeBounds[TimeSpan.today.rawValue] == SyncManager.currentRangeBounds()[.today],
                    "没有边界的老快照没按写入时刻推算区间")
        let merged = SyncManager.merge(local: try Sample.usage(), peers: first.peers)
        try require(merged.claudeStat.periods.today.inputTokens == 5, "老快照的今日没合并")

        try write("peer", claudeTodayIn: 12345, bounds: true)
        let second = manager.loadPeers()
        try require(second.peers.first?.usage.claudeStat.periods.today.inputTokens == 12345, "文件改了却还在用缓存")
        try FileManager.default.removeItem(at: dir.appendingPathComponent("peer.json"))
        try require(manager.loadPeers().peers.isEmpty, "删掉的对端文件还在")
        let missing = loader(dir.appendingPathComponent("nope"), device: "x").loadPeers()
        try require(missing.issues.first?.stage == .read, "同步目录不存在时应报读取问题")
    }
}

// MARK: - 配置文件（子进程里换 HOME，免得碰到真实配置）

private enum IsolatedConfig {
    static func makeHome(_ contents: String) throws -> (home: URL, config: URL) {
        let home = try Scratch.directory().appendingPathComponent("home", isDirectory: true)
        let dir = home.appendingPathComponent(".tokei", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let config = dir.appendingPathComponent("config.json")
        try Data(contents.utf8).write(to: config)
        return (home, config)
    }

    static func runChild(_ mode: String, home: URL) throws {
        let me = URL(fileURLWithPath: CommandLine.arguments[0],
                     relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL
        let result = try Shell.run(me.path, [mode, home.path], in: home.deletingLastPathComponent(),
                                   environment: ["HOME": home.path, "CFFIXED_USER_HOME": home.path])
        try require(result.status == 0, "子进程失败（\(result.status)）：\(result.output)")
    }

    static func requireIsolated(_ home: URL) throws {
        let expected = home.appendingPathComponent(".tokei/config.json").standardizedFileURL
        try require(SyncManager.configPath.standardizedFileURL == expected,
                    "配置路径没被隔离：\(SyncManager.configPath.path)")
    }

    static func parentRejectsIdentityChange() throws {
        let original = """
        {
          "auto_sync" : true,
          "device_id" : "stable-device",
          "preserved_key" : "preserved-value",
          "sync_dir" : "/tmp/stable-sync",
          "sync_interval" : 60
        }
        """
        let (home, config) = try makeHome(original)
        try runChild(ChildMode.identity, home: home)
        try require(try Data(contentsOf: config) == Data(original.utf8), "被拒绝的改名仍然改动了配置文件")
    }

    static func childRejectsIdentityChange(home: URL) throws {
        try requireIsolated(home)
        let manager = SyncManager()
        try require(manager.config?.device_id == "stable-device", "没读到原有设备名")
        let saved = manager.saveConfig(SyncConfig(device_id: "changed-device", sync_dir: "/tmp/changed",
                                                  auto_sync: false, sync_interval: 120))
        try require(!saved, "改设备名竟然保存成功")
        try require(manager.config?.device_id == "stable-device", "被拒绝的改名改了内存里的配置")
        try require(SyncManager.loadConfig()?.device_id == "stable-device", "被拒绝的改名改了磁盘配置")
    }

    static func parentKeepsOtherFields() throws {
        let (home, config) = try makeHome(#"{"device_id":" mac-a ","sync_dir":"~/s","auto_sync":true,"sync_interval":60,"qoder_ide_enabled":true,"custom":{"k":1}}"#)
        try runChild(ChildMode.fields, home: home)
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as! [String: Any]
        try require(object["custom"] as? [String: Int] == ["k": 1], "未知键丢了")
        try require(object["qoder_ide_enabled"] as? Bool == true, "别的开关丢了")
        try require(object["device_id"] as? String == "mac-a" && object["sync_dir"] as? String == "/tmp/other",
                    "同步配置没写对：\(object)")
        try require(object["auto_sync"] == nil && object["sync_interval"] == nil, "为空的可选键应删掉")
        try require(object["sub2api_base_url"] as? String == "https://x.example" && object["zai_region"] == nil,
                    "文字设置没按规则写")
        try require(object["cursor_quota_enabled"] as? Bool == true && object["bogus_quota_enabled"] == nil,
                    "额度开关没按白名单写")
        let mode = (try FileManager.default.attributesOfItem(atPath: config.path)[.posixPermissions] as? NSNumber)?.intValue
        try require(mode == 0o600, "配置文件权限不是 0600：\(String(describing: mode))")
    }

    static func childKeepsOtherFields(home: URL) throws {
        try requireIsolated(home)
        let manager = SyncManager()
        try require(manager.config?.device_id == "mac-a", "读设备名时没去掉首尾空白")
        // 内存里已绑定设备名时，磁盘上的设备名没了也不能换成别的
        let original = try Data(contentsOf: SyncManager.configPath)
        try Data("{}".utf8).write(to: SyncManager.configPath)
        try require(!manager.saveConfig(SyncConfig(device_id: "other", sync_dir: "/tmp/x")), "内存已绑定的设备名被换掉")
        try require(try Data(contentsOf: SyncManager.configPath) == Data("{}".utf8), "被拒绝的保存改了磁盘")
        try original.write(to: SyncManager.configPath)
        try require(!manager.saveConfig(SyncConfig(device_id: "../evil", sync_dir: "/tmp/x")), "不合法的设备名被保存")
        try require(SyncManager.resolvedSyncDir(manager.config!) == home.appendingPathComponent("s").path,
                    "同步目录没展开 ~：\(SyncManager.resolvedSyncDir(manager.config!))")
        try require(manager.saveConfig(SyncConfig(device_id: "mac-a ", sync_dir: "/tmp/other")), "同名保存失败")
        try require(SyncManager.setProviderSetting("  https://x.example ", forKey: "sub2api_base_url"), "文字设置写入失败")
        try require(SyncManager.providerSetting("sub2api_base_url") == "https://x.example", "文字设置没去空白")
        try require(SyncManager.setProviderSetting("eu", forKey: "zai_region")
                        && SyncManager.setProviderSetting("   ", forKey: "zai_region"), "空白设置应删除键")
        try require(!SyncManager.setProviderSetting("x", forKey: "not_allowed"), "白名单外的设置被写入")
        try require(SyncManager.setProviderQuotaEnabled("cursor", enabled: true), "额度开关写入失败")
        try require(!SyncManager.setProviderQuotaEnabled("bogus", enabled: true), "白名单外的额度开关被写入")
        try require(SyncManager.normalizedSyncInterval(45) == 30 && SyncManager.normalizedSyncInterval(120) == 120
                        && SyncManager.normalizedSyncInterval(nil) == 30, "同步间隔规整不对")
    }
}

// MARK: - Git 事务

private final class ResultSlot {
    var value: GitSyncResult?
}

private struct Lab {
    var root: URL
    var origin: URL
    var clones: [String: URL]

    subscript(_ name: String) -> URL { clones[name]! }

    /// 一个裸远端 + 若干克隆，远端 main 上有一个 seed 提交。
    static func make(_ names: String...) throws -> Lab {
        let root = try Scratch.directory()
        let origin = root.appendingPathComponent("origin.git")
        try Shell.git(["init", "--bare", "--initial-branch=main", origin.path], in: root)
        let seed = root.appendingPathComponent("seed")
        try Shell.git(["clone", origin.path, seed.path], in: root)
        try configure(seed)
        try Data("seed\n".utf8).write(to: seed.appendingPathComponent("seed.txt"))
        try Shell.git(["add", "seed.txt"], in: seed)
        try Shell.git(["commit", "-m", "seed"], in: seed)
        try Shell.git(["push", "origin", "HEAD:main"], in: seed)
        var clones: [String: URL] = [:]
        for name in names {
            let clone = root.appendingPathComponent(name)
            try Shell.git(["clone", origin.path, clone.path], in: root)
            try configure(clone)
            clones[name] = clone
        }
        return Lab(root: root, origin: origin, clones: clones)
    }

    static func configure(_ repo: URL) throws {
        for (key, value) in [("user.name", "Tokei Check"), ("user.email", "tokei-check@example.invalid"),
                             ("commit.gpgsign", "false"), ("core.hooksPath", "/dev/null")] {
            try Shell.git(["config", key, value], in: repo)
        }
    }

    func file(_ name: String) -> URL { root.appendingPathComponent(name) }

    var remoteMain: String {
        get throws { try Shell.git(["--git-dir", origin.path, "rev-parse", "refs/heads/main"], in: root).trimmed }
    }

    func remoteFile(_ name: String) throws -> String {
        try Shell.git(["--git-dir", origin.path, "show", "main:\(name)"], in: root).trimmed
    }

    func commit(_ name: String, contents: String, in repo: URL, message: String, push: Bool) throws {
        try Data(contents.utf8).write(to: repo.appendingPathComponent(name))
        try Shell.git(["add", name], in: repo)
        try Shell.git(["commit", "-m", message], in: repo)
        if push { try Shell.git(["push", "origin", "HEAD:main"], in: repo) }
    }
}

private enum TransactionChecks {
    static func manager(_ repo: URL, _ device: String) -> SyncManager {
        PeerChecks.loader(repo, device: device)
    }

    static func command(_ shell: String, timeout: TimeInterval = 240, supervised: Bool = true) -> SyncCommand {
        SyncCommand(executable: "/bin/sh", arguments: ["-c", shell],
                    supervisorExecutable: supervised ? "/usr/bin/python3" : nil, transactionTimeout: timeout)
    }

    static func start(_ repo: URL, _ device: String, _ cmd: SyncCommand) -> ResultSlot {
        let slot = ResultSlot()
        manager(repo, device).synchronize(snapshotCommand: cmd) { slot.value = $0 }
        return slot
    }

    static func sync(_ repo: URL, _ device: String, _ shell: String, supervised: Bool = true) throws -> GitSyncResult {
        try wait(start(repo, device, command(shell, supervised: supervised)), seconds: 25)
    }

    static func wait(_ slot: ResultSlot, seconds: TimeInterval) throws -> GitSyncResult {
        try Poll.until(seconds, "等同步结果超时") { slot.value != nil }
        return slot.value!
    }

    static func head(_ repo: URL) throws -> String { try Shell.git(["rev-parse", "HEAD"], in: repo).trimmed }

    static func status(_ repo: URL) throws -> String {
        try Shell.git(["status", "--porcelain=v1", "--untracked-files=all"], in: repo)
    }

    /// 快照命令：先留个记号（证明它跑过），再写本机快照。
    static func snapshot(_ device: String, ts: Int, sentinel: URL? = nil) -> String {
        let touch = sentinel.map { "/usr/bin/touch \(Shell.quote($0.path)); " } ?? ""
        return touch + "printf '{\"_device\":\"\(device)\",\"_ts\":\(ts)}' > \(Shell.quote(device + ".json"))"
    }

    static func invalidDeviceNames() throws {
        let lab = try Lab.make("client")
        for bad in ["", "   ", ".", "..", "a/b", "a\\b", "line\nbreak", String(repeating: "x", count: 129)] {
            let ran = lab.file("bad-name-ran")
            let result = try sync(lab["client"], bad, snapshot("x", ts: 1, sentinel: ran))
            try require(result.code == .invalidConfiguration, "不合法的设备名 \(bad.debugDescription) 没被拒绝：\(result.code)")
            try require(!FileManager.default.fileExists(atPath: ran.path), "设备名不合法时快照还是跑了")
        }
        try require(SyncDeviceName.validated("  办公室 Mac ") == "办公室 Mac", "中文和空格应是合法设备名")
        let notRepo = try Scratch.directory()
        try require(try sync(notRepo, "dev", "true").code == .invalidRepository, "不是 Git 仓库时应报仓库无效")
    }

    static func environmentIsSanitized() throws {
        let env = SyncGitTransaction.environment(from: [
            "PATH": "/usr/bin", "GIT_DIR": "/x", "GIT_WORK_TREE": "/y", "GIT_CONFIG_COUNT": "1",
            "GIT_CONFIG_KEY_0": "core.hooksPath", "GIT_CONFIG_VALUE_0": "/evil", "ZDOTDIR": "/z",
            "GIT_ASKPASS": "/evil", "TOKEI_OPENCODE_GO_API_KEY": "secret", "GIT_SSH_COMMAND": "evil",
        ])
        try require(env["PATH"] == "/usr/bin", "普通环境变量被丢了")
        for gone in ["GIT_DIR", "GIT_WORK_TREE", "GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0",
                     "ZDOTDIR", "TOKEI_OPENCODE_GO_API_KEY"] {
            try require(env[gone] == nil, "\(gone) 没被清掉")
        }
        try require(env["GIT_ASKPASS"] == "/usr/bin/false" && env["GIT_TERMINAL_PROMPT"] == "0"
                        && env["SSH_ASKPASS_REQUIRE"] == "never" && env["TOKEI_OPENCODE_GO_QUOTA"] == "0"
                        && env["GIT_SSH_COMMAND"]?.hasPrefix("/usr/bin/ssh -o BatchMode=yes") == true,
                    "不交互的环境变量没设好")
        let script = SyncGitTransaction.script(snapshot: command("true"), deviceID: "it's")
        for flag in ["core.hooksPath=/dev/null", "core.fsmonitor=false", "commit.gpgSign=false",
                     "rebase.updateRefs=false", "rebase.autoStash=false", "push.gpgSign=false",
                     "push.followTags=false", "remote.origin.mirror=false"] {
            try require(script.contains("-c \(flag)"), "Git 安全参数缺了 \(flag)")
        }
        try require(script.contains(#"device='it'\''s'"#), "设备名没有按单引号字面量嵌入")
    }

    static func foreignRebaseStops() throws {
        let lab = try Lab.make("client")
        let before = try head(lab["client"])
        try FileManager.default.createDirectory(at: lab["client"].appendingPathComponent(".git/rebase-merge"),
                                                withIntermediateDirectories: false)
        let ran = lab.file("ran")
        let result = try sync(lab["client"], "device-a", snapshot("device-a", ts: 1, sentinel: ran))
        try require(result.code == .foreignOperation, "外部 rebase 没被拒绝：\(result.output)")
        try require(!FileManager.default.fileExists(atPath: ran.path), "拒绝前快照已经跑了")
        try require(try head(lab["client"]) == before, "拒绝时改了 HEAD")
    }

    static func detachedHeadStops() throws {
        let lab = try Lab.make("client")
        try Shell.git(["checkout", "--detach"], in: lab["client"])
        let ran = lab.file("ran")
        let result = try sync(lab["client"], "device-a", snapshot("device-a", ts: 1, sentinel: ran))
        try require(result.code == .detachedHead, "detached HEAD 没被拒绝：\(result.output)")
        try require(!FileManager.default.fileExists(atPath: ran.path), "拒绝前快照已经跑了")
    }

    /// 第一个事务卡在快照里（等放行文件），期间再起第二个。
    static func whileFirstHoldsLock(supervisedSecond: Bool) throws {
        let lab = try Lab.make("client")
        let started = lab.file("first-started"), release = lab.file("first-release"), secondRan = lab.file("second-ran")
        let first = start(lab["client"], "device-a", command(
            "touch \(Shell.quote(started.path)); while [ ! -f \(Shell.quote(release.path)) ]; do sleep 0.05; done; "
                + snapshot("device-a", ts: 1)))
        try Poll.file(started)
        let second = try sync(lab["client"], "device-a", snapshot("device-a", ts: 2, sentinel: secondRan),
                              supervised: supervisedSecond)
        try require(second.code == .busy, "第二个事务应报忙：\(second.code) \(second.output)")
        try require(!FileManager.default.fileExists(atPath: secondRan.path), "第二个事务没拿到锁却跑了快照")
        try Data().write(to: release)
        let done = try wait(first, seconds: 25)
        try require(done.code == .success, "第一个事务失败：\(done.output)")
    }

    static func secondTransactionIsBusy() throws { try whileFirstHoldsLock(supervisedSecond: true) }
    static func lockfPathIsBusy() throws { try whileFirstHoldsLock(supervisedSecond: false) }

    static func pushRaceRetries() throws {
        let lab = try Lab.make("a", "b")
        let started = lab.file("race-started"), release = lab.file("race-release")
        let first = start(lab["a"], "device-a", command(
            "touch \(Shell.quote(started.path)); while [ ! -f \(Shell.quote(release.path)) ]; do sleep 0.05; done; "
                + snapshot("device-a", ts: 2)))
        try Poll.file(started)
        try lab.commit("device-b.json", contents: #"{"_device":"device-b","_ts":3}"#, in: lab["b"],
                       message: "device b", push: true)
        try Data().write(to: release)
        let result = try wait(first, seconds: 30)
        try require(result.code == .success, "推送竞争没恢复：\(result.output)")
        try require(try lab.remoteFile("device-a.json").contains("\"_ts\":2")
                        && lab.remoteFile("device-b.json").contains("\"_ts\":3"), "远端没同时保留两台设备")
    }

    static func unsafeHistoryRejected() throws {
        let lab = try Lab.make("client")
        let remoteBefore = try lab.remoteMain
        try lab.commit("device-b.json", contents: #"{"_ts":4}"#, in: lab["client"], message: "peer edit", push: false)
        let localBefore = try head(lab["client"])
        let ran = lab.file("ran")
        let result = try sync(lab["client"], "device-a", snapshot("device-a", ts: 1, sentinel: ran))
        try require(result.code == .dirtyRepository, "改了对端的本地提交没被拒绝：\(result.output)")
        try require(!FileManager.default.fileExists(atPath: ran.path), "发现不安全历史后快照还跑了")
        try require(try lab.remoteMain == remoteBefore && head(lab["client"]) == localBefore
                        && status(lab["client"]).isEmpty, "拒绝时动了远端、HEAD 或工作区")
    }

    static func peerEditsPreserved() throws {
        for staged in [false, true] {
            let lab = try Lab.make("client")
            let peerFile = lab["client"].appendingPathComponent("device-b.json")
            try lab.commit("device-b.json", contents: #"{"_ts":1}"#, in: lab["client"], message: "peer", push: true)
            let remoteBefore = try lab.remoteMain
            let edited = #"{"_ts":2,"hand":"edited"}"#
            try Data(edited.utf8).write(to: peerFile)
            if staged { try Shell.git(["add", "device-b.json"], in: lab["client"]) }
            let ran = lab.file("ran")
            let result = try sync(lab["client"], "device-a", snapshot("device-a", ts: 1, sentinel: ran))
            let label = staged ? "已暂存" : "未暂存"
            try require(result.code == .dirtyRepository && result.output.contains("device-b.json"),
                        "\(label)的对端改动没被拒绝或没点名文件：\(result.output)")
            try require(try String(contentsOf: peerFile, encoding: .utf8) == edited, "\(label)的对端改动被覆盖")
            try require(!FileManager.default.fileExists(atPath: ran.path), "\(label)的对端改动下快照还跑了")
            try require(try lab.remoteMain == remoteBefore, "\(label)：拒绝时改了远端")
        }
    }

    static func strayFileRejected() throws {
        let lab = try Lab.make("client")
        try Data("x".utf8).write(to: lab["client"].appendingPathComponent("notes.txt"))
        try Data("junk".utf8).write(to: lab["client"].appendingPathComponent(".DS_Store"))
        let ran = lab.file("ran")
        let result = try sync(lab["client"], "device-a", snapshot("device-a", ts: 1, sentinel: ran))
        try require(result.code == .dirtyRepository, "多余的未跟踪文件没被拒绝：\(result.output)")
        try require(!FileManager.default.fileExists(atPath: ran.path), "有多余文件时快照还跑了")
        // .DS_Store 本身不挡同步
        try FileManager.default.removeItem(at: lab["client"].appendingPathComponent("notes.txt"))
        let ok = try sync(lab["client"], "device-a", snapshot("device-a", ts: 2))
        try require(ok.code == .success, ".DS_Store 挡住了同步：\(ok.output)")
        try require(try lab.remoteFile("device-a.json").contains("\"_ts\":2"), "远端没收到快照")
    }

    /// 造一个真实的、停在冲突上的 rebase。
    static func conflictedRebase(_ lab: Lab, file: String, mine: String, theirs: String) throws -> (head: String, onto: String) {
        try lab.commit(file, contents: mine, in: lab["client"], message: "client change", push: false)
        let original = try head(lab["client"])
        try lab.commit(file, contents: theirs, in: lab["peer"], message: "peer change", push: true)
        try Shell.git(["fetch", "origin", "main"], in: lab["client"])
        let onto = try Shell.git(["rev-parse", "origin/main"], in: lab["client"]).trimmed
        let rebase = try Shell.run("/usr/bin/git", ["rebase", "--merge", "origin/main"], in: lab["client"])
        try require(rebase.status != 0, "样本没产生冲突：\(rebase.output)")
        let state = lab["client"].appendingPathComponent(".git/rebase-merge")
        try require(try Shell.text(state.appendingPathComponent("orig-head")) == original
                        && Shell.text(state.appendingPathComponent("onto")) == onto, "样本 rebase 现场不对")
        return (original, onto)
    }

    static func writeMarker(_ lab: Lab, head: String, onto: String) throws {
        let text = "tokei-sync-rebase-v2\nrefs/heads/main\n\(head)\norigin/main\n\(onto)\npid=check\nstarted_at=2000-01-01T00:00:00Z\n"
        try Data(text.utf8).write(to: lab["client"].appendingPathComponent(".git/tokei-sync-rebase"))
    }

    /// rebase 现场、标记、HEAD、index 原样不动。
    static func gitState(_ lab: Lab) throws -> [String: Data] {
        let git = lab["client"].appendingPathComponent(".git")
        var state: [String: Data] = [:]
        for name in ["HEAD", "index", "tokei-sync-rebase"] {
            state[name] = try Data(contentsOf: git.appendingPathComponent(name))
        }
        let rebase = git.appendingPathComponent("rebase-merge")
        for case let file as URL in FileManager.default.enumerator(at: rebase, includingPropertiesForKeys: nil)! {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue {
                state["rebase" + String(file.path.dropFirst(rebase.path.count))] = try Data(contentsOf: file)
            }
        }
        return state
    }

    static func mismatchedMarkerKeepsRebase() throws {
        let lab = try Lab.make("client", "peer")
        let rebase = try conflictedRebase(lab, file: "seed.txt", mine: "client\n", theirs: "peer\n")
        try writeMarker(lab, head: rebase.head, onto: String(repeating: "0", count: rebase.onto.count))
        let before = try gitState(lab)
        let ran = lab.file("ran")
        let result = try sync(lab["client"], "device-a", snapshot("device-a", ts: 1, sentinel: ran))
        try require(result.code == .foreignOperation, "标记不符时应按外部操作处理：\(result.output)")
        try require(!FileManager.default.fileExists(atPath: ran.path), "rebase 现场下快照还跑了")
        try require(try gitState(lab) == before, "rebase 现场、标记、HEAD 或 index 被改了")
    }

    static func matchingMarkerKeepsRebase() throws {
        let lab = try Lab.make("client", "peer")
        try lab.commit("device-a.json", contents: "{\"v\":\"base\"}\n", in: lab["client"], message: "base", push: true)
        try Shell.git(["pull", "--ff-only", "origin", "main"], in: lab["peer"])
        let rebase = try conflictedRebase(lab, file: "device-a.json", mine: "{\"v\":\"client\"}\n", theirs: "{\"v\":\"peer\"}\n")
        try writeMarker(lab, head: rebase.head, onto: rebase.onto)
        let before = try gitState(lab)
        let remoteBefore = try lab.remoteMain
        let ran = lab.file("ran")
        let result = try sync(lab["client"], "device-a", "touch \(Shell.quote(ran.path)); exit 1")
        try require(result.code == .foreignOperation, "上次的 rebase 应交人工处理：\(result.output)")
        try require(!FileManager.default.fileExists(atPath: ran.path), "rebase 现场下快照还跑了")
        try require(try gitState(lab) == before && lab.remoteMain == remoteBefore, "跨进程的 rebase 现场或远端被改了")
    }

    static func leftoverMarkerIsCleared() throws {
        let lab = try Lab.make("client")
        let marker = lab["client"].appendingPathComponent(".git/tokei-sync-rebase")
        try writeMarker(lab, head: try head(lab["client"]), onto: String(repeating: "a", count: 40))
        let result = try sync(lab["client"], "device-a", snapshot("device-a", ts: 1))
        try require(result.code == .success, "合法的遗留标记挡住了同步：\(result.output)")
        try require(!FileManager.default.fileExists(atPath: marker.path), "遗留标记没清掉")
        // 格式不对的标记：停下、不删
        try Data("garbage\n".utf8).write(to: marker)
        let bad = try sync(lab["client"], "device-a", snapshot("device-a", ts: 2))
        try require(bad.code == .foreignOperation && FileManager.default.fileExists(atPath: marker.path),
                    "格式不对的标记应停下并保留：\(bad.output)")
    }

    static func supervisorTimesOut() throws {
        let lab = try Lab.make("client")
        let started = lab.file("started"), finished = lab.file("finished")
        let shellPID = lab.file("shell-pid"), childPID = lab.file("child-pid")
        let shell = """
        touch \(Shell.quote(started.path))
        printf '%s' "$$" > \(Shell.quote(shellPID.path))
        trap 'exit 143' TERM
        /bin/sleep 30 &
        child="$!"
        printf '%s' "$child" > \(Shell.quote(childPID.path))
        wait "$child"
        touch \(Shell.quote(finished.path))
        """
        let began = Date()
        let result = try wait(start(lab["client"], "device-a", command(shell, timeout: 5)), seconds: 18)
        try require(result.code == .timedOut, "应报超时：\(result.code) \(result.output)")
        try require(Date().timeIntervalSince(began) < 15, "超时后收尾太慢")
        try require(FileManager.default.fileExists(atPath: started.path)
                        && !FileManager.default.fileExists(atPath: finished.path), "快照没开始或竟然跑完了")
        for pidFile in [shellPID, childPID] {
            let pid = try Shell.text(pidFile)
            try require(try Process.exits(pid, within: 2), "超时后进程 \(pid) 还活着")
        }
    }

    static func supervisorKillsOrphan() throws {
        let lab = try Lab.make("client")
        let started = lab.file("started"), pidFile = lab.file("grandchild-pid")
        let python = """
        import os, signal, sys, time
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        open(sys.argv[1], "w").write(str(os.getpid()))
        time.sleep(30)
        """
        let shell = """
        /usr/bin/touch \(Shell.quote(started.path))
        /usr/bin/python3 -c \(Shell.quote(python)) \(Shell.quote(pidFile.path)) </dev/null >/dev/null 2>&1 &
        wait "$!"
        """
        let result = try wait(start(lab["client"], "device-orphan", command(shell, timeout: 5)), seconds: 18)
        try require(result.code == .timedOut, "应报超时：\(result.output)")
        try Poll.file(pidFile)
        let pid = try Shell.text(pidFile)
        let gone = try Process.exits(pid, within: 5)
        if !gone { _ = try? Shell.run("/bin/kill", ["-KILL", pid], in: lab.root) }
        try require(gone, "忽略 TERM 的孙进程在组长退出后还活着：\(pid)")
    }

    static func hookFixture(_ hookName: String, device: String, ts: Int) throws {
        let lab = try Lab.make("client")
        let hooks = lab.file("hooks-\(hookName)")
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: false)
        let ran = lab.file("\(hookName)-ran")
        try Shell.executable(hooks.appendingPathComponent(hookName),
                             "#!/bin/sh\n/usr/bin/touch \(Shell.quote(ran.path))\nexit 99\n")
        try Shell.git(["config", "core.hooksPath", hooks.path], in: lab["client"])
        let result = try sync(lab["client"], device, snapshot(device, ts: ts))
        try require(result.code == .success, "\(hookName) 钩子挡住了同步：\(result.output)")
        try require(!FileManager.default.fileExists(atPath: ran.path), "同步时跑了 \(hookName) 钩子")
        try require(try lab.remoteFile("\(device).json") == #"{"_device":"\#(device)","_ts":\#(ts)}"#, "远端没收到快照")
    }

    static func prePushHookSkipped() throws { try hookFixture("pre-push", device: "device-a", ts: 5) }
    static func referenceHookSkipped() throws { try hookFixture("reference-transaction", device: "device-ref", ts: 6) }

    static func signingSkipped() throws {
        let lab = try Lab.make("client")
        let ran = lab.file("signer-ran"), signer = lab.file("failing-gpg")
        try Shell.executable(signer, "#!/bin/sh\n/usr/bin/touch \(Shell.quote(ran.path))\nexit 99\n")
        for (key, value) in [("commit.gpgSign", "true"), ("gpg.program", signer.path), ("user.signingKey", "check")] {
            try Shell.git(["config", key, value], in: lab["client"])
        }
        let result = try sync(lab["client"], "device-sign", snapshot("device-sign", ts: 7))
        try require(result.code == .success, "强制签名挡住了同步：\(result.output)")
        try require(!FileManager.default.fileExists(atPath: ran.path), "同步时调用了签名程序")
        try require(try lab.remoteFile("device-sign.json").contains("\"_ts\":7"), "远端没收到快照")
    }

    static func headDriftNotPushed() throws {
        let lab = try Lab.make("client", "builder")
        let builder = lab["builder"], client = lab["client"]
        let snapshotText = #"{"_device":"device-drift","_ts":8}"#
        let remoteBefore = try lab.remoteMain
        // 造一个 tree 与快照提交完全相同、却是 merge（未经审计）的提交
        try lab.commit("device-drift.json", contents: snapshotText, in: builder, message: "tree", push: false)
        try Shell.git(["checkout", "-b", "side", remoteBefore], in: builder)
        try Shell.git(["commit", "--allow-empty", "-m", "side"], in: builder)
        try Shell.git(["checkout", "main"], in: builder)
        try Shell.git(["merge", "--no-ff", "-s", "ours", "side", "-m", "unaudited merge"], in: builder)
        let unaudited = try head(builder)
        try Shell.git(["fetch", builder.path, "refs/heads/main:refs/tokei-check/unaudited"], in: client)

        // 监视器：等最后一轮审计的清单文件出现又消失，立刻把 main 挪到未审计提交
        let ready = lab.file("drift-ready"), done = lab.file("drift-done"), timedOut = lab.file("drift-timeout")
        let monitor = lab.file("drift-monitor.py")
        try Data("""
        import glob, os, subprocess, sys, time
        git_dir, target, ready, done, timed_out = sys.argv[1:]
        open(ready, "w").close()
        seen = False
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if glob.glob(os.path.join(git_dir, "tokei-sync-audit.*")):
                seen = True
            elif seen:
                code = subprocess.run(["/usr/bin/git", "--git-dir", git_dir, "update-ref", "refs/heads/main", target],
                                      stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode
                open(done, "w").write(str(code))
                sys.exit(code)
            time.sleep(0.001)
        open(timed_out, "w").close()
        sys.exit(124)
        """.utf8).write(to: monitor)
        let gitDir = client.appendingPathComponent(".git").path
        let shell = """
        /usr/bin/python3 \(Shell.quote(monitor.path)) \(Shell.quote(gitDir)) \(Shell.quote(unaudited)) \
          \(Shell.quote(ready.path)) \(Shell.quote(done.path)) \(Shell.quote(timedOut.path)) </dev/null >/dev/null 2>&1 &
        while [ ! -f \(Shell.quote(ready.path)) ]; do /bin/sleep 0.01; done
        printf '%s' \(Shell.quote(snapshotText)) > device-drift.json
        """
        let result = try sync(client, "device-drift", shell)
        try Poll.file(done)
        try require(!FileManager.default.fileExists(atPath: timedOut.path), "监视器没等到最后一轮审计")
        try require(try Shell.text(done) == "0" && head(client) == unaudited, "监视器没能挪动 main")
        try require(result.code == .success || result.code == .dirtyRepository, "意外的结果：\(result.output)")
        let remoteAfter = try lab.remoteMain
        try require(remoteAfter != unaudited, "未审计的提交被推上了远端")
        if result.code == .success {
            try require(try lab.remoteFile("device-drift.json") == snapshotText, "推上去的不是审计过的快照")
        } else {
            try require(remoteAfter == remoteBefore, "拒绝后远端仍被改了")
        }
    }

    static func inheritedRedirectIgnored() throws {
        let target = try Lab.make("target")
        let decoy = try Lab.make("decoy")
        let decoyHead = try head(decoy["decoy"]), decoyRemote = try decoy.remoteMain, decoyStatus = try status(decoy["decoy"])
        let zdot = target.file("zdotdir")
        try FileManager.default.createDirectory(at: zdot, withIntermediateDirectories: false)
        let zshenvRan = target.file("zshenv-ran")
        try Data("""
        export GIT_DIR=\(Shell.quote(decoy["decoy"].appendingPathComponent(".git").path))
        export GIT_WORK_TREE=\(Shell.quote(decoy["decoy"].path))
        cd \(Shell.quote(decoy["decoy"].path))
        /usr/bin/touch \(Shell.quote(zshenvRan.path))

        """.utf8).write(to: zdot.appendingPathComponent(".zshenv"))

        let overrides = ["GIT_DIR": decoy["decoy"].appendingPathComponent(".git").path,
                         "GIT_WORK_TREE": decoy["decoy"].path, "ZDOTDIR": zdot.path]
        let saved = overrides.keys.map { ($0, ProcessInfo.processInfo.environment[$0]) }
        defer {
            for (key, value) in saved {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        for (key, value) in overrides { try require(setenv(key, value, 1) == 0, "设不了环境变量 \(key)") }

        let result = try sync(target["target"], "device-env", snapshot("device-env", ts: 9))
        try require(result.code == .success, "继承的 Git 变量挡住了同步：\(result.output)")
        try require(try target.remoteFile("device-env.json").contains("\"_ts\":9"), "目标远端没收到快照")
        try require(try head(decoy["decoy"]) == decoyHead && decoy.remoteMain == decoyRemote
                        && status(decoy["decoy"]) == decoyStatus, "诱饵仓库被改了")
        try require(!FileManager.default.fileExists(atPath: zshenvRan.path), "事务读了 ZDOTDIR 下的 .zshenv")
        try require(!FileManager.default.fileExists(atPath: decoy["decoy"].appendingPathComponent("device-env.json").path),
                    "快照写进了诱饵仓库")
    }
}

// MARK: - 小工具

private enum Scratch {
    static var made: [URL] = []

    static func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokei-sync-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        made.append(url)
        return url
    }

    static func removeAll() {
        for url in made { try? FileManager.default.removeItem(at: url) }
    }
}

private enum Poll {
    static func until(_ seconds: TimeInterval, _ message: String, _ done: () throws -> Bool) throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if try done() { return }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        if try done() { return }
        throw Failure(description: message)
    }

    static func file(_ url: URL, _ seconds: TimeInterval = 10) throws {
        try until(seconds, "等文件超时：\(url.path)") { FileManager.default.fileExists(atPath: url.path) }
    }
}

private extension Process {
    static func exits(_ pid: String, within seconds: TimeInterval) throws -> Bool {
        do {
            try Poll.until(seconds, "") { try Shell.run("/bin/kill", ["-0", pid], in: URL(fileURLWithPath: "/")).status != 0 }
            return true
        } catch is Failure {
            return false
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

private enum Shell {
    struct Outcome {
        var status: Int32
        var output: String
    }

    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    static func run(_ executable: String, _ arguments: [String], in directory: URL,
                    environment extra: [String: String] = [:]) throws -> Outcome {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env.merge(extra) { _, new in new }
        process.environment = env
        try process.run()
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Outcome(status: process.terminationStatus, output: String(decoding: bytes, as: UTF8.self))
    }

    @discardableResult
    static func git(_ arguments: [String], in directory: URL) throws -> String {
        let outcome = try run("/usr/bin/git", arguments, in: directory)
        guard outcome.status == 0 else {
            throw Failure(description: "git \(arguments.joined(separator: " ")) 失败：\(outcome.output)")
        }
        return outcome.output
    }

    static func text(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8).trimmed
    }

    static func executable(_ url: URL, _ contents: String) throws {
        try Data(contents.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
