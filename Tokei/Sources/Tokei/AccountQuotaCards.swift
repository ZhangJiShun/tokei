import SwiftUI
import AppKit

// 「账号」页的额度聚合：Codex / Claude / Grok / Grok Bot 各一张卡。
// 数据都是别处已经在采的；这里只负责摆放。窗口配色走 `Theme.quotaBarColor`（通用规则，见 `WindowTier`）。

// MARK: - 基础部件

/// 卡片里的小胶囊：「当前」「PRO」「未登录」。
struct AccountChip: View {
    var text: String
    var color: Color

    var body: some View {
        Text(text)
            .font(.system(size: Theme.fontSize(10), weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.16)))
            .lineLimit(1)
            .fixedSize()
    }
}

/// 一条额度：「● 5h … 40%」+ 条 + 「X 后重置 … 日期」。
/// 并排的两条每一行都定高，左右才对得齐（标签、百分比、条、脚注各占固定高度）。
struct AccountQuotaMeter: View {
    var title: String
    /// 剩余百分比；没有读数传 nil，显示「—」。
    var remaining: Double?
    var reset: Int?
    var tint: Color
    /// 窗口在同一工具里的次序（0 = 最短的窗口）。
    var tier = 0
    var stale = false
    /// 覆盖左下角的文字（如「读于 …」）。
    var note: String?

    var body: some View {
        let value = remaining.map { min(100, max(0, $0)) }
        let resetSinceReading = SubscriptionQuotaPresentation.hasResetSinceReading(stale: stale, reset: reset)
        let color = Theme.quotaBarColor(remaining: value ?? 100, base: tint, tier: tier,
                                        stale: stale && !resetSinceReading)
        let alert = value.map { !stale && WindowTier.isAlert(remaining: $0) } ?? false
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(title)
                    .font(.system(size: Theme.fontSize(12)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(valueText(value, resetSinceReading))
                    .font(.num(Theme.fontSize(13), .semibold))
                    .foregroundStyle(alert ? Theme.quotaTint(remaining: value ?? 100, base: Theme.tPrimary)
                                     : stale ? Theme.tTertiary : Theme.tPrimary)
                    .lineLimit(1)
            }
            .frame(height: 18)
            Group {
                if let value, !resetSinceReading {
                    MiniBar(value: value, tint: color).frame(height: 6)
                } else {
                    // 没读数 / 窗口已翻篇：不画旧进度条，只留空轨道占位。
                    Capsule().fill(Theme.trackFill).frame(height: 5)
                }
            }
            .frame(height: 6)
            HStack(spacing: 4) {
                Text(footLeft(value, resetSinceReading))
                    .lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 2)
                if reset != nil && !resetSinceReading {
                    Text(Fmt.reset(reset)).lineLimit(1)
                }
            }
            .font(.num(Theme.fontSize(10)))
            .foregroundStyle(Theme.tTertiary)
            .frame(height: 15)
        }
        .opacity(stale ? 0.8 : 1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func valueText(_ value: Double?, _ resetSinceReading: Bool) -> String {
        if resetSinceReading { return L("已重置") }
        guard let value else { return "—" }
        return SubscriptionQuotaPresentation.remainingLabel(value)
    }

    private func footLeft(_ value: Double?, _ resetSinceReading: Bool) -> String {
        if let note { return note }
        if resetSinceReading { return L("还没读到新窗口的额度") }
        if stale { return L("读数已过期") }
        guard value != nil, reset != nil else { return " " }
        return L("%@ 后重置", Fmt.countdown(reset))
    }
}

/// 卡片标题行：圆点 + 工具名 + 账号名，右边放胶囊。
private struct AccountCardHeader<Trailing: View>: View {
    var tool: String
    var tint: Color
    var identity: String?
    @ViewBuilder var trailing: () -> Trailing
    @Environment(\.maskPersonalInfo) private var mask

    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(tint).frame(width: 9, height: 9)
            Text(tool).font(.system(size: Theme.fontSize(14), weight: .semibold)).lineLimit(1).fixedSize()
            if let identity, !identity.isEmpty {
                Text(mask ? Privacy.mask(identity) : identity)
                    .font(.system(size: Theme.fontSize(11.5)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 4)
            trailing()
        }
    }
}

private struct UpdatedLine: View {
    var updated: Int?
    var body: some View {
        if let updated {
            HStack(spacing: 5) {
                Image(systemName: "clock").font(.system(size: Theme.fontSize(9)))
                Text(L("额度更新于 %@", Fmt.reset(updated)))
            }
            .font(.num(Theme.fontSize(10)))
            .foregroundStyle(Theme.tTertiary)
        }
    }
}

private struct CardNote: View {
    var text: String
    var color: Color = Theme.tSecondary
    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "info.circle").font(.system(size: Theme.fontSize(10.5)))
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: Theme.fontSize(11)))
        .foregroundStyle(color)
    }
}

