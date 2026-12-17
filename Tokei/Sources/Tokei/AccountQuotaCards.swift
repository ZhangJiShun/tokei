import SwiftUI
import AppKit

private struct CardDivider: View {
    var body: some View { Rectangle().fill(Theme.separator).frame(height: 0.5) }
}

// MARK: - Codex

struct CodexAccountCard: View {
    var codex: CodexReport
    var now: Int = Int(Date().timeIntervalSince1970)
    @AppStorage("accountsCodexWakeExpanded") private var wakeExpanded = AccountsShot.expand

    /// 有任何可显示的东西才出这张卡（没装 Codex 的人不用看到一张空卡）。
    static func hasContent(_ c: CodexReport) -> Bool { AccountVisibility.codex(c) }

    private var windows: [AccountWindow] {
        [AccountWindow(id: "5h", title: "5h", remaining: remainingPercent(codex.fiveHourPercent), reset: codex.fiveHourResetTime, tier: 0,
                       stale: codex.fiveHourIsStale == true, minutes: 300),
         AccountWindow(id: "week", title: L("周"), remaining: remainingPercent(codex.weekPercent), reset: codex.weekResetTime, tier: 1,
                       stale: codex.weekIsStale == true, minutes: 10_080)]
    }

    var body: some View {
        SurfaceCard(tint: Theme.codex) {
            VStack(alignment: .leading, spacing: 10) {
                ToolCardHeader(mark: .tool(.codex), name: "Codex") { EmptyView() }
                AccountIdentityLine(identity: codex.accountLabel?.accountEmail, plan: codex.planName, tint: Theme.codex,
                                    status: codex.loginExpired == true
                                        ? (L("登录已过期"), Theme.warnOrange)
                                        : (L("当前"), Theme.okGreen))
                if codex.fiveHourPercent == nil && codex.weekPercent == nil {
                    CardNote(text: L("还没读到额度"))
                } else {
                    AccountWindowsView(windows: windows, tint: Theme.codex)
                    AccountPaceLine(windows: windows)
                }
                if codex.loginExpired == true {
                    QuotaAuthDiagnosticBanner(
                        message: L("Codex 登录已失效，实时额度暂停更新"),
                        buttonTitle: L("去重新登录")
                    ) {
                        withAnimation(Motion.disclose(opening: true)) { wakeExpanded = true }
                    }
                }
                AccountSubscriptionSlot(base: SubscriptionCatalog.codexEntry(codex), now: now)
                UpdatedLine(updated: codex.quotaUpdatedAt)
                CardDivider()
                CodexWakeSection(email: codex.accountLabel?.accountEmail, expanded: $wakeExpanded)
            }
        }
    }
}

/// 账号卡里的订阅一栏：有到期日出有效期条；官方读不到又没填时出虚线条“填订阅到期日”。
/// 数据和铃铛里的总表是同一份（`SubscriptionCatalog` + `SubscriptionReminderStore`）。
struct AccountSubscriptionSlot: View {
    var base: SubscriptionEntry
    var now: Int = Int(Date().timeIntervalSince1970)
    /// Claude 的手填日期存在账号管理里，点开用那边的编辑窗；其他工具用通用小窗。
    var onClaudeEdit: (() -> Void)? = nil
    @ObservedObject private var store = SubscriptionReminderStore.shared

    var body: some View {
        let e = store.state.merged([base]).first ?? base
        if let until = e.until, let state = e.state(now: now) {
            SubscriptionStrip(state: state, until: until, dateOnly: e.source == .manual,
                              manual: e.source == .manual, onTap: e.source == .manual ? edit(e) : nil)
        } else if e.until == nil, !e.hidden {
            EmptySubscriptionStrip(onTap: edit(e)) { store.hideEmptyStrip(id: e.id) }
        }
    }

    private func edit(_ e: SubscriptionEntry) -> () -> Void {
        onClaudeEdit ?? { SubscriptionDateEditor.present(for: e) }
    }
}

