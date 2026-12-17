import AppKit
import Foundation

/// 用量汇总（docs/app-spec/stats.md 第 1 节）：每个工具一行怎么取数、合计怎么算、复制文字长什么样。
/// 顺带守着几处同一条复制路径会用到的小工具：金额写法、Reserve 额度解码、工具主题色、账号打码。
@main
struct UsageSummaryBuilderCheck {
    private struct Failure: Error, CustomStringConvertible { let description: String }

    private static func check(_ ok: @autoclosure () -> Bool, _ what: String) throws {
        if !ok() { throw Failure(description: what) }
    }

    static func main() throws {
        L10n.forcedLanguage = AppLanguage.zh   // 断言中文输出，不随测试机的系统语言变
        _ = NSApplication.shared            // 取主题色要有 AppKit 实例

        let sample = try Sample.usage()
        try checkLines(sample)
        try checkText(sample)
        try checkUpdatedStamp(sample)
        try checkAccountLevelTools(sample)
        try checkSpecialTools(sample)
        try checkHelpers()
        print("usage summary builder checks passed")
    }

    // MARK: - 每个工具一行

    private static func checkLines(_ usage: UsageSnapshot) throws {
        var quiet = UsageToolVisibility.allVisible
        quiet.gemini = false
        quiet.codebuddy = false
        let lines = UsageSummaryBuilder.toolLines(usage: usage, range: .today, visibility: quiet)
        try check(lines.map(\.id) == ["claude", "codex", "codex_reserve", "devin", "minimax"],
                  "顺序和 id 不对：\(lines.map(\.id))")
        try check(lines.map(\.name) == ["Claude Code", "Codex", "Luna Reserve", "Devin", "MiniMax Code"],
                  "名称不对：\(lines.map(\.name))")

        let claude = lines[0]
        try check(claude.tokens == 2_000 + 300 + 400 + 100, "Claude token = 输入+输出+缓存读+缓存写")
        try check(claude.cost == 2.40 && claude.input == 2_000 && claude.output == 300
                  && claude.cacheRead == 400 && claude.cacheWrite == 100, "Claude 明细")
        try check(claude.hit == 35, "Claude 命中率")
        try check(lines[1].tokens == 900 && lines[1].cacheRead == 250 && lines[1].reason == 20,
                  "Codex 用采集器的 tokens，缓存读取 cached")
        try check(lines[2].tokens == 120 && lines[2].cost == 0.15, "Luna Reserve 取 reserve 那份数据")

        let devin = UsageSummaryBuilder.line(forToolID: "devin", usage: usage, range: .today, visibility: .allVisible)
        try check(devin?.name == "Devin" && devin?.tokens == 12_000 + 300 + 20_000 && devin?.sessions == 2,
                  "按 id 取 Devin 一行")
        let miniMax = UsageSummaryBuilder.line(forToolID: "minimax", usage: usage, range: .today, visibility: .allVisible)
        try check(miniMax?.name == "MiniMax Code" && miniMax?.tokens == 99_000 && miniMax?.sessions == 4,
                  "按 id 取 MiniMax 一行")
        try check(usage.minimaxStat.quotaSnapshot.isAvailable, "MiniMax 的额度和用量能一起解码")

        let gemini = UsageSummaryBuilder.line(forToolID: "gemini", usage: usage, range: .today, visibility: .allVisible)
        try check(gemini?.tokens == 90 + 15 + 30 + 6 && gemini?.reason == 6, "Gemini 把 thoughts 当推理算进总数")

        let all = UsageSummaryBuilder.toolLines(usage: usage, range: .today, visibility: .allVisible)
        try check(!all.contains { $0.id == "opencode" || $0.id == "grok" }, "全是 0 的工具不出现")
        try check(!UsageSummaryBuilder.toolLines(usage: usage, range: .today, visibility: quiet)
            .contains { $0.id == "gemini" }, "关掉的工具不出现")

        try check(usage.openclawStat.periods.today.reasoningTokens == 0, "旧版 OpenClaw 数据没有 reason 时按 0 解码")
        let openClaw = UsageSummaryBuilder.line(forToolID: "openclaw", usage: usage, range: .year, visibility: .allVisible)
        try check(openClaw?.tokens == 9 && openClaw?.reason == 9, "OpenClaw 的推理 token 进总数")

        let t = UsageSummaryBuilder.totals(for: lines)
        try check(t.tools == 5, "合计工具数")
        try check(abs(t.cost - 3.35) < 0.000_1, "合计成本 2.40+0.80+0.15")
        try check(t.input == 2_000 + 500 + 60 + 12_000 + 80_000, "合计输入")
        try check(t.output == 300 + 150 + 30 + 300 + 3_000, "合计输出")
    }