private func remainingPercent(_ used: Double?) -> Double? { used.map { 100 - $0 } }

// MARK: - Codex

struct CodexAccountCard: View {
    var codex: CodexStat
    var now: Int = Int(Date().timeIntervalSince1970)

    /// 有任何可显示的东西才出这张卡（没装 Codex 的人不用看到一张空卡）。
    static func hasContent(_ c: CodexStat) -> Bool {
        c.p5 != nil || c.pw != nil || c.account != nil || c.plan != nil
    }

    var body: some View {
        Card(tint: Theme.codex) {
            VStack(alignment: .leading, spacing: 10) {
                AccountCardHeader(tool: "Codex", tint: Theme.codex, identity: codex.account?.email) {
                    AccountChip(text: L("当前"), color: Theme.okGreen)
                    if let plan = codex.plan, !plan.isEmpty {
                        AccountChip(text: plan.uppercased(), color: Theme.codex)
                    }
                }
                if codex.p5 == nil && codex.pw == nil {
                    CardNote(text: L("还没读到额度"))
                } else {
                    HStack(alignment: .top, spacing: 14) {
                        AccountQuotaMeter(title: "5h", remaining: remainingPercent(codex.p5), reset: codex.r5,
                                          tint: Theme.codex, tier: 0, stale: codex.p5_stale == true)
                        AccountQuotaMeter(title: L("周"), remaining: remainingPercent(codex.pw), reset: codex.rw,
                                          tint: Theme.codex, tier: 1, stale: codex.pw_stale == true)
                    }
                }
                if let state = CodexSubscriptionState.resolve(until: codex.account?.subscription_until, now: now,
                                                  quotaFresh: (codex.p5 != nil || codex.pw != nil) && codex.p5_stale != true && codex.pw_stale != true),
                   let until = codex.account?.subscription_until {
                    SubscriptionStrip(state: state, until: until)
                }
                UpdatedLine(updated: codex.q_updated)
            }
        }
    }
}

/// 订阅有效期条：绿（正常）、橙（≤3 天）、红（已过期）。
private struct SubscriptionStrip: View {
    var state: CodexSubscriptionState
    var until: Int

    var body: some View {
        let (text, color): (String, Color) = {
            switch state {
            case .active(let days): return (L("订阅有效期 %@ 天", "\(days)"), Theme.okGreen)
            case .expiringSoon(let days): return (L("订阅有效期 %@ 天", "\(days)"), Theme.warnOrange)
            case .expired: return (L("订阅已过期"), Theme.warnRed)
            case .tokenOutdated: return (L("到期日待更新"), Theme.tSecondary)
            }
        }()
        HStack(spacing: 7) {
            Image(systemName: "calendar").font(.system(size: Theme.fontSize(11)))
            Text(text).font(.system(size: Theme.fontSize(11.5), weight: .semibold))
            Spacer(minLength: 4)
            Text(Self.format(until)).font(.num(Theme.fontSize(10.5)))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(color.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(color.opacity(0.35), lineWidth: 0.5))
    }

    private static func format(_ epoch: Int) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(epoch)))
    }
}