/// 没填到期日时的淡虚线条：点一下填，点 × 收起（以后在铃铛「订阅到期日」里还能填）。
private struct EmptySubscriptionStrip: View {
    var onTap: () -> Void
    var onHide: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: 7) {
            Button(action: onTap) {
                HStack(spacing: 7) {
                    Image(systemName: "calendar.badge.plus").font(.system(size: Theme.fontSize(11)))
                    Text(L("填订阅到期日，快到期时提醒你"))
                        .font(.system(size: Theme.fontSize(11.5), weight: .medium))
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button(action: onHide) {
                Image(systemName: "xmark").font(.system(size: Theme.fontSize(9), weight: .semibold))
                    .foregroundStyle(Theme.tTertiary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .tip(L("不需要；以后可在铃铛「订阅到期日」里填写"))
        }
        .foregroundStyle(hover ? Theme.tPrimary : Theme.tSecondary)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(hover ? Theme.controlFill : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Theme.separator, style: StrokeStyle(lineWidth: 0.8, dash: [3, 3])))
        .onHover { hover = $0 }
    }
}

/// 订阅有效期条：绿（正常）、橙（≤5 天，和提醒中心同一门槛）、红（已过期）。天数和到期日都显示。
/// 手填到期日时标「手填」，点击直接打开编辑框微调或续期。
private struct SubscriptionStrip: View {
    var state: CodexSubscriptionState
    var until: Int
    var dateOnly: Bool = false
    var manual: Bool = false
    var onTap: (() -> Void)? = nil

    var body: some View {
        let (text, color): (String, Color) = {
            switch state {
            case .active(let days): return (L("订阅有效期 %@ 天", "\(days)"), Theme.okGreen)
            case .expiringSoon(let days): return (L("订阅有效期 %@ 天", "\(days)"), Theme.warnOrange)
            case .expired: return (L("订阅已过期"), Theme.warnRed)
            case .tokenOutdated: return (L("到期日待更新"), Theme.tSecondary)
            }
        }()
        let content = HStack(spacing: 7) {
            Image(systemName: "calendar").font(.system(size: Theme.fontSize(11)))
            Text(text).font(.system(size: Theme.fontSize(11.5), weight: .semibold))
            if manual {
                Text(L("手填"))
                    .font(.system(size: Theme.fontSize(9.5), weight: .semibold))
                    .opacity(0.8)
                    .padding(.horizontal, 4).padding(.vertical, 0.5)
                    .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).stroke(color.opacity(0.6), lineWidth: 0.5))
            }
            Spacer(minLength: 4)
            Text(Self.format(until, dateOnly: dateOnly)).font(.num(Theme.fontSize(10.5)))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(color.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(color.opacity(0.28), lineWidth: 0.5))

        if let onTap {
            Button(action: onTap) { content }
                .buttonStyle(.plain)
                .tip(L("点击修改订阅到期日"))
        } else {
            content
        }
    }

    private static func format(_ epoch: Int, dateOnly: Bool) -> String {
        let f = DateFormatter()
        f.dateFormat = dateOnly ? "yyyy-MM-dd" : "yyyy-MM-dd HH:mm"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(epoch)))
    }
}

// MARK: - Claude（多账号：卡头分段控件；自动唤醒与会话同步跟着所选账号走）

struct ClaudeAccountsCard: View {
    var claude: ClaudeReport
    @ObservedObject var sync: AccountSync
    @ObservedObject private var orchestrator = WakeOrchestrator.shared
    /// 对调编号、改了邮箱 / 套餐之后让面板重读一次。
    var onChange: () -> Void = {}
    /// 离屏截图用 `TOKEI_ACCOUNT_SEGMENT=1` 预先选中某个账号（看没登录那一页的样子）；平时为 nil，跟随当前登录。
    @State private var picked: Int? = ProcessInfo.processInfo.environment["TOKEI_ACCOUNT_SEGMENT"].flatMap { Int($0) }
    /// 自动唤醒、会话同步两行默认收起（方案 C）；离屏截图用 `TOKEI_ACCOUNT_EXPAND=1` 看展开的样子。
    @AppStorage("accountsClaudeWakeExpanded") private var wakeExpanded = AccountsShot.expand
    @AppStorage("accountsClaudeSyncExpanded") private var syncExpanded = AccountsShot.expand
    @AppStorage("accountsClaudeManageExpanded") private var manageExpanded = AccountsShot.expand
    /// 换号 / 同步进行中或停在结果（完成、失败、等登录）时，用户手动收起的记号。
    /// 原来写成 `syncExpanded || syncBusy`，只要不是空闲就被强制展开，点了也收不回去（停在「已完成」时最明显）。
    /// 现在：阶段一变就自动展开（进度不会被藏住），但用户点一下可以收起；阶段再变又自动展开。
    @State private var syncCollapsedWhileBusy = false

    var body: some View {
        // 当前登录的账号排第一（最左边），其余按编号；换号后新登录的自动挪到第一个。
        let all = claude.accountRows ?? []
        let order = AccountSegment.order(numbers: all.map(\.accountBadge), live: all.filter(\.isSignedIn).map(\.accountBadge))
        let accounts = order.compactMap { n in all.first { $0.accountBadge == n } }
        let shown = AccountSegment.shown(numbers: accounts.map(\.accountBadge),
                                         live: accounts.filter(\.isSignedIn).map(\.accountBadge), picked: picked)
        SurfaceCard(tint: Theme.claude) {
            VStack(alignment: .leading, spacing: 10) {
                ToolCardHeader(mark: .tool(.claude), name: "Claude") {
                    if accounts.count >= 2, let shown {
                        ChoiceSegmented(options: accounts.map { ($0.accountBadge, $0.isSignedIn ? L("当前") : L("未登录")) },
                                        selection: Binding(get: { shown }, set: { v in withAnimation(Motion.page) { picked = v } }),
                                        badge: { $0 })
                            .frame(width: 168)
                    } else {
                        Text(L("读自本机缓存")).font(.system(size: Theme.fontSize(10.5))).foregroundStyle(Theme.tTertiary)
                    }
                }
                if accounts.count >= 2, let account = accounts.first(where: { $0.accountBadge == shown }) {
                    accountBody(account)
                        .id(account.accountBadge)
                        .transition(.opacity)
                    // 下面两行属于整个 Claude（两个账号共用），切换账号时不动。
                    CardDivider()
                    sharedRows(accounts, shown: shown)
                } else {
                    singleAccountBody
                }
            }
        }
    }

