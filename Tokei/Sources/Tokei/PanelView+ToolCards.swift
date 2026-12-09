import SwiftUI
import AppKit
import TokeiUpdateSecurity

extension PanelView {
    // MARK: - Claude 卡片
    @ViewBuilder
    func claudeBlock(_ c: ClaudeStat, _ r: ClaudeRange) -> some View {
        let quotaState = SubscriptionQuotaState.resolve([
            (value: c.q5, stale: c.q5_stale),
            (value: c.q7, stale: c.q7_stale),
            (value: c.qf, stale: c.qf_stale),
        ])
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("Claude Code", tint: Theme.claude, sessions: r.sessions, toolID: r.sessions > 0 ? "claude" : nil)
            if r.sessions > 0 {
                CostHeadline(value: Fmt.human(r.in + r.out + r.cr + r.cw), caption: L("%@ 总量", sel.label), tint: Theme.claude,
                             cost: nativeMoney(r.cost))
                metricGrid([], hit: r.hit, extra: [
                    .init("arrow.down", L("输入"), Fmt.human(r.in)),
                    .init("arrow.up", L("输出"), Fmt.human(r.out)),
                    .init("bolt.fill", L("缓存读"), Fmt.human(r.cr)),
                    .init("square.stack.3d.up.fill", L("缓存写"), Fmt.human(r.cw)),
                ] + perfMetrics(r.perf), tint: Theme.claude)
                let claudeRows = r.models.filter { $0.name != "合成" }.map { m in // l10n-ignore
                    let denom = m.cr + m.cw + m.in
                    let hit = denom > 0 ? Double(m.cr) / Double(denom) * 100 : 0
                    return ModelRow(name: m.name, pin: m.pin, pout: m.pout, pcr: m.pcr ?? 0,
                                   cost: m.cost, total: m.total, hit: hit,
                                   tokIn: m.in, tokOut: m.out, tokCR: m.cr, tokCW: m.cw,
                                   perf: r.perf?.model(named: m.name),
                                   webSearches: m.web_searches ?? 0, webFetches: m.web_fetches ?? 0)
                }
                if !claudeRows.isEmpty {
                    modelDisclosure(claudeRows, open: modelListOpen("claude"), tint: Theme.claude)
                }
            } else if quotaState != .unavailable {
                usageEmptyHint(recent: recentUsageHint { key in
                    let range = c.ranges.get(key)
                    return range.in + range.out + range.cr + range.cw
                })
            }

            Group {
            if quotaState != .unavailable, let accounts = c.accounts, accounts.count >= 2 {
                // 桌面版登录了多个账号：额度按账号拆成几小块，数字角标对应表盘上的账号。
                thinDivider
                claudeAccountQuotas(accounts)
            } else if quotaState != .unavailable {
                thinDivider
                if let q5 = c.q5 {
                    quotaRow(title: L("5h 剩余"), pct: 100 - q5, reset: c.q5_reset,
                             tint: Theme.claude, stale: c.q5_stale == true)
                }
                if let q7 = c.q7 {
                    quotaRow(title: L("周 · 全部 剩余"), pct: 100 - q7, reset: c.q7_reset,
                             tint: Theme.claude, stale: c.q7_stale == true)
                    cycleSpendRow("claude", reset: c.q7_reset)
                }
                if let qf = c.qf {
                    quotaRow(title: L("周 · Fable 剩余"), pct: 100 - qf, reset: c.qf_reset,
                             tint: .orange, stale: c.qf_stale == true)
                }
                claudeQuotaStatus(c)
            } else if r.sessions > 0 {
                thinDivider
                quotaStateNotice(
                    title: L("暂未读取到额度数据"),
                    detail: L("用量统计不受影响。在「账号」页完成命令行登录后，客户端没开时也能读到额度。"),
                    source: L("Claude Code 额度缓存"),
                    updated: c.q_updated,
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
    func codexBlock(_ x: CodexStat, _ r: CodexRange) -> some View {
        let reserve = x.reserveRanges?.get(sel)
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("Codex", tint: Theme.codex, sessions: r.sessions,
                     toolID: r.hasUsage || reserve?.hasUsage == true ? "codex" : nil)
            if r.hasUsage {
                CostHeadline(value: Fmt.human(r.in + r.cached + r.out), caption: L("%@ 总量", sel.label), tint: Theme.codex, cost: nativeMoney(r.cost))
                metricGrid([],
                    hit: r.hit, extra: {
                    var items: [Metric] = [
                        .init("arrow.down", L("输入"), Fmt.human(r.in)),
                        .init("bolt.fill", L("缓存读"), Fmt.human(r.cached)),
                        .init("arrow.up", L("输出"), Fmt.human(r.out)),
                    ]
                    if r.reason > 0 { items.append(.init("brain", L("推理"), Fmt.human(r.reason))) }
                    return items + perfMetrics(r.perf)
                }(), tint: Theme.codex)
                if !r.models.isEmpty {
                    tokenModelDisclosure(r.models, open: modelListOpen("codex"), tint: Theme.codex,
                                         reasonIncludedInOutput: true, perf: r.perf)
                }
            } else if x.hasQuotaData && reserve?.hasUsage != true {
                usageEmptyHint(recent: recentUsageHint { key in
                    let range = x.ranges.get(key)
                    return range.in + range.out + range.reason
                })
            }
            Group {
            if x.hasQuotaData {
                thinDivider
            }
            if let p5 = x.p5 {
                quotaRow(title: L("5h 剩余"), pct: 100 - p5, reset: x.r5,
                         tint: Theme.codex, stale: x.p5_stale == true)
            }
            if let pw = x.pw {
                quotaRow(title: L("周 剩余"), pct: 100 - pw, reset: x.rw,
                         tint: Theme.codex, stale: x.pw_stale == true)
                cycleSpendRow("codex", reset: x.rw)
            }
            // Reserve 常驻:额度行跟 5h/周排在一起;按模型紧跟额度行,不跟重置卡/plan隔开。
            if let q = x.reserveQuota, let pct = q.usedPercent {
                quotaRow(title: L("Reserve 剩余"), pct: 100 - pct, detail: L("常规额度外"),
                         reset: q.resetsAt, tint: Theme.codex, stale: q.stale == true)
            }
            }
            .cardShareExcluded()
            // Reserve 用量明细:只有按模型一行,紧跟额度行。
            if let reserve, reserve.hasUsage {
                codexReserveBlock(reserve)
            }
            Group {
            if x.p5_stale == true || x.pw_stale == true || x.reserveQuota?.stale == true {
                staleQuotaFootnote(
                    updated: x.q_updated,
                    help: L("窗口重置后本机又用过 Codex，旧读数不再准确；等下一条额度记录更新。"))
            }
            if let cards = x.reset_cards, cards.count > 0 {
                codexResetCardsRow(cards)
            }
            if let plan = x.plan {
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
            ResetAnnouncementView(monitor: .shared(source), live: scrollable && store.popoverVisible)
        }
    }

    // MARK: - Kimi Code 卡片
    // 额度来自官方 usages 接口,登录态由 Kimi Code CLI 自己刷新(有效期很短),
    // 因此这里必须能表达"读数已过期",而不是把上一次的百分比一直显示下去。
    @ViewBuilder
    func kimiCodeBlock(_ x: KimiCodeStat, _ r: TokenUsageRange) -> some View {
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("Kimi Code", tint: Theme.kimicode, sessions: r.sessions, toolID: r.sessions > 0 ? "kimicode" : nil)
            if r.sessions > 0 {
                CostHeadline(value: Fmt.human(r.in + r.out + r.cr + r.cw + r.reason),
                             caption: L("%@ 总量", sel.label), tint: Theme.kimicode)
                metricGrid([], hit: r.hit, extra: tokenUsageMetrics(r), tint: Theme.kimicode)
                if !r.models.isEmpty {
                    tokenModelDisclosure(r.models, open: modelListOpen("kimicode"), tint: Theme.kimicode)
                }
            } else if x.hasQuota {
                usageEmptyHint(recent: recentUsageHint { key in
                    let range = x.ranges.get(key)
                    return range.in + range.out + range.cr + range.cw + range.reason
                })
            } else {
                emptyHint
            }
            Group {
            if x.hasQuota || x.hasStaleQuota {
                thinDivider
            }
            if let p5 = x.p5 {
                quotaRow(title: L("5h 剩余"), pct: 100 - p5, reset: x.r5,
                         tint: Theme.kimicode, stale: x.p5_stale == true)
            }
            if let pw = x.pw {
                // 接口只给了这一档的重置时刻,没有说周期是周还是月,所以标题不写周期名。
                quotaRow(title: L("订阅额度 剩余"), pct: 100 - pw, reset: x.rw,
                         tint: Theme.kimicode, stale: x.pw_stale == true)
            }
            if x.hasStaleQuota {
                staleQuotaFootnote(
                    updated: x.q_updated,
                    help: L("Kimi Code 的登录态很快到期，过期后 Tokei 不再查询官方额度，也不会代它刷新。在 Kimi Code 里发一条消息即可让它自行刷新，额度随后恢复更新。"))
            }
            if let plan = x.plan, !plan.isEmpty {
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
            if r.sessions > 0 && !x.hasQuota && !x.hasStaleQuota {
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
    func codexResetCardsRow(_ cards: CodexResetCards) -> some View {
        let now = Date()
        let nowEpoch = Int(now.timeIntervalSince1970)
        let expirations = cards.expires.filter { $0 > nowEpoch }.sorted()
        let activeCount = cards.expires.isEmpty ? cards.count : expirations.count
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
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.tSecondary)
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
                        .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                        .foregroundStyle(Theme.tTertiary)
                    Spacer()
                    Text(Fmt.localTimeZoneCaption())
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
                            .font(.system(size: Theme.fontSize(10.5), weight: .medium))
                            .foregroundStyle(Theme.tSecondary)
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
    func codexReserveBlock(_ r: CodexRange) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            tokenModelDisclosure(r.models, open: modelListOpen("codex_reserve"), tint: Theme.codex,
                                 reasonIncludedInOutput: true)
        }
    }

    // MARK: - Gemini / Antigravity 卡片
    @ViewBuilder
    func geminiBlock(
        _ r: GeminiRange,
        quota: ProviderQuotaStat
    ) -> some View {
        let usageLabel = sel.label
        RevealVStack(alignment: .leading, spacing: 11) {
            if r.hasUsage {
                cardHead("Gemini / Antigravity", tint: Theme.gemini, sessions: r.sessions,
                         toolID: "gemini")
                CostHeadline(value: Fmt.human(r.totalTokens), caption: L("%@ 总量", usageLabel), tint: Theme.gemini, cost: nativeMoney(r.cost))
                metricGrid([],
                    hit: r.hit, extra: {
                    var items: [Metric] = [
                        .init("arrow.down", L("输入"), Fmt.human(r.in)),
                        .init("arrow.up", L("输出"), Fmt.human(r.out)),
                        .init("bolt.fill", L("缓存"), Fmt.human(r.cached)),
                    ]
                    if r.thoughts > 0 { items.append(.init("brain", L("推理"), Fmt.human(r.thoughts))) }
                    let speedHelp = L("共 %@ 个有效请求。回复 token 合计 ÷ 流式时长合计。流式时长从首个 token 到结束，包含流中的思考时间。首个 token 前的等待见 TTFT。", r.perf?.n ?? 0)
                    return items + perfMetrics(r.perf, speedHelp: speedHelp)
                }(), tint: Theme.gemini)
                if !r.models.isEmpty {
                    let geminiRows = r.models.map { m in
                        let total = m.in + m.out + m.cached + m.thoughts
                        let denom = m.cached + m.in
                        let hit = denom > 0 ? Double(m.cached) / Double(denom) * 100 : 0
                        return ModelRow(name: m.name, pin: m.pin, pout: m.pout, pcr: m.pcr ?? 0,
                                        cost: m.cost, total: total, hit: hit,
                                        tokIn: m.in, tokOut: m.out, tokCR: m.cached, tokReason: m.thoughts,
                                        perf: r.perf?.model(named: m.name))
                    }
                    modelDisclosure(geminiRows, open: modelListOpen("gemini"), tint: Theme.gemini,
                                    periodLabel: usageLabel)
                }
            } else if quota.available {
                cardHead("Gemini / Antigravity", tint: Theme.gemini, sessions: r.sessions)
            }
            Group {
            if quota.available {
                if r.hasUsage { thinDivider }
                providerQuotaContent(quota, tint: Theme.gemini)
            }
            // 今天没用过、也没额度时（从四家一览临时点开）卡里只有这一块，顶上不画分隔线。
            resetAnnouncements(.antigravity, divider: r.hasUsage || quota.available)
            }
            .cardShareExcluded()
        }
    }

    /// Devin 的两个来源互不相干，卡片上也分开呈现：上半是 CLI 会话库里的
    /// 本地 token，下半是桌面端启动时写下的套餐额度。任何一半有数据就画那一半。
    func devinBlock(_ r: TokenUsageRange, quota: ProviderQuotaStat) -> some View {
        let setupHint = L("请打开一次 Devin 桌面端并登录，它会把套餐额度写入本地；")
            + L("Token 统计来自 Devin CLI 的会话库。")
        let quotaHint: String?
        switch quota.status {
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
    func openCodeBlock(_ r: TokenUsageRange, quota: ProviderQuotaStat?) -> some View {
        if let quota {
            tokenAndQuotaBlock(
                title: "OpenCode", toolID: "opencode", tint: Theme.opencode, r,
                quota: openCodeQuotaForDisplay(quota),
                modelsOpen: modelListOpen("opencode"),
                emptyHint: L("暂时无法查询 OpenCode Go 额度。"),
                quotaHint: quota.available ? nil : openCodeGoQuotaMessage(quota.status),
                settingsRow: "ai-opencode",
                expiresAtReset: true)
        } else {
            tokenUsageBlock(title: "OpenCode", r, tint: Theme.opencode,
                            modelsOpen: modelListOpen("opencode"), toolID: "opencode")
        }
    }

    private func openCodeQuotaForDisplay(_ quota: ProviderQuotaStat) -> ProviderQuotaStat {
        var display = quota
        display.windows = quota.windows.map { window in
            var displayWindow = window
            switch window.id {
            case "opencode-go-5h": displayWindow.title = "5h 剩余" // l10n-ignore
            case "opencode-go-weekly": displayWindow.title = "周剩余" // l10n-ignore
            case "opencode-go-monthly": displayWindow.title = "月剩余" // l10n-ignore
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
    func miniMaxBlock(_ r: TokenUsageRange, quota: ProviderQuotaStat) -> some View {
        tokenAndQuotaBlock(
            title: "MiniMax Code", toolID: "minimax", tint: Theme.minimax, r, quota: quota,
            modelsOpen: modelListOpen("minimax"),
            emptyHint: L("Token 统计来自 MiniMax Code 桌面端的本地数据库；")
                + L("填入 Token Plan Key 后可显示 5 小时与周额度。"),
            settingsRow: "ai-minimax")
    }

    func tokenAndQuotaBlock(
        title: String, toolID: String, tint: Color, _ r: TokenUsageRange,
        quota: ProviderQuotaStat, modelsOpen: Binding<Bool>, emptyHint: String,
        quotaHint: String? = nil, settingsRow: String? = nil,
        expiresAtReset: Bool = false
    ) -> some View {
        let hasUsage = r.sessions > 0
        return RevealVStack(alignment: .leading, spacing: 11) {
            cardHead(title, tint: tint, sessions: r.sessions, toolID: hasUsage ? toolID : nil)
            if hasUsage {
                CostHeadline(value: Fmt.human(r.totalTokens),
                             caption: L("%@ 总量", sel.label), tint: tint,
                             cost: estimatedCostLabel(r))
                metricGrid([],
                           hit: r.hit, extra: tokenUsageMetrics(r) + perfMetrics(r.perf), tint: tint)
                unpricedModelsNote(r.models)
                if !r.models.isEmpty {
                    tokenModelDisclosure(r.models, open: modelsOpen, tint: tint, perf: r.perf)
                }
            }
            Group {
            if quota.available {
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
        quota: ProviderQuotaStat,
        usage: TokenUsageRange? = nil,
        modelsOpen: Binding<Bool>? = nil,
        tint: Color,
        toolID: String? = nil,
        range: RangeKey? = nil,
        setupHint: String,
        settingsRow: String? = nil
    ) -> some View {
        let rangeData = usage ?? TokenUsageRange()
        let hasUsage = rangeData.totalTokens > 0 || rangeData.requests > 0
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHeadPlain(title, tint: tint, toolID: hasUsage ? toolID : nil, range: range)
            if hasUsage {
                providerTokenUsageContent(rangeData, modelsOpen: modelsOpen, tint: tint)
            }
            Group {
            if quota.available {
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
        _ r: TokenUsageRange,
        modelsOpen: Binding<Bool>?,
        tint: Color,
        periodLabel: String? = nil
    ) -> some View {
        var top: [Metric] = []
        if r.cost > 0 {
            top.append(.init("dollarsign.circle", L("API 价"), nativeMoney(r.cost, r.cost_cny)))
        }
        if r.requests > 0 {
            top.append(.init("arrow.triangle.2.circlepath", L("请求"), Fmt.human(r.requests)))
        }
        var details: [Metric] = []
        if r.hasComponents {
            details = [
                .init("arrow.down", L("输入"), Fmt.human(r.in)),
                .init("arrow.up", L("输出"), Fmt.human(r.out)),
            ]
            if r.cr > 0 { details.append(.init("bolt.fill", L("缓存读"), Fmt.human(r.cr))) }
            if r.cw > 0 {
                details.append(.init("square.stack.3d.up.fill", L("缓存写"), Fmt.human(r.cw)))
            }
            if r.reason > 0 { details.append(.init("brain", L("推理"), Fmt.human(r.reason))) }
        }
        return VStack(alignment: .leading, spacing: 9) {
            CostHeadline(
                value: Fmt.human(r.totalTokens),
                caption: L("%@ 账号总量", r.coverage.map { L10n.data($0) } ?? periodLabel ?? sel.label),
                tint: tint
            )
            Text(L("账号级用量 · 单列统计，避免与本地工具日志重复计算"))
                .font(.system(size: Theme.fontSize(8.5)))
                .foregroundStyle(Theme.tTertiary)
            if !top.isEmpty || !details.isEmpty {
                metricGrid(top, hit: r.hit, extra: details, tint: tint)
            }
            if !r.models.isEmpty, let modelsOpen {
                tokenModelDisclosure(
                    r.models,
                    open: modelsOpen,
                    tint: tint,
                    periodLabel: periodLabel
                )
            }
        }
    }

    @ViewBuilder
    func providerQuotaContent(
        _ quota: ProviderQuotaStat, tint: Color, expiresAtReset: Bool = false
    ) -> some View {
        if quota.plan != nil || quota.account != nil {
            HStack(spacing: 6) {
                if let plan = quota.plan, !plan.isEmpty {
                    providerQuotaPill(plan, tint: tint)
                }
                if let account = quota.account, !account.isEmpty {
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
        ForEach(quota.windows) { window in
            if window.usage_known, let used = window.used_pct {
                // 采集器给的窗口名、说明是中文原文，显示时才翻译。
                let windowStale = expiresAtReset
                    ? (quota.stale || SubscriptionQuotaPresentation.hasResetSinceReading(stale: true, reset: window.reset))
                    : (quota.windowIsStale(window) || (window.reset.map { $0 <= nowEpoch } ?? false))
                quotaRow(
                    title: L10n.data(window.title),
                    pct: max(0, min(100, 100 - used)),
                    detail: window.detail.map { L10n.data($0) },
                    reset: window.reset,
                    tint: tint,
                    stale: windowStale,
                    dimWhenStale: !expiresAtReset
                )
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(L10n.data(window.title))
                        .font(.system(size: Theme.fontSize(11)))
                        .foregroundStyle(Theme.tSecondary)
                    Spacer(minLength: 6)
                    Text(window.detail.map { L10n.data($0) } ?? L("额度比例未知"))
                        .font(.num(Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                        .multilineTextAlignment(.trailing)
                }
            }
        }

        if !quota.details.isEmpty {
            thinDivider
            VStack(spacing: 6) {
                ForEach(Array(quota.details.prefix(12).enumerated()), id: \.offset) { item in
                    let detail = item.element
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(L10n.data(detail.label))
                            .font(.system(size: Theme.fontSize(10)))
                            .foregroundStyle(Theme.tTertiary)
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(providerQuotaDetailValue(detail))
                                .font(.num(Theme.fontSize(10), .semibold))
                                .foregroundStyle(Theme.tPrimary)
                            if let secondary = detail.secondary, !secondary.isEmpty {
                                Text(L10n.data(secondary))
                                    .font(.num(Theme.fontSize(8.5)))
                                    .foregroundStyle(Theme.tTertiary)
                                    .multilineTextAlignment(.trailing)
                            }
                        }
                    }
                }
            }
        }

        if quota.stale {
            staleQuotaFootnote(
                updated: quota.updated,
                help: L("当前展示最近一次成功结果；登录态或网络恢复后会自动刷新。"))
        } else if let updated = quota.updated {
            HStack(spacing: 5) {
                Image(systemName: "clock")
                    .font(.system(size: Theme.fontSize(8.5)))
                Text(L("额度更新于 %@", Fmt.reset(updated)))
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

    func providerQuotaDetailValue(_ detail: ProviderQuotaDetail) -> String {
        // 采集器给的标签是中文原文（显示时才翻译），按原文认。
        if detail.label.contains("到期"), let epoch = Int(detail.value) { // l10n-ignore
            return Fmt.reset(epoch)
        }
        return L10n.data(detail.value)
    }

    @ViewBuilder
    func doubaoWorkBlock(_ r: DoubaoWorkRange) -> some View {
        let stat = store.usage?.doubaoWork
        let quota = stat?.quota.flatMap { $0.windows.isEmpty ? nil : $0 }
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("Doubao Work", tint: Theme.doubaoWork, toolID: r.sessions > 0 ? "doubaowork" : nil)
            // 额度（登录提示、额度包、5h / 周剩余、连接按钮）不进单张卡片图，会话数留着。
            if let login = stat?.quota, login.status == "login_required",
               login.balance?.available != nil || !login.windows.isEmpty {
                doubaoLoginNotice(updated: login.updated).cardShareExcluded()
                doubaoSessionsRow(r)
                Text(L("Tokei 里单独保存的豆包官网登录已失效，和豆包 App 本身的登录无关。"))
                    .font(.system(size: Theme.fontSize(8.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .cardShareExcluded()
            } else if let package = stat?.quota, package.packageOnly, let balance = package.balance {
                doubaoPackages(balance, fresh: package.isFresh(), updated: package.updated).cardShareExcluded()
                doubaoSessionsRow(r)
                Group {
                if package.isFresh() {
                    Text(L("读自豆包官网「订阅与额度管理」 · 更新于 %@", Fmt.localTime(package.updated ?? 0)))
                        .font(.system(size: Theme.fontSize(8.5)))
                        .foregroundStyle(Theme.tTertiary)
                } else {
                    HStack {
                        Text(L("上次读取的额度，等待刷新"))
                            .font(.system(size: Theme.fontSize(8.5)))
                            .foregroundStyle(Theme.tTertiary)
                        Spacer()
                        doubaoConnectButton(L("重新连接"))
                    }
                }
                }
                .cardShareExcluded()
            } else if let quota {
                let fresh = quota.isFresh()
                let rows = quota.windows.sorted { $0.window_type < $1.window_type }
                Group {
                ForEach(Array(rows.enumerated()), id: \.element.window_type) { tier, window in
                    // 多窗口按工具色深浅区分（WindowTier），和表盘、额度条同一规则。
                    let tint = Theme.doubaoWork.opacity(WindowTier.opacity(tier))
                    if window.less_than_one_percent && !window.hasReset() {
                        HStack {
                            Text(window.window_type == 1 ? L("5h 剩余") : L("周 剩余")).foregroundStyle(Theme.tPrimary)
                            Spacer()
                            Text(L("已用 <1%")).foregroundStyle(Theme.tSecondary)
                            if let reset = window.reset {
                                Text("· \(Fmt.reset(reset))").foregroundStyle(Theme.tTertiary)
                            }
                        }
                        .font(.system(size: Theme.fontSize(11.5)))
                        .opacity(fresh ? 1 : 0.65)
                    } else {
                        quotaRow(title: window.window_type == 1 ? L("5h 剩余") : L("周 剩余"), pct: window.remaining,
                                 reset: window.reset, tint: tint,
                                 stale: !fresh || window.hasReset())
                    }
                }
                }
                .cardShareExcluded()
                doubaoSessionsRow(r)
                if !fresh {
                    HStack {
                        Text(L("上次读取的额度，等待刷新"))
                            .font(.system(size: Theme.fontSize(8.5)))
                            .foregroundStyle(Theme.tTertiary)
                        Spacer()
                        doubaoConnectButton(L("重新连接"))
                    }
                    .cardShareExcluded()
                }
            } else {
                CostHeadline(value: Fmt.human(r.sessions),
                             caption: DoubaoWorkStat.activityLabel(for: sel), tint: Theme.doubaoWork)
                Text(stat?.displaySourceCaption ?? DoubaoWorkStat.sourceCaption)
                    .font(.system(size: Theme.fontSize(8.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if let status = stat?.quota?.status, status != "connected" {
                    Text(MenuBarDynamic.doubaoQuotaNote(stat?.quota))
                        .font(.system(size: Theme.fontSize(8.5)))
                        .foregroundStyle(Theme.staleAmber)
                        .fixedSize(horizontal: false, vertical: true)
                        .cardShareExcluded()
                }
                doubaoConnectButton(stat?.quota == nil ? L("连接豆包账号查看额度") : L("重新连接"), icon: true)
                    .cardShareExcluded()
            }
        }
    }

    /// 今日新建会话（豆包卡里各种状态共用的一行）。
    func doubaoSessionsRow(_ r: DoubaoWorkRange) -> some View {
        HStack {
            Text(DoubaoWorkStat.activityLabel(for: sel))
            Spacer()
            Text(Fmt.human(r.sessions)).font(.num(Theme.fontSize(10.5)))
        }
        .font(.system(size: Theme.fontSize(10)))
        .foregroundStyle(Theme.tSecondary)
    }

    /// 登录过期：橙色提示条 + 重新登录。保留「额度停在哪天」，不冒充当前额度。
    func doubaoLoginNotice(updated: Int?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: Theme.fontSize(13)))
                .foregroundStyle(Theme.staleAmber)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("豆包登录已过期"))
                    .font(.system(size: Theme.fontSize(11.5), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                if let updated {
                    Text(L("额度停在 %@ 的读数", Fmt.reset(updated)))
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
    func doubaoPackages(_ balance: DoubaoWorkQuotaBalance, fresh: Bool, updated: Int?) -> some View {
        let shown = Array(balance.itemsByExpiry.prefix(2))
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(balance.available.map { Fmt.grouped(Int($0.rounded())) } ?? "—")
                    .font(.num(Theme.fontSize(22), .semibold))
                    .foregroundStyle(fresh ? Theme.tPrimary : Theme.tSecondary)
                    .numberTransition(balance.available.map { Fmt.grouped(Int($0.rounded())) } ?? "—")
                Text(L("可用额度"))
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tSecondary)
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
                        .font(.system(size: Theme.fontSize(11.5)))
                        .foregroundStyle(Theme.tPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if let remaining = item.remaining {
                        Text(L("剩 %@", Fmt.grouped(Int(remaining.rounded()))))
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
                        .font(.system(size: Theme.fontSize(11.5)))
                        .foregroundStyle(Theme.tPrimary)
                    Spacer()
                    Text(L("剩 %@", Fmt.grouped(Int(rest.rounded()))))
                        .font(.num(Theme.fontSize(10), .semibold))
                        .foregroundStyle(fresh ? Theme.doubaoWork.opacity(0.75) : Theme.tSecondary)
                }
                .padding(.top, 11)
            }
        }
    }

    /// 「/ 7,200 · 12-24 11:40 到期」：总量和到期（或重置）时间。
    func doubaoPackageCaption(_ item: DoubaoWorkQuotaBalance.Item) -> String {
        var parts: [String] = []
        if let total = item.total { parts.append("/ " + Fmt.grouped(Int(total.rounded()))) }
        if let end = item.end {
            parts.append(item.time_type == 1 ? L("%@ 重置", Fmt.reset(end)) : L("%@ 到期", Fmt.reset(end)))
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
        _ stat: GrokBotStat,
        _ r: QoderRange,
        _ usage: TokenUsageRange,
        displayedRange: RangeKey
    ) -> some View {
        let hasActivity = r.sessions > 0 || r.calls > 0 || r.turns > 0
        let hasSelectedUsage = usage.totalTokens > 0 || usage.requests > 0
        let usageStatus = stat.quota.usage_fetch?.status
        let quotaUpdated = stat.quota.available && !stat.quota.stale && stat.quota.source == "grok-bot-api"
        let recentUsage: TokenUsageRange? = {
            guard displayedRange == .today, !hasSelectedUsage, usageStatus != "complete",
                  let fetch = stat.quota.usage_fetch, fetch.latest_day != nil,
                  let latest = fetch.latest_usage, latest.totalTokens > 0 else { return nil }
            return latest
        }()
        let hasUsage = hasSelectedUsage || recentUsage != nil
        let periodLabel = recentUsage == nil ? displayedRange.label : stat.quota.usage_fetch?.latest_day
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("Grok Bot", tint: Theme.grokBot,
                     sessions: r.sessions > 0 ? r.sessions : usage.sessions,
                     toolID: (hasActivity || hasUsage) ? "grok-bot" : nil,
                     range: displayedRange)
            if hasUsage {
                if displayedRange != sel {
                    Text(L("%@暂无活动，显示%@最近记录", sel.label, displayedRange.label))
                        .font(.system(size: Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                }
                providerTokenUsageContent(
                    recentUsage ?? usage,
                    modelsOpen: modelListOpen("grok-bot"),
                    tint: Theme.grokBot,
                    periodLabel: periodLabel
                )
                if recentUsage != nil {
                    Text(L("今日 Token 明细待更新"))
                        .font(.system(size: Theme.fontSize(8.5)))
                        .foregroundStyle(Theme.tTertiary)
                } else if usageStatus == "unavailable" {
                    Text(L("官方用量暂未更新 · 显示已保存的记录"))
                        .font(.system(size: Theme.fontSize(8.5)))
                        .foregroundStyle(Theme.tTertiary)
                } else if !stat.quota.stale && usageStatus == "partial" {
                    Text(L("本次官方用量明细可能不全"))
                        .font(.system(size: Theme.fontSize(8.5)))
                        .foregroundStyle(Theme.tTertiary)
                }
                if hasActivity {
                    Text(recentUsage == nil
                         ? L("本地记录 · %@ 条消息 · %@ 次响应", r.turns, r.calls)
                         : L("今日本地记录 · %@ 条消息 · %@ 次响应", r.turns, r.calls))
                        .font(.system(size: Theme.fontSize(8.5)))
                        .foregroundStyle(Theme.tTertiary)
                }
            } else if hasActivity {
                if displayedRange != sel {
                    Text(L("%@暂无活动，显示%@最近记录", sel.label, displayedRange.label))
                        .font(.system(size: Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                }
                CostHeadline(
                    value: Fmt.human(r.calls > 0 ? r.calls : r.turns),
                    caption: L("%@ 响应", displayedRange.label),
                    tint: Theme.grokBot
                )
                metricGrid({
                    var items: [Metric] = [
                        .init("bubble.left", L("你的消息"), Fmt.human(r.turns)),
                        .init("sparkles", L("响应"), Fmt.human(r.calls)),
                    ]
                    if r.tools > 0 {
                        items.append(.init("wrench.and.screwdriver", L("工具调用"), Fmt.human(r.tools)))
                    }
                    if r.duration > 0 {
                        items.append(.init("clock", L("活跃"), Fmt.duration(r.duration * 1000)))
                    }
                    return items
                }(), tint: Theme.grokBot)
            } else if !stat.quota.available {
                emptyHint
            }
            if !hasUsage && (hasActivity || quotaUpdated) {
                Text(grokBotActivityCaption(stat.quota))
                    .font(.system(size: Theme.fontSize(8.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
            Group {
            if stat.quota.available {
                if hasActivity || hasUsage { thinDivider }
                providerQuotaContent(stat.quota, tint: Theme.grokBot, expiresAtReset: true)
            } else if grokBotQuotaEnabled {
                Text(GrokBotHelperManager.isBackgroundAccessBlocked
                     ? L("为避免系统授权弹窗，已暂停后台查询；历史统计保留")
                     : L("官方数据暂时不可用，Tokei 将自动重试"))
                    .font(.system(size: Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
            }
            resetAnnouncements(.grokBot)
            }
            .cardShareExcluded()
        }
    }

    func grokBotActivityCaption(_ quota: ProviderQuotaStat) -> String {
        if !quota.available && !grokBotQuotaEnabled {
            return L("本地活动 · 授权后显示官方 Token、模型和成本")
        }
        if quota.available && !quota.stale && quota.source == "grok-bot-api" {
            return quota.usage_fetch?.status == "complete"
                ? L("额度已更新 · 该时段暂无官方用量记录")
                : quota.usage_fetch?.latest_day.map { L("最近一笔 Token 明细 · %@", $0) }
                    ?? L("额度已更新 · 该时段用量明细暂不可用")
        }
        return L("本地活动 · 该时段用量明细暂不可用")
    }

    // MARK: - Grok 卡片
    @ViewBuilder
    func grokBlock(_ g: GrokStat, _ r: GrokRange) -> some View {
        let hasUsage = r.sessions > 0 || r.usage_calls > 0
        let periodEnded = SubscriptionQuotaPresentation.hasResetSinceReading(
            stale: true, reset: g.reset)
        let stale = g.stale == true || periodEnded
        // 旧版采集器在周期过期后会抹掉 reset 并把用量清零。
        let used = stale && g.reset == nil && g.pct == 0 ? nil : g.pct
        let quotaState = SubscriptionQuotaState.resolve([(value: used, stale: stale)])
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("Grok", tint: Theme.grok, sessions: r.sessions, toolID: hasUsage ? "grok" : nil)
            if hasUsage {
                CostHeadline(value: Fmt.human(r.tokens),
                             caption: r.usage_available ? L("%@ 真实用量", sel.label) : L("%@ 上下文快照", sel.label),
                             tint: Theme.grok)
                let grokMetrics: [Metric] = {
                    var items: [Metric] = []
                    if r.usage_available {
                        if r.cost > 0 {
                            items.append(.init("dollarsign.circle", L("≈成本"), nativeMoney(r.cost)))
                        }
                        items.append(.init("arrow.down", L("输入"), Fmt.human(r.in)))
                        items.append(.init("bolt.fill", L("缓存读"), Fmt.human(r.cr)))
                        if r.cw > 0 {
                            items.append(.init("square.stack", L("缓存写"), Fmt.human(r.cw)))
                        }
                        items.append(.init("arrow.up", L("输出"), Fmt.human(r.out)))
                        if r.reason > 0 { items.append(.init("brain", L("推理"), Fmt.human(r.reason))) }
                        items.append(.init("waveform", L("调用"), "\(r.usage_calls)"))
                    }
                    items.append(contentsOf: [
                        .init("arrow.triangle.2.circlepath", L("轮次"), "\(r.turns ?? 0)"),
                        .init("wrench.and.screwdriver", L("工具"), "\(r.tools ?? 0)"),
                    ])
                    if let duration = r.duration, duration > 0 {
                        items.append(.init("clock", L("耗时"), Fmt.duration(duration * 1000)))
                    }
                    if let ctx = r.ctx, ctx > 0 {
                        items.append(.init("chart.bar.fill", L("窗口"), String(format: "%.0f%%", ctx)))
                    }
                    if let ttft = r.ttft, ttft > 0 {
                        items.append(.init("timer", L("首字"), String(format: "%.1fs", Double(ttft) / 1000)))
                    }
                    if let response = r.response, response > 0 {
                        items.append(.init("speedometer", L("响应"), String(format: "%.1fs", Double(response) / 1000)))
                    }
                    // 首字时间 Grok 自己已有统计，这里只补输出速度
                    let estimated = r.perf?.estimated ?? 0
                    let speedHelp = estimated > 0
                        ? L("%@ 次调用按客户端思考和输出阶段估算，计入推理 Token，扣除首字等待和工具执行时间。", estimated)
                        : nil
                    items += perfMetrics(r.perf, includeTTFT: false, speedHelp: speedHelp)
                    if (r.errors ?? 0) > 0 {
                        items.append(.init("exclamationmark.triangle", L("错误"), "\(r.errors ?? 0)"))
                    }
                    if (r.cancellations ?? 0) > 0 {
                        items.append(.init("xmark.circle", L("取消"), "\(r.cancellations ?? 0)"))
                    }
                    return items
                }()
                metricGrid([], hit: r.usage_available ? r.hit : 0,
                           extra: grokMetrics, tint: Theme.grok)
                if r.usage_available && !r.models.isEmpty {
                    tokenModelDisclosure(r.models, open: modelListOpen("grok"), tint: Theme.grok, perf: r.perf)
                } else if let model = g.model, !model.isEmpty {
                    modelBadge(model, tint: Theme.grok)
                }
                Text(r.usage_available
                     ? (r.cost > 0
                        ? L("来自 Grok Build 本地推理日志；成本按 API 价估算，订阅实付不按此。")
                        : L("来自 Grok Build 本地推理日志；当前模型未匹配到公开价格。"))
                     : L("旧版日志未保存真实用量，当前仅展示上下文与执行指标。"))
                    .font(.system(size: Theme.fontSize(8.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if quotaState != .unavailable {
                usageEmptyHint(recent: recentUsageHint { key in
                    let range = g.ranges.get(key)
                    return range.in + range.out + range.cr + range.cw + range.reason
                })
            }

            Group {
            if let pct = used {
                thinDivider
                let title = (g.window == "month") ? L("月 剩余") : L("周 剩余")
                // 总剩余：同一周额度池。分产品 usagePercent 是该产品在池内的占用占比，不是独立额度剩余。
                quotaRow(title: title, pct: 100 - pct, reset: g.reset,
                         tint: Theme.grok, stale: stale, dimWhenStale: false)
                if !periodEnded { cycleSpendRow("grok", reset: g.reset) }
                // 周期结束后，分产品占比说的是上一个周期，不再列出
                ForEach(periodEnded ? [] : g.products.filter { $0.pct != nil }) { product in
                    if let used = product.pct {
                        grokProductShareRow(
                            name: Self.grokProductLabel(product.name),
                            usedPct: used,
                            tint: Theme.grok,
                            help: Self.grokProductHelp(product.name)
                        )
                    }
                }
                if let plan = g.plan, !plan.isEmpty {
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
                if g.auth_expired == true { grokAuthExpiredNotice(g) }
            } else if g.auth_expired == true {
                if hasUsage { thinDivider }
                grokAuthExpiredNotice(g)
            } else if hasUsage || g.pct != nil {
                thinDivider
                quotaStateNotice(
                    title: L("暂未读取到额度数据"),
                    detail: L("用量统计不受影响；检测到订阅周期后会自动展示。"),
                    source: grokQuotaSourceLabel(g.source),
                    updated: g.q_updated,
                    tint: Theme.grok
                )
            }
            }
            .cardShareExcluded()
        }
    }

    /// 实时开关开着但登录过期时，明说现在看的是本地值，以及怎么恢复。
    func grokAuthExpiredNotice(_ g: GrokStat) -> some View {
        quotaStateNotice(
            title: L("Grok 登录已过期"),
            detail: L("实时额度暂停查询，先显示本地日志里的额度。运行一次 grok 续期后自动恢复。"),
            source: grokQuotaSourceLabel(g.source),
            updated: g.q_updated,
            tint: Theme.grok,
            warning: true
        )
    }

    func grokQuotaStatus(_ stat: GrokStat) -> some View {
        let sourceLabel = grokQuotaSourceLabel(stat.source)
        let updated = stat.q_updated.map { Fmt.reset($0) } ?? L("更新时间未知")
        return HStack(spacing: 5) {
            Image(systemName: "clock")
                .font(.system(size: Theme.fontSize(9)))
            Text(L("额度来源 %@ · %@", sourceLabel, updated))
                .font(.num(Theme.fontSize(9.5)))
            Spacer()
        }
        .foregroundStyle(Theme.tTertiary)
        .help(stat.source == "live"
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
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                Spacer(minLength: 6)
                Text(L("占用 %@%%", String(format: "%.0f", usedPct)))
                    .font(.num(Theme.fontSize(12), .semibold))
                    .foregroundStyle(Theme.tPrimary)
            }
            MiniBar(value: max(0, min(100, 100 - usedPct)), tint: tint.opacity(0.75))
        }
        .help(help)
    }

    // MARK: - 千问办公额度卡片
    @ViewBuilder
    func qwenWorkBlock(_ quota: QwenWorkQuota) -> some View {
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHeadPlain(L("千问办公"), tint: Theme.qwenwork)

            if quota.available || quota.remaining != nil || !quota.segments.isEmpty || quota.shared != nil {
                if quota.exceeded {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text(L("官方额度状态：已用尽"))
                    }
                    .font(.system(size: Theme.fontSize(10), weight: .semibold))
                    .foregroundStyle(Color.red.opacity(0.92))
                }

                if let remaining = quota.remaining {
                    CostHeadline(
                        value: Fmt.credits(remaining),
                        caption: quota.is_team ? L("团队账号个人可用积分") : L("个人可用积分"),
                        tint: Theme.qwenwork
                    )
                }

                // 有明确比例时才画进度条。部分千问办公套餐只返回绝对积分余额。
                if let remainingPct = quota.remaining_pct {
                    quotaRow(
                        title: L("综合剩余比例"),
                        pct: max(0, min(100, remainingPct)),
                        reset: nil,
                        tint: Theme.qwenwork,
                        stale: quota.stale
                    )
                }

                if let expiresAt = quota.expires_at {
                    qwenWorkDateRow(L("额度有效期"), epoch: expiresAt)
                }
                if let planExpiration = quota.plan_expiration,
                   planExpiration != quota.expires_at {
                    qwenWorkDateRow(L("套餐有效期"), epoch: planExpiration)
                }

                if !quota.segments.isEmpty {
                    thinDivider
                    Text(L("个人积分明细"))
                        .font(.system(size: Theme.fontSize(10), weight: .semibold))
                        .foregroundStyle(Theme.tSecondary)
                    ForEach(Array(quota.segments.enumerated()), id: \.offset) { item in
                        qwenWorkSegmentRow(item.element)
                    }
                }

                if let shared = quota.shared {
                    thinDivider
                    qwenWorkSharedBlock(shared)
                }

                qwenWorkQuotaStatus(quota)
            } else if qwenWorkQuotaEnabled {
                Text(L("未读取到额度。请确认千问办公已登录并保持运行。"))
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                settingsLinkHint(L("开启千问办公的额度查询后显示。"), row: "ai-qwenwork")
            }
        }
    }

    func qwenWorkSegmentRow(_ segment: QwenWorkQuotaSegment) -> some View {
        let remainingPct = ((segment.total ?? 0) > 0)
            ? segment.percentage_used.map { max(0, min(100, 100 - $0)) }
            : nil
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(Self.qwenWorkSegmentLabel(segment))
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let remaining = segment.remaining {
                    Text(L("剩余 %@ %@", Fmt.credits(remaining), Self.qwenWorkUnitLabel(segment.unit)))
                        .font(.num(Theme.fontSize(11), .semibold))
                        .foregroundStyle(Theme.tPrimary)
                }
            }

            if let total = segment.total, total > 0 {
                let used = segment.used.map(Fmt.credits) ?? "?"
                Text(L("已用 %@ / 总量 %@", used, Fmt.credits(total)))
                    .font(.num(Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
            }

            if let remainingPct {
                HStack(spacing: 6) {
                    MiniBar(value: remainingPct, tint: remainingPct <= 15 ? .red : Theme.qwenwork)
                    Text(String(format: "%.0f%%", remainingPct))
                        .font(.num(Theme.fontSize(9.5), .semibold))
                        .foregroundStyle(remainingPct <= 15 ? Color.red : Theme.tSecondary)
                }
            }

            if let renewsAt = segment.renews_at {
                qwenWorkDateRow(L("续期"), epoch: renewsAt)
            } else if let expiresAt = segment.expires_at {
                qwenWorkDateRow(L("到期"), epoch: expiresAt)
            }
        }
        .padding(.vertical, 1)
    }

    func qwenWorkSharedBlock(_ shared: QwenWorkSharedQuota) -> some View {
        let remainingPct = ((shared.total ?? 0) > 0)
            ? shared.percentage_used.map { max(0, min(100, 100 - $0)) }
            : nil
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L("团队共享资源包"))
                    .font(.system(size: Theme.fontSize(10), weight: .semibold))
                    .foregroundStyle(Theme.tSecondary)
                Spacer(minLength: 6)
                if let remaining = shared.remaining {
                    Text(L("剩余 %@ %@", Fmt.credits(remaining), Self.qwenWorkUnitLabel(shared.unit)))
                        .font(.num(Theme.fontSize(11), .semibold))
                        .foregroundStyle(Theme.tPrimary)
                }
            }
            Text(L("共享包独立展示，不计入上方个人积分"))
                .font(.system(size: Theme.fontSize(8.5)))
                .foregroundStyle(Theme.tTertiary)
            if let total = shared.total, total > 0 {
                let used = shared.used.map(Fmt.credits) ?? "?"
                Text(L("已用 %@ / 总量 %@", used, Fmt.credits(total)))
                    .font(.num(Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
            }
            if let remainingPct {
                HStack(spacing: 6) {
                    MiniBar(value: remainingPct, tint: remainingPct <= 15 ? .red : Theme.qwenwork)
                    Text(String(format: "%.0f%%", remainingPct))
                        .font(.num(Theme.fontSize(9.5), .semibold))
                        .foregroundStyle(remainingPct <= 15 ? Color.red : Theme.tSecondary)
                }
            }
            if let expiresAt = shared.expires_at {
                qwenWorkDateRow(L("共享包到期"), epoch: expiresAt)
            }
        }
    }

    func qwenWorkDateRow(_ label: String, epoch: Int) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "calendar")
                .font(.system(size: Theme.fontSize(8.5)))
            Text("\(label) · \(Fmt.reset(epoch))")
                .font(.num(Theme.fontSize(9.5)))
            Spacer()
        }
        .foregroundStyle(Theme.tTertiary)
    }

    func qwenWorkQuotaStatus(_ quota: QwenWorkQuota) -> some View {
        let sourceLabel: String
        switch quota.source {
        case "mcp", "local_mcp": sourceLabel = L("本机 QwenWork 接口")
        case "cache": sourceLabel = L("本地缓存")
        default: sourceLabel = L("额度数据")
        }
        let updated = quota.updated.map { Fmt.reset($0) } ?? L("更新时间未知")
        return HStack(spacing: 5) {
            Image(systemName: quota.stale ? "exclamationmark.triangle.fill" : "clock")
                .font(.system(size: Theme.fontSize(9)))
            Text("\(quota.stale ? L("缓存可能已过期") : sourceLabel) · \(updated)")
                .font(.num(Theme.fontSize(9.5)))
            Spacer()
        }
        .foregroundStyle(quota.stale ? Color.orange.opacity(0.88) : Theme.tTertiary)
        .help(L("Tokei 仅通过千问办公桌面端的本机 QwenWork 接口读取额度，不读取或保存登录凭据。"))
    }

    static func qwenWorkSegmentLabel(_ segment: QwenWorkQuotaSegment) -> String {
        let key = segment.id.isEmpty ? segment.kind : segment.id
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
    func qoderIdeBlock(_ q: QoderIdeStat, _ r: QoderIdeRange) -> some View {
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHeadPlain("Qoder Desktop", tint: Theme.qoder, toolID: "qoder")
            let total = r.in + r.cached + r.out
            if r.calls > 0 || total > 0 {
                if total > 0 {
                    CostHeadline(value: Fmt.human(total), caption: L("%@ 总量", sel.label), tint: Theme.qoder)
                }
                metricGrid({
                    var items: [Metric] = [
                        .init("terminal", L("模型调用"), "\(r.calls)"),
                        .init("person.2", L("会话"), "\(r.sessions)"),
                    ]
                    if r.sub_agents > 0 {
                        items.append(.init("point.3.connected.trianglepath.dotted", L("子 Agent"), "\(r.sub_agents)"))
                    }
                    if r.messages > 0 {
                        items.append(.init("bubble.left.and.bubble.right", L("消息数"), Fmt.human(r.messages)))
                    }
                    if r.ctx > 0 {
                        items.append(.init("chart.bar.fill", L("缓存命中"), String(format: "%.0f%%", r.ctx)))
                    }
                    if r.duration > 0 {
                        items.append(.init("clock", L("耗时"), Fmt.duration(r.duration * 1000)))
                    }
                    if r.in > 0 {
                        items.append(.init("arrow.down", L("输入"), Fmt.human(r.in)))
                    }
                    if r.out > 0 {
                        items.append(.init("arrow.up", L("输出"), Fmt.human(r.out)))
                    }
                    if r.cached > 0 {
                        items.append(.init("bolt.fill", L("缓存读"), Fmt.human(r.cached)))
                    }
                    return items
                }(), tint: Theme.qoder)
                if let model = q.model, !model.isEmpty {
                    modelBadge(model, tint: Theme.qoder)
                }
            } else {
                emptyHint
            }
        }
    }

    // MARK: - QoderWork 卡片
    @ViewBuilder
    func qoderworkBlock(_ q: QoderStat, _ r: QoderRange) -> some View {
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHeadPlain("QoderWork", tint: Theme.qoderwork, toolID: "qoderwork")
            if r.calls > 0 || r.totalTokens > 0 {
                if r.totalTokens > 0 {
                    CostHeadline(value: Fmt.human(r.totalTokens), caption: L("%@ 总量", sel.label), tint: Theme.qoderwork)
                }
                metricGrid({
                    var items: [Metric] = [
                        .init("terminal", L("任务"), "\(r.calls)"),
                        .init("person.2", L("会话"), "\(r.sessions)"),
                        .init("clock", L("耗时"), Fmt.duration(r.duration)),
                    ]
                    if r.in > 0 { items.append(.init("arrow.down", L("输入"), Fmt.human(r.in))) }
                    if r.out > 0 { items.append(.init("arrow.up", L("输出"), Fmt.human(r.out))) }
                    if r.sub_agents > 0 {
                        items.append(.init("point.3.connected.trianglepath.dotted", L("子 Agent"), "\(r.sub_agents)"))
                    }
                    if r.turns > 0 {
                        items.append(.init("bubble.left.and.bubble.right", L("模型调用"), Fmt.human(r.turns)))
                    }
                    if r.ctx > 0 {
                        items.append(.init("chart.bar.fill", L("平均深度"), String(format: "%.0f%%", r.ctx)))
                    }
                    return items
                }(), tint: Theme.qoderwork)
                if let model = q.model, !model.isEmpty {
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
    func qodercliBlock(_ q: QoderStat, _ r: QoderRange, name: String, toolID: String,
                       tint: Color, modelsOpen: Binding<Bool>) -> some View {
        let exactTokens = r.usage_available && r.totalTokens > 0
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHeadPlain(name, tint: tint, toolID: toolID)
            if r.calls > 0 || r.totalTokens > 0 {
                if exactTokens {
                    CostHeadline(value: Fmt.human(r.totalTokens), caption: L("%@ 总量", sel.label), tint: tint)
                } else if r.credits > 0 {
                    // 内置路由不把 token 落盘（usage 全是 0），这时 Credits 是唯一的计量
                    CostHeadline(value: Fmt.credits(r.credits), caption: L("%@ Credits", sel.label), tint: tint)
                }
                metricGrid(exactTokens && r.credits > 0 ? [
                    .init("circle.hexagongrid.fill", "Credits", Fmt.credits(r.credits)),
                ] : [], hit: r.hit, extra: {
                    var items: [Metric] = [
                        .init("terminal", L("模型调用"), "\(r.calls)"),
                        .init("person.2", L("会话"), "\(r.sessions)"),
                        .init("bubble.left.and.bubble.right", L("消息数"), Fmt.human(r.turns)),
                        .init("clock", L("活跃"), Fmt.duration(r.duration)),
                    ]
                    if r.usage_available {
                        items.append(.init("arrow.down", L("输入"), Fmt.human(r.in)))
                        items.append(.init("arrow.up", L("输出"), Fmt.human(r.out)))
                        if r.cr > 0 { items.append(.init("bolt.fill", L("缓存读"), Fmt.human(r.cr))) }
                        if r.cw > 0 { items.append(.init("square.stack.3d.up.fill", L("缓存写"), Fmt.human(r.cw))) }
                    }
                    if r.tools > 0 {
                        items.append(.init("wrench.and.screwdriver", L("工具调用"), Fmt.human(r.tools)))
                    }
                    if r.sub_agents > 0 {
                        items.append(.init("point.3.connected.trianglepath.dotted", L("子 Agent"), "\(r.sub_agents)"))
                    }
                    return items + perfMetrics(r.perf)
                }(), tint: tint)
                if !r.models.isEmpty {
                    tokenModelDisclosure(r.models, open: modelsOpen, tint: tint, perf: r.perf)
                } else if let model = q.model, !model.isEmpty {
                    modelBadge(model, tint: tint)
                }
            } else {
                emptyHint
            }
        }
    }

    // MARK: - Hermes 卡片
    @ViewBuilder
    func hermesBlock(_ r: HermesRange, modelsOpen: Binding<Bool>) -> some View {
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("Hermes", tint: Theme.hermes, sessions: r.sessions, toolID: "hermes")
            if r.sessions > 0 {
                CostHeadline(value: Fmt.human(r.in + r.out + r.cr + r.cw + r.reason), caption: L("%@ 总量", sel.label), tint: Theme.hermes, cost: nativeMoney(r.cost))
                metricGrid([],
                    hit: r.hit, extra: {
                    var items: [Metric] = [
                        .init("arrow.down", L("输入"), Fmt.human(r.in)),
                        .init("arrow.up", L("输出"), Fmt.human(r.out)),
                        .init("bolt.fill", L("缓存读"), Fmt.human(r.cr)),
                    ]
                    if r.reason > 0 { items.append(.init("brain", L("推理"), Fmt.human(r.reason))) }
                    return items + perfMetrics(r.perf)
                }(), tint: Theme.hermes)
                if !r.models.isEmpty {
                    tokenModelDisclosure(r.models, open: modelsOpen, tint: Theme.hermes, perf: r.perf)
                }
            } else {
                emptyHint
            }
        }
    }

    // MARK: - OpenClaw 卡片
    @ViewBuilder
    func openclawBlock(_ r: OpenClawRange, modelsOpen: Binding<Bool>) -> some View {
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("OpenClaw", tint: Theme.openclaw, sessions: r.sessions, toolID: "openclaw")
            if r.in + r.out + r.cr + r.cw + r.reason > 0 {
                CostHeadline(value: Fmt.human(r.in + r.out + r.cr + r.cw), caption: L("%@ 总量", sel.label), tint: Theme.openclaw, cost: nativeMoney(r.cost))
                metricGrid([],
                    hit: r.hit, extra: {
                    var items: [Metric] = [
                        .init("arrow.down", L("输入"), Fmt.human(r.in)),
                        .init("arrow.up", L("输出"), Fmt.human(r.out)),
                        .init("bolt.fill", L("缓存读"), Fmt.human(r.cr)),
                    ]
                    if r.reason > 0 { items.append(.init("brain", L("推理"), Fmt.human(r.reason))) }
                    if r.tasks > 0 { items.append(.init("checklist", L("任务"), "\(r.tasks)")) }
                    return items + perfMetrics(r.perf)
                }(), tint: Theme.openclaw)
                if !r.models.isEmpty {
                    tokenModelDisclosure(r.models, open: modelsOpen, tint: Theme.openclaw,
                                         reasonIncludedInOutput: true, perf: r.perf)
                }
            } else if r.tasks > 0 {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("任务")).font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
                        Text("\(r.tasks)")
                            .font(.system(size: Theme.fontSize(16), weight: .bold, design: .rounded))
                            .foregroundStyle(Theme.tPrimary)
                    }
                    if r.completed > 0 {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("完成")).font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
                            Text("\(r.completed)")
                                .font(.system(size: Theme.fontSize(16), weight: .bold, design: .rounded))
                                .foregroundStyle(.green)
                        }
                    }
                    if r.failed > 0 {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("失败")).font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
                            Text("\(r.failed)")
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
    func copilotOutputBlock(_ r: TokenUsageRange) -> some View {
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead("GitHub Copilot", tint: Theme.copilot, sessions: r.sessions, toolID: "copilot")
            if r.sessions > 0 || r.out + r.reason > 0 || r.credits > 0 {
                CostHeadline(value: Fmt.human(r.out + r.reason), caption: "\(sel.label) · \(L("仅输出"))", tint: Theme.copilot)
                let premium: [Metric] = r.credits > 0
                    ? [.init("circle.hexagongrid.fill", "Premium Requests", Fmt.credits(r.credits))] : []
                metricGrid([], hit: 0, extra: premium + [
                    .init("arrow.up", L("输出"), Fmt.human(r.out)),
                    .init("brain", L("推理"), Fmt.human(r.reason))
                ], tint: Theme.copilot)
                ForEach(r.models) { model in
                    Text("\(L10n.data(model.name)) · \(L("仅输出")): \(Fmt.human(model.out + model.reason)) (\(L("输出")) \(Fmt.human(model.out)) · \(L("推理")) \(Fmt.human(model.reason)))")
                        .font(.system(size: Theme.fontSize(10)))
                        .foregroundStyle(Theme.tSecondary)
                }
            } else { emptyHint }
        }
    }

    func tokenUsageBlock(title: String, _ r: TokenUsageRange, tint: Color,
                         modelsOpen: Binding<Bool>, inclusiveIO: Bool = false,
                         showsCost: Bool = true, showsCredits: Bool = false,
                         reasonIncludedInOutput: Bool = false,
                         toolID: String? = nil) -> some View {
        RevealVStack(alignment: .leading, spacing: 11) {
            cardHead(title, tint: tint, sessions: r.sessions, toolID: toolID)
            if r.sessions > 0 {
                let total = r.in + r.out + r.cr + r.cw + (reasonIncludedInOutput ? 0 : r.reason)
                CostHeadline(value: Fmt.human(total), caption: L("%@ 总量", sel.label), tint: tint,
                             cost: showsCost ? estimatedCostLabel(r) : nil)
                let creditMetrics: [Metric] = showsCredits && r.credits > 0
                    ? [.init("circle.hexagongrid.fill", "Credits", Fmt.credits(r.credits))]
                    : []
                metricGrid([],
                    hit: r.hit, extra: creditMetrics + tokenUsageMetrics(r, inclusiveIO: inclusiveIO)
                        + perfMetrics(r.perf), tint: tint)
                if showsCost { unpricedModelsNote(r.models) }
                if !r.models.isEmpty {
                    tokenModelDisclosure(r.models, open: modelsOpen, tint: tint,
                                         reasonIncludedInOutput: reasonIncludedInOutput,
                                         inclusiveIO: inclusiveIO, perf: r.perf)
                }
            } else {
                emptyHint
            }
        }
    }

    /// 有 token、却既没有公开价也没有 Credits 的模型。这些不估美元（不按别的模型猜价）。
    func unpricedModels(_ models: [TokenModelStat]) -> [TokenModelStat] {
        models.filter {
            $0.in + $0.out + $0.cr + $0.cw + $0.reason > 0 && $0.cost == 0
                && ($0.cost_cny ?? 0) == 0 && $0.credits == 0
        }
    }

    /// 「≈成本」的值。用到的模型全都没有公开价时写「—」：$0.00 看着像算出来的结果。
    func estimatedCostLabel(_ r: TokenUsageRange) -> String {
        let used = r.models.filter { $0.in + $0.out + $0.cr + $0.cw + $0.reason > 0 }
        if r.cost == 0 && (r.cost_cny ?? 0) == 0 && !used.isEmpty
            && unpricedModels(used).count == used.count {
            return "—"
        }
        return nativeMoney(r.cost, r.cost_cny)
    }

    /// 写明哪些模型没算进「≈成本」，免得把部分成本当成全部花费。
    @ViewBuilder
    func unpricedModelsNote(_ models: [TokenModelStat]) -> some View {
        let unpriced = unpricedModels(models)
        if !unpriced.isEmpty {
            Text(L("≈成本未计入没有公开价的模型：%@",
                   unpriced.map { L10n.data($0.name) }.joined(separator: " · ")))
                .font(.system(size: Theme.fontSize(9)))
                .foregroundStyle(Theme.tTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    func tokenUsageMetrics(_ r: TokenUsageRange, inclusiveIO: Bool = false) -> [Metric] {
        if inclusiveIO {
            var items: [Metric] = [
                .init("arrow.down", L("输入"), Fmt.human(r.in + r.cr + r.cw)),
                .init("arrow.up", L("输出"), Fmt.human(r.out + r.reason)),
            ]
            if r.cr > 0 { items.append(.init("bolt.fill", L("其中缓存读"), Fmt.human(r.cr))) }
            if r.reason > 0 { items.append(.init("brain", L("其中推理"), Fmt.human(r.reason))) }
            if r.cw > 0 { items.append(.init("square.stack.3d.up.fill", L("其中缓存写"), Fmt.human(r.cw))) }
            return items
        }
        var items: [Metric] = [
            .init("arrow.down", L("输入"), Fmt.human(r.in)),
            .init("arrow.up", L("输出"), Fmt.human(r.out)),
            .init("bolt.fill", L("缓存读"), Fmt.human(r.cr)),
            .init("square.stack.3d.up.fill", L("缓存写"), Fmt.human(r.cw)),
        ]
        if r.reason > 0 { items.append(.init("brain", L("推理"), Fmt.human(r.reason))) }
        return items
    }

    /// 工具卡上「要去设置里配一下」的提示：灰字 + 「去设置」，点了直接跳到设置「AI 工具」里这个工具那一行并展开。
    @ViewBuilder
    func settingsLinkHint(_ text: String, row: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(text)
                .font(.system(size: Theme.fontSize(10)))
                .foregroundStyle(Theme.tTertiary)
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
            .font(.system(size: Theme.fontSize(10)))
            .foregroundStyle(Theme.tTertiary)
    }

    /// 空态措辞见 `UsageEmptyState`：刷新中 / 真的没有，两者必须能分辨。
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
        .font(.system(size: Theme.fontSize(10)))
        .foregroundStyle(Theme.tTertiary)
    }

    func recentUsageHint(_ tokens: (RangeKey) -> Int) -> String? {
        guard case .empty(let recent) = UsageEmptyState.resolve(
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
        let updatedLabel = updated.map { L("上次更新 %@", Fmt.reset($0)) } ?? L("尚无更新时间")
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
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.tSecondary)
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
    func perfMetrics(_ perf: PerfStat?, includeTTFT: Bool = true, speedHelp: String? = nil) -> [Metric] {
        guard let perf, perf.n > 0 else { return [] }
        let includesWait = (perf.en ?? 0) > 0
        var items: [Metric] = [.init("gauge.medium", includesWait ? L("输出速度（含等待）") : L("输出速度"),
                                     Fmt.tps(perf.tps, estimated: (perf.estimated ?? 0) > 0),
                                     help: includesWait
                                       ? L("输出 token 总数 ÷ 记录耗时；%@ 个请求中，%@ 个包含首字等待，无法还原纯生成速度", perf.n, perf.en ?? 0)
                                       : speedHelp ?? L("输出 token 总数 ÷ 生成总时长，来自 %@ 个请求；拿不到首字时间的请求按整个请求的耗时算", perf.n))]
        if includeTTFT, let ttft = perf.ttft {
            items.append(.init("timer", L("首字时间"), Fmt.seconds(ttft),
                               help: L("从发出请求到收到第一个 token 的时间，%@ 个请求的中位数", perf.tn ?? perf.n)))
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
        var perf: PerfModelStat? = nil
        var webSearches: Int = 0
        var webFetches: Int = 0
        var id: String { name }
        /// 成本走统一的金额写法（<$0.01）。
        var costLabel: String { nativeMoney(cost) }
    }

    func tokenModelTotal(_ m: TokenModelStat, reasonIncludedInOutput: Bool = false) -> Int {
        if let tokens = m.tokens, tokens > 0 { return tokens }
        return m.in + m.out + m.cr + m.cw + (reasonIncludedInOutput ? 0 : m.reason)
    }

    func tokenModelHit(_ m: TokenModelStat) -> Double {
        let denom = m.cr + m.cw + m.in
        return denom > 0 ? Double(m.cr) / Double(denom) * 100 : 0
    }

    func cardHead(_ title: String, tint: Color, sessions: Int = 0, toolID: String? = nil, range: RangeKey? = nil) -> some View {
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
    func cardHeadPlain(_ title: String, tint: Color, toolID: String? = nil, range: RangeKey? = nil) -> some View {
        CardHeadRow(title: title, tint: tint, sessions: 0,
                    copyButton: toolID.map { AnyView(cardCopyButton(toolID: $0, tint: tint, range: range)) })
            // 嵌在列表里时这一行只放相机按钮：复制成图时整行拿掉，连它占的间距一起收。
            .cardShareExcluded()
    }

    @ViewBuilder
    func cardCopyButton(toolID: String, tint: Color, range: RangeKey? = nil) -> some View {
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
                    MetricCell(icon: metric.icon, label: metric.label,
                               value: metric.value, tint: tint, help: metric.help)
                case .cacheHit(let value):
                    RingMetricCell(value: value, label: L("缓存命中"), tint: tint)
                }
            }
        }
    }

    var thinDivider: some View {
        Rectangle().fill(Theme.separator).frame(height: 0.5)
    }

    @ViewBuilder
    func tokenModelDisclosure(_ models: [TokenModelStat], open: Binding<Bool>, tint: Color,
                              reasonIncludedInOutput: Bool = false,
                              inclusiveIO: Bool = false,
                              periodLabel: String? = nil,
                              perf: PerfStat? = nil) -> some View {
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
                    .font(.system(size: Theme.fontSize(11), weight: .medium))
                    .foregroundStyle(Theme.tSecondary)
                DisclosureChevron(open: open.wrappedValue || Self.expandModelsForShot, size: 8)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        DisclosureReveal(open: open.wrappedValue || Self.expandModelsForShot) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("按模型 · %@", periodLabel ?? sel.label))
                    .font(.system(size: Theme.fontSize(11), weight: .semibold))
                    .foregroundStyle(Theme.tSecondary)
                ForEach(models) { m in
                    let total = tokenModelTotal(m, reasonIncludedInOutput: reasonIncludedInOutput)
                    let hit = tokenModelHit(m)
                    let hasBreakdown = m.in + m.out + m.cr + m.cw + m.reason > 0
                        || m.cost > 0 || m.credits > 0 || m.pin > 0 || m.pout > 0
                    let isExpanded = expandedModels.contains(m.id) || Self.expandModelsForShot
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
                                Text(L10n.data(m.name)).font(.system(size: Theme.fontSize(11.5))).foregroundStyle(Theme.tPrimary)
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .layoutPriority(1)
                                Spacer(minLength: 6)
                                HStack(spacing: 6) {
                                    if total > 0 {
                                        Text(Fmt.human(total))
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
                                    if m.cost > 0 || (m.cost_cny ?? 0) > 0 {
                                        moneyText(m.cost, m.cost_cny)
                                            .font(.num(Theme.fontSize(11.5), .semibold))
                                            .foregroundStyle(Theme.tPrimary)
                                    }
                                    if m.credits > 0 {
                                        Text("\(Fmt.credits(m.credits)) C")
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
                            modelDetailRow(tokIn: inclusiveIO ? m.in + m.cr + m.cw : m.in,
                                           tokOut: inclusiveIO ? m.out + m.reason : m.out,
                                           tokCR: m.cr, tokCW: m.cw,
                                           tokReason: m.reason,
                                           pin: m.pin, pout: m.pout, pcr: m.pcr, hit: hit, tint: tint,
                                           componentsAreSubtotals: inclusiveIO, priceRef: m.pref,
                                           perf: perf?.model(named: m.name))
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
                    .font(.system(size: Theme.fontSize(11), weight: .medium))
                    .foregroundStyle(Theme.tSecondary)
                DisclosureChevron(open: open.wrappedValue || Self.expandModelsForShot, size: 8)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        DisclosureReveal(open: open.wrappedValue || Self.expandModelsForShot) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("按模型 · %@", periodLabel ?? sel.label))
                    .font(.system(size: Theme.fontSize(11), weight: .semibold))
                    .foregroundStyle(Theme.tSecondary)
                ForEach(models) { m in
                    let isExpanded = expandedModels.contains(m.id) || Self.expandModelsForShot
                    let hasWebTools = m.webSearches > 0 || m.webFetches > 0
                    let name = L10n.data(m.name)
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
                                        .font(.system(size: Theme.fontSize(11.5)))
                                        .foregroundStyle(Theme.tPrimary)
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
                         perf: PerfModelStat? = nil) -> some View {
        let tagFont = Font.num(Theme.fontSize(9), .medium)
        let labelFont = Font.system(size: Theme.fontSize(8.5))
        let bg = tint.opacity(0.08)
        let border = tint.opacity(0.18)
        HStack(spacing: 0) {
            Spacer().frame(width: 20)
            FlowRow(spacing: 4) {
                detailTag("↓ \(Fmt.human(tokIn))", label: L("输入"), tagFont: tagFont, labelFont: labelFont, bg: bg, border: border)
                detailTag("↑ \(Fmt.human(tokOut))", label: L("输出"), tagFont: tagFont, labelFont: labelFont, bg: bg, border: border)
                if tokCR > 0 {
                    detailTag("⚡ \(Fmt.human(tokCR))", label: componentsAreSubtotals ? L("其中缓存读") : L("缓存读"),
                              tagFont: tagFont, labelFont: labelFont, bg: bg, border: border)
                }
                if tokCW > 0 {
                    detailTag("✎ \(Fmt.human(tokCW))", label: componentsAreSubtotals ? L("其中缓存写") : L("缓存写"),
                              tagFont: tagFont, labelFont: labelFont, bg: bg, border: border)
                }
                if tokReason > 0 {
                    detailTag("◉ \(Fmt.human(tokReason))", label: componentsAreSubtotals ? L("其中推理") : L("推理"),
                              tagFont: tagFont, labelFont: labelFont, bg: bg, border: border)
                }
                if let perf {
                    HStack(spacing: 2) {
                        Text((perf.en ?? 0) > 0 ? L("速度（含等待）") : L("速度")).font(labelFont).foregroundStyle(Theme.tSecondary)
                        Text(Fmt.tps(perf.tps, estimated: (perf.estimated ?? 0) > 0))
                            .font(tagFont).foregroundStyle(tint)
                        if let ttft = perf.ttft {
                            Text("·").font(tagFont).foregroundStyle(tint.opacity(0.6))
                            Text(L("首字")).font(labelFont).foregroundStyle(Theme.tSecondary)
                            Text(Fmt.seconds(ttft)).font(tagFont).foregroundStyle(tint)
                        }
                    }
                    .padding(.horizontal, 6).padding(.vertical, 2.5)
                    .background(Capsule().fill(bg))
                    .overlay(Capsule().strokeBorder(border, lineWidth: 0.5))
                    .help((perf.en ?? 0) > 0
                          ? L("输出 token 总数 ÷ 记录耗时；%@ 个请求中，%@ 个包含首字等待，无法还原纯生成速度", perf.n, perf.en ?? 0)
                          : perf.ttft == nil
                            ? L("输出速度来自 %@ 个请求", perf.n)
                            : L("输出速度来自 %@ 个请求，首字时间中位数来自其中 %@ 个", perf.n, perf.tn ?? perf.n))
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
                    .help(priceRef.map { L("没有公开价格，按 %@ 的单价估算", L10n.data($0)) }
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
        let resetSinceReading = SubscriptionQuotaPresentation.hasResetSinceReading(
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
                        .font(.system(size: Theme.fontSize(11), weight: .semibold))
                        .foregroundStyle(Theme.tTertiary)
                } else {
                    Text(SubscriptionQuotaPresentation.remainingLabel(pct))
                        .font(.num(Theme.fontSize(12), .semibold))
                        .foregroundStyle(valueStyle)
                    // 无重置时间时不显示「· ?」，避免分产品行误导。
                    if reset != nil {
                        Text("· \(Fmt.reset(reset))")
                            .font(.num(Theme.fontSize(10.5)))
                            .foregroundStyle(Theme.tTertiary)
                    }
                }
            }
            // 已经翻篇的窗口不画旧进度条：空条像「剩 0%」，满条像「回满了」，都不对
            if !resetSinceReading {
                MiniBar(value: pct, tint: barTint)
            }
        }
        .opacity(dimmed ? 0.65 : 1)
        .help(resetSinceReading
              ? L("窗口已在 %@ 重置，还没读到新窗口的额度", Fmt.reset(reset))
              : stale ? L("上次读到的额度，尚未刷新")
                      : (reset != nil ? L("%@ 后重置", Fmt.countdown(reset)) : ""))
    }

    /// 多账号的 Claude 额度：每个账号一块（角标 + 当前登录/未登录 + 各窗口）。
    @ViewBuilder
    func claudeAccountQuotas(_ accounts: [ClaudeAccountStat]) -> some View {
        let shown = accounts.liveFirst.filter { !claudeHideSignedOut || $0.live }
        VStack(alignment: .leading, spacing: 12) {
            Text(L("额度 · 按账号"))
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.tTertiary)
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, a in
                if index > 0 { thinDivider }
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 6) {
                        AccountBadge(number: a.number, tint: Theme.claude)
                        if a.live { Circle().fill(Theme.okGreen).frame(width: 6, height: 6) }
                        Text(a.live ? L("当前登录") : L("未登录"))
                            .font(.system(size: Theme.fontSize(11), weight: .medium))
                            .foregroundStyle(a.live ? Theme.okGreen : Theme.warnOrange)
                        Spacer()
                        if let updated = a.q_updated {
                            Text((a.live ? L("额度更新") : L("读于")) + " · " + Fmt.reset(updated))
                                .font(.num(Theme.fontSize(9.5)))
                                .foregroundStyle(Theme.tTertiary)
                        }
                    }
                    if let q5 = a.q5 {
                        quotaRow(title: L("5h 剩余"), pct: 100 - q5, reset: a.q5_reset,
                                 tint: Theme.claude, stale: a.q5_stale == true)
                    }
                    if let q7 = a.q7 {
                        quotaRow(title: L("周 · 全部 剩余"), pct: 100 - q7, reset: a.q7_reset,
                                 tint: Theme.claude, stale: a.q7_stale == true)
                        cycleSpendRow("claude", account: a.org, reset: a.q7_reset)
                    }
                    if let qf = a.qf {
                        quotaRow(title: L("周 · Fable 剩余"), pct: 100 - qf, reset: a.qf_reset,
                                 tint: .orange, stale: a.qf_stale == true)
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
    func claudeQuotaStatus(_ stat: ClaudeStat) -> some View {
        // 读数的来源是一起刷新的：只要还有一个窗口是新的，其余过期的只是窗口翻篇（行上写「已重置」）
        let hasFreshQuota = (stat.q5 != nil && stat.q5_stale != true) ||
            (stat.q7 != nil && stat.q7_stale != true) ||
            (stat.qf != nil && stat.qf_stale != true)
        if hasFreshQuota {
            HStack(spacing: 5) {
                Image(systemName: "clock")
                    .font(.system(size: Theme.fontSize(9)))
                Text(L("额度更新") + " · " + (stat.q_updated.map { Fmt.reset($0) } ?? L("更新时间未知")))
                    .font(.num(Theme.fontSize(9.5)))
                Spacer()
            }
            .foregroundStyle(Theme.tTertiary)
            .help(L("来自 Claude Code CLI 或 Desktop"))
        } else {
            staleQuotaFootnote(
                updated: stat.q_updated,
                help: L("Claude Code 或 Claude 桌面端下次读到额度时自动刷新"))
        }
    }

    /// 模型明细行右侧：总量、缓存命中率、成本。
    @ViewBuilder
    func modelTrailing(_ m: ModelRow) -> some View {
        HStack(spacing: 6) {
            if m.total > 0 {
                Text(Fmt.human(m.total))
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
            Text(L("上次读到 · %@", updated.map { Fmt.reset($0) } ?? L("更新时间未知")))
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