// MARK: - Claude（会话同步由页面传进来，放在卡片底部）

struct ClaudeAccountsCard<Footer: View>: View {
    var claude: ClaudeStat
    @ViewBuilder var footer: () -> Footer
    @Environment(\.maskPersonalInfo) private var maskPersonalInfo

    var body: some View {
        let accounts = (claude.accounts ?? []).sorted { $0.number < $1.number }
        Card(tint: Theme.claude) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 7) {
                    Circle().fill(Theme.claude).frame(width: 9, height: 9)
                    Text("Claude").font(.system(size: Theme.fontSize(14), weight: .semibold))
                    Spacer(minLength: 4)
                    Text(accounts.count >= 2 ? L("%@ 个账号", "\(accounts.count)") : L("读自本机缓存"))
                        .font(.system(size: Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.tTertiary)
                }
                if accounts.count >= 2 {
                    ForEach(Array(accounts.enumerated()), id: \.element.id) { index, a in
                        if index > 0 { Divider().opacity(0.6) }
                        accountBlock(a)
                    }
                } else if claude.q5 != nil || claude.q7 != nil {
                    windows(q5: claude.q5, r5: claude.q5_reset, s5: claude.q5_stale == true,
                            q7: claude.q7, r7: claude.q7_reset, s7: claude.q7_stale == true,
                            qf: claude.qf, rf: claude.qf_reset, sf: claude.qf_stale == true,
                            note5: nil)
                    UpdatedLine(updated: claude.q_updated)
                } else {
                    CardNote(text: L("还没读到额度"))
                }
                Divider().opacity(0.6)
                AutoWakeCardBlock()
                Divider().opacity(0.6)
                footer()
            }
        }
    }

    private func accountBlock(_ a: ClaudeAccountStat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                AccountBadge(number: a.number, tint: Theme.claude, size: 17)
                Text(a.email.map { maskPersonalInfo ? Privacy.mask($0) : $0 } ?? L("账号 %@", "\(a.number)"))
                    .font(.system(size: Theme.fontSize(12.5), weight: .medium))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                AccountChip(text: a.live ? L("当前登录") : L("未登录"),
                            color: a.live ? Theme.okGreen : Theme.warnOrange)
                if let plan = a.plan, !plan.isEmpty {
                    AccountChip(text: plan.uppercased(), color: Theme.claude)
                }
            }
            windows(q5: a.q5, r5: a.q5_reset, s5: a.q5_stale == true,
                    q7: a.q7, r7: a.q7_reset, s7: a.q7_stale == true,
                    qf: a.qf, rf: a.qf_reset, sf: a.qf_stale == true,
                    note5: a.live ? nil : a.q_updated.map { L("读于") + " " + Fmt.reset($0) })
        }
    }

    @ViewBuilder
    private func windows(q5: Double?, r5: Int?, s5: Bool, q7: Double?, r7: Int?, s7: Bool,
                         qf: Double?, rf: Int?, sf: Bool, note5: String?) -> some View {
        HStack(alignment: .top, spacing: 14) {
            AccountQuotaMeter(title: "5h", remaining: remainingPercent(q5), reset: r5,
                              tint: Theme.claude, tier: 0, stale: s5, note: s5 ? note5 : nil)
            AccountQuotaMeter(title: L("周"), remaining: remainingPercent(q7), reset: r7,
                              tint: Theme.claude, tier: 1, stale: s7)
        }
        if let qf {
            AccountQuotaMeter(title: L("周 · Fable"), remaining: remainingPercent(qf), reset: rf,
                              tint: Theme.warnOrange, tier: 0, stale: sf)
        }
    }
}

// MARK: - Grok

struct GrokAccountCard: View {
    var grok: GrokStat
    var liveEnabled: Bool
    var onOpenSettings: () -> Void

    static func isVisible(_ g: GrokStat, liveEnabled: Bool) -> Bool { g.pct != nil || liveEnabled }