    // MARK: - 复制出去的文字

    private static func checkText(_ usage: UsageSnapshot) throws {
        let today = UsageSummaryBuilder.text(usage: usage, range: .today, visibility: .allVisible, updated: "09:15")
        for piece in ["Tokei 用量 · 今日", "Claude Code", "$2.40", "Codex", "$0.80", "Luna Reserve", "$0.15",
                      "Gemini", "$0.05", "CodeBuddy", "2.5 Credits", "Devin", "合计", "$3.40", "更新于 09:15"] {
            try check(today.contains(piece), "今日文字缺「\(piece)」：\(today)")
        }
        try check(!today.contains("OpenCode"), "全是 0 的工具不写进文字")

        var quiet = UsageToolVisibility.allVisible
        quiet.gemini = false
        quiet.codebuddy = false
        let quietText = UsageSummaryBuilder.text(usage: usage, range: .today, visibility: quiet)
        try check(!quietText.contains("Gemini") && quietText.contains("Luna Reserve"), "关掉的工具不写：\(quietText)")
        try check(quietText.contains("$3.35"), "合计跟着少掉关掉的工具：\(quietText)")
        try check(quietText.contains("输入"), "明细行写输入：\(quietText)")
        var noDevin = UsageToolVisibility.allVisible
        noDevin.devin = false
        try check(!UsageSummaryBuilder.text(usage: usage, range: .today, visibility: noDevin).contains("Devin"),
                  "关掉 Devin 后文字里没有它")

        let week = UsageSummaryBuilder.text(usage: usage, range: .week, visibility: .allVisible)
        try check(week.contains("Tokei 用量 · 本周") && week.contains("$5.50"), "本周用本周的数：\(week)")

        var mixed = usage
        mixed.deepseekHarnessStat.periods.today.costUSD = 0.42
        mixed.deepseekHarnessStat.periods.today.costYuan = 3.10
        mixed.deepseekHarnessStat.periods.today.inputTokens = 80
        try check(UsageSummaryBuilder.text(usage: mixed, range: .today, visibility: .allVisible).contains("¥3.10"),
                  "人民币成本照原币写出来")
        let mixedTotals = UsageSummaryBuilder.totals(
            for: UsageSummaryBuilder.toolLines(usage: mixed, range: .today, visibility: .allVisible))
        try check(mixedTotals.cost_cny == 3.10, "人民币单独合计")
    }

    private static func checkUpdatedStamp(_ usage: UsageSnapshot) throws {
        let stamped = UsageSummaryBuilder.text(usage: usage, range: .today, visibility: .allVisible,
                                               updated: "更新 08:07:06")
        try check(stamped.contains("更新于 08:07:06") && !stamped.contains("更新于 更新"), "店里的「更新 …」要换成「更新于 …」")
        try check(UsageSummaryBuilder.formatUpdatedLine("更新 08:07:06") == "更新于 08:07:06", "去掉「更新」前缀")
        try check(UsageSummaryBuilder.formatUpdatedLine("更新于 10:00") == "更新于 10:00", "已有「更新于」不重复加")
        try check(UsageSummaryBuilder.formatUpdatedLine("10:00") == "更新于 10:00", "光秃秃的时间补上前缀")
        try check(UsageSummaryBuilder.formatUpdatedLine("加载中…") == nil, "加载中不算时间")
        try check(UsageSummaryBuilder.formatUpdatedLine("预览") == nil
                  && UsageSummaryBuilder.formatUpdatedLine("加载失败") == nil
                  && UsageSummaryBuilder.formatUpdatedLine("  ") == nil
                  && UsageSummaryBuilder.formatUpdatedLine(nil) == nil, "状态字样和空白都不写")
    }

