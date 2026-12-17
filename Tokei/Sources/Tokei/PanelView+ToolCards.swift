import SwiftUI
import AppKit
import TokeiUpdateSecurity

extension PanelRoot {
    // MARK: - Claude 卡片
    @ViewBuilder
    func claudeBlock(_ c: ClaudeReport, _ r: ClaudeSpan) -> some View {
        let quotaState = SubscriptionQuotaState.classify([
            (value: c.fiveHourPct, stale: c.fiveHourStale),
            (value: c.weekPct, stale: c.weekStale),
            (value: c.fableWeekPct, stale: c.fableWeekStale),
        ])
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("Claude Code", tint: Theme.claude, sessions: r.sessionCount, toolID: r.sessionCount > 0 ? "claude" : nil)
            if r.sessionCount > 0 {
                SpendHeadline(value: Fmt.compactCount(r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens), caption: L("%@ 总量", sel.label), tint: Theme.claude,
                             cost: nativeMoney(r.costUSD))
                metricGrid([], hit: r.cacheHitRate, extra: [
                    .init("arrow.down", L("输入"), Fmt.compactCount(r.inputTokens)),
                    .init("arrow.up", L("输出"), Fmt.compactCount(r.outputTokens)),
                    .init("bolt.fill", L("缓存读"), Fmt.compactCount(r.cacheReadTokens)),
                    .init("square.stack.3d.up.fill", L("缓存写"), Fmt.compactCount(r.cacheWriteTokens)),
                ] + perfMetrics(r.speed), tint: Theme.claude)
                let claudeRows = r.modelRows.filter { $0.modelName != "合成" }.map { m in // l10n-ignore
                    let denom = m.cacheReadTokens + m.cacheWriteTokens + m.inputTokens
                    let hit = denom > 0 ? Double(m.cacheReadTokens) / Double(denom) * 100 : 0
                    return ModelRow(name: m.modelName, pin: m.inputPrice, pout: m.outputPrice, pcr: m.cacheReadPrice ?? 0,
                                   cost: m.costUSD, total: m.totalPoints, hit: hit,
                                   tokIn: m.inputTokens, tokOut: m.outputTokens, tokCR: m.cacheReadTokens, tokCW: m.cacheWriteTokens,
                                   perf: r.speed?.model(named: m.modelName),
                                   webSearches: m.webSearchCount ?? 0, webFetches: m.webFetchCount ?? 0)
                }
                if !claudeRows.isEmpty {
                    modelDisclosure(claudeRows, open: modelListOpen("claude"), tint: Theme.claude)
                }
            } else if quotaState != .unavailable {
                usageEmptyHint(recent: recentUsageHint { key in
                    let range = c.periods.get(key)
                    return range.inputTokens + range.outputTokens + range.cacheReadTokens + range.cacheWriteTokens
                })
            }

            Group {
            if quotaState != .unavailable, let accounts = c.accountRows, accounts.count >= 2 {
                // 桌面版登录了多个账号：额度按账号拆成几小块，数字角标对应表盘上的账号。
                thinDivider
                claudeAccountQuotas(accounts)
            } else if quotaState != .unavailable {
                thinDivider
                if let q5 = c.fiveHourPct {
                    quotaRow(title: L("5h 剩余"), pct: 100 - q5, reset: c.fiveHourResetAt,
                             tint: Theme.claude, stale: c.fiveHourStale == true)
                }
                if let q7 = c.weekPct {
                    quotaRow(title: L("周 · 全部 剩余"), pct: 100 - q7, reset: c.weekResetAt,
                             tint: Theme.claude, stale: c.weekStale == true)
                    cycleSpendRow("claude", reset: c.weekResetAt)
                }
                if let qf = c.fableWeekPct {
                    quotaRow(title: L("周 · Fable 剩余"), pct: 100 - qf, reset: c.fableWeekResetAt,
                             tint: .orange, stale: c.fableWeekStale == true)
                }
                claudeQuotaStatus(c)
            } else if r.sessionCount > 0 {
                thinDivider
                quotaStateNotice(
                    title: L("暂未读取到额度数据"),
                    detail: L("用量统计不受影响。在「账号」页完成命令行登录后，客户端没开时也能读到额度。"),
                    source: L("Claude Code 额度缓存"),
                    updated: c.quotaUpdatedAt,
                    tint: Theme.claude
                )
            }
            resetAnnouncements(.claude)
            }
            .cardShareExcluded()
        }
    }

    // MARK: - Codex 卡片
    @ViewBuilder
    func codexBlock(_ x: CodexReport, _ r: CodexSpan) -> some View {
        let reserve = x.reservePeriods?.get(sel)
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("Codex", tint: Theme.codex, sessions: r.sessionCount,
                     toolID: r.hasUsage || reserve?.hasUsage == true ? "codex" : nil)
            if r.hasUsage {
                SpendHeadline(value: Fmt.compactCount(r.inputTokens + r.cachedTokens + r.outputTokens), caption: L("%@ 总量", sel.label), tint: Theme.codex, cost: nativeMoney(r.costUSD))
                metricGrid([],
                    hit: r.cacheHitRate, extra: {
                    var items: [Metric] = [
                        .init("arrow.down", L("输入"), Fmt.compactCount(r.inputTokens)),
                        .init("bolt.fill", L("缓存读"), Fmt.compactCount(r.cachedTokens)),
                        .init("arrow.up", L("输出"), Fmt.compactCount(r.outputTokens)),
                    ]
                    if r.reasoningTokens > 0 { items.append(.init("brain", L("推理"), Fmt.compactCount(r.reasoningTokens))) }
                    return items + perfMetrics(r.speed)
                }(), tint: Theme.codex)
                if !r.modelRows.isEmpty {
                    tokenModelDisclosure(r.modelRows, open: modelListOpen("codex"), tint: Theme.codex,
                                         reasonIncludedInOutput: true, perf: r.speed)
                }
            } else if x.hasQuotaData && reserve?.hasUsage != true {
                usageEmptyHint(recent: recentUsageHint { key in
                    let range = x.periods.get(key)
                    return range.inputTokens + range.outputTokens + range.reasoningTokens
                })
            }
            Group {
            if x.hasQuotaData {
                thinDivider
            }
            if let p5 = x.fiveHourPercent {
                quotaRow(title: L("5h 剩余"), pct: 100 - p5, reset: x.fiveHourResetTime,
                         tint: Theme.codex, stale: x.fiveHourIsStale == true)
            }
            if let pw = x.weekPercent {
                quotaRow(title: L("周 剩余"), pct: 100 - pw, reset: x.weekResetTime,
                         tint: Theme.codex, stale: x.weekIsStale == true)
                cycleSpendRow("codex", reset: x.weekResetTime)
            }
            // Reserve 常驻:额度行跟 5h/周排在一起;按模型紧跟额度行,不跟重置卡/plan隔开。
            if let q = x.reserveLimit, let pct = q.percentUsed {
                quotaRow(title: L("Reserve 剩余"), pct: 100 - pct, detail: L("常规额度外"),
                         reset: q.resetsAtEpoch, tint: Theme.codex, stale: q.staleFlag == true)
            }
            }
            .cardShareExcluded()
            // Reserve 用量明细:只有按模型一行,紧跟额度行。
            if let reserve, reserve.hasUsage {
                codexReserveBlock(reserve)
            }
            Group {
            if x.fiveHourIsStale == true || x.weekIsStale == true || x.reserveLimit?.staleFlag == true {
                staleQuotaFootnote(
                    updated: x.quotaUpdatedAt,
                    help: L("窗口重置后本机又用过 Codex，旧读数不再准确；等下一条额度记录更新。"))
            }
            if let cards = x.resetCards, cards.cardCount > 0 {
                codexResetCardsRow(cards)
            }
            if let plan = x.planName {
                HStack {
                    Text("plan").font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tTertiary)
                    Spacer()
                    Text(plan)
                        .font(.num(Theme.fontSize(10), .semibold))
                        .foregroundStyle(Theme.tSecondary)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(Theme.codex.opacity(0.16)))
                }
            }
            if r.hasUsage && !x.hasQuotaData {
                thinDivider
                quotaStateNotice(
                    title: L("暂未读取到额度数据"),
                    detail: L("用量统计不受影响；检测到订阅周期后会自动展示。"),
                    source: L("Codex 本地状态"),
                    updated: nil,
                    tint: Theme.codex
                )
            }
            resetAnnouncements(.codex)
            }
            .cardShareExcluded()
        }
    }

    /// AIHOT「额外重置」紧凑块：Codex、Gemini（Antigravity）、Claude、Grok Bot 四张卡的底部共用。
    @ViewBuilder
    func resetAnnouncements(_ source: ResetSource, divider: Bool = true) -> some View {
        if showsResetAnnouncements(source) {
            if divider { thinDivider }
            ResetAnnouncementView(monitor: .shared(source), live: scrollsContent && store.popoverVisible)
        }
    }

    // MARK: - Kimi Code 卡片
    // 额度来自官方 usages 接口,登录态由 Kimi Code CLI 自己刷新(有效期很短),
    // 因此这里必须能表达"读数已过期",而不是把上一次的百分比一直显示下去。
    @ViewBuilder
    func kimiCodeBlock(_ x: KimiCodeReport, _ r: TokenUsageSpan) -> some View {
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("Kimi Code", tint: Theme.kimicode, sessions: r.sessionCount, toolID: r.sessionCount > 0 ? "kimicode" : nil)
            if r.sessionCount > 0 {
                SpendHeadline(value: Fmt.compactCount(r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens + r.reasoningTokens),
                             caption: L("%@ 总量", sel.label), tint: Theme.kimicode)
                metricGrid([], hit: r.cacheHitRate, extra: tokenUsageMetrics(r), tint: Theme.kimicode)
                if !r.modelRows.isEmpty {
                    tokenModelDisclosure(r.modelRows, open: modelListOpen("kimicode"), tint: Theme.kimicode)
                }
            } else if x.hasQuota {
                usageEmptyHint(recent: recentUsageHint { key in
                    let range = x.periods.get(key)
                    return range.inputTokens + range.outputTokens + range.cacheReadTokens + range.cacheWriteTokens + range.reasoningTokens
                })
            } else {
                emptyHint
            }
            Group {
            if x.hasQuota || x.hasStaleQuota {
                thinDivider
            }
            if let p5 = x.fiveHourPercent {
                quotaRow(title: L("5h 剩余"), pct: 100 - p5, reset: x.fiveHourResetTime,
                         tint: Theme.kimicode, stale: x.fiveHourIsStale == true)
            }
            if let pw = x.weekPercent {
                // 接口只给了这一档的重置时刻,没有说周期是周还是月,所以标题不写周期名。
                quotaRow(title: L("订阅额度 剩余"), pct: 100 - pw, reset: x.weekResetTime,
                         tint: Theme.kimicode, stale: x.weekIsStale == true)
            }
            if x.hasStaleQuota {
                staleQuotaFootnote(
                    updated: x.quotaUpdatedAt,
                    help: L("Kimi Code 的登录态很快到期，过期后 Tokei 不再查询官方额度，也不会代它刷新。在 Kimi Code 里发一条消息即可让它自行刷新，额度随后恢复更新。"))
            }
            if let plan = x.planName, !plan.isEmpty {
                HStack {
                    Text("plan").font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tTertiary)
                    Spacer()
                    Text(plan.replacingOccurrences(of: "LEVEL_", with: ""))
                        .font(.num(Theme.fontSize(10), .semibold))
                        .foregroundStyle(Theme.tSecondary)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(Theme.kimicode.opacity(0.16)))
                }
            }
            if r.sessionCount > 0 && !x.hasQuota && !x.hasStaleQuota {
                thinDivider
                quotaStateNotice(
                    title: L("暂未读取到额度数据"),
                    detail: L("用量统计不受影响；登录 Kimi Code 后会自动展示官方额度。"),
                    source: L("Kimi Code 本地登录态"),
                    updated: nil,
                    tint: Theme.kimicode
                )
            }
            }
            .cardShareExcluded()
        }
    }

    private func resetCardExpiryText(_ epoch: Int, now: Date = Date()) -> String {
        let remaining = Fmt.remaining(epoch, now: now)
        if remaining == L("已到期") {
            return "\(Fmt.localTime(epoch)) · \(remaining)"
        }
        return L("%@ · %@后", Fmt.localTime(epoch), remaining)
    }

    @ViewBuilder
    func codexResetCardsRow(_ cards: CodexResetCardSet) -> some View {
        let now = Date()
        let nowEpoch = Int(now.timeIntervalSince1970)
        let expirations = cards.expiryTimes.filter { $0 > nowEpoch }.sorted()
        let activeCount = cards.expiryTimes.isEmpty ? cards.cardCount : expirations.count
        if activeCount > 0 {
        VStack(alignment: .leading, spacing: 0) {
        Button {
            Disclosure.toggle($codexResetCardsOpen)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.clockwise.circle.fill")
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.codex)
                Text(L("重置卡"))
                    .ink(11, Theme.tSecondary)
                Text(L("%@ 张", activeCount))
                    .font(.num(Theme.fontSize(10), .semibold))
                    .foregroundStyle(Theme.tPrimary)
                Spacer(minLength: 6)
                if let nearest = expirations.first {
                    // 按系统时区显示，再带上还剩多久（PR #112）
                    Text(resetCardExpiryText(nearest, now: now))
                        .font(.num(Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                }
                DisclosureChevron(open: codexResetCardsOpen, size: 8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L("查看重置卡到期时间"))

        DisclosureReveal(open: codexResetCardsOpen) {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(L("到期时间"))
                        .ink(9.5, Theme.tTertiary, weight: .medium)
                    Spacer()
                    Text(Fmt.zoneNote())
                        .font(.num(Theme.fontSize(9)))
                        .foregroundStyle(Theme.tTertiary)
                }
                ForEach(Array(expirations.enumerated()), id: \.offset) { index, expiry in
                    HStack(spacing: 7) {
                        Text("\(index + 1)")
                            .font(.num(Theme.fontSize(9), .semibold))
                            .foregroundStyle(Theme.codex)
                            .frame(width: 16, height: 16)
                            .background(Circle().fill(Theme.codex.opacity(0.14)))
                        Text(L("完整重置"))
                            .ink(10.5, Theme.tSecondary, weight: .medium)
                        Spacer()
                        Text(resetCardExpiryText(expiry, now: now))
                            .font(.num(Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tPrimary)
                    }
                }
            }
            .padding(9)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
            .padding(.top, 11)
        }
        }
        }
    }

    // MARK: - Codex Luna Reserve 用量明细(额度行在上方跟 5h/周排在一起)
    // 明细只有按模型展开,没有顶层总量/成本大字:Reserve 只有 gpt-reserve 一个模型,
    // 顶层再摆一遍和按模型里完全重复。无用量时整个分区不显示(额度行常驻在上方)。
    @ViewBuilder
    func codexReserveBlock(_ r: CodexSpan) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            tokenModelDisclosure(r.modelRows, open: modelListOpen("codex_reserve"), tint: Theme.codex,
                                 reasonIncludedInOutput: true)
        }
    }

    // MARK: - Gemini / Antigravity 卡片
    @ViewBuilder
    func geminiBlock(
        _ r: GeminiSpan,
        quota: ProviderQuotaReport
    ) -> some View {
        let usageLabel = sel.label
        RevealVStack(alignment: .leading, spacing: 11) {
            if r.hasUsage {
                cardHead("Gemini / Antigravity", tint: Theme.gemini, sessions: r.sessionCount,
                         toolID: "gemini")
                SpendHeadline(value: Fmt.compactCount(r.totalTokens), caption: L("%@ 总量", usageLabel), tint: Theme.gemini, cost: nativeMoney(r.costUSD))
                metricGrid([],
                    hit: r.cacheHitRate, extra: {
                    var items: [Metric] = [
                        .init("arrow.down", L("输入"), Fmt.compactCount(r.inputTokens)),
                        .init("arrow.up", L("输出"), Fmt.compactCount(r.outputTokens)),
                        .init("bolt.fill", L("缓存"), Fmt.compactCount(r.cachedTokens)),
                    ]
                    if r.thoughtTokens > 0 { items.append(.init("brain", L("推理"), Fmt.compactCount(r.thoughtTokens))) }
                    let speedHelp = L("共 %@ 个有效请求。回复 token 合计 ÷ 流式时长合计。流式时长从首个 token 到结束，包含流中的思考时间。首个 token 前的等待见 TTFT。", r.speed?.timedRequests ?? 0)
                    return items + perfMetrics(r.speed, speedHelp: speedHelp)
                }(), tint: Theme.gemini)
                if !r.modelRows.isEmpty {
                    let geminiRows = r.modelRows.map { m in
                        let total = m.inputTokens + m.outputTokens + m.cachedTokens + m.thoughtTokens
                        let denom = m.cachedTokens + m.inputTokens
                        let hit = denom > 0 ? Double(m.cachedTokens) / Double(denom) * 100 : 0
                        return ModelRow(name: m.modelName, pin: m.inputPrice, pout: m.outputPrice, pcr: m.cacheReadPrice ?? 0,
                                        cost: m.costUSD, total: total, hit: hit,
                                        tokIn: m.inputTokens, tokOut: m.outputTokens, tokCR: m.cachedTokens, tokReason: m.thoughtTokens,
                                        perf: r.speed?.model(named: m.modelName))
                    }
                    modelDisclosure(geminiRows, open: modelListOpen("gemini"), tint: Theme.gemini,
                                    periodLabel: usageLabel)
                }
            } else if quota.isAvailable {
                cardHead("Gemini / Antigravity", tint: Theme.gemini, sessions: r.sessionCount)
            }
            Group {
            if quota.isAvailable {
                if r.hasUsage { thinDivider }
                providerQuotaContent(quota, tint: Theme.gemini)
            }
            // 今天没用过、也没额度时（从四家一览临时点开）卡里只有这一块，顶上不画分隔线。
            resetAnnouncements(.antigravity, divider: r.hasUsage || quota.isAvailable)
            }
            .cardShareExcluded()
        }
    }

    /// Devin 的两个来源互不相干，卡片上也分开呈现：上半是 CLI 会话库里的
    /// 本地 token，下半是桌面端启动时写下的套餐额度。任何一半有数据就画那一半。
    func devinBlock(_ r: TokenUsageSpan, quota: ProviderQuotaReport) -> some View {
        let setupHint = L("请打开一次 Devin 桌面端并登录，它会把套餐额度写入本地；")
            + L("Token 统计来自 Devin CLI 的会话库。")
        let quotaHint: String?
        switch quota.snapshotState {
        case "cache_expired": quotaHint = L("Devin 额度缓存已过期。请打开 Devin 桌面端刷新额度。")
        case "desktop_cache_missing": quotaHint = setupHint
        default: quotaHint = nil
        }
        return tokenAndQuotaBlock(
            title: "Devin", toolID: "devin", tint: Theme.devin, r, quota: quota,
            modelsOpen: modelListOpen("devin"), emptyHint: setupHint, quotaHint: quotaHint)
    }

    /// OpenCode：没开 Go 额度查询时和普通 token 卡一样；开了就在 token 下面接 Go / Go Plus 额度，
    /// 查不到时写明原因（没登录、密钥无效、没有订阅）。
    @ViewBuilder
    func openCodeBlock(_ r: TokenUsageSpan, quota: ProviderQuotaReport?) -> some View {
        if let quota {
            tokenAndQuotaBlock(
                title: "OpenCode", toolID: "opencode", tint: Theme.opencode, r,
                quota: openCodeQuotaForDisplay(quota),
                modelsOpen: modelListOpen("opencode"),
                emptyHint: L("暂时无法查询 OpenCode Go 额度。"),
                quotaHint: quota.isAvailable ? nil : openCodeGoQuotaMessage(quota.snapshotState),
                settingsRow: "ai-opencode",
                expiresAtReset: true)
        } else {
            tokenUsageBlock(title: "OpenCode", r, tint: Theme.opencode,
                            modelsOpen: modelListOpen("opencode"), toolID: "opencode")
        }
    }

    private func openCodeQuotaForDisplay(_ quota: ProviderQuotaReport) -> ProviderQuotaReport {
        var display = quota
        display.quotaWindows = quota.quotaWindows.map { window in
            var displayWindow = window
            switch window.id {
            case "opencode-go-5h": displayWindow.windowHeading = "5h 剩余" // l10n-ignore
            case "opencode-go-weekly": displayWindow.windowHeading = "周剩余" // l10n-ignore
            case "opencode-go-monthly": displayWindow.windowHeading = "月剩余" // l10n-ignore
            default: break
            }
            return displayWindow
        }
        return display
    }

    func openCodeGoQuotaMessage(_ status: String?) -> String {
        switch status {
        case "missing_key": return L("请打开已登录的 OpenCode。")
        case "invalid_key": return L("OpenCode Go 密钥验证失败。请检查 OpenCode 中配置的 Go 密钥。")
        case "no_subscription": return L("此密钥无权查询 OpenCode Go 额度。请检查密钥权限和 Go 或 Go Plus 订阅状态。")
        default: return L("暂时无法查询 OpenCode Go 额度。")
        }
    }

    /// MiniMax Code：token 来自桌面端的本地库，额度要用户在设置里填 Token Plan Key
    /// 才会联网查询；没填就只画 token，不催。
    func miniMaxBlock(_ r: TokenUsageSpan, quota: ProviderQuotaReport) -> some View {
        tokenAndQuotaBlock(
            title: "MiniMax Code", toolID: "minimax", tint: Theme.minimax, r, quota: quota,
            modelsOpen: modelListOpen("minimax"),
            emptyHint: L("Token 统计来自 MiniMax Code 桌面端的本地数据库；")
                + L("填入 Token Plan Key 后可显示 5 小时与周额度。"),
            settingsRow: "ai-minimax")
    }

    func tokenAndQuotaBlock(
        title: String, toolID: String, tint: Color, _ r: TokenUsageSpan,
        quota: ProviderQuotaReport, modelsOpen: Binding<Bool>, emptyHint: String,
        quotaHint: String? = nil, settingsRow: String? = nil,
        expiresAtReset: Bool = false
    ) -> some View {
        let hasUsage = r.sessionCount > 0
        return RevealVStack(alignment: .leading, spacing: 11) {
            cardHead(title, tint: tint, sessions: r.sessionCount, toolID: hasUsage ? toolID : nil)
            if hasUsage {
                SpendHeadline(value: Fmt.compactCount(r.totalTokens),
                             caption: L("%@ 总量", sel.label), tint: tint,
                             cost: estimatedCostLabel(r))
                metricGrid([],
                           hit: r.cacheHitRate, extra: tokenUsageMetrics(r) + perfMetrics(r.speed), tint: tint)
                unpricedModelsNote(r.modelRows)
                if !r.modelRows.isEmpty {
                    tokenModelDisclosure(r.modelRows, open: modelsOpen, tint: tint, perf: r.speed)
                }
            }
            Group {
            if quota.isAvailable {
                if hasUsage { thinDivider }
                providerQuotaContent(quota, tint: tint, expiresAtReset: expiresAtReset)
            } else if let hint = quotaHint ?? (hasUsage ? nil : emptyHint) {
                if hasUsage { thinDivider }
                settingsLinkHint(hint, row: settingsRow)
            }
            }
            .cardShareExcluded()
        }
    }

    // MARK: - CodexBar-compatible quota providers
    @ViewBuilder
    func providerQuotaBlock(
        _ title: String,
        quota: ProviderQuotaReport,
        usage: TokenUsageSpan? = nil,
        modelsOpen: Binding<Bool>? = nil,
        tint: Color,
        toolID: String? = nil,
        range: TimeSpan? = nil,
        setupHint: String,
        settingsRow: String? = nil
    ) -> some View {
        let rangeData = usage ?? TokenUsageSpan()
        let hasUsage = rangeData.totalTokens > 0 || rangeData.requestCount > 0
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHeadPlain(title, tint: tint, toolID: hasUsage ? toolID : nil, range: range)
            if hasUsage {
                providerTokenUsageContent(rangeData, modelsOpen: modelsOpen, tint: tint)
            }
            Group {
            if quota.isAvailable {
                if hasUsage { thinDivider }
                providerQuotaContent(quota, tint: tint)
            } else if !hasUsage {
                settingsLinkHint(setupHint, row: settingsRow)
            }
            }
            .cardShareExcluded()
        }
    }

    func providerTokenUsageContent(
        _ r: TokenUsageSpan,
        modelsOpen: Binding<Bool>?,
        tint: Color,
        periodLabel: String? = nil
    ) -> some View {
        var top: [Metric] = []
        if r.costUSD > 0 {
            top.append(.init("dollarsign.circle", L("API 价"), nativeMoney(r.costUSD, r.costYuan)))
        }
        if r.requestCount > 0 {
            top.append(.init("arrow.triangle.2.circlepath", L("请求"), Fmt.compactCount(r.requestCount)))
        }
        var details: [Metric] = []
        if r.hasComponents {
            details = [
                .init("arrow.down", L("输入"), Fmt.compactCount(r.inputTokens)),
                .init("arrow.up", L("输出"), Fmt.compactCount(r.outputTokens)),
            ]
            if r.cacheReadTokens > 0 { details.append(.init("bolt.fill", L("缓存读"), Fmt.compactCount(r.cacheReadTokens))) }
            if r.cacheWriteTokens > 0 {
                details.append(.init("square.stack.3d.up.fill", L("缓存写"), Fmt.compactCount(r.cacheWriteTokens)))
            }
            if r.reasoningTokens > 0 { details.append(.init("brain", L("推理"), Fmt.compactCount(r.reasoningTokens))) }
        }
        return VStack(alignment: .leading, spacing: 9) {
            SpendHeadline(
                value: Fmt.compactCount(r.totalTokens),
                caption: L("%@ 账号总量", r.coverageNote.map { Lingo.data($0) } ?? periodLabel ?? sel.label),
                tint: tint
            )
            Text(L("账号级用量 · 单列统计，避免与本地工具日志重复计算"))
                .ink(8.5, Theme.tTertiary)
            if !top.isEmpty || !details.isEmpty {
                metricGrid(top, hit: r.cacheHitRate, extra: details, tint: tint)
            }
            if !r.modelRows.isEmpty, let modelsOpen {
                tokenModelDisclosure(
                    r.modelRows,
                    open: modelsOpen,
                    tint: tint,
                    periodLabel: periodLabel
                )
            }
        }
    }

    @ViewBuilder
    func providerQuotaContent(
        _ quota: ProviderQuotaReport, tint: Color, expiresAtReset: Bool = false
    ) -> some View {
        if quota.planName != nil || quota.accountLabel != nil {
            HStack(spacing: 6) {
                if let plan = quota.planName, !plan.isEmpty {
                    providerQuotaPill(plan, tint: tint)
                }
                if let account = quota.accountLabel, !account.isEmpty {
                    Text(account)
                        .font(.num(Theme.fontSize(9)))
                        .foregroundStyle(Theme.tTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
        }

        let nowEpoch = Int(Date().timeIntervalSince1970)
        ForEach(quota.quotaWindows) { window in
            if window.usageKnown, let used = window.usedShare {
                // 采集器给的窗口名、说明是中文原文，显示时才翻译。
                let windowStale = expiresAtReset
                    ? (quota.staleFlag || QuotaReadingDisplay.resetPassedSinceReading(stale: true, reset: window.resetEpoch))
                    : (quota.windowIsStale(window) || (window.resetEpoch.map { $0 <= nowEpoch } ?? false))
                quotaRow(
                    title: Lingo.data(window.windowHeading),
                    pct: max(0, min(100, 100 - used)),
                    detail: window.detailText.map { Lingo.data($0) },
                    reset: window.resetEpoch,
                    tint: tint,
                    stale: windowStale,
                    dimWhenStale: !expiresAtReset
                )
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(Lingo.data(window.windowHeading))
                        .ink(11, Theme.tSecondary)
                    Spacer(minLength: 6)
                    Text(window.detailText.map { Lingo.data($0) } ?? L("额度比例未知"))
                        .font(.num(Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                        .multilineTextAlignment(.trailing)
                }
            }
        }

        if !quota.detailRows.isEmpty {
            thinDivider
            VStack(spacing: 6) {
                ForEach(Array(quota.detailRows.prefix(12).enumerated()), id: \.offset) { item in
                    let detail = item.element
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(Lingo.data(detail.rowCaption))
                            .ink(10, Theme.tTertiary)
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(providerQuotaDetailValue(detail))
                                .font(.num(Theme.fontSize(10), .semibold))
                                .foregroundStyle(Theme.tPrimary)
                            if let secondary = detail.secondaryText, !secondary.isEmpty {
                                Text(Lingo.data(secondary))
                                    .font(.num(Theme.fontSize(8.5)))
                                    .foregroundStyle(Theme.tTertiary)
                                    .multilineTextAlignment(.trailing)
                            }
                        }
                    }
                }
            }
        }

        if quota.staleFlag {
            staleQuotaFootnote(
                updated: quota.updatedEpoch,
                help: L("当前展示最近一次成功结果；登录态或网络恢复后会自动刷新。"))
        } else if let updated = quota.updatedEpoch {
            HStack(spacing: 5) {
                Image(systemName: "clock")
                    .font(.system(size: Theme.fontSize(8.5)))
                Text(L("额度更新于 %@", Fmt.resetStamp(updated)))
                    .font(.num(Theme.fontSize(9)))
                Spacer(minLength: 4)
            }
            .foregroundStyle(Theme.tTertiary)
        }
    }

    func providerQuotaPill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.num(Theme.fontSize(9.5), .semibold))
            .foregroundStyle(Theme.tSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(0.16)))
    }

    func providerQuotaDetailValue(_ detail: ProviderQuotaNote) -> String {
        // 采集器给的标签是中文原文（显示时才翻译），按原文认。
        if detail.rowCaption.contains("到期"), let epoch = Int(detail.valueText) { // l10n-ignore
            return Fmt.resetStamp(epoch)
        }
        return Lingo.data(detail.valueText)
    }

    @ViewBuilder
    func doubaoWorkBlock(_ r: DoubaoWorkSpan) -> some View {
        let stat = store.usage?.doubaoWorkStat
        let quota = stat?.quotaSnapshot.flatMap { $0.quotaWindows.isEmpty ? nil : $0 }
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("Doubao Work", tint: Theme.doubaoWork, toolID: r.sessionCount > 0 ? "doubaowork" : nil)
            // 额度（登录提示、额度包、5h / 周剩余、连接按钮）不进单张卡片图，会话数留着。
            if let login = stat?.quotaSnapshot, login.snapshotState == "login_required",
               login.balance?.availablePoints != nil || !login.quotaWindows.isEmpty {
                doubaoLoginNotice(updated: login.updatedEpoch).cardShareExcluded()
                doubaoSessionsRow(r)
                Text(L("Tokei 里单独保存的豆包官网登录已失效，和豆包 App 本身的登录无关。"))
                    .ink(8.5, Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .cardShareExcluded()
            } else if let package = stat?.quotaSnapshot, package.packageOnly, let balance = package.balance {
                doubaoPackages(balance, fresh: package.isRecent(), updated: package.updatedEpoch).cardShareExcluded()
                doubaoSessionsRow(r)
                Group {
                if package.isRecent() {
                    Text(L("读自豆包官网「订阅与额度管理」 · 更新于 %@", Fmt.localTime(package.updatedEpoch ?? 0)))
                        .ink(8.5, Theme.tTertiary)
                } else {
                    HStack {
                        Text(L("上次读取的额度，等待刷新"))
                            .ink(8.5, Theme.tTertiary)
                        Spacer()
                        doubaoConnectButton(L("重新连接"))
                    }
                }
                }
                .cardShareExcluded()
            } else if let quota {
                let fresh = quota.isRecent()
                let rows = quota.quotaWindows.sorted { $0.windowCode < $1.windowCode }
                Group {
                ForEach(Array(rows.enumerated()), id: \.element.windowCode) { tier, window in
                    // 多窗口按工具色深浅区分（WindowTier），和表盘、额度条同一规则。
                    let tint = Theme.doubaoWork.opacity(WindowTier.opacity(tier))
                    if window.underOnePercent && !window.resetHasPassed() {
                        HStack {
                            Text(window.windowCode == 1 ? L("5h 剩余") : L("周 剩余")).foregroundStyle(Theme.tPrimary)
                            Spacer()
                            Text(L("已用 <1%")).foregroundStyle(Theme.tSecondary)
                            if let reset = window.resetEpoch {
                                Text("· \(Fmt.resetStamp(reset))").foregroundStyle(Theme.tTertiary)
                            }
                        }
                        .font(.system(size: Theme.fontSize(11.5)))
                        .opacity(fresh ? 1 : 0.65)
                    } else {
                        quotaRow(title: window.windowCode == 1 ? L("5h 剩余") : L("周 剩余"), pct: window.remainingPoints,
                                 reset: window.resetEpoch, tint: tint,
                                 stale: !fresh || window.resetHasPassed())
                    }
                }
                }
                .cardShareExcluded()
                doubaoSessionsRow(r)
                if !fresh {
                    HStack {
                        Text(L("上次读取的额度，等待刷新"))
                            .ink(8.5, Theme.tTertiary)
                        Spacer()
                        doubaoConnectButton(L("重新连接"))
                    }
                    .cardShareExcluded()
                }
            } else {
                SpendHeadline(value: Fmt.compactCount(r.sessionCount),
                             caption: DoubaoWorkReport.sessionCaption(for: sel), tint: Theme.doubaoWork)
                Text(stat?.provenanceText ?? DoubaoWorkReport.provenanceNote)
                    .ink(8.5, Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if let status = stat?.quotaSnapshot?.snapshotState, status != "connected" {
                    Text(MenuBarDynamic.doubaoQuotaNote(stat?.quotaSnapshot))
                        .font(.system(size: Theme.fontSize(8.5)))
                        .foregroundStyle(Theme.staleAmber)
                        .fixedSize(horizontal: false, vertical: true)
                        .cardShareExcluded()
                }
                doubaoConnectButton(stat?.quotaSnapshot == nil ? L("连接豆包账号查看额度") : L("重新连接"), icon: true)
                    .cardShareExcluded()
            }
        }
    }

    /// 今日新建会话（豆包卡里各种状态共用的一行）。
    func doubaoSessionsRow(_ r: DoubaoWorkSpan) -> some View {
        HStack {
            Text(DoubaoWorkReport.sessionCaption(for: sel))
            Spacer()
            Text(Fmt.compactCount(r.sessionCount)).font(.num(Theme.fontSize(10.5)))
        }
        .ink(10, Theme.tSecondary)
    }

    /// 登录过期：橙色提示条 + 重新登录。保留「额度停在哪天」，不冒充当前额度。
    func doubaoLoginNotice(updated: Int?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: Theme.fontSize(13)))
                .foregroundStyle(Theme.staleAmber)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("豆包登录已过期"))
                    .ink(11.5, Theme.tPrimary, weight: .semibold)
                if let updated {
                    Text(L("额度停在 %@ 的读数", Fmt.resetStamp(updated)))
                        .font(.num(Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tSecondary)
                }
            }
            Spacer(minLength: 6)
            doubaoConnectButton(L("重新登录"))
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.staleAmber.opacity(0.13)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.staleAmber.opacity(0.3), lineWidth: 1))
    }

    /// 额度包：顶部可用合计与构成，下面先到期的两包各一条（条长 = 剩余），其余合成一行。
    @ViewBuilder
    func doubaoPackages(_ balance: DoubaoPointsBalance, fresh: Bool, updated: Int?) -> some View {
        let shown = Array(balance.itemsByExpiry.prefix(2))
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(balance.availablePoints.map { Fmt.withCommas(Int($0.rounded())) } ?? "—")
                    .font(.num(Theme.fontSize(22), .semibold))
                    .foregroundStyle(fresh ? Theme.tPrimary : Theme.tSecondary)
                    .numberTransition(balance.availablePoints.map { Fmt.withCommas(Int($0.rounded())) } ?? "—")
                Text(L("可用额度"))
                    .ink(10, Theme.tSecondary)
                Spacer(minLength: 6)
                if let summary = balance.summaryText {
                    Text(summary)
                        .font(.num(Theme.fontSize(10)))
                        .foregroundStyle(Theme.tTertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            ForEach(Array(shown.enumerated()), id: \.offset) { tier, item in
                let pct = item.remainingPercent ?? 0
                let tint = Theme.quotaBarColor(remaining: pct, base: Theme.doubaoWork, tier: tier, stale: !fresh)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(item.displayName)
                        .ink(11.5, Theme.tPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if let remaining = item.remainingPoints {
                        Text(L("剩 %@", Fmt.withCommas(Int(remaining.rounded()))))
                            .font(.num(Theme.fontSize(10), .semibold))
                            .foregroundStyle(fresh ? Theme.doubaoWork : Theme.tSecondary)
                    }
                    Text(doubaoPackageCaption(item))
                        .font(.num(Theme.fontSize(10)))
                        .foregroundStyle(Theme.tTertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .padding(.top, 11)
                Capsule().fill(Theme.trackFill)
                    .frame(height: 5)
                    .overlay(alignment: .leading) {
                        GeometryReader { proxy in
                            Capsule().fill(tint)
                                .frame(width: proxy.size.width * min(1, max(0, pct / 100)))
                                .animation(Motion.ring, value: pct)
                        }
                    }
                    .padding(.top, 6)
            }
            if let rest = balance.restRemaining(after: shown.count) {
                HStack(alignment: .firstTextBaseline) {
                    Text(L("其余额度"))
                        .ink(11.5, Theme.tPrimary)
                    Spacer()
                    Text(L("剩 %@", Fmt.withCommas(Int(rest.rounded()))))
                        .font(.num(Theme.fontSize(10), .semibold))
                        .foregroundStyle(fresh ? Theme.doubaoWork.opacity(0.75) : Theme.tSecondary)
                }
                .padding(.top, 11)
            }
        }
    }

    /// 「/ 7,200 · 12-24 11:40 到期」：总量和到期（或重置）时间。
    func doubaoPackageCaption(_ item: DoubaoPointsBalance.Item) -> String {
        var parts: [String] = []
        if let total = item.totalPoints { parts.append("/ " + Fmt.withCommas(Int(total.rounded()))) }
        if let end = item.end {
            parts.append(item.time_type == 1 ? L("%@ 重置", Fmt.resetStamp(end)) : L("%@ 到期", Fmt.resetStamp(end)))
        }
        return parts.joined(separator: " · ")
    }

    /// 豆包额度的连接入口：小胶囊，只在没连接或读数过期时出现。
    func doubaoConnectButton(_ title: String, icon: Bool = false) -> some View {
        Button { DoubaoWorkQuotaBridge.shared.connect() } label: {
            HStack(spacing: 4) {
                if icon { Image(systemName: "person.crop.circle") }
                Text(title)
            }
            .font(.system(size: Theme.fontSize(10), weight: .medium))
            .foregroundStyle(Theme.doubaoWork)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Capsule().fill(Theme.doubaoWork.opacity(0.14)))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Grok Bot 卡片
    @ViewBuilder
    func grokBotBlock(
        _ stat: GrokBotReport,
        _ r: QoderSpan,
        _ usage: TokenUsageSpan,
        displayedRange: TimeSpan
    ) -> some View {
        let hasActivity = r.sessionCount > 0 || r.callCount > 0 || r.turnCount > 0
        let hasSelectedUsage = usage.totalTokens > 0 || usage.requestCount > 0
        let usageStatus = stat.quotaSnapshot.grokUsageFetch?.snapshotState
        let quotaUpdated = stat.quotaSnapshot.isAvailable && !stat.quotaSnapshot.staleFlag && stat.quotaSnapshot.dataSource == "grok-bot-api"
        let recentUsage: TokenUsageSpan? = {
            guard displayedRange == .today, !hasSelectedUsage, usageStatus != "complete",
                  let fetch = stat.quotaSnapshot.grokUsageFetch, fetch.latestDay != nil,
                  let latest = fetch.latestUsage, latest.totalTokens > 0 else { return nil }
            return latest
        }()
        let hasUsage = hasSelectedUsage || recentUsage != nil
        let periodLabel = recentUsage == nil ? displayedRange.label : stat.quotaSnapshot.grokUsageFetch?.latestDay
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("Grok Bot", tint: Theme.grokBot,
                     sessions: r.sessionCount > 0 ? r.sessionCount : usage.sessionCount,
                     toolID: (hasActivity || hasUsage) ? "grok-bot" : nil,
                     range: displayedRange)
            if hasUsage {
                if displayedRange != sel {
                    Text(L("%@暂无活动，显示%@最近记录", sel.label, displayedRange.label))
                        .ink(9.5, Theme.tTertiary)
                }
                providerTokenUsageContent(
                    recentUsage ?? usage,
                    modelsOpen: modelListOpen("grok-bot"),
                    tint: Theme.grokBot,
                    periodLabel: periodLabel
                )
                if recentUsage != nil {
                    Text(L("今日 Token 明细待更新"))
                        .ink(8.5, Theme.tTertiary)
                } else if usageStatus == "unavailable" {
                    Text(L("官方用量暂未更新 · 显示已保存的记录"))
                        .ink(8.5, Theme.tTertiary)
                } else if !stat.quotaSnapshot.staleFlag && usageStatus == "partial" {
                    Text(L("本次官方用量明细可能不全"))
                        .ink(8.5, Theme.tTertiary)
                }
                if hasActivity {
                    Text(recentUsage == nil
                         ? L("本地记录 · %@ 条消息 · %@ 次响应", r.turnCount, r.callCount)
                         : L("今日本地记录 · %@ 条消息 · %@ 次响应", r.turnCount, r.callCount))
                        .ink(8.5, Theme.tTertiary)
                }
            } else if hasActivity {
                if displayedRange != sel {
                    Text(L("%@暂无活动，显示%@最近记录", sel.label, displayedRange.label))
                        .ink(9.5, Theme.tTertiary)
                }
                SpendHeadline(
                    value: Fmt.compactCount(r.callCount > 0 ? r.callCount : r.turnCount),
                    caption: L("%@ 响应", displayedRange.label),
                    tint: Theme.grokBot
                )
                metricGrid({
                    var items: [Metric] = [
                        .init("bubble.left", L("你的消息"), Fmt.compactCount(r.turnCount)),
                        .init("sparkles", L("响应"), Fmt.compactCount(r.callCount)),
                    ]
                    if r.toolCallCount > 0 {
                        items.append(.init("wrench.and.screwdriver", L("工具调用"), Fmt.compactCount(r.toolCallCount)))
                    }
                    if r.durationMs > 0 {
                        items.append(.init("clock", L("活跃"), Fmt.durationText(r.durationMs * 1000)))
                    }
                    return items
                }(), tint: Theme.grokBot)
            } else if !stat.quotaSnapshot.isAvailable {
                emptyHint
            }
            if !hasUsage && (hasActivity || quotaUpdated) {
                Text(grokBotActivityCaption(stat.quotaSnapshot))
                    .ink(8.5, Theme.tTertiary)
            }
            Group {
            if stat.quotaSnapshot.isAvailable {
                if hasActivity || hasUsage { thinDivider }
                providerQuotaContent(stat.quotaSnapshot, tint: Theme.grokBot, expiresAtReset: true)
            } else if grokBotQuotaEnabled {
                Text(GrokBotHelperManager.isBackgroundAccessBlocked
                     ? L("为避免系统授权弹窗，已暂停后台查询；历史统计保留")
                     : L("官方数据暂时不可用，Tokei 将自动重试"))
                    .ink(9, Theme.tTertiary)
            }
            resetAnnouncements(.grokBot)
            }
            .cardShareExcluded()
        }
    }

    func grokBotActivityCaption(_ quota: ProviderQuotaReport) -> String {
        if !quota.isAvailable && !grokBotQuotaEnabled {
            return L("本地活动 · 授权后显示官方 Token、模型和成本")
        }
        if quota.isAvailable && !quota.staleFlag && quota.dataSource == "grok-bot-api" {
            return quota.grokUsageFetch?.snapshotState == "complete"
                ? L("额度已更新 · 该时段暂无官方用量记录")
                : quota.grokUsageFetch?.latestDay.map { L("最近一笔 Token 明细 · %@", $0) }
                    ?? L("额度已更新 · 该时段用量明细暂不可用")
        }
        return L("本地活动 · 该时段用量明细暂不可用")
    }

    // MARK: - Grok 卡片
    @ViewBuilder
    func grokBlock(_ g: GrokReport, _ r: GrokSpan) -> some View {
        let hasUsage = r.sessionCount > 0 || r.usageCallCount > 0
        let periodEnded = QuotaReadingDisplay.resetPassedSinceReading(
            stale: true, reset: g.resetEpoch)
        let stale = g.staleFlag == true || periodEnded
        // 旧版采集器在周期过期后会抹掉 reset 并把用量清零。
        let used = stale && g.resetEpoch == nil && g.usedPctNow == 0 ? nil : g.usedPctNow
        let quotaState = SubscriptionQuotaState.classify([(value: used, stale: stale)])
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("Grok", tint: Theme.grok, sessions: r.sessionCount, toolID: hasUsage ? "grok" : nil)
            if hasUsage {
                SpendHeadline(value: Fmt.compactCount(r.tokensReported),
                             caption: r.hasUsageDetail ? L("%@ 真实用量", sel.label) : L("%@ 上下文快照", sel.label),
                             tint: Theme.grok)
                let grokMetrics: [Metric] = {
                    var items: [Metric] = []
                    if r.hasUsageDetail {
                        if r.costUSD > 0 {
                            items.append(.init("dollarsign.circle", L("≈成本"), nativeMoney(r.costUSD)))
                        }
                        items.append(.init("arrow.down", L("输入"), Fmt.compactCount(r.inputTokens)))
                        items.append(.init("bolt.fill", L("缓存读"), Fmt.compactCount(r.cacheReadTokens)))
                        if r.cacheWriteTokens > 0 {
                            items.append(.init("square.stack", L("缓存写"), Fmt.compactCount(r.cacheWriteTokens)))
                        }
                        items.append(.init("arrow.up", L("输出"), Fmt.compactCount(r.outputTokens)))
                        if r.reasoningTokens > 0 { items.append(.init("brain", L("推理"), Fmt.compactCount(r.reasoningTokens))) }
                        items.append(.init("waveform", L("调用"), "\(r.usageCallCount)"))
                    }
                    items.append(contentsOf: [
                        .init("arrow.triangle.2.circlepath", L("轮次"), "\(r.turnCount ?? 0)"),
                        .init("wrench.and.screwdriver", L("工具"), "\(r.toolCallCount ?? 0)"),
                    ])
                    if let duration = r.durationMs, duration > 0 {
                        items.append(.init("clock", L("耗时"), Fmt.durationText(duration * 1000)))
                    }
                    if let ctx = r.contextFill, ctx > 0 {
                        items.append(.init("chart.bar.fill", L("窗口"), String(format: "%.0f%%", ctx)))
                    }
                    if let ttft = r.firstTokenLatency, ttft > 0 {
                        items.append(.init("timer", L("首字"), String(format: "%.1fs", Double(ttft) / 1000)))
                    }
                    if let response = r.responseLatency, response > 0 {
                        items.append(.init("speedometer", L("响应"), String(format: "%.1fs", Double(response) / 1000)))
                    }
                    // 首字时间 Grok 自己已有统计，这里只补输出速度
                    let estimated = r.speed?.estimatedSampleCount ?? 0
                    let speedHelp = estimated > 0
                        ? L("%@ 次调用按客户端思考和输出阶段估算，计入推理 Token，扣除首字等待和工具执行时间。", estimated)
                        : nil
                    items += perfMetrics(r.speed, includeTTFT: false, speedHelp: speedHelp)
                    if (r.errorCount ?? 0) > 0 {
                        items.append(.init("exclamationmark.triangle", L("错误"), "\(r.errorCount ?? 0)"))
                    }
                    if (r.cancelCount ?? 0) > 0 {
                        items.append(.init("xmark.circle", L("取消"), "\(r.cancelCount ?? 0)"))
                    }
                    return items
                }()
                metricGrid([], hit: r.hasUsageDetail ? r.cacheHitRate : 0,
                           extra: grokMetrics, tint: Theme.grok)
                if r.hasUsageDetail && !r.modelRows.isEmpty {
                    tokenModelDisclosure(r.modelRows, open: modelListOpen("grok"), tint: Theme.grok, perf: r.speed)
                } else if let model = g.activeModel, !model.isEmpty {
                    modelBadge(model, tint: Theme.grok)
                }
                Text(r.hasUsageDetail
                     ? (r.costUSD > 0
                        ? L("来自 Grok Build 本地推理日志；成本按 API 价估算，订阅实付不按此。")
                        : L("来自 Grok Build 本地推理日志；当前模型未匹配到公开价格。"))
                     : L("旧版日志未保存真实用量，当前仅展示上下文与执行指标。"))
                    .ink(8.5, Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if quotaState != .unavailable {
                usageEmptyHint(recent: recentUsageHint { key in
                    let range = g.periods.get(key)
                    return range.inputTokens + range.outputTokens + range.cacheReadTokens + range.cacheWriteTokens + range.reasoningTokens
                })
            }

            Group {
            if let pct = used {
                thinDivider
                let title = (g.cycleKind == "month") ? L("月 剩余") : L("周 剩余")
                // 总剩余：同一周额度池。分产品 usagePercent 是该产品在池内的占用占比，不是独立额度剩余。
                quotaRow(title: title, pct: 100 - pct, reset: g.resetEpoch,
                         tint: Theme.grok, stale: stale, dimWhenStale: false)
                if !periodEnded { cycleSpendRow("grok", reset: g.resetEpoch) }
                // 周期结束后，分产品占比说的是上一个周期，不再列出
                ForEach(periodEnded ? [] : g.productRows.filter { $0.usedPctNow != nil }) { product in
                    if let used = product.usedPctNow {
                        grokProductShareRow(
                            name: Self.grokProductLabel(product.productName),
                            usedPct: used,
                            tint: Theme.grok,
                            help: Self.grokProductHelp(product.productName)
                        )
                    }
                }
                if let plan = g.planName, !plan.isEmpty {
                    HStack {
                        Text("plan").font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tTertiary)
                        Spacer()
                        Text(plan)
                            .font(.num(Theme.fontSize(10), .semibold))
                            .foregroundStyle(Theme.tSecondary)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Capsule().fill(Theme.grok.opacity(0.16)))
                    }
                }
                grokQuotaStatus(g)
                if g.loginExpired == true { grokAuthExpiredNotice(g) }
            } else if g.loginExpired == true {
                if hasUsage { thinDivider }
                grokAuthExpiredNotice(g)
            } else if hasUsage || g.usedPctNow != nil {
                thinDivider
                quotaStateNotice(
                    title: L("暂未读取到额度数据"),
                    detail: L("用量统计不受影响；检测到订阅周期后会自动展示。"),
                    source: grokQuotaSourceLabel(g.dataSource),
                    updated: g.quotaUpdatedAt,
                    tint: Theme.grok
                )
            }
            }
            .cardShareExcluded()
        }
    }

    /// 实时开关开着但登录过期时，明说现在看的是本地值，以及怎么恢复。
    func grokAuthExpiredNotice(_ g: GrokReport) -> some View {
        quotaStateNotice(
            title: L("Grok 登录已过期"),
            detail: L("实时额度暂停查询，先显示本地日志里的额度。运行一次 grok 续期后自动恢复。"),
            source: grokQuotaSourceLabel(g.dataSource),
            updated: g.quotaUpdatedAt,
            tint: Theme.grok,
            warning: true
        )
    }

    func grokQuotaStatus(_ stat: GrokReport) -> some View {
        let sourceLabel = grokQuotaSourceLabel(stat.dataSource)
        let updated = stat.quotaUpdatedAt.map { Fmt.resetStamp($0) } ?? L("更新时间未知")
        return HStack(spacing: 5) {
            Image(systemName: "clock")
                .font(.system(size: Theme.fontSize(9)))
            Text(L("额度来源 %@ · %@", sourceLabel, updated))
                .font(.num(Theme.fontSize(9.5)))
            Spacer()
        }
        .foregroundStyle(Theme.tTertiary)
        .help(stat.dataSource == "live"
              ? L("已开启 Grok 实时额度查询。Grok Build / API 等为同一周额度池内的占用拆分，共享上方重置时间。")
              : L("默认只读 ~/.grok 本地日志，不访问网络"))
    }

    func grokQuotaSourceLabel(_ source: String?) -> String {
        switch source {
        case "cli": return "Grok CLI"
        case "live": return L("Grok 实时接口")
        case "cache": return L("Grok 本地缓存")
        default: return L("Grok 本地日志")
        }
    }

    /// 账单 product 字段 → 更可读的名称。
    static func grokProductLabel(_ raw: String) -> String {
        switch raw.lowercased() {
        case "grokbuild": return L("Grok Build（本机 CLI）")
        case "api": return L("开放 API（api.x.ai）")
        case "grokchat": return L("Grok 网页聊天")
        default: return raw
        }
    }

    /// 分产品占用说明（悬停 / 辅助读屏）。
    static func grokProductHelp(_ raw: String) -> String {
        switch raw.lowercased() {
        case "grokbuild":
            return L("Grok Build / 本机 CLI 编程消耗，占用本周统一额度池的比例。")
        case "api":
            return L("通过 xAI 开放 API（api.x.ai / Console 密钥）调用模型的消耗，与 CLI 共用同一周额度池。")
        case "grokchat":
            return L("grok.com 网页聊天消耗，与 CLI / 开放 API 共用同一周额度池。")
        default:
            return L("该产品在本周统一额度池中的占用比例（与周剩余共用同一重置时间）。")
        }
    }

    /// 分产品占用：显示该产品在统一周额度里占了多少，不展示独立重置时间。
    func grokProductShareRow(name: String, usedPct: Double, tint: Color, help: String) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(name)
                    .ink(11, Theme.tSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                Spacer(minLength: 6)
                Text(L("占用 %@%%", String(format: "%.0f", usedPct)))
                    .font(.num(Theme.fontSize(12), .semibold))
                    .foregroundStyle(Theme.tPrimary)
            }
            SlimBar(percent: max(0, min(100, 100 - usedPct)), tint: tint.opacity(0.75))
        }
        .help(help)
    }

    // MARK: - 千问办公额度卡片
    @ViewBuilder
    func qwenWorkBlock(_ quota: QwenWorkQuotaReport) -> some View {
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHeadPlain(L("千问办公"), tint: Theme.qwenwork)

            if quota.isAvailable || quota.remainingPoints != nil || !quota.segmentRows.isEmpty || quota.sharedPool != nil {
                if quota.isExceeded {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text(L("官方额度状态：已用尽"))
                    }
                    .font(.system(size: Theme.fontSize(10), weight: .semibold))
                    .foregroundStyle(Color.red.opacity(0.92))
                }

                if let remaining = quota.remainingPoints {
                    SpendHeadline(
                        value: Fmt.credits(remaining),
                        caption: quota.isTeam ? L("团队账号个人可用积分") : L("个人可用积分"),
                        tint: Theme.qwenwork
                    )
                }

                // 有明确比例时才画进度条。部分千问办公套餐只返回绝对积分余额。
                if let remainingPct = quota.remainingPercentage {
                    quotaRow(
                        title: L("综合剩余比例"),
                        pct: max(0, min(100, remainingPct)),
                        reset: nil,
                        tint: Theme.qwenwork,
                        stale: quota.staleFlag
                    )
                }

                if let expiresAt = quota.expiryEpoch {
                    qwenWorkDateRow(L("额度有效期"), epoch: expiresAt)
                }
                if let planExpiration = quota.planExpiresAt,
                   planExpiration != quota.expiryEpoch {
                    qwenWorkDateRow(L("套餐有效期"), epoch: planExpiration)
                }

                if !quota.segmentRows.isEmpty {
                    thinDivider
                    Text(L("个人积分明细"))
                        .ink(10, Theme.tSecondary, weight: .semibold)
                    ForEach(Array(quota.segmentRows.enumerated()), id: \.offset) { item in
                        qwenWorkSegmentRow(item.element)
                    }
                }

                if let shared = quota.sharedPool {
                    thinDivider
                    qwenWorkSharedBlock(shared)
                }

                qwenWorkQuotaStatus(quota)
            } else if qwenWorkQuotaEnabled {
                Text(L("未读取到额度。请确认千问办公已登录并保持运行。"))
                    .ink(10, Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                settingsLinkHint(L("开启千问办公的额度查询后显示。"), row: "ai-qwenwork")
            }
        }
    }

    func qwenWorkSegmentRow(_ segment: QwenWorkQuotaPart) -> some View {
        let remainingPct = ((segment.totalPoints ?? 0) > 0)
            ? segment.usedPercentage.map { max(0, min(100, 100 - $0)) }
            : nil
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(Self.qwenWorkSegmentLabel(segment))
                    .ink(11, Theme.tSecondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let remaining = segment.remainingPoints {
                    Text(L("剩余 %@ %@", Fmt.credits(remaining), Self.qwenWorkUnitLabel(segment.unitName)))
                        .font(.num(Theme.fontSize(11), .semibold))
                        .foregroundStyle(Theme.tPrimary)
                }
            }

            if let total = segment.totalPoints, total > 0 {
                let used = segment.usedPoints.map(Fmt.credits) ?? "?"
                Text(L("已用 %@ / 总量 %@", used, Fmt.credits(total)))
                    .font(.num(Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
            }

            if let remainingPct {
                HStack(spacing: 6) {
                    SlimBar(percent: remainingPct, tint: remainingPct <= 15 ? .red : Theme.qwenwork)
                    Text(String(format: "%.0f%%", remainingPct))
                        .font(.num(Theme.fontSize(9.5), .semibold))
                        .foregroundStyle(remainingPct <= 15 ? Color.red : Theme.tSecondary)
                }
            }

            if let renewsAt = segment.renewalEpoch {
                qwenWorkDateRow(L("续期"), epoch: renewsAt)
            } else if let expiresAt = segment.expiryEpoch {
                qwenWorkDateRow(L("到期"), epoch: expiresAt)
            }
        }
        .padding(.vertical, 1)
    }

    func qwenWorkSharedBlock(_ shared: QwenWorkPoolQuota) -> some View {
        let remainingPct = ((shared.totalPoints ?? 0) > 0)
            ? shared.usedPercentage.map { max(0, min(100, 100 - $0)) }
            : nil
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L("团队共享资源包"))
                    .ink(10, Theme.tSecondary, weight: .semibold)
                Spacer(minLength: 6)
                if let remaining = shared.remainingPoints {
                    Text(L("剩余 %@ %@", Fmt.credits(remaining), Self.qwenWorkUnitLabel(shared.unitName)))
                        .font(.num(Theme.fontSize(11), .semibold))
                        .foregroundStyle(Theme.tPrimary)
                }
            }
            Text(L("共享包独立展示，不计入上方个人积分"))
                .ink(8.5, Theme.tTertiary)
            if let total = shared.totalPoints, total > 0 {
                let used = shared.usedPoints.map(Fmt.credits) ?? "?"
                Text(L("已用 %@ / 总量 %@", used, Fmt.credits(total)))
                    .font(.num(Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
            }
            if let remainingPct {
                HStack(spacing: 6) {
                    SlimBar(percent: remainingPct, tint: remainingPct <= 15 ? .red : Theme.qwenwork)
                    Text(String(format: "%.0f%%", remainingPct))
                        .font(.num(Theme.fontSize(9.5), .semibold))
                        .foregroundStyle(remainingPct <= 15 ? Color.red : Theme.tSecondary)
                }
            }
            if let expiresAt = shared.expiryEpoch {
                qwenWorkDateRow(L("共享包到期"), epoch: expiresAt)
            }
        }
    }

    func qwenWorkDateRow(_ label: String, epoch: Int) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "calendar")
                .font(.system(size: Theme.fontSize(8.5)))
            Text("\(label) · \(Fmt.resetStamp(epoch))")
                .font(.num(Theme.fontSize(9.5)))
            Spacer()
        }
        .foregroundStyle(Theme.tTertiary)
    }

    func qwenWorkQuotaStatus(_ quota: QwenWorkQuotaReport) -> some View {
        let sourceLabel: String
        switch quota.dataSource {
        case "mcp", "local_mcp": sourceLabel = L("本机 QwenWork 接口")
        case "cache": sourceLabel = L("本地缓存")
        default: sourceLabel = L("额度数据")
        }
        let updated = quota.updatedEpoch.map { Fmt.resetStamp($0) } ?? L("更新时间未知")
        return HStack(spacing: 5) {
            Image(systemName: quota.staleFlag ? "exclamationmark.triangle.fill" : "clock")
                .font(.system(size: Theme.fontSize(9)))
            Text("\(quota.staleFlag ? L("缓存可能已过期") : sourceLabel) · \(updated)")
                .font(.num(Theme.fontSize(9.5)))
            Spacer()
        }
        .foregroundStyle(quota.staleFlag ? Color.orange.opacity(0.88) : Theme.tTertiary)
        .help(L("Tokei 仅通过千问办公桌面端的本机 QwenWork 接口读取额度，不读取或保存登录凭据。"))
    }

    static func qwenWorkSegmentLabel(_ segment: QwenWorkQuotaPart) -> String {
        let key = segment.id.isEmpty ? segment.segmentKind : segment.id
        switch key.lowercased().replacingOccurrences(of: "-", with: "_") {
        case "plan", "plan_credits": return L("套餐积分")
        case "addon", "add_on", "add_on_credits": return L("加购积分")
        case "shared_addon", "shared_add_on", "shared_add_on_credits": return L("共享加购积分")
        default: return key.isEmpty ? L("积分") : key
        }
    }

    static func qwenWorkUnitLabel(_ unit: String?) -> String {
        guard let unit, !unit.isEmpty else { return L("积分") }
        return ["credit", "credits"].contains(unit.lowercased()) ? L("积分") : unit
    }

    // MARK: - Qoder IDE 卡片
    @ViewBuilder
    func qoderIdeBlock(_ q: QoderIdeReport, _ r: QoderIdeSpan) -> some View {
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHeadPlain("Qoder Desktop", tint: Theme.qoder, toolID: "qoder")
            let total = r.inputTokens + r.cachedTokens + r.outputTokens
            if r.callCount > 0 || total > 0 {
                if total > 0 {
                    SpendHeadline(value: Fmt.compactCount(total), caption: L("%@ 总量", sel.label), tint: Theme.qoder)
                }
                metricGrid({
                    var items: [Metric] = [
                        .init("terminal", L("模型调用"), "\(r.callCount)"),
                        .init("person.2", L("会话"), "\(r.sessionCount)"),
                    ]
                    if r.subAgentCount > 0 {
                        items.append(.init("point.3.connected.trianglepath.dotted", L("子 Agent"), "\(r.subAgentCount)"))
                    }
                    if r.messageCount > 0 {
                        items.append(.init("bubble.left.and.bubble.right", L("消息数"), Fmt.compactCount(r.messageCount)))
                    }
                    if r.contextFill > 0 {
                        items.append(.init("chart.bar.fill", L("缓存命中"), String(format: "%.0f%%", r.contextFill)))
                    }
                    if r.durationMs > 0 {
                        items.append(.init("clock", L("耗时"), Fmt.durationText(r.durationMs * 1000)))
                    }
                    if r.inputTokens > 0 {
                        items.append(.init("arrow.down", L("输入"), Fmt.compactCount(r.inputTokens)))
                    }
                    if r.outputTokens > 0 {
                        items.append(.init("arrow.up", L("输出"), Fmt.compactCount(r.outputTokens)))
                    }
                    if r.cachedTokens > 0 {
                        items.append(.init("bolt.fill", L("缓存读"), Fmt.compactCount(r.cachedTokens)))
                    }
                    return items
                }(), tint: Theme.qoder)
                if let model = q.activeModel, !model.isEmpty {
                    modelBadge(model, tint: Theme.qoder)
                }
            } else {
                emptyHint
            }
        }
    }

    // MARK: - QoderWork 卡片
    @ViewBuilder
    func qoderworkBlock(_ q: QoderReport, _ r: QoderSpan) -> some View {
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHeadPlain("QoderWork", tint: Theme.qoderwork, toolID: "qoderwork")
            if r.callCount > 0 || r.totalTokens > 0 {
                if r.totalTokens > 0 {
                    SpendHeadline(value: Fmt.compactCount(r.totalTokens), caption: L("%@ 总量", sel.label), tint: Theme.qoderwork)
                }
                metricGrid({
                    var items: [Metric] = [
                        .init("terminal", L("任务"), "\(r.callCount)"),
                        .init("person.2", L("会话"), "\(r.sessionCount)"),
                        .init("clock", L("耗时"), Fmt.durationText(r.durationMs)),
                    ]
                    if r.inputTokens > 0 { items.append(.init("arrow.down", L("输入"), Fmt.compactCount(r.inputTokens))) }
                    if r.outputTokens > 0 { items.append(.init("arrow.up", L("输出"), Fmt.compactCount(r.outputTokens))) }
                    if r.subAgentCount > 0 {
                        items.append(.init("point.3.connected.trianglepath.dotted", L("子 Agent"), "\(r.subAgentCount)"))
                    }
                    if r.turnCount > 0 {
                        items.append(.init("bubble.left.and.bubble.right", L("模型调用"), Fmt.compactCount(r.turnCount)))
                    }
                    if r.contextFill > 0 {
                        items.append(.init("chart.bar.fill", L("平均深度"), String(format: "%.0f%%", r.contextFill)))
                    }
                    return items
                }(), tint: Theme.qoderwork)
                if let model = q.activeModel, !model.isEmpty {
                    modelBadge(model, tint: Theme.qoderwork)
                }
            } else {
                emptyHint
            }
        }
    }

    // MARK: - Qoder CLI / Qoder CN 卡片
    /// 国际版与国内版（~/.qoder-cn）transcript 同格式，共用一张卡片的排法。
    @ViewBuilder
    func qodercliBlock(_ q: QoderReport, _ r: QoderSpan, name: String, toolID: String,
                       tint: Color, modelsOpen: Binding<Bool>) -> some View {
        let exactTokens = r.hasUsageDetail && r.totalTokens > 0
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHeadPlain(name, tint: tint, toolID: toolID)
            if r.callCount > 0 || r.totalTokens > 0 {
                if exactTokens {
                    SpendHeadline(value: Fmt.compactCount(r.totalTokens), caption: L("%@ 总量", sel.label), tint: tint)
                } else if r.creditPoints > 0 {
                    // 内置路由不把 token 落盘（usage 全是 0），这时 Credits 是唯一的计量
                    SpendHeadline(value: Fmt.credits(r.creditPoints), caption: L("%@ Credits", sel.label), tint: tint)
                }
                metricGrid(exactTokens && r.creditPoints > 0 ? [
                    .init("circle.hexagongrid.fill", "Credits", Fmt.credits(r.creditPoints)),
                ] : [], hit: r.cacheHitRate, extra: {
                    var items: [Metric] = [
                        .init("terminal", L("模型调用"), "\(r.callCount)"),
                        .init("person.2", L("会话"), "\(r.sessionCount)"),
                        .init("bubble.left.and.bubble.right", L("消息数"), Fmt.compactCount(r.turnCount)),
                        .init("clock", L("活跃"), Fmt.durationText(r.durationMs)),
                    ]
                    if r.hasUsageDetail {
                        items.append(.init("arrow.down", L("输入"), Fmt.compactCount(r.inputTokens)))
                        items.append(.init("arrow.up", L("输出"), Fmt.compactCount(r.outputTokens)))
                        if r.cacheReadTokens > 0 { items.append(.init("bolt.fill", L("缓存读"), Fmt.compactCount(r.cacheReadTokens))) }
                        if r.cacheWriteTokens > 0 { items.append(.init("square.stack.3d.up.fill", L("缓存写"), Fmt.compactCount(r.cacheWriteTokens))) }
                    }
                    if r.toolCallCount > 0 {
                        items.append(.init("wrench.and.screwdriver", L("工具调用"), Fmt.compactCount(r.toolCallCount)))
                    }
                    if r.subAgentCount > 0 {
                        items.append(.init("point.3.connected.trianglepath.dotted", L("子 Agent"), "\(r.subAgentCount)"))
                    }
                    return items + perfMetrics(r.speed)
                }(), tint: tint)
                if !r.modelRows.isEmpty {
                    tokenModelDisclosure(r.modelRows, open: modelsOpen, tint: tint, perf: r.speed)
                } else if let model = q.activeModel, !model.isEmpty {
                    modelBadge(model, tint: tint)
                }
            } else {
                emptyHint
            }
        }
    }

    // MARK: - Hermes 卡片
    @ViewBuilder
    func hermesBlock(_ r: HermesSpan, modelsOpen: Binding<Bool>) -> some View {
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("Hermes", tint: Theme.hermes, sessions: r.sessionCount, toolID: "hermes")
            if r.sessionCount > 0 {
                SpendHeadline(value: Fmt.compactCount(r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens + r.reasoningTokens), caption: L("%@ 总量", sel.label), tint: Theme.hermes, cost: nativeMoney(r.costUSD))
                metricGrid([],
                    hit: r.cacheHitRate, extra: {
                    var items: [Metric] = [
                        .init("arrow.down", L("输入"), Fmt.compactCount(r.inputTokens)),
                        .init("arrow.up", L("输出"), Fmt.compactCount(r.outputTokens)),
                        .init("bolt.fill", L("缓存读"), Fmt.compactCount(r.cacheReadTokens)),
                    ]
                    if r.reasoningTokens > 0 { items.append(.init("brain", L("推理"), Fmt.compactCount(r.reasoningTokens))) }
                    return items + perfMetrics(r.speed)
                }(), tint: Theme.hermes)
                if !r.modelRows.isEmpty {
                    tokenModelDisclosure(r.modelRows, open: modelsOpen, tint: Theme.hermes, perf: r.speed)
                }
            } else {
                emptyHint
            }
        }
    }

    // MARK: - OpenClaw 卡片
    @ViewBuilder
    func openclawBlock(_ r: OpenClawSpan, modelsOpen: Binding<Bool>) -> some View {
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("OpenClaw", tint: Theme.openclaw, sessions: r.sessionCount, toolID: "openclaw")
            if r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens + r.reasoningTokens > 0 {
                SpendHeadline(value: Fmt.compactCount(r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens), caption: L("%@ 总量", sel.label), tint: Theme.openclaw, cost: nativeMoney(r.costUSD))
                metricGrid([],
                    hit: r.cacheHitRate, extra: {
                    var items: [Metric] = [
                        .init("arrow.down", L("输入"), Fmt.compactCount(r.inputTokens)),
                        .init("arrow.up", L("输出"), Fmt.compactCount(r.outputTokens)),
                        .init("bolt.fill", L("缓存读"), Fmt.compactCount(r.cacheReadTokens)),
                    ]
                    if r.reasoningTokens > 0 { items.append(.init("brain", L("推理"), Fmt.compactCount(r.reasoningTokens))) }
                    if r.taskCount > 0 { items.append(.init("checklist", L("任务"), "\(r.taskCount)")) }
                    return items + perfMetrics(r.speed)
                }(), tint: Theme.openclaw)
                if !r.modelRows.isEmpty {
                    tokenModelDisclosure(r.modelRows, open: modelsOpen, tint: Theme.openclaw,
                                         reasonIncludedInOutput: true, perf: r.speed)
                }
            } else if r.taskCount > 0 {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("任务")).font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
                        Text("\(r.taskCount)")
                            .font(.system(size: Theme.fontSize(16), weight: .bold, design: .rounded))
                            .foregroundStyle(Theme.tPrimary)
                    }
                    if r.completedCount > 0 {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("完成")).font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
                            Text("\(r.completedCount)")
                                .font(.system(size: Theme.fontSize(16), weight: .bold, design: .rounded))
                                .foregroundStyle(.green)
                        }
                    }
                    if r.failedCount > 0 {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("失败")).font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
                            Text("\(r.failedCount)")
                                .font(.system(size: Theme.fontSize(16), weight: .bold, design: .rounded))
                                .foregroundStyle(.red.opacity(0.8))
                        }
                    }
                    Spacer()
                }
            } else {
                emptyHint
            }
        }
    }

    // MARK: - Token usage cards
    @ViewBuilder
    func copilotOutputBlock(_ r: TokenUsageSpan) -> some View {
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("GitHub Copilot", tint: Theme.copilot, sessions: r.sessionCount, toolID: "copilot")
            if r.sessionCount > 0 || r.outputTokens + r.reasoningTokens > 0 || r.creditPoints > 0 {
                SpendHeadline(value: Fmt.compactCount(r.outputTokens + r.reasoningTokens), caption: "\(sel.label) · \(L("仅输出"))", tint: Theme.copilot)
                let premium: [Metric] = r.creditPoints > 0
                    ? [.init("circle.hexagongrid.fill", "Premium Requests", Fmt.credits(r.creditPoints))] : []
                metricGrid([], hit: 0, extra: premium + [
                    .init("arrow.up", L("输出"), Fmt.compactCount(r.outputTokens)),
                    .init("brain", L("推理"), Fmt.compactCount(r.reasoningTokens))
                ], tint: Theme.copilot)
                ForEach(r.modelRows) { model in
                    Text("\(Lingo.data(model.modelName)) · \(L("仅输出")): \(Fmt.compactCount(model.outputTokens + model.reasoningTokens)) (\(L("输出")) \(Fmt.compactCount(model.outputTokens)) · \(L("推理")) \(Fmt.compactCount(model.reasoningTokens)))")
                        .ink(10, Theme.tSecondary)
                }
            } else { emptyHint }
        }
    }

    func tokenUsageBlock(title: String, _ r: TokenUsageSpan, tint: Color,
                         modelsOpen: Binding<Bool>, inclusiveIO: Bool = false,
                         showsCost: Bool = true, showsCredits: Bool = false,
                         reasonIncludedInOutput: Bool = false,
                         toolID: String? = nil) -> some View {
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead(title, tint: tint, sessions: r.sessionCount, toolID: toolID)
            if r.sessionCount > 0 {
                let total = r.inputTokens + r.outputTokens + r.cacheReadTokens + r.cacheWriteTokens + (reasonIncludedInOutput ? 0 : r.reasoningTokens)
                SpendHeadline(value: Fmt.compactCount(total), caption: L("%@ 总量", sel.label), tint: tint,
                             cost: showsCost ? estimatedCostLabel(r) : nil)
                let creditMetrics: [Metric] = showsCredits && r.creditPoints > 0
                    ? [.init("circle.hexagongrid.fill", "Credits", Fmt.credits(r.creditPoints))]
                    : []
                metricGrid([],
                    hit: r.cacheHitRate, extra: creditMetrics + tokenUsageMetrics(r, inclusiveIO: inclusiveIO)
                        + perfMetrics(r.speed), tint: tint)
                if showsCost { unpricedModelsNote(r.modelRows) }
                if !r.modelRows.isEmpty {
                    tokenModelDisclosure(r.modelRows, open: modelsOpen, tint: tint,
                                         reasonIncludedInOutput: reasonIncludedInOutput,
                                         inclusiveIO: inclusiveIO, perf: r.speed)
                }
            } else {
                emptyHint
            }
        }
    }

    /// 有 token、却既没有公开价也没有 Credits 的模型。这些不估美元（不按别的模型猜价）。
    func unpricedModels(_ models: [TokenModelRow]) -> [TokenModelRow] {
        models.filter {
            $0.inputTokens + $0.outputTokens + $0.cacheReadTokens + $0.cacheWriteTokens + $0.reasoningTokens > 0 && $0.costUSD == 0
                && ($0.costYuan ?? 0) == 0 && $0.creditPoints == 0
        }
    }

    /// 「≈成本」的值。用到的模型全都没有公开价时写「—」：$0.00 看着像算出来的结果。
    func estimatedCostLabel(_ r: TokenUsageSpan) -> String {
        let used = r.modelRows.filter { $0.inputTokens + $0.outputTokens + $0.cacheReadTokens + $0.cacheWriteTokens + $0.reasoningTokens > 0 }
        if r.costUSD == 0 && (r.costYuan ?? 0) == 0 && !used.isEmpty
            && unpricedModels(used).count == used.count {
            return "—"
        }
        return nativeMoney(r.costUSD, r.costYuan)
    }

    /// 写明哪些模型没算进「≈成本」，免得把部分成本当成全部花费。
    @ViewBuilder
    func unpricedModelsNote(_ models: [TokenModelRow]) -> some View {
        let unpriced = unpricedModels(models)
        if !unpriced.isEmpty {
            Text(L("≈成本未计入没有公开价的模型：%@",
                   unpriced.map { Lingo.data($0.modelName) }.joined(separator: " · ")))
                .ink(9, Theme.tTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    func tokenUsageMetrics(_ r: TokenUsageSpan, inclusiveIO: Bool = false) -> [Metric] {
        if inclusiveIO {
            var items: [Metric] = [
                .init("arrow.down", L("输入"), Fmt.compactCount(r.inputTokens + r.cacheReadTokens + r.cacheWriteTokens)),
                .init("arrow.up", L("输出"), Fmt.compactCount(r.outputTokens + r.reasoningTokens)),
            ]
            if r.cacheReadTokens > 0 { items.append(.init("bolt.fill", L("其中缓存读"), Fmt.compactCount(r.cacheReadTokens))) }
            if r.reasoningTokens > 0 { items.append(.init("brain", L("其中推理"), Fmt.compactCount(r.reasoningTokens))) }
            if r.cacheWriteTokens > 0 { items.append(.init("square.stack.3d.up.fill", L("其中缓存写"), Fmt.compactCount(r.cacheWriteTokens))) }
            return items
        }
        var items: [Metric] = [
            .init("arrow.down", L("输入"), Fmt.compactCount(r.inputTokens)),
            .init("arrow.up", L("输出"), Fmt.compactCount(r.outputTokens)),
            .init("bolt.fill", L("缓存读"), Fmt.compactCount(r.cacheReadTokens)),
            .init("square.stack.3d.up.fill", L("缓存写"), Fmt.compactCount(r.cacheWriteTokens)),
        ]
        if r.reasoningTokens > 0 { items.append(.init("brain", L("推理"), Fmt.compactCount(r.reasoningTokens))) }
        return items
    }

    /// 工具卡上「要去设置里配一下」的提示：灰字 + 「去设置」，点了直接跳到设置「AI 工具」里这个工具那一行并展开。
    @ViewBuilder
    func settingsLinkHint(_ text: String, row: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(text)
                .ink(10, Theme.tTertiary)
                .fixedSize(horizontal: false, vertical: true)
            if let row {
                Button { openSettings(.aiTools, row: row) } label: {
                    HStack(spacing: 3) {
                        Text(L("去设置"))
                        Image(systemName: "chevron.right").font(.system(size: Theme.fontSize(8), weight: .semibold))
                    }
                    .font(.system(size: Theme.fontSize(10), weight: .medium))
                    .foregroundStyle(Theme.accent)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    var emptyHint: some View {
        Text(L("暂无数据"))
            .ink(10, Theme.tTertiary)
    }

    /// 空态措辞见 `CardEmptyReason`：刷新中 / 真的没有，两者必须能分辨。
    func usageEmptyHint(recent: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if store.isRefreshing {
                Text(L("正在刷新%@用量…", sel.label))
            } else {
                Text(L("%@暂无用量，额度状态如下", sel.label))
                if let recent = recent {
                    Text(L("最近一次 · %@", recent))
                }
            }
        }
        .ink(10, Theme.tTertiary)
    }

    func recentUsageHint(_ tokens: (TimeSpan) -> Int) -> String? {
        guard case .idle(let recent) = CardEmptyReason.decide(
            selected: sel, refreshing: false, tokens: tokens
        ) else { return nil }
        return recent
    }

    func quotaStateNotice(
        title: String,
        detail: String,
        source: String,
        updated: Int?,
        tint: Color,
        warning: Bool = false
    ) -> some View {
        let statusTint = warning ? Color.orange : tint
        let updatedLabel = updated.map { L("上次更新 %@", Fmt.resetStamp($0)) } ?? L("尚无更新时间")
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: warning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                    .font(.system(size: Theme.fontSize(10), weight: .semibold))
                Text(title)
                    .font(.system(size: Theme.fontSize(11), weight: .semibold))
                Spacer(minLength: 4)
            }
            .foregroundStyle(statusTint)

            Text(detail)
                .ink(10.5, Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 5) {
                Image(systemName: "clock")
                    .font(.system(size: Theme.fontSize(8.5)))
                Text("\(source) · \(updatedLabel)")
                    .font(.num(Theme.fontSize(10)))
                Spacer(minLength: 4)
            }
            .foregroundStyle(Theme.tTertiary)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(statusTint.opacity(0.13))
        )
    }

    func modelBadge(_ model: String, tint: Color) -> some View {
        HStack {
            Text("model").font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tTertiary)
            Spacer()
            Text(model)
                .font(.num(Theme.fontSize(10), .semibold))
                .foregroundStyle(Theme.tSecondary)
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.controlFill))
        }
    }

    // MARK: - 复用片段

    /// 输出速度、首字时间两格，只在有样本时出现。速度 = 输出 token 总数 ÷ 生成总时长，
    /// 拿不到首字时间的请求速度含等待（端到端）；首字时间有长尾，取中位数。
    func perfMetrics(_ perf: SpeedReading?, includeTTFT: Bool = true, speedHelp: String? = nil) -> [Metric] {
        guard let perf, perf.timedRequests > 0 else { return [] }
        let includesWait = (perf.waitIncludedCount ?? 0) > 0
        var items: [Metric] = [.init("gauge.medium", includesWait ? L("输出速度（含等待）") : L("输出速度"),
                                     Fmt.speedText(perf.outputSpeed, estimated: (perf.estimatedSampleCount ?? 0) > 0),
                                     help: includesWait
                                       ? L("输出 token 总数 ÷ 记录耗时；%@ 个请求中，%@ 个包含首字等待，无法还原纯生成速度", perf.timedRequests, perf.waitIncludedCount ?? 0)
                                       : speedHelp ?? L("输出 token 总数 ÷ 生成总时长，来自 %@ 个请求；拿不到首字时间的请求按整个请求的耗时算", perf.timedRequests))]
        if includeTTFT, let ttft = perf.firstTokenLatency {
            items.append(.init("timer", L("首字时间"), Fmt.seconds(ttft),
                               help: L("从发出请求到收到第一个 token 的时间，%@ 个请求的中位数", perf.ttftSampleCount ?? perf.timedRequests)))
        }
        return items
    }
    struct Metric { var icon, label, value: String
        var help: String?
        init(_ i: String, _ l: String, _ v: String, help: String? = nil) { icon = i; label = l; value = v; self.help = help } }

    private enum MetricGridCell: Identifiable {
        case metric(Metric)
        case cacheHit(Double)

        var id: String {
            switch self {
            case .metric(let metric): return "metric:\(metric.icon):\(metric.label)"
            case .cacheHit: return "cache-hit"
            }
        }
    }

    // 模型明细行(Claude / Gemini 共用)。
    struct ModelRow: Identifiable {
        var name: String
        var pin: Double
        var pout: Double
        var pcr: Double = 0
        var cost: Double
        var total: Int = 0
        var hit: Double = 0
        var tokIn: Int = 0
        var tokOut: Int = 0
        var tokCR: Int = 0
        var tokCW: Int = 0
        var tokReason: Int = 0
        var perf: ModelSpeedReading? = nil
        var webSearches: Int = 0
        var webFetches: Int = 0
        var id: String { name }
        /// 成本走统一的金额写法（<$0.01）。
        var costLabel: String { nativeMoney(cost) }
    }

    func tokenModelTotal(_ m: TokenModelRow, reasonIncludedInOutput: Bool = false) -> Int {
        if let tokens = m.tokensReported, tokens > 0 { return tokens }
        return m.inputTokens + m.outputTokens + m.cacheReadTokens + m.cacheWriteTokens + (reasonIncludedInOutput ? 0 : m.reasoningTokens)
    }

    func tokenModelHit(_ m: TokenModelRow) -> Double {
        let denom = m.cacheReadTokens + m.cacheWriteTokens + m.inputTokens
        return denom > 0 ? Double(m.cacheReadTokens) / Double(denom) * 100 : 0
    }

    func cardHead(_ title: String, tint: Color, sessions: Int = 0, toolID: String? = nil, range: TimeSpan? = nil) -> some View {
        CardHeadRow(title: title, tint: tint, sessions: sessions,
                    copyButton: toolID.map { AnyView(cardCopyButton(toolID: $0, tint: tint, range: range)) })
            // 嵌在列表里时这一行只放相机按钮：复制成图时整行拿掉，连它占的间距一起收。
            .cardShareExcluded()
    }

    /// 工具名前的圆点：工具色只出现在这里、进度条和命中环上。
    func toolDot(_ tint: Color) -> some View {
        Circle().fill(tint).frame(width: 8, height: 8)
            .background(Circle().fill(tint.opacity(0.22)).frame(width: 13, height: 13))
            .frame(width: 13, height: 13)
    }

    // 无命中环的卡头(Grok 无缓存命中数据)。
    func cardHeadPlain(_ title: String, tint: Color, toolID: String? = nil, range: TimeSpan? = nil) -> some View {
        CardHeadRow(title: title, tint: tint, sessions: 0,
                    copyButton: toolID.map { AnyView(cardCopyButton(toolID: $0, tint: tint, range: range)) })
            // 嵌在列表里时这一行只放相机按钮：复制成图时整行拿掉，连它占的间距一起收。
            .cardShareExcluded()
    }

    @ViewBuilder
    func cardCopyButton(toolID: String, tint: Color, range: TimeSpan? = nil) -> some View {
        let done = copiedToolID == toolID
        ToolbarIconButton(icon: done ? "checkmark" : "camera", active: false,
                          size: 22, iconSize: 11, color: done ? tint : nil) {
            copySingleToolImage(id: toolID, range: range)
        }
        .iconTip(done ? L("已复制图片") : L("复制此工具用量图"))
    }

    @ViewBuilder
    func metricGrid(_ top: [Metric], hit: Double = 0, extra: [Metric] = [], tint: Color) -> some View {
        // LazyVGrid 的所有单元格共用一个列表，标识不随插入、删除或数值更新变化。
        let cells = top.map(MetricGridCell.metric)
            + (hit > 0 ? [.cacheHit(hit)] : [])
            + extra.map(MetricGridCell.metric)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .leading), count: 3),
                  alignment: .leading, spacing: 10) {
            ForEach(cells) { cell in
                switch cell {
                case .metric(let metric):
                    FigureCell(icon: metric.icon, caption: metric.label,
                               reading: metric.value, tint: tint, help: metric.help)
                case .cacheHit(let value):
                    RingFigureCell(percent: value, caption: L("缓存命中"), tint: tint)
                }
            }
        }
    }

    var thinDivider: some View {
        Rectangle().fill(Theme.separator).frame(height: 0.5)
    }

    @ViewBuilder
    func tokenModelDisclosure(_ models: [TokenModelRow], open: Binding<Bool>, tint: Color,
                              reasonIncludedInOutput: Bool = false,
                              inclusiveIO: Bool = false,
                              periodLabel: String? = nil,
                              perf: SpeedReading? = nil) -> some View {
        // 统一折叠组件（Disclosure.swift）：标题行与内容包在一起，内容区高度从 0 长开并裁切。
        // 和上一行之间的 11pt 间距放进内容区里，收起时不留空。
        VStack(alignment: .leading, spacing: 0) {
        Button {
            Disclosure.toggle(open)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "chart.pie.fill")
                    .font(.system(size: Theme.fontSize(9))).foregroundStyle(tint)
                Text(L("按模型 (%@)", models.count))
                    .ink(11, Theme.tSecondary, weight: .medium)
                DisclosureChevron(open: open.wrappedValue || Self.showsAllModelRowsForShot, size: 8)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        DisclosureReveal(open: open.wrappedValue || Self.showsAllModelRowsForShot) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("按模型 · %@", periodLabel ?? sel.label))
                    .ink(11, Theme.tSecondary, weight: .semibold)
                ForEach(models) { m in
                    let total = tokenModelTotal(m, reasonIncludedInOutput: reasonIncludedInOutput)
                    let hit = tokenModelHit(m)
                    let hasBreakdown = m.inputTokens + m.outputTokens + m.cacheReadTokens + m.cacheWriteTokens + m.reasoningTokens > 0
                        || m.costUSD > 0 || m.creditPoints > 0 || m.inputPrice > 0 || m.outputPrice > 0
                    let isExpanded = expandedModels.contains(m.id) || Self.showsAllModelRowsForShot
                    VStack(alignment: .leading, spacing: 0) {
                        Button {
                            guard hasBreakdown else { return }
                            Disclosure.toggle(m.id, in: $expandedModels)
                        } label: {
                            HStack(alignment: .top, spacing: 7) {
                                if hasBreakdown {
                                    DisclosureChevron(open: isExpanded, size: 7)
                                        .frame(width: 8, height: 16)
                                } else {
                                    Color.clear.frame(width: 8, height: 16)
                                }
                                Circle().fill(tint.opacity(0.7)).frame(width: 5, height: 5)
                                    .padding(.top, 5)
                                Text(Lingo.data(m.modelName)).font(.system(size: Theme.fontSize(11.5))).foregroundStyle(Theme.tPrimary)
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .layoutPriority(1)
                                Spacer(minLength: 6)
                                HStack(spacing: 6) {
                                    if total > 0 {
                                        Text(Fmt.compactCount(total))
                                            .font(.num(Theme.fontSize(9.5)))
                                            .foregroundStyle(Theme.tTertiary)
                                    }
                                    if hit > 0 {
                                        Text(String(format: "%.0f%%", hit))
                                            .font(.num(Theme.fontSize(9.5)))
                                            .foregroundStyle(Theme.tTertiary)
                                            .padding(.horizontal, 4).padding(.vertical, 1)
                                            .background(Capsule().fill(Color.primary.opacity(0.06)))
                                    }
                                    if m.costUSD > 0 || (m.costYuan ?? 0) > 0 {
                                        moneyText(m.costUSD, m.costYuan)
                                            .font(.num(Theme.fontSize(11.5), .semibold))
                                            .foregroundStyle(Theme.tPrimary)
                                    }
                                    if m.creditPoints > 0 {
                                        Text("\(Fmt.credits(m.creditPoints)) C")
                                            .font(.num(Theme.fontSize(11.5), .semibold))
                                            .foregroundStyle(Theme.tPrimary)
                                    }
                                }
                                .fixedSize(horizontal: true, vertical: false)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        DisclosureReveal(open: isExpanded && hasBreakdown) {
                            modelDetailRow(tokIn: inclusiveIO ? m.inputTokens + m.cacheReadTokens + m.cacheWriteTokens : m.inputTokens,
                                           tokOut: inclusiveIO ? m.outputTokens + m.reasoningTokens : m.outputTokens,
                                           tokCR: m.cacheReadTokens, tokCW: m.cacheWriteTokens,
                                           tokReason: m.reasoningTokens,
                                           pin: m.inputPrice, pout: m.outputPrice, pcr: m.cacheReadPrice, hit: hit, tint: tint,
                                           componentsAreSubtotals: inclusiveIO, priceRef: m.priceBasis,
                                           perf: perf?.model(named: m.modelName))
                        }
                    }
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.05)))
            .padding(.top, 11)
        }
        }
    }

    @ViewBuilder
    func modelDisclosure(
        _ models: [ModelRow],
        open: Binding<Bool>,
        tint: Color,
        periodLabel: String? = nil
    ) -> some View {
        // 统一折叠组件（Disclosure.swift）：标题行与内容包在一起，内容区高度从 0 长开并裁切。
        // 和上一行之间的 11pt 间距放进内容区里，收起时不留空。
        VStack(alignment: .leading, spacing: 0) {
        Button {
            Disclosure.toggle(open)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "chart.pie.fill")
                    .font(.system(size: Theme.fontSize(9))).foregroundStyle(tint)
                Text(L("按模型 (%@)", models.count))
                    .ink(11, Theme.tSecondary, weight: .medium)
                DisclosureChevron(open: open.wrappedValue || Self.showsAllModelRowsForShot, size: 8)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        DisclosureReveal(open: open.wrappedValue || Self.showsAllModelRowsForShot) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("按模型 · %@", periodLabel ?? sel.label))
                    .ink(11, Theme.tSecondary, weight: .semibold)
                ForEach(models) { m in
                    let isExpanded = expandedModels.contains(m.id) || Self.showsAllModelRowsForShot
                    let hasWebTools = m.webSearches > 0 || m.webFetches > 0
                    let name = Lingo.data(m.name)
                    let compactWebTools = name.count > 18 || (m.webSearches > 0 && m.webFetches > 0)
                    VStack(alignment: .leading, spacing: 0) {
                        Button {
                            Disclosure.toggle(m.id, in: $expandedModels)
                        } label: {
                            HStack(alignment: hasWebTools ? .center : .top, spacing: 7) {
                                DisclosureChevron(open: isExpanded, size: 7)
                                    .frame(width: 8, height: 16)
                                Circle().fill(tint.opacity(0.7)).frame(width: 5, height: 5)
                                    .padding(.top, hasWebTools ? 0 : 5)
                                HStack(spacing: 4) {
                                    Text(name)
                                        .ink(11.5, Theme.tPrimary)
                                        .lineLimit(hasWebTools ? 1 : 2)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .help(hasWebTools ? name : "")
                                    if m.webSearches > 0 {
                                        webToolBadge(L("搜索 ×%@", m.webSearches), count: m.webSearches,
                                                     icon: compactWebTools ? "magnifyingglass" : nil, tint: tint)
                                    }
                                    if m.webFetches > 0 {
                                        webToolBadge(L("网页读取 ×%@", m.webFetches), count: m.webFetches,
                                                     icon: compactWebTools ? "doc.text" : nil, tint: tint)
                                    }
                                }
                                .frame(maxWidth: hasWebTools ? .infinity : nil, alignment: .leading)
                                .layoutPriority(1)
                                if !hasWebTools {
                                    Spacer(minLength: 6)
                                }
                                modelTrailing(m)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        DisclosureReveal(open: isExpanded) {
                            modelDetailRow(tokIn: m.tokIn, tokOut: m.tokOut, tokCR: m.tokCR, tokCW: m.tokCW,
                                           tokReason: m.tokReason,
                                           pin: m.pin, pout: m.pout, pcr: m.pcr, hit: m.hit, tint: tint,
                                           perf: m.perf)
                        }
                    }
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.05)))
            .padding(.top, 11)
        }
        }
    }

    func webToolBadge(_ label: String, count: Int, icon: String?, tint: Color) -> some View {
        HStack(spacing: 2) {
            if let icon {
                Image(systemName: icon)
                Text("×\(count)")
            } else {
                Text(label)
            }
        }
        .font(.num(Theme.fontSize(9), .medium))
        .foregroundStyle(Theme.tSecondary)
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.14)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .help(label)
    }

    @ViewBuilder
    func modelDetailRow(tokIn: Int, tokOut: Int, tokCR: Int, tokCW: Int, tokReason: Int = 0,
                         pin: Double, pout: Double, pcr: Double = 0, hit: Double = 0, tint: Color,
                         componentsAreSubtotals: Bool = false, priceRef: String? = nil,
                         perf: ModelSpeedReading? = nil) -> some View {
        let tagFont = Font.num(Theme.fontSize(9), .medium)
        let labelFont = Font.system(size: Theme.fontSize(8.5))
        let bg = tint.opacity(0.08)
        let border = tint.opacity(0.18)
        HStack(spacing: 0) {
            Spacer().frame(width: 20)
            FlowRow(spacing: 4) {
                detailTag("↓ \(Fmt.compactCount(tokIn))", label: L("输入"), tagFont: tagFont, labelFont: labelFont, bg: bg, border: border)
                detailTag("↑ \(Fmt.compactCount(tokOut))", label: L("输出"), tagFont: tagFont, labelFont: labelFont, bg: bg, border: border)
                if tokCR > 0 {
                    detailTag("⚡ \(Fmt.compactCount(tokCR))", label: componentsAreSubtotals ? L("其中缓存读") : L("缓存读"),
                              tagFont: tagFont, labelFont: labelFont, bg: bg, border: border)
                }
                if tokCW > 0 {
                    detailTag("✎ \(Fmt.compactCount(tokCW))", label: componentsAreSubtotals ? L("其中缓存写") : L("缓存写"),
                              tagFont: tagFont, labelFont: labelFont, bg: bg, border: border)
                }
                if tokReason > 0 {
                    detailTag("◉ \(Fmt.compactCount(tokReason))", label: componentsAreSubtotals ? L("其中推理") : L("推理"),
                              tagFont: tagFont, labelFont: labelFont, bg: bg, border: border)
                }
                if let perf {
                    HStack(spacing: 2) {
                        Text((perf.waitIncludedCount ?? 0) > 0 ? L("速度（含等待）") : L("速度")).font(labelFont).foregroundStyle(Theme.tSecondary)
                        Text(Fmt.speedText(perf.outputSpeed, estimated: (perf.estimatedSampleCount ?? 0) > 0))
                            .font(tagFont).foregroundStyle(tint)
                        if let ttft = perf.firstTokenLatency {
                            Text("·").font(tagFont).foregroundStyle(tint.opacity(0.6))
                            Text(L("首字")).font(labelFont).foregroundStyle(Theme.tSecondary)
                            Text(Fmt.seconds(ttft)).font(tagFont).foregroundStyle(tint)
                        }
                    }
                    .padding(.horizontal, 6).padding(.vertical, 2.5)
                    .background(Capsule().fill(bg))
                    .overlay(Capsule().strokeBorder(border, lineWidth: 0.5))
                    .help((perf.waitIncludedCount ?? 0) > 0
                          ? L("输出 token 总数 ÷ 记录耗时；%@ 个请求中，%@ 个包含首字等待，无法还原纯生成速度", perf.timedRequests, perf.waitIncludedCount ?? 0)
                          : perf.firstTokenLatency == nil
                            ? L("输出速度来自 %@ 个请求", perf.timedRequests)
                            : L("输出速度来自 %@ 个请求，首字时间中位数来自其中 %@ 个", perf.timedRequests, perf.ttftSampleCount ?? perf.timedRequests))
                }
                if hit > 0 {
                    HStack(spacing: 2) {
                        Text(L("命中")).font(labelFont).foregroundStyle(Theme.tTertiary)
                        Text(String(format: "%.0f%%", hit)).font(tagFont).foregroundStyle(tint)
                    }
                    .padding(.horizontal, 6).padding(.vertical, 2.5)
                    .background(Capsule().fill(bg))
                    .overlay(Capsule().strokeBorder(border, lineWidth: 0.5))
                }
                if pin > 0 || pout > 0 {
                    HStack(spacing: 2) {
                        // 没有公开价、借别的模型估算的，加「≈」，悬停说明参照了谁
                        Text(priceRef == nil ? "$" : "≈$").font(tagFont).foregroundStyle(tint)
                        Text("\(String(format: "%.2g", pin))/\(String(format: "%.2g", pout))")
                            .font(tagFont).foregroundStyle(tint)
                        // 缓存读常占 Token 的绝大部分：不写出它的单价，按输入 / 输出价
                        // 比较两个模型会得出反直觉的结论（例如 Opus 5.5 与 Sonnet 5.5 同为 0.2）。
                        if pcr > 0 {
                            Text("·").font(tagFont).foregroundStyle(tint.opacity(0.6))
                            Text(L("读")).font(labelFont).foregroundStyle(Theme.tTertiary)
                            Text(String(format: "%.2g", pcr)).font(tagFont).foregroundStyle(tint)
                        }
                    }
                    .padding(.horizontal, 6).padding(.vertical, 2.5)
                    .background(Capsule().fill(tint.opacity(0.12)))
                    .overlay(Capsule().strokeBorder(tint.opacity(0.25), lineWidth: 0.5))
                    .help(priceRef.map { L("没有公开价格，按 %@ 的单价估算", Lingo.data($0)) }
                          ?? L("每百万 token 的输入 / 输出单价，读 = 缓存读"))
                }
            }
        }
        .padding(.top, 5).padding(.bottom, 2)
        .transition(Motion.dropIn)
    }

    func detailTag(_ value: String, label: String, tagFont: Font, labelFont: Font,
                    bg: Color, border: Color) -> some View {
        HStack(spacing: 3) {
            Text(label).font(labelFont).foregroundStyle(Theme.tTertiary)
            Text(value).font(tagFont).foregroundStyle(Theme.tSecondary)
        }
        .padding(.horizontal, 6).padding(.vertical, 2.5)
        .background(Capsule().fill(bg))
        .overlay(Capsule().strokeBorder(border, lineWidth: 0.5))
    }

    /// 一行额度。
    ///
    /// `stale` 为真时仍然把数字画出来，只是压暗——额度过期就整行消失的话，卡片
    /// 会在有和没有之间反复横跳，用户既看不出上次是多少，也说不清是坏了还是
    /// 真没有。压暗加上下方的过期提示，足以说明「这是最后一次读到的值」。
    func quotaRow(title: String, pct: Double, detail: String? = nil, reset: Int?,
                  tint: Color, stale: Bool = false, dimWhenStale: Bool = true) -> some View {
        // ≤15% 红（原有规则）；15–30% 橙（新增预警）。颜色和数字同时变化，不只靠颜色。
        let dimmed = stale && dimWhenStale
        let low = pct <= 15 && !stale
        let warn = pct <= 30 && !low && !stale
        let barTint = dimmed ? tint.opacity(0.4) : Theme.quotaTint(remaining: pct, base: tint)
        let valueStyle: AnyShapeStyle = low ? AnyShapeStyle(Color.red)
            : warn ? AnyShapeStyle(Color.orange)
            : AnyShapeStyle(dimmed ? Theme.tTertiary : Theme.tPrimary)
        let resetSinceReading = QuotaReadingDisplay.resetPassedSinceReading(
            stale: stale, reset: reset)
        return VStack(spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title).font(.system(size: Theme.fontSize(11.5))).foregroundStyle(Theme.tPrimary)
                if let d = detail {
                    Text(d)
                        .font(.num(Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.tTertiary)
                }
                Spacer()
                if resetSinceReading {
                    Text(L("已重置"))
                        .ink(11, Theme.tTertiary, weight: .semibold)
                } else {
                    Text(QuotaReadingDisplay.remainingPercentText(pct))
                        .font(.num(Theme.fontSize(12), .semibold))
                        .foregroundStyle(valueStyle)
                    // 无重置时间时不显示「· ?」，避免分产品行误导。
                    if reset != nil {
                        Text("· \(Fmt.resetStamp(reset))")
                            .font(.num(Theme.fontSize(10.5)))
                            .foregroundStyle(Theme.tTertiary)
                    }
                }
            }
            // 已经翻篇的窗口不画旧进度条：空条像「剩 0%」，满条像「回满了」，都不对
            if !resetSinceReading {
                SlimBar(percent: pct, tint: barTint)
            }
        }
        .opacity(dimmed ? 0.65 : 1)
        .help(resetSinceReading
              ? L("窗口已在 %@ 重置，还没读到新窗口的额度", Fmt.resetStamp(reset))
              : stale ? L("上次读到的额度，尚未刷新")
                      : (reset != nil ? L("%@ 后重置", Fmt.timeLeft(reset)) : ""))
    }

    /// 多账号的 Claude 额度：每个账号一块（角标 + 当前登录/未登录 + 各窗口）。
    @ViewBuilder
    func claudeAccountQuotas(_ accounts: [ClaudeAccountReport]) -> some View {
        let shown = accounts.liveFirst.filter { !claudeHideSignedOut || $0.isSignedIn }
        VStack(alignment: .leading, spacing: 12) {
            Text(L("额度 · 按账号"))
                .ink(10.5, Theme.tTertiary)
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, a in
                if index > 0 { thinDivider }
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 6) {
                        AccountBadge(number: a.accountBadge, tint: Theme.claude)
                        if a.isSignedIn { Circle().fill(Theme.okGreen).frame(width: 6, height: 6) }
                        Text(a.isSignedIn ? L("当前登录") : L("未登录"))
                            .font(.system(size: Theme.fontSize(11), weight: .medium))
                            .foregroundStyle(a.isSignedIn ? Theme.okGreen : Theme.warnOrange)
                        Spacer()
                        if let updated = a.quotaUpdatedAt {
                            Text((a.isSignedIn ? L("额度更新") : L("读于")) + " · " + Fmt.resetStamp(updated))
                                .font(.num(Theme.fontSize(9.5)))
                                .foregroundStyle(Theme.tTertiary)
                        }
                    }
                    if let q5 = a.fiveHourPct {
                        quotaRow(title: L("5h 剩余"), pct: 100 - q5, reset: a.fiveHourResetAt,
                                 tint: Theme.claude, stale: a.fiveHourStale == true)
                    }
                    if let q7 = a.weekPct {
                        quotaRow(title: L("周 · 全部 剩余"), pct: 100 - q7, reset: a.weekResetAt,
                                 tint: Theme.claude, stale: a.weekStale == true)
                        cycleSpendRow("claude", account: a.orgKey, reset: a.weekResetAt)
                    }
                    if let qf = a.fableWeekPct {
                        quotaRow(title: L("周 · Fable 剩余"), pct: 100 - qf, reset: a.fableWeekResetAt,
                                 tint: .orange, stale: a.fableWeekStale == true)
                    }
                }
            }
        }
    }

    /// 额度行下面的「从上次重置到现在花了多少」。数据来自额度曲线页同一份周期统计，
    /// 已合并所有设备；周期已经翻篇（还没刷到新周期）时不显示，免得算上旧周期的钱。
    /// 多账号时按账号（组织 ID）找各自的周期。
    @ViewBuilder
    func cycleSpendRow(_ tool: String, account: String? = nil, reset: Int?) -> some View {
        CycleSpendRow(tool: tool, account: account, reset: reset)
    }

    @ViewBuilder
    func claudeQuotaStatus(_ stat: ClaudeReport) -> some View {
        // 读数的来源是一起刷新的：只要还有一个窗口是新的，其余过期的只是窗口翻篇（行上写「已重置」）
        let hasFreshQuota = (stat.fiveHourPct != nil && stat.fiveHourStale != true) ||
            (stat.weekPct != nil && stat.weekStale != true) ||
            (stat.fableWeekPct != nil && stat.fableWeekStale != true)
        if hasFreshQuota {
            HStack(spacing: 5) {
                Image(systemName: "clock")
                    .font(.system(size: Theme.fontSize(9)))
                Text(L("额度更新") + " · " + (stat.quotaUpdatedAt.map { Fmt.resetStamp($0) } ?? L("更新时间未知")))
                    .font(.num(Theme.fontSize(9.5)))
                Spacer()
            }
            .foregroundStyle(Theme.tTertiary)
            .help(L("来自 Claude Code CLI 或 Desktop"))
        } else {
            staleQuotaFootnote(
                updated: stat.quotaUpdatedAt,
                help: L("Claude Code 或 Claude 桌面端下次读到额度时自动刷新"))
        }
    }

    /// 模型明细行右侧：总量、缓存命中率、成本。
    @ViewBuilder
    func modelTrailing(_ m: ModelRow) -> some View {
        HStack(spacing: 6) {
            if m.total > 0 {
                Text(Fmt.compactCount(m.total))
                    .font(.num(Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
            if m.hit > 0 {
                Text(String(format: "%.0f%%", m.hit))
                    .font(.num(Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
            }
            Text(m.costLabel)
                .font(.num(Theme.fontSize(11.5), .semibold))
                .foregroundStyle(Theme.tPrimary)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    /// 读数过期时的落款。照常展示最后一次读数，这里只轻轻标一下是什么时候读到的——
    /// 应用退出一晚、工具久没用都会这样，不是故障，不用警告框。
    func staleQuotaFootnote(updated: Int?, help: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: Theme.fontSize(9)))
            Text(L("上次读到 · %@", updated.map { Fmt.resetStamp($0) } ?? L("更新时间未知")))
                .font(.num(Theme.fontSize(9.5)))
            Spacer()
        }
        .foregroundStyle(Theme.tTertiary)
        .help(help)
    }

}

private struct CardHeadRow: View {
    var title: String
    var tint: Color
    var sessions: Int
    var copyButton: AnyView?
    @Environment(\.toolDetailEmbedded) private var embedded
    @Environment(\.maskPersonalInfo) private var capturing

    var body: some View {
        if embedded {
            // 嵌在列表里：相机按钮直接在详情顶部右侧单占一行，首帧高度即最终高度，不再二次下推 24pt。
            // 复制成图时整行由 `cardShareExcluded()` 拿掉；这里再保险不画按钮。
            if let copyButton, !capturing {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    copyButton
                }
                .frame(height: 24, alignment: .top)
            } else {
                Color.clear.frame(height: 0)
            }
        } else {
            HStack(spacing: 7) {
                if !embedded {
                    Circle().fill(tint).frame(width: 8, height: 8)
                        .background(Circle().fill(tint.opacity(0.22)).frame(width: 13, height: 13))
                        .frame(width: 13, height: 13)
                    Text(title).font(.system(size: Theme.fontSize(13), weight: .semibold))
                        .foregroundStyle(Theme.tPrimary)
                    if sessions > 0 {
                        Text("\(sessions)")
                            .font(.num(Theme.fontSize(10.5), .medium))
                            .foregroundStyle(tint)
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(Capsule().fill(tint.opacity(0.16)))
                    }
                }
                Spacer()
                copyButton
            }
        }
    }
}