    private func windows(q5: Double?, r5: Int?, s5: Bool, q7: Double?, r7: Int?, s7: Bool,
                         qf: Double?, rf: Int?, sf: Bool, readAt: Int?) -> [AccountWindow] {
        var list = [
            AccountWindow(id: "5h", title: "5h", remaining: remainingPercent(q5), reset: r5, tier: 0, stale: s5,
                          minutes: 300, readAt: s5 ? readAt : nil),
            AccountWindow(id: "week", title: L("周"), remaining: remainingPercent(q7), reset: r7, tier: 1, stale: s7,
                          minutes: 10_080),
        ]
        if qf != nil {
            list.append(AccountWindow(id: "fable", title: L("周 · Fable"), remaining: remainingPercent(qf), reset: rf,
                                      tier: 0, stale: sf, minutes: 10_080, tint: Theme.warnOrange))
        }
        return list
    }

    private func accountBody(_ a: ClaudeAccountReport) -> some View {
        let _ = orchestrator.revision
        let list = windows(q5: a.fiveHourPct, r5: a.fiveHourResetAt, s5: a.fiveHourStale == true,
                           q7: a.weekPct, r7: a.weekResetAt, s7: a.weekStale == true,
                           qf: a.fableWeekPct, rf: a.fableWeekResetAt, sf: a.fableWeekStale == true,
                           readAt: a.isSignedIn ? nil : a.quotaUpdatedAt)
        let staleDiagnostic: WakeAuthHealth? = (!a.isSignedIn && (a.fiveHourStale == true || a.weekStale == true))
            ? orchestrator.claudeQuotaDiagnostic(forOrg: a.orgKey, number: a.accountBadge)
            : nil
        return VStack(alignment: .leading, spacing: 10) {
            AccountIdentityLine(identity: a.accountEmail ?? L("账号 %@", "\(a.accountBadge)"), plan: a.planName, tint: Theme.claude,
                                status: a.isSignedIn ? (L("当前登录"), Theme.okGreen) : (L("未登录"), Theme.warnOrange))
            AccountWindowsView(windows: list, tint: Theme.claude)
            if a.isSignedIn { AccountPaceLine(windows: list) }
            if let diag = staleDiagnostic {
                switch diag {
                case .expired:
                    QuotaAuthDiagnosticBanner(
                        message: L("后台登录已到期，额度暂停刷新"),
                        buttonTitle: L("去重新登录")
                    ) {
                        withAnimation(Motion.disclose(opening: true)) { wakeExpanded = true }
                    }
                case .unconfigured:
                    QuotaAuthDiagnosticBanner(
                        message: L("未登录后台命令行，无法自动刷额度"),
                        buttonTitle: L("去登录")
                    ) {
                        withAnimation(Motion.disclose(opening: true)) { wakeExpanded = true }
                    }
                case .binaryMissing:
                    QuotaAuthDiagnosticBanner(
                        message: L("未找到 claude 命令行，无法刷额度"),
                        buttonTitle: L("查看详情")
                    ) {
                        withAnimation(Motion.disclose(opening: true)) { wakeExpanded = true }
                    }
                case .expiringSoon, .valid:
                    EmptyView()
                }
            }
            AccountSubscriptionSlot(base: SubscriptionCatalog.claudeEntry(a),
                                    onClaudeEdit: { ClaudeAccountProfileEditor.present(for: a) { onChange() } })
            UpdatedLine(updated: a.quotaUpdatedAt)
        }
    }

    private func wakeItems(for accounts: [ClaudeAccountReport]) -> [WakeDisplayItem] {
        let allTargets = orchestrator.targets(for: "claude")
        var ordered: [WakeDisplayItem] = []
        var usedIds = Set<WakeTargetID>()
        for acct in accounts {
            if let target = orchestrator.claudeTarget(forOrg: acct.orgKey, number: acct.accountBadge),
               !usedIds.contains(target.id) {
                usedIds.insert(target.id)
                ordered.append(WakeDisplayItem(
                    target: target,
                    badgeNumber: acct.accountBadge,
                    email: acct.accountEmail,
                    tint: Theme.claude
                ))
            }
        }
        for target in allTargets where !usedIds.contains(target.id) {
            ordered.append(WakeDisplayItem(
                target: target,
                badgeNumber: orchestrator.claudeDisplayNumber(for: target),
                email: orchestrator.state(for: target.id).email,
                tint: Theme.claude
            ))
        }
        return ordered
    }

