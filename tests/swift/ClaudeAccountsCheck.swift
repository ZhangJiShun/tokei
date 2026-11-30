import Foundation

@main struct ClaudeAccountsCheck {
    static let orgA = "bdd716b7-1111-4222-8333-444455556666"
    static let orgB = "ea7f7362-aaaa-4bbb-8ccc-ddddeeeeffff"

    static func obs(_ org: String, q5: Double?, updated: Int, q7: Double? = 10, reset: Int = 5_000) -> ClaudeAccountObservation {
        ClaudeAccountObservation(org: org, q5: q5, q5Reset: reset, q7: q7, q7Reset: reset + 100,
                                 qf: nil, qfReset: nil, updated: updated)
    }

    static func main() {
        // 组织 ID：缓存文件里请求地址带的那一个；别的组织路径、不完整的、非 usage 的都不认。
        let data = Data("junk\u{0}https://claude.ai/api/organizations/\(orgB)/usage?x=1\u{0}zstd".utf8)
        precondition(ClaudeAccounts.organizationID(in: data) == orgB)
        precondition(ClaudeAccounts.organizationID(in: Data("organizations/\(orgB)/members".utf8)) == nil)
        precondition(ClaudeAccounts.organizationID(in: Data("organizations/short/usage".utf8)) == nil)
        let two = Data("organizations/\(orgA)/settings organizations/\(orgB)/usage".utf8)
        precondition(ClaudeAccounts.organizationID(in: two) == orgB)

        // 记账：一次发现两个账号时，读数更老的是 ①。
        var registry = ClaudeAccountRegistry()
        precondition(ClaudeAccounts.record([obs(orgB, q5: 3, updated: 2_000), obs(orgA, q5: 77, updated: 1_000)], into: &registry))
        precondition(registry.accounts[orgA]?.number == 1)
        precondition(registry.accounts[orgB]?.number == 2)
        // 旧读数不覆盖新读数；新读数覆盖旧读数；没有额度数字的读数不记。
        precondition(!ClaudeAccounts.record([obs(orgA, q5: 1, updated: 900)], into: &registry))
        precondition(registry.accounts[orgA]?.q5 == 77)
        precondition(!ClaudeAccounts.record([obs(orgA, q5: nil, updated: 5_000, q7: nil)], into: &registry))
        precondition(ClaudeAccounts.record([obs(orgA, q5: 50, updated: 1_500)], into: &registry))
        precondition(registry.accounts[orgA]?.q5 == 50)
        // 第三个账号拿到下一个编号，不挤占已有编号。
        let orgC = "c0ffee00-0000-4000-8000-000000000000"
        precondition(ClaudeAccounts.record([obs(orgC, q5: 9, updated: 100)], into: &registry))
        precondition(registry.accounts[orgC]?.number == 3)

        // 输出：不足两个账号不输出；读数最新且新鲜的是当前登录，其余整体标过期。
        var single = ClaudeAccountRegistry()
        _ = ClaudeAccounts.record([obs(orgA, q5: 10, updated: 1_000)], into: &single)
        precondition(ClaudeAccounts.payload(from: single, now: 1_100) == nil)

        var pair = ClaudeAccountRegistry()
        _ = ClaudeAccounts.record([obs(orgA, q5: 77, updated: 1_000, reset: 9_000),
                                   obs(orgB, q5: 3, updated: 1_900, reset: 9_000)], into: &pair)
        let now = 2_000
        let list = ClaudeAccounts.payload(from: pair, now: now)!
        precondition(list.count == 2)
        precondition(list[0]["number"] as? Int == 1 && list[0]["live"] as? Bool == false)
        precondition(list[0]["q5_stale"] as? Bool == true && list[0]["q7_stale"] as? Bool == true)
        precondition(list[1]["number"] as? Int == 2 && list[1]["live"] as? Bool == true)
        precondition(list[1]["q5_stale"] as? Bool == false)
        // 当前登录账号的窗口自己重置时间过了，也要标过期。
        let afterReset = ClaudeAccounts.payload(from: pair, now: 9_500)!
        precondition(afterReset[1]["live"] as? Bool == false)   // 读数太久没更新，没人算当前登录
        precondition(afterReset[1]["q5_stale"] as? Bool == true)
        let expiredOnly = ClaudeAccounts.payload(from: pair, now: 9_100)!
        precondition(expiredOnly[1]["q5_stale"] as? Bool == true)

        // 对调编号。
        precondition(ClaudeAccounts.swapNumbers(orgA, orgB, in: &pair))
        precondition(pair.accounts[orgA]?.number == 2 && pair.accounts[orgB]?.number == 1)
        precondition(!ClaudeAccounts.swapNumbers(orgA, "missing", in: &pair))

        // 落盘往返（用环境变量指定的临时文件）。
        let file = NSTemporaryDirectory() + "claude_accounts_check_\(UUID().uuidString).json"
        setenv("TOKEI_CLAUDE_ACCOUNTS_FILE", file, 1)
        defer { try? FileManager.default.removeItem(atPath: file) }
        ClaudeAccounts.observe([obs(orgA, q5: 77, updated: 1_000), obs(orgB, q5: 3, updated: 1_900)], discoveredAt: 1_950)
        let loaded = ClaudeAccounts.load()
        precondition(loaded.accounts.count == 2 && loaded.lastDiscovery == 1_950)
        var raw: [String: Any] = ["claude": ["q5": 3]]
        ClaudeAccounts.attach(to: &raw, now: 2_000)
        precondition(((raw["claude"] as? [String: Any])?["accounts"] as? [[String: Any]])?.count == 2)
        // 顶层读数跟「当前登录」的账号走，哪怕之前顶层装的是别的账号（命令行读了没登录的账号）。
        var mixed: [String: Any] = ["claude": ["q5": 0.0, "q7": 21.0, "q_updated": 1_990]]
        ClaudeAccounts.attach(to: &mixed, now: 2_000)
        let topClaude = mixed["claude"] as! [String: Any]
        precondition(topClaude["q5"] as? Double == 3 && topClaude["q7"] as? Double == 10)
        precondition(topClaude["q_updated"] as? Int == 1_900 && topClaude["q5_stale"] as? Bool == false)
        precondition((mixed["quota_identity"] as? [String: String])?["claude"]?.count == 64)
        // 换号时间线：第一次同时发现两个账号，按读数先后各记一笔；之后最新账号变了才追加。
        var tl = ClaudeAccountRegistry()
        _ = ClaudeAccounts.record([obs(orgB, q5: 3, updated: 2_000), obs(orgA, q5: 77, updated: 1_000)], into: &tl)
        precondition(tl.timeline == [ClaudeAccountSwitch(t: 1_000, org: orgA), ClaudeAccountSwitch(t: 2_000, org: orgB)])
        _ = ClaudeAccounts.record([obs(orgB, q5: 4, updated: 2_500)], into: &tl)       // 还是 B：不追加
        precondition(tl.timeline.count == 2)
        _ = ClaudeAccounts.record([obs(orgA, q5: 70, updated: 3_000)], into: &tl)      // 换回 A：追加
        precondition(tl.timeline.last == ClaudeAccountSwitch(t: 3_000, org: orgA) && tl.timeline.count == 3)
        _ = ClaudeAccounts.record([obs(orgB, q5: 5, updated: 2_800)], into: &tl)       // 迟到的旧读数：不追加
        precondition(tl.timeline.count == 3)
        // 老格式的账号文件（没有 timeline / lastDiscovery）也能读。
        let legacy = Data("{\"version\":1,\"accounts\":{}}".utf8)
        precondition((try? JSONDecoder().decode(ClaudeAccountRegistry.self, from: legacy))?.timeline == [])
        // 命令行补读：只更新已认识的账号，不新建、不动编号和换号时间线；比桌面读数新才用来显示。
        var cli = ClaudeAccountRegistry()
        _ = ClaudeAccounts.record([obs(orgA, q5: 77, updated: 1_000, reset: 9_000), obs(orgB, q5: 3, updated: 5_000, reset: 9_000)], into: &cli)
        let timelineBefore = cli.timeline
        precondition(!ClaudeAccounts.recordCLI(org: orgC, q5: 1, q5Reset: 2, q7: 3, q7Reset: 4, at: 6_000, into: &cli))
        precondition(cli.accounts.count == 2)
        precondition(ClaudeAccounts.recordCLI(org: orgA.uppercased(), q5: 0, q5Reset: 20_000, q7: 11, q7Reset: 90_000, at: 6_000, into: &cli))
        precondition(cli.timeline == timelineBefore)
        precondition(cli.accounts[orgA]?.number == 1 && cli.accounts[orgA]?.q5 == 77)
        // 命令行读数 6_000 比桌面读数 1_000 新：账号 ① 显示命令行的数，不是「当前登录」，读数新鲜时不标过期。
        let shown = ClaudeAccounts.payload(from: cli, now: 6_100)!
        let first = shown.first { ($0["number"] as? Int) == 1 }!
        precondition(first["live"] as? Bool == false)
        precondition(first["q5"] as? Double == 0 && first["q5_reset"] as? Int == 20_000)
        precondition(first["q5_stale"] as? Bool == false && first["q7"] as? Double == 11)
        precondition(first["q_updated"] as? Int == 6_000)
        // 命令行读数太久没更新就标过期；桌面读数更新时仍用桌面的。
        let old = ClaudeAccounts.payload(from: cli, now: 6_000 + ClaudeAccounts.cliFreshTTL + 60)!
        precondition(old.first { ($0["number"] as? Int) == 1 }!["q5_stale"] as? Bool == true)
        let second = shown.first { ($0["number"] as? Int) == 2 }!
        precondition(second["q5"] as? Double == 3 && second["live"] as? Bool == true)
        _ = ClaudeAccounts.record([obs(orgA, q5: 40, updated: 7_000, reset: 30_000)], into: &cli)
        let desktopWins = ClaudeAccounts.payload(from: cli, now: 7_050)!.first { ($0["number"] as? Int) == 1 }!
        precondition(desktopWins["q5"] as? Double == 40)

        // Fable 周额度：命令行读到比桌面新就用它，新鲜期按自己的读取时间算；没读到 Fable 的那次不冲掉旧数。
        var fable = ClaudeAccountRegistry()
        _ = ClaudeAccounts.record([obs(orgA, q5: 77, updated: 1_000, reset: 90_000),
                                   ClaudeAccountObservation(org: orgB, q5: 3, q5Reset: 90_000, q7: 10, q7Reset: 90_100,
                                                            qf: 11, qfReset: 90_200, updated: 1_000)], into: &fable)
        precondition(ClaudeAccounts.recordCLI(org: orgB, q5: 32, q5Reset: 90_000, q7: 37, q7Reset: 90_100,
                                              qf: 40, qfReset: 90_200, at: 6_000, into: &fable))
        let withQf = ClaudeAccounts.payload(from: fable, now: 6_100)!.first { ($0["number"] as? Int) == 2 }!
        precondition(withQf["qf"] as? Double == 40 && withQf["qf_stale"] as? Bool == false)
        _ = ClaudeAccounts.recordCLI(org: orgB, q5: 33, q5Reset: 90_000, q7: 38, q7Reset: 90_100, at: 7_000, into: &fable)
        precondition(fable.accounts[orgB]?.cliQf == 40 && fable.accounts[orgB]?.cliQfUpdated == 6_000)
        let lateQf = ClaudeAccounts.payload(from: fable, now: 6_000 + ClaudeAccounts.cliFreshTTL + 60)!.first { ($0["number"] as? Int) == 2 }!
        precondition(lateQf["qf"] as? Double == 40 && lateQf["qf_stale"] as? Bool == true)

        // 顶层读数的命令行来源：取各账号里命令行读数最新的那条；形状和客户端读数一致；超过新鲜期标过期。
        var snap = ClaudeAccountRegistry()
        _ = ClaudeAccounts.record([obs(orgA, q5: 70, updated: 1_000, reset: 9_000), obs(orgB, q5: 3, updated: 1_100, reset: 9_000)], into: &snap)
        precondition(ClaudeAccounts.freshestCLISnapshot(from: snap, now: 6_000) == nil)
        _ = ClaudeAccounts.recordCLI(org: orgA, q5: 5, q5Reset: 20_000, q7: 12, q7Reset: 90_000, at: 5_000, into: &snap)
        _ = ClaudeAccounts.recordCLI(org: orgB, q5: 40, q5Reset: 21_000, q7: 20, q7Reset: 91_000, at: 5_500, into: &snap)
        let top = ClaudeAccounts.freshestCLISnapshot(from: snap, now: 5_600)!
        precondition(top["q5"] as? Double == 40 && top["q5_reset"] as? Int == 21_000 && top["q_updated"] as? Int == 5_500)
        precondition(top["q5_stale"] as? Bool == false && (top["_identity"] as? String)?.count == 64)
        precondition(top["_identity"] as? String != (ClaudeAccounts.freshestCLISnapshot(from: {
            var r = snap; r.accounts[orgA]?.cliUpdated = 9_000; return r }(), now: 9_100)!["_identity"] as? String))
        let aged = ClaudeAccounts.freshestCLISnapshot(from: snap, now: 5_500 + ClaudeAccounts.cliFreshTTL + 10)!
        precondition(aged["q5_stale"] as? Bool == true && aged["q7_stale"] as? Bool == true)

        // 换号时间线：旧点位按时间推断账号；第一条记录之前归不了账号。
        let line = [ClaudeAccountSwitch(t: 1_000, org: orgA), ClaudeAccountSwitch(t: 2_000, org: orgB), ClaudeAccountSwitch(t: 3_000, org: orgA)]
        precondition(ClaudeAccounts.org(at: 999, in: line) == nil)
        precondition(ClaudeAccounts.org(at: 1_000, in: line) == orgA)
        precondition(ClaudeAccounts.org(at: 2_500, in: line) == orgB)
        precondition(ClaudeAccounts.org(at: 9_999, in: line) == orgA)
        precondition(ClaudeAccounts.org(at: 5, in: []) == nil)

        // 桌面版刚换号、还没查额度：任何组织接口的请求都能认出当前账号。
        precondition(ClaudeAccounts.requestOrganizationID(in: Data("https://claude.ai/api/organizations/\(orgB)/plugins?x".utf8)) == orgB)
        precondition(ClaudeAccounts.requestOrganizationID(in: Data("organizations/\(orgB)".utf8)) == nil)
        precondition(ClaudeAccounts.requestOrganizationID(in: Data("organizations/short/plugins".utf8)) == nil)
        precondition(ClaudeAccounts.requestOrganizationID(in: Data(String(repeating: "x", count: 5000).utf8) + Data("organizations/\(orgB)/usage".utf8)) == nil)
        var switched = ClaudeAccountRegistry()
        _ = ClaudeAccounts.record([obs(orgB, q5: 0, updated: 1_000), obs(orgA, q5: 11, updated: 10_000, reset: 50_000)], into: &switched)
        precondition(switched.timeline.last?.org == orgA)
        // 换号前：A 读数最新，是当前登录。
        precondition(ClaudeAccounts.payload(from: switched, now: 10_100)!.first { $0["org"] as? String == orgA }!["live"] as? Bool == true)
        precondition(ClaudeAccounts.noteActive(org: orgB.uppercased(), at: 10_400, since: 10_200, in: &switched))
        let afterSwitch = ClaudeAccounts.payload(from: switched, now: 10_500)!
        let rowA = afterSwitch.first { $0["org"] as? String == orgA }!, rowB = afterSwitch.first { $0["org"] as? String == orgB }!
        precondition(rowB["live"] as? Bool == true && rowA["live"] as? Bool == false)
        // B 的桌面读数还是换号前的老数：当前登录，但读数照样标过期；A 换走了也标过期。
        precondition(rowB["q5_stale"] as? Bool == true && rowA["q5_stale"] as? Bool == true)
        // 时间线从这一轮连续请求里最早那条记起；旧请求不倒退；重复同一条不算变化。
        precondition(switched.timeline.last == ClaudeAccountSwitch(t: 10_200, org: orgB))
        precondition(!ClaudeAccounts.noteActive(org: orgA, at: 10_300, since: 10_300, in: &switched))
        precondition(!ClaudeAccounts.noteActive(org: orgB, at: 10_400, since: 10_200, in: &switched))
        // 换回 A 并查了额度：额度读数比请求新，按读数判断。
        _ = ClaudeAccounts.record([obs(orgA, q5: 12, updated: 11_000, reset: 50_000)], into: &switched)
        precondition(ClaudeAccounts.payload(from: switched, now: 11_100)!.first { $0["org"] as? String == orgA }!["live"] as? Bool == true)
        // 请求超过新鲜期：退回老规则（读数也过期了，谁都不是当前登录）。
        var quiet = switched; quiet.accounts[orgA]?.updated = 10_000
        precondition(ClaudeAccounts.payload(from: quiet, now: 10_400 + ClaudeAccounts.liveTTL + 10)!.allSatisfy { $0["live"] as? Bool == false })
        // 没记过额度的账号：不进时间线，也不让别人变成「未登录」。
        var unknown = switched
        let orgD = "d0d0d0d0-0000-4000-8000-000000000000"
        precondition(ClaudeAccounts.noteActive(org: orgD, at: 12_000, since: 12_000, in: &unknown))
        precondition(unknown.timeline.last?.org != orgD)
        precondition(ClaudeAccounts.payload(from: unknown, now: 12_100)!.first { $0["org"] as? String == orgA }!["live"] as? Bool == true)
        // 旧记录文件没有这两个字段也能读。
        let legacyActive = try! JSONDecoder().decode(ClaudeAccountRegistry.self, from: Data(#"{"version":1,"accounts":{}}"#.utf8))
        precondition(legacyActive.activeOrg == nil && legacyActive.activeSeen == 0)

        // 后台 CLI 读数享 35 分钟宽限（32 分钟仍新鲜，避免 30 分钟刷新边界闪烁）；用尽态享 2 小时宽限。
        var bg = ClaudeAccountRegistry()
        _ = ClaudeAccounts.record([obs(orgA, q5: 10, updated: 1_000, reset: 20_000),
                                   obs(orgB, q5: 20, updated: 10_000, reset: 20_000)], into: &bg)
        _ = ClaudeAccounts.recordCLI(org: orgA, q5: 35, q5Reset: 20_000, q7: 50, q7Reset: 90_000, at: 10_000, into: &bg)
        let at32m = ClaudeAccounts.payload(from: bg, now: 10_000 + 32 * 60)!.first { $0["org"] as? String == orgA }!
        precondition(at32m["q5_stale"] as? Bool == false && at32m["q7_stale"] as? Bool == false)
        let at36m = ClaudeAccounts.payload(from: bg, now: 10_000 + 36 * 60)!.first { $0["org"] as? String == orgA }!
        precondition(at36m["q5_stale"] as? Bool == true)
        _ = ClaudeAccounts.recordCLI(org: orgA, q5: 100, q5Reset: 20_000, q7: 50, q7Reset: 90_000, at: 10_000, into: &bg)
        let exhausted90m = ClaudeAccounts.payload(from: bg, now: 10_000 + 90 * 60)!.first { $0["org"] as? String == orgA }!
        precondition(exhausted90m["q5_stale"] as? Bool == false)

        // backfillEmail 只在邮箱为空时自动补填，绝不覆盖用户手填邮箱。
        precondition(ClaudeAccounts.backfillEmail(org: orgA, email: "auto@example.com", in: &bg))
        precondition(bg.accounts[orgA]?.email == "auto@example.com")
        precondition(!ClaudeAccounts.backfillEmail(org: orgA, email: "other@example.com", in: &bg))
        precondition(bg.accounts[orgA]?.email == "auto@example.com")

        // 订阅详情缓存路径识别：只认 subscription_details，不误认 paused_subscription_details。
        precondition(ClaudeAccounts.subscriptionOrganizationID(in: Data("https://claude.ai/api/organizations/\(orgA)/subscription_details?cached=true".utf8)) == orgA)
        precondition(ClaudeAccounts.subscriptionOrganizationID(in: Data("https://claude.ai/api/organizations/\(orgA)/paused_subscription_details".utf8)) == nil)

        // 订阅持久化与 payload 透出：手动到期日 + 官方到期日优先级。
        precondition(ClaudeAccounts.recordBillingMeta(org: orgA, billingType: "apple_subscription", createdAt: 1_790_000_000, in: &bg))
        precondition(ClaudeAccounts.recordSubscription(
            org: orgA,
            details: ClaudeSubscriptionDetails(until: nil, billingInterval: "monthly", detailsURL: "https://apps.apple.com/account/subscriptions"),
            updated: 10_500,
            in: &bg
        ))
        precondition(ClaudeAccounts.setProfile(org: orgA, email: "auto@example.com", plan: "Pro", manualSubscriptionUntil: 1_800_000_000, in: &bg))
        let subRowA = ClaudeAccounts.payload(from: bg, now: 10_600)!.first { $0["org"] as? String == orgA }!
        precondition(subRowA["subscription_until"] as? Int == 1_800_000_000 && subRowA["subscription_source"] as? String == "manual")
        precondition(subRowA["billing_type"] as? String == "apple_subscription" && subRowA["billing_interval"] as? String == "monthly")
        // 官方返回精确到期日时覆盖手动值。
        precondition(ClaudeAccounts.recordSubscription(
            org: orgA,
            details: ClaudeSubscriptionDetails(until: 1_805_000_000, billingInterval: "monthly", detailsURL: nil),
            updated: 10_700,
            in: &bg
        ))
        let subRowOfficial = ClaudeAccounts.payload(from: bg, now: 10_800)!.first { $0["org"] as? String == orgA }!
        precondition(subRowOfficial["subscription_until"] as? Int == 1_805_000_000 && subRowOfficial["subscription_source"] as? String == "official")

        print("Claude accounts checks passed")
    }
}