    // MARK: - 账号级工具不进合计

    private static func checkAccountLevelTools(_ usage: UsageSnapshot) throws {
        var ranges = TokenUsageSpans.empty
        ranges.today = TokenUsageSpan(tokensReported: 64_000, cacheHitRate: 20.0, inputTokens: 40_000, outputTokens: 12_000, cacheReadTokens: 12_000, cacheWriteTokens: 0,
                                       reasoningTokens: 0, costUSD: 1.10, requestCount: 30)
        var withAccounts = usage
        withAccounts.cursorStat.isAvailable = true
        withAccounts.cursorStat.usageStats = TokenUsageReport(periods: ranges)
        withAccounts.zaiStat.usageStats = TokenUsageReport(periods: ranges)

        let cursor = UsageSummaryBuilder.line(forToolID: "cursor", usage: withAccounts, range: .today,
                                              visibility: .allVisible)
        try check(cursor?.name == "Cursor" && cursor?.tokens == 64_000 && cursor?.calls == 30 && cursor?.cost == 1.10,
                  "Cursor 一行取账号用量")
        let lines = UsageSummaryBuilder.toolLines(usage: withAccounts, range: .today, visibility: .allVisible)
        try check(lines.contains { $0.id == "zai" }, "z.ai 也能单独复制")
        let plain = UsageSummaryBuilder.toolLines(usage: usage, range: .today, visibility: .allVisible)
        try check(UsageSummaryBuilder.totals(for: lines) == UsageSummaryBuilder.totals(for: plain),
                  "账号级的两行不改变任何合计")
        var hidden = UsageToolVisibility.allVisible
        hidden.cursor = false
        hidden.zai = false
        try check(!UsageSummaryBuilder.toolLines(usage: withAccounts, range: .today, visibility: hidden)
            .contains { $0.id == "cursor" || $0.id == "zai" }, "关掉后账号级的行不出现")
    }

    // MARK: - Copilot、Grok Bot