    /// 方案 C：「自动唤醒」「换号与同步」各收成一行摘要，点开是对齐两边的分组（苹果分组列表的写法：组 + 组下说明）。
    /// 换号 / 同步 / 录入进行中、完成或失败时自动展开，进度不会被收起来。
    @ViewBuilder
    private func sharedRows(_ accounts: [ClaudeAccountReport], shown: Int?) -> some View {
        let wakeItems = wakeItems(for: accounts)
        let targetStat = accounts.first { $0.accountBadge == shown && !$0.isSignedIn } ?? accounts.first { !$0.isSignedIn }
        let target = targetStat.map { ClaudeSwitchTarget(number: $0.accountBadge, org: $0.orgKey, email: $0.accountEmail) }
        let syncBusy = sync.phase != .idle
        let syncOpen = syncBusy ? !syncCollapsedWhileBusy : syncExpanded
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 0) {
                AccountDisclosureRow(icon: "clock.arrow.circlepath", iconColor: .teal, title: L("自动唤醒"),
                                     expanded: $wakeExpanded) {
                    WakeSummaryStrip(items: wakeItems)
                }
                DisclosureReveal(open: wakeExpanded) {
                    WakeGroupBody(
                        toolId: "claude",
                        items: wakeItems,
                        note: L("窗口结束 2 分钟后没开新会话，自动发一条消息点着新窗口"),
                        tip: L("只用本机的 Claude 命令行，每次约 800 token；登录约 30 天续一次，到期前会提前提醒。")
                    )
                    .padding(.top, 4).padding(.bottom, 4)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                AccountDisclosureRow(icon: "arrow.triangle.2.circlepath", iconColor: .indigo, title: L("换号与同步"),
                                     expanded: Binding(get: { syncOpen }, set: { v in
                                         if syncBusy { syncCollapsedWhileBusy = !v } else { syncExpanded = v }
                                     })) {
                    ClaudeSessionSyncChip(sync: sync, targetOrg: target?.org)
                }
                DisclosureReveal(open: syncOpen) {
                    ClaudeSessionSyncSection(sync: sync, target: target, showsHeader: false, onCompleted: onChange)
                        .padding(.top, 8)
                }
            }
            // 账号管理：编号、邮箱 / 订阅、总览里隐藏未登录（2026-11-26 从设置页「Claude 账号」搬来，一样东西只有一个家）。
            VStack(alignment: .leading, spacing: 0) {
                AccountDisclosureRow(icon: "person.text.rectangle", iconColor: .blue, title: L("账号管理"),
                                     expanded: $manageExpanded) {
                    Text(L("编号、邮箱 / 订阅")).font(.system(size: Theme.fontSize(10.5))).foregroundStyle(Theme.tTertiary)
                }
                DisclosureReveal(open: manageExpanded) {
                    ClaudeAccountManageGroup(accounts: accounts, onChange: onChange).padding(.top, 4).padding(.bottom, 4)
                }
            }
        }
        // 进入新阶段（开始换号、跑到下一步、出结果）时清掉手动收起的记号，让新进度自动露出来。
        // 只看阶段「种类」：跑步骤时 step 每跳一下不算，免得刚收起又被弹开。
        .onChange(of: Self.syncPhaseKind(sync.phase)) { _ in syncCollapsedWhileBusy = false }
    }

    private static func syncPhaseKind(_ phase: AccountSync.Phase) -> Int {
        switch phase {
        case .idle: return 0
        case .running: return 1
        case .awaitingLogin: return 2
        case .done: return 3
        case .failed: return 4
        }
    }

    @ViewBuilder
    private var singleAccountBody: some View {
        if claude.fiveHourPct != nil || claude.weekPct != nil {
            let list = windows(q5: claude.fiveHourPct, r5: claude.fiveHourResetAt, s5: claude.fiveHourStale == true,
                               q7: claude.weekPct, r7: claude.weekResetAt, s7: claude.weekStale == true,
                               qf: claude.fableWeekPct, rf: claude.fableWeekResetAt, sf: claude.fableWeekStale == true, readAt: nil)
            AccountWindowsView(windows: list, tint: Theme.claude)
            AccountPaceLine(windows: list)
            if let until = claude.subscriptionEndsAt,
               let state = CodexSubscriptionState.resolve(
                   until: until,
                   now: Int(Date().timeIntervalSince1970),
                   quotaFresh: (claude.fiveHourPct != nil && claude.fiveHourStale != true) || (claude.weekPct != nil && claude.weekStale != true)
               ) {
                SubscriptionStrip(
                    state: state,
                    until: until,
                    dateOnly: claude.subscriptionOrigin == ClaudeSubscriptionSource.manual.rawValue,
                    manual: claude.subscriptionOrigin == ClaudeSubscriptionSource.manual.rawValue
                )
            }
            UpdatedLine(updated: claude.quotaUpdatedAt)
        } else {
            CardNote(text: L("还没读到额度"))
        }
        CardDivider()
        ClaudeSingleWakeBlock()
        CardDivider()
        ClaudeSessionSyncSection(sync: sync, target: nil)
    }
}