    var body: some View {
        let state = GrokQuotaCardState.resolve(
            hasQuota: grok.pct != nil, authExpired: grok.auth_expired == true,
            liveEnabled: liveEnabled, loginFileExists: GrokQuotaCardState.loginFileExists())
        Card(tint: Theme.grok) {
            VStack(alignment: .leading, spacing: 10) {
                AccountCardHeader(tool: "Grok", tint: Theme.grok, identity: nil) {
                    if let plan = grok.plan, !plan.isEmpty { AccountChip(text: plan, color: Theme.grok) }
                }
                switch state {
                case .reading:
                    AccountQuotaMeter(title: L("本周期额度"), remaining: remainingPercent(grok.pct), reset: grok.reset,
                                      tint: Theme.grok, tier: 0, stale: grok.stale == true)
                    if grok.source == "log" {
                        CardNote(text: L("读自本机日志，可能不是最新"))
                    }
                    UpdatedLine(updated: grok.q_updated)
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
            }
        }
    }

    private var openSettingsButton: some View {
        Button(action: onOpenSettings) {
            Text(L("去设置里开启"))
                .font(.system(size: Theme.fontSize(11), weight: .medium))
                .foregroundStyle(Theme.tPrimary)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(Theme.controlFill))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Grok Bot

struct GrokBotAccountCard: View {
    var quota: ProviderQuotaStat
    var queryEnabled: Bool

    static func isVisible(_ q: ProviderQuotaStat, queryEnabled: Bool) -> Bool { q.available || queryEnabled }

    var body: some View {
        let windows = quota.windows.filter { $0.usage_known && $0.used_pct != nil }
        Card(tint: Theme.grokBot) {
            VStack(alignment: .leading, spacing: 10) {
                AccountCardHeader(tool: "Grok Bot", tint: Theme.grokBot, identity: quota.account) {
                    if let plan = quota.plan, !plan.isEmpty { AccountChip(text: plan, color: Theme.grokBot) }
                }
                if windows.isEmpty {
                    CardNote(text: quota.available ? L("还没读到额度")
                                                   : L("官方数据暂时不可用，Tokei 将自动重试"))
                } else if windows.count == 2 {
                    HStack(alignment: .top, spacing: 14) {
                        meter(windows[0], tier: 0)
                        meter(windows[1], tier: 1)
                    }
                } else {
                    ForEach(Array(windows.enumerated()), id: \.element.id) { i, w in meter(w, tier: i) }
                }
                UpdatedLine(updated: quota.updated)
            }
        }
    }

    private func meter(_ w: ProviderQuotaWindow, tier: Int) -> some View {
        AccountQuotaMeter(title: w.title, remaining: remainingPercent(w.used_pct), reset: w.reset,
                          tint: Theme.grokBot, tier: tier, stale: quota.stale)
    }
}

// MARK: - 设置里手填 Claude 账号的邮箱和套餐

enum ClaudeAccountProfileEditor {
    /// 弹一个小窗口填邮箱和套餐（面板本身不抢焦点，输入框放在独立的提示窗里才能稳定打字）。
    static func present(for account: ClaudeAccountStat, onSaved: () -> Void) {
        let alert = NSAlert()
        alert.messageText = L("账号 %@ 的邮箱和套餐", "\(account.number)")
        alert.informativeText = L("只在本机显示，Tokei 读不到这两项，需要自己填一次。留空表示不显示。")
        alert.addButton(withTitle: L("保存"))
        alert.addButton(withTitle: L("取消"))

        let email = NSTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 24))
        email.placeholderString = L("邮箱 / 账号名")
        email.stringValue = account.email ?? ""
        let plan = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        plan.placeholderString = L("套餐，如 Pro")
        plan.stringValue = account.plan ?? ""
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 56))
        box.addSubview(email)
        box.addSubview(plan)
        alert.accessoryView = box
        alert.window.initialFirstResponder = email

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let saved = ClaudeAccounts.mutate { registry in
            ClaudeAccounts.setProfile(org: account.org, email: email.stringValue,
                                      plan: plan.stringValue, in: &registry)
        }
        if saved { onSaved() }
    }
}