    private static func checkSpecialTools(_ usage: UsageSnapshot) throws {
        var ranges = TokenUsageSpans.empty
        ranges.today = TokenUsageSpan(inputTokens: 70, outputTokens: 18, cacheReadTokens: 40, cacheWriteTokens: 5, reasoningTokens: 4, costUSD: 0.9, creditPoints: 3,
                                       sessionCount: 2, coverageNote: "output_only")
        var withCopilot = usage
        withCopilot.copilotStat = TokenUsageReport(periods: ranges)
        let copilot = UsageSummaryBuilder.line(forToolID: "copilot", usage: withCopilot, range: .today,
                                               visibility: .allVisible)
        try check(copilot?.tokens == 18 + 4, "Copilot 只算输出和推理")
        try check(copilot?.output == 18 && copilot?.reason == 4, "Copilot 的输出、推理照写")
        try check(copilot?.input == nil && copilot?.cacheRead == nil && copilot?.cacheWrite == nil
                  && copilot?.cost == nil && copilot?.hit == nil, "Copilot 说不准的格子都不写")
        try check(copilot?.extra?.hasPrefix("仅输出") == true && copilot?.extra?.contains("3 Premium Requests") == true,
                  "Copilot 标「仅输出」并带上 Premium Requests：\(copilot?.extra ?? "nil")")
        var noCopilot = UsageToolVisibility.allVisible
        noCopilot.copilot = false
        try check(UsageSummaryBuilder.line(forToolID: "copilot", usage: withCopilot, range: .today,
                                           visibility: noCopilot) == nil, "关掉的 Copilot 不进分享")
        try check(UsageSummaryBuilder.line(forToolID: "copilot", usage: usage, range: .today,
                                           visibility: .allVisible) == nil, "Copilot 全是 0 时整行不出现")

        // Muse Code 的推理已经算在输出里，合计不能再加一遍；推理格照写。
        var museRanges = TokenUsageSpans.empty
        museRanges.today = TokenUsageSpan(inputTokens: 50, outputTokens: 30, cacheReadTokens: 10, cacheWriteTokens: 2, reasoningTokens: 8, costUSD: 0.2, sessionCount: 1)
        var withMuse = usage
        withMuse.musecodeStat = TokenUsageReport(periods: museRanges)
        let muse = UsageSummaryBuilder.line(forToolID: "musecode", usage: withMuse, range: .today,
                                            visibility: .allVisible)
        try check(muse?.tokens == 50 + 30 + 10 + 2, "Muse Code 合计不重复加推理：\(muse?.tokens ?? -1)")
        try check(muse?.reason == 8 && muse?.cost == 0.2, "Muse Code 推理、成本照写")

        // Qoder CLI / CN 用 CLI 给的精确 token（输入 + 输出 + 缓存读 + 缓存写），各格照写。
        var cliRanges = QoderSpans.empty
        cliRanges.today = QoderSpan(inputTokens: 40, outputTokens: 12, cacheReadTokens: 300, cacheWriteTokens: 6, sessionCount: 2)
        var withCli = usage
        withCli.qodercliStat.periods = cliRanges
        withCli.qodercliCNStat.periods = cliRanges
        for (id, name) in [("qodercli", "Qoder CLI"), ("qodercli_cn", "Qoder CN")] {
            let cli = UsageSummaryBuilder.line(forToolID: id, usage: withCli, range: .today, visibility: .allVisible)
            try check(cli?.name == name && cli?.tokens == 40 + 12 + 300 + 6, "\(name) 合计用精确 token")
            try check(cli?.input == 40 && cli?.output == 12 && cli?.cacheRead == 300 && cli?.cacheWrite == 6,
                      "\(name) 输入、输出、缓存读写照写")
        }

        var botRanges = QoderSpans.empty
        botRanges.previousWeek = QoderSpan(sessionCount: 0, callCount: 27, turnCount: 27)
        var withBot = usage
        withBot.grokBotStat.periods = botRanges
        let bot = UsageSummaryBuilder.line(forToolID: "grok-bot", usage: withBot, range: .priorWeek,
                                           visibility: .allVisible)
        try check(bot?.name == "Grok Bot" && bot?.calls == 27, "Grok Bot 没有账号用量时用本机调用数")
        try check(bot?.extra?.contains("27") == true, "Grok Bot 写上消息条数")
    }

    // MARK: - 同一条路径上的小工具