/// Claude 卡「账号管理」展开后的内容：每个账号一行（编号、登录状态、邮箱 / 套餐，可编辑），两个账号时可对调编号，
/// 加上「总览里隐藏未登录的账号」。存储和副作用与原来设置页的「Claude 账号」完全一样。
struct ClaudeAccountManageGroup: View {
    var accounts: [ClaudeAccountReport]
    var onChange: () -> Void
    @AppStorage("claudeHideSignedOut") private var hideSignedOut = false

    var body: some View {
        let sorted = accounts.sorted { $0.accountBadge < $1.accountBadge }
        VStack(alignment: .leading, spacing: 6) {
            AccountInsetGroup {
                ForEach(Array(sorted.enumerated()), id: \.element.id) { index, a in
                    if index > 0 { Rectangle().fill(Theme.separator).frame(height: 0.5).padding(.leading, 24) }
                    HStack(spacing: 8) {
                        AccountBadge(number: a.accountBadge, tint: Theme.claude, size: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(a.isSignedIn ? L("当前登录") : L("未登录"))
                                .font(.system(size: Theme.fontSize(11.5)))
                                .foregroundStyle(a.isSignedIn ? Theme.okGreen : Theme.warnOrange)
                            Text(Self.profileLine(a))
                                .font(.num(Theme.fontSize(9.5)))
                                .foregroundStyle(Theme.tTertiary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        SettingsActionButton(icon: "pencil", title: L("资料 / 订阅")) {
                            ClaudeAccountProfileEditor.present(for: a) { onChange() }
                        }
                    }
                    .padding(.vertical, 8)
                }
                if sorted.count == 2 {
                    Rectangle().fill(Theme.separator).frame(height: 0.5)
                    HStack {
                        Text(L("编号按第一次读到的先后排"))
                            .ink(10, Theme.tSecondary)
                        Spacer(minLength: 8)
                        SettingsActionButton(icon: "arrow.left.arrow.right", title: L("对调编号")) {
                            let swapped = ClaudeAccounts.mutate { registry in
                                ClaudeAccounts.swapNumbers(sorted[0].orgKey, sorted[1].orgKey, in: &registry)
                            }
                            if swapped { onChange() }
                        }
                    }
                    .padding(.vertical, 8)
                }
                Rectangle().fill(Theme.separator).frame(height: 0.5)
                HStack {
                    Text(L("总览里隐藏未登录的账号"))
                        .ink(11, Theme.tPrimary)
                    Spacer(minLength: 8)
                    Toggle("", isOn: $hideSignedOut)
                        .toggleStyle(PanelSwitchStyle(compact: true))
                        .labelsHidden()
                        .fixedSize()
                }
                .padding(.vertical, 8)
            }
        }
    }

    /// 账号行的第二行：填了邮箱 / 套餐就显示它们（有到期日顺带拼短日期），没填显示组织 ID 前 8 位。
    static func profileLine(_ a: ClaudeAccountReport) -> String {
        var parts = [a.accountEmail, a.planName?.uppercased()].compactMap { $0 }.filter { !$0.isEmpty }
        if let until = a.subscriptionEndsAt, until > 0 {
            let f = DateFormatter()
            f.dateFormat = "MM-dd"
            parts.append(L("%@ 到期", f.string(from: Date(timeIntervalSince1970: TimeInterval(until)))))
        }
        return parts.isEmpty ? L("组织 %@", String(a.orgKey.prefix(8)) + "…") : parts.joined(separator: " · ")
    }
}

// MARK: - Grok

struct GrokAccountCard: View {
    var grok: GrokReport
    var liveEnabled: Bool
    var onOpenSettings: () -> Void

    static func isVisible(_ g: GrokReport, liveEnabled: Bool) -> Bool { AccountVisibility.grok(g, liveEnabled: liveEnabled) }

    var body: some View {
        let state = GrokQuotaCardState.resolve(
            hasQuota: grok.usedPctNow != nil, authExpired: grok.loginExpired == true,
            liveEnabled: liveEnabled, loginFileExists: GrokQuotaCardState.loginFileExists())
        SurfaceCard(tint: Theme.grok) {
            VStack(alignment: .leading, spacing: 10) {
                ToolCardHeader(mark: .mask("grok", Theme.tPrimary), name: "Grok") {
                    switch state {
                    case .reading:
                        if let plan = grok.planName, !plan.isEmpty { AccountChip(text: plan, color: Theme.grok) }
                    case .authExpired, .noLogin:
                        statusText(state == .authExpired ? L("登录已过期") : L("未登录"), color: Theme.warnOrange)
                    case .liveOff:
                        statusText(L("未开启"), color: Theme.tTertiary)
                    case .waiting:
                        statusText(L("检查中…"), color: Theme.tTertiary)
                    }
                }
                switch state {
                case .reading:
                    let list = [AccountWindow(id: "cycle", title: L("本周期额度"), remaining: remainingPercent(grok.usedPctNow),
                                              reset: grok.resetEpoch, tier: 0, stale: grok.staleFlag == true, minutes: nil)]
                    AccountWindowsView(windows: list, tint: Theme.grok)
                    if grok.dataSource == "log" {
                        CardNote(text: L("读自本机日志，可能不是最新"))
                    }
                    UpdatedLine(updated: grok.quotaUpdatedAt)
                case .authExpired:
                    CardNote(text: L("Grok 登录已过期，下次运行 grok 时会自动续期，之后这里就有额度。"),
                             color: Theme.warnOrange)
                case .liveOff:
                    CardNote(text: L("「Grok 实时额度查询」没开，目前读不到剩余额度。"))
                    openSettingsButton
                case .noLogin:
                    CardNote(text: L("实时额度已开启，但没找到 Grok 登录（~/.grok/auth.json 不存在），读不到剩余额度。在终端运行 grok 重新登录后会自动恢复。"),
                             color: Theme.warnOrange)
                case .waiting:
                    CardNote(text: L("实时额度已开启，还没读到额度，稍等下一次刷新。"))
                }
                AccountSubscriptionSlot(base: SubscriptionCatalog.grokEntry(grok))
            }
        }
    }

    private func statusText(_ text: String, color: Color) -> some View {
        Text(text).font(.system(size: Theme.fontSize(11.5), weight: .medium)).foregroundStyle(color)
    }

    private var openSettingsButton: some View {
        Button(action: onOpenSettings) {
            Text(L("去设置开启"))
                .ink(11, Theme.tPrimary, weight: .medium)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(Theme.controlFill))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Grok Bot

struct GrokBotAccountCard: View {
    var quota: ProviderQuotaReport
    var queryEnabled: Bool

    static func isVisible(_ q: ProviderQuotaReport, queryEnabled: Bool) -> Bool {
        AccountVisibility.grokBot(q, queryEnabled: queryEnabled)
    }

    var body: some View {
        let windows = quota.quotaWindows.filter { $0.usageKnown && $0.usedShare != nil }
        let list = windows.enumerated().map { i, w in
            AccountWindow(id: w.id.isEmpty ? "w\(i)" : w.id, title: w.windowHeading, remaining: remainingPercent(w.usedShare),
                          reset: w.resetEpoch, tier: i, stale: quota.staleFlag, minutes: w.windowLengthMin.map(Double.init))
        }
        SurfaceCard(tint: Theme.grokBot) {
            VStack(alignment: .leading, spacing: 10) {
                ToolCardHeader(mark: .mask("grok", Theme.grokBot), name: "Grok Bot") {
                    if let plan = quota.planName, !plan.isEmpty { AccountChip(text: plan, color: Theme.grokBot) }
                }
                if let account = quota.accountLabel, !account.isEmpty {
                    AccountIdentityLine(identity: account, plan: nil, tint: Theme.grokBot)
                }
                if list.isEmpty {
                    CardNote(text: quota.isAvailable ? L("还没读到额度")
                                                   : L("官方数据暂时不可用，Tokei 将自动重试"))
                } else {
                    AccountWindowsView(windows: list, tint: Theme.grokBot)
                    AccountPaceLine(windows: list)
                }
                AccountSubscriptionSlot(base: SubscriptionCatalog.grokBotEntry(quota))
                UpdatedLine(updated: quota.updatedEpoch)
            }
        }
    }
}

// MARK: - Antigravity 账号卡（agy 命令行 / 桌面版）

/// 两组模型（Gemini；Claude · GPT）各有 5h 与周两个窗口：分两小组，组内 5h 在左、周在右。
struct AntigravityAccountCard: View {
    var quota: ProviderQuotaReport
    @AppStorage("accountsAntigravityWakeExpanded") private var wakeExpanded = AccountsShot.expand

    /// 读到过额度、或有账号信息才出这张卡（没装 Antigravity 的人不用看到空卡）。
    static func isVisible(_ q: ProviderQuotaReport) -> Bool { AccountVisibility.antigravity(q) }

    private struct Group: Identifiable {
        var id: String
        var title: String
        var windows: [AccountWindow]
    }

    private var groups: [Group] {
        let specs: [(key: String, prefix: String, title: String)] = [
            ("gemini", "antigravity-gemini-", L("Gemini 模型")),
            ("3p", "antigravity-3p-", L("Claude · GPT 模型")),
        ]
        var result: [Group] = []
        for spec in specs {
            let matching = quota.quotaWindows.filter { w in
                w.id.hasPrefix(spec.prefix) && w.usageKnown && w.usedShare != nil
            }
            let sorted = matching.sorted { a, b in
                func order(_ id: String) -> Int {
                    if id.hasSuffix("-5h") { return 0 }
                    if id == "antigravity-gemini-argon-weekly" { return 2 }
                    return 1
                }
                return order(a.id) < order(b.id)
            }
            let list: [AccountWindow] = sorted.compactMap { w in
                guard let used = w.usedShare else { return nil }
                let is5h = w.id.hasSuffix("-5h")
                let title: String = w.id == "antigravity-gemini-argon-weekly"
                    ? L("Gemini 4 Argon 周")
                    : (is5h ? "5h" : L("周"))
                let minutes = Double(w.windowLengthMin ?? (is5h ? 300 : 10_080))
                return AccountWindow(id: w.id, title: title, remaining: remainingPercent(used), reset: w.resetEpoch,
                                     tier: is5h ? 0 : 1, stale: quota.windowIsStale(w), minutes: minutes)
            }
            if !list.isEmpty {
                result.append(Group(id: spec.key, title: spec.title, windows: list))
            }
        }
        return result
    }

    var body: some View {
        let groups = groups
        SurfaceCard(tint: Theme.gemini) {
            VStack(alignment: .leading, spacing: 10) {
                ToolCardHeader(mark: .tool(.antigravity), name: "Antigravity") {
                    if let plan = quota.planName, !plan.isEmpty { AccountChip(text: plan, color: Theme.gemini) }
                }
                if let account = quota.accountLabel, !account.isEmpty {
                    AccountIdentityLine(identity: account, plan: nil, tint: Theme.gemini,
                                        status: quota.staleFlag ? (L("读数已过期"), Theme.warnOrange) : (L("当前"), Theme.okGreen))
                }
                if groups.isEmpty {
                    CardNote(text: quota.isAvailable ? L("还没读到额度")
                                                   : L("还没读到额度。agy 没在运行，或本机服务暂时读不到；打开 agy 后会自动读取。"))
                } else {
                    ForEach(groups) { group in
                        Text(group.title)
                            .ink(11.5, Theme.tSecondary, weight: .semibold)
                        AccountWindowsView(windows: group.windows, tint: Theme.gemini)
                        AccountPaceLine(windows: group.windows.map { w in
                            var named = w
                            if w.id != "antigravity-gemini-argon-weekly" {
                                named.title = group.id == "gemini" ? "Gemini \(w.title)" : "Claude/GPT \(w.title)"
                            }
                            return named
                        })
                    }
                }
                AccountSubscriptionSlot(base: SubscriptionCatalog.antigravityEntry(quota))
                UpdatedLine(updated: quota.updatedEpoch)
                CardDivider()
                AntigravityWakeSection(expanded: $wakeExpanded)
            }
        }
    }
}

// MARK: - 设置里编辑 Claude 账号资料与订阅到期日

private final class ClaudeProfileEditorActionTarget: NSObject {
    weak var checkbox: NSButton?
    weak var picker: NSDatePicker?
    var detailsURL: URL?

    @objc func toggleExpiry(_ sender: NSButton) {
        picker?.isEnabled = (sender.state == .on)
    }

    @objc func openDetailsURL(_ sender: NSButton) {
        guard let url = detailsURL else { return }
        NSWorkspace.shared.open(url)
    }
}

enum ClaudeAccountProfileEditor {
    /// 弹一个小窗口编辑邮箱、套餐和可选订阅到期日（网页信用卡订阅会自动读官方日期；Apple 内购可按开通日预填后微调）。
    static func present(for account: ClaudeAccountReport, onSaved: () -> Void) {
        let now = Int(Date().timeIntervalSince1970)
        let entry = ClaudeAccounts.load().accounts[account.orgKey.lowercased()]
        let officialUntil = entry?.subscriptionUntil
        let manualUntil = entry?.manualSubscriptionUntil
        let isApple = (account.billingKind ?? entry?.billingType) == "apple_subscription"
        let createdAt = account.subscriptionStartedAt ?? entry?.subscriptionCreatedAt
        let interval = account.billingCycle ?? entry?.billingInterval
        let detailsURLString = account.subscriptionPageURL ?? entry?.subscriptionDetailsURL
            ?? (isApple ? "https://apps.apple.com/account/subscriptions" : nil)

        let alert = NSAlert()
        alert.messageText = L("账号 %@ 的资料与订阅", "\(account.accountBadge)")
        alert.informativeText = L("邮箱与套餐仅在本机显示。网页信用卡订阅会自动读取到期日；Apple 内购可在此手动记录到期日。")
        alert.addButton(withTitle: L("保存"))
        alert.addButton(withTitle: L("取消"))

        let width: CGFloat = 310
        let helper = ClaudeProfileEditorActionTarget()
        helper.detailsURL = detailsURLString.flatMap(URL.init(string:))

        let hasOfficial = (officialUntil ?? 0) > 0
        let hasDetailsLink = helper.detailsURL != nil
        let totalHeight: CGFloat = hasDetailsLink ? 170 : 144
        let box = NSView(frame: NSRect(x: 0, y: 0, width: width, height: totalHeight))

        var y = totalHeight - 24
        let email = NSTextField(frame: NSRect(x: 0, y: y, width: width, height: 24))
        email.placeholderString = L("邮箱 / 账号名")
        email.stringValue = account.accountEmail ?? ""
        box.addSubview(email)

        y -= 30
        let plan = NSTextField(frame: NSRect(x: 0, y: y, width: width, height: 24))
        plan.placeholderString = L("套餐，如 Pro")
        plan.stringValue = account.planName ?? ""
        box.addSubview(plan)

        y -= 32
        let checkbox = NSButton(checkboxWithTitle: L("记录订阅到期日"), target: helper, action: #selector(ClaudeProfileEditorActionTarget.toggleExpiry(_:)))
        checkbox.frame = NSRect(x: 0, y: y + 2, width: 132, height: 20)

        let picker = NSDatePicker(frame: NSRect(x: 138, y: y, width: width - 138, height: 24))
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = .yearMonthDay
        picker.timeZone = .current

        let suggestedEpoch = createdAt.flatMap {
            ClaudeSubscriptionLogic.suggestedNextRenewal(createdAtEpoch: $0, billingInterval: interval, now: now)
        }
        if let official = officialUntil, official > 0 {
            checkbox.state = .on
            picker.dateValue = Date(timeIntervalSince1970: TimeInterval(official))
            checkbox.isEnabled = false
            picker.isEnabled = false
        } else if let savedManual = manualUntil, savedManual > 0 {
            checkbox.state = .on
            picker.dateValue = Date(timeIntervalSince1970: TimeInterval(savedManual))
            picker.isEnabled = true
        } else if let suggestedEpoch {
            checkbox.state = .off
            picker.dateValue = Date(timeIntervalSince1970: TimeInterval(suggestedEpoch))
            picker.isEnabled = false
        } else {
            checkbox.state = .off
            picker.dateValue = Calendar.current.date(byAdding: .month, value: 1, to: Date()) ?? Date()
            picker.isEnabled = false
        }
        helper.checkbox = checkbox
        helper.picker = picker
        box.addSubview(checkbox)
        box.addSubview(picker)

        y -= 50
        let note = NSTextField(wrappingLabelWithString: Self.hintText(
            officialUntil: officialUntil,
            isApple: isApple,
            createdAt: createdAt
        ))
        note.font = NSFont.systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.frame = NSRect(x: 0, y: y, width: width, height: 44)
        box.addSubview(note)

        if hasDetailsLink {
            y -= 26
            let linkTitle = isApple ? L("打开苹果订阅页核对日期 ↗") : L("打开官方订阅页 ↗")
            let linkButton = NSButton(title: linkTitle, target: helper, action: #selector(ClaudeProfileEditorActionTarget.openDetailsURL(_:)))
            linkButton.bezelStyle = .inline
            linkButton.isBordered = false
            linkButton.contentTintColor = .controlAccentColor
            linkButton.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
            linkButton.frame = NSRect(x: 0, y: y, width: width, height: 20)
            linkButton.alignment = .left
            box.addSubview(linkButton)
        }

        alert.accessoryView = box
        alert.window.initialFirstResponder = email

        let response = withExtendedLifetime(helper) { alert.runModal() }
        guard response == .alertFirstButtonReturn else { return }

        let newManualUntil: Int?
        if hasOfficial {
            newManualUntil = manualUntil
        } else if checkbox.state == .on {
            newManualUntil = ClaudeSubscriptionLogic.endOfDayEpoch(for: picker.dateValue)
        } else {
            newManualUntil = nil
        }

        let saved = ClaudeAccounts.mutate { registry in
            ClaudeAccounts.setProfile(
                org: account.orgKey,
                email: email.stringValue,
                plan: plan.stringValue,
                manualSubscriptionUntil: newManualUntil,
                in: &registry
            )
        }
        if saved { onSaved() }
    }

    private static func hintText(officialUntil: Int?, isApple: Bool, createdAt: Int?) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        if let officialUntil, officialUntil > 0 {
            let day = f.string(from: Date(timeIntervalSince1970: TimeInterval(officialUntil)))
            return L("已从官方订阅详情自动读取到期日（%@），无需手动填写。", day)
        }
        if isApple {
            if let createdAt, createdAt > 0 {
                let opened = f.string(from: Date(timeIntervalSince1970: TimeInterval(createdAt)))
                return L("苹果内购官方不返回到期日；已按首次开通日（%@）预填参考日期，勾选后可按苹果订阅页微调。", opened)
            }
            return L("苹果内购官方不返回到期日，勾选后可对照苹果订阅页手动填写。")
        }
        return L("网页信用卡订阅会自动读取到期日；未自动读到时可勾选此处手动记录。")
    }
}