    private static func checkHelpers() throws {
        try check(nativeMoney(0.42, 3.10) == "$0.42 + ¥3.10", "美元、人民币分开写")
        try check(nativeMoney(0.004) == "<$0.01", "不足一分不能写成 $0.00")
        try check(nativeMoney(0) == "$0.00", "零就是零")
        let money = try JSONDecoder().decode(TokenUsageSpan.self, from: Data(#"{"cost":0.42,"cost_cny":3.1}"#.utf8))
        try check(money.costUSD == 0.42 && money.costYuan == 3.1, "两种币种都能解码")

        let stale = try JSONDecoder().decode(CodexReserveReading.self, from: Data(#"{"used_percent":61,"stale":true}"#.utf8))
        try check(stale.percentUsed == 61 && stale.staleFlag == true, "Reserve 额度的过期标记能解码")
        let legacy = try JSONDecoder().decode(CodexReserveReading.self, from: Data(#"{"used_percent":61}"#.utf8))
        try check(legacy.staleFlag == nil, "旧数据没有过期标记照样能解码")

        // 主题色按展示名取；漏登记的工具会掉进默认灰。
        let gray = NSColor(Theme.tTertiary)
        for name in ["Prime Agent", "DeepSeek Harness", "Kimi Code", "Muse Code", "GitHub Copilot", "Cursor",
                     "Grok Bot", "z.ai"] {
            try check(!NSColor(Theme.toolColor(for: name)).isEqual(gray), "\(name) 不能是默认灰")
        }

        // 复制页面图时账号打码：邮箱留前 3 位和域名，其余账号名留前 2 个字符。
        try check(Privacy.mask("reader@example.org") == "rea•••@example.org", "邮箱打码")
        try check(Privacy.mask("cd@y.io") == "c•••@y.io", "很短的邮箱只留一个字符")
        try check(Privacy.mask("tokeiuser") == "to•••", "非邮箱账号打码")
    }

    // MARK: - 样本数据

    /// 今天：Claude、Codex（含 Reserve）、Gemini、CodeBuddy、Devin、MiniMax 有用量；本周只有 Claude；
    /// 今年只有 OpenClaw 的推理 token；OpenCode、Grok 全是 0。
    private enum Sample {
        static func usage() throws -> UsageSnapshot {
            let json: [String: Any] = [
                "claude": ["ranges": ranges(
                    today: ["hit": 35, "in": 2_000, "out": 300, "cr": 400, "cw": 100, "cost": 2.40, "sessions": 3],
                    week: ["hit": 30, "in": 5_000, "out": 900, "cr": 800, "cw": 200, "cost": 5.50, "sessions": 6]),
                    "session_name": "sample", "session_total": 3],
                "codex": [
                    "ranges": ranges(today: ["hit": 33, "tokens": 900, "in": 500, "cached": 250, "out": 150,
                                             "reason": 20, "cost": 0.80, "sessions": 2]),
                    "reserve_ranges": ranges(today: ["hit": 25, "tokens": 120, "in": 60, "cached": 30, "out": 30,
                                                     "reason": 4, "cost": 0.15, "sessions": 1]),
                ],
                "gemini": ["ranges": ranges(today: ["hit": 12, "in": 90, "out": 30, "cached": 15, "thoughts": 6,
                                                    "cost": 0.05, "sessions": 1])],
                "grok": ["ranges": ranges()],
                "hermes": ["ranges": ranges()],
                "openclaw": ["ranges": ranges(year: ["reason": 9], extra: ["tasks": 0, "completed": 0, "failed": 0])],
                "codebuddy": ["ranges": ranges(today: ["hit": 30, "in": 70, "out": 25, "cr": 30, "credits": 2.5,
                                                       "sessions": 1])],
                "devin": ["ranges": ranges(today: ["hit": 62.5, "in": 12_000, "out": 300, "cr": 20_000, "sessions": 2]),
                          "quota": ["available": true, "plan": "Sample Free"]],
                "minimax": ["ranges": ranges(today: ["hit": 1.0, "in": 80_000, "out": 3_000, "cr": 1_000,
                                                     "cw": 15_000, "sessions": 4]),
                            "quota": ["available": true, "plan": "Sample Plan"]],
                "opencode": ["ranges": ranges()],
            ]
            let data = try JSONSerialization.data(withJSONObject: json)
            do { return try JSONDecoder().decode(UsageSnapshot.self, from: data) } catch {
                throw Failure(description: "样本解码失败：\(error)")
            }
        }

        /// 六个时间范围；没给的范围全是 0。
        private static func ranges(today: [String: Any] = [:], week: [String: Any] = [:], year: [String: Any] = [:],
                                   extra: [String: Any] = [:]) -> [String: Any] {
            func filled(_ values: [String: Any]) -> [String: Any] {
                var range: [String: Any] = ["models": [Any]()]
                for key in ["hit", "in", "out", "cr", "cw", "cached", "thoughts", "reason", "cost", "sessions",
                            "tokens", "credits"] { range[key] = 0 }
                range.merge(extra) { a, _ in a }
                range.merge(values) { _, b in b }
                return range
            }
            return ["today": filled(today), "yesterday": filled([:]), "week": filled(week),
                    "last_week": filled([:]), "month": filled([:]), "year": filled(year)]
        }
    }
}
