import SwiftUI
import AppKit

// 「账号」页（2026-11-18 定稿方案 C）：按工具聚合，一个工具一张卡；同一工具有多个账号时，卡头用分段控件一次看一个。
// 每张卡固定从上到下：账号身份 → 额度窗口（大数字 + 细条 + 倒计时与重置时刻）→ 配速预警 → 订阅 → 自动唤醒 → 会话同步 → 更新时间。
// 改版只调整位置和层级，原有信息一项不省：倒计时和具体重置时刻、读于…、Fable、订阅有效期与到期日、额度更新于都在。
// 窗口配色走 `Theme.quotaBarColor`（通用规则，见 `WindowTier`）。

// MARK: - 基础部件

/// 卡片里的小胶囊：「PRO」「PLUS」「SuperGrok」。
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

/// 工具图标：登记表里有彩色图就用它；Grok 系列用单色图形按给定颜色上色。
enum AccountToolMark {
    case tool(ActivityTool)
    case mask(String, Color)
}

struct AccountToolIcon: View {
    var mark: AccountToolMark
    var size: CGFloat = 18

    var body: some View {
        Group {
            switch mark {
            case .tool(let tool):
                if let image = ToolIcons.colorImage(tool) {
                    Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                } else {
                    Circle().fill(Theme.tTertiary).padding(size * 0.25)
                }
            case .mask(let name, let color):
                if let image = ToolIcons.image(name) {
                    Image(nsImage: image).renderingMode(.template).resizable().interpolation(.high).scaledToFit()
                        .foregroundStyle(color)
                } else {
                    Circle().fill(color).padding(size * 0.25)
                }
            }
        }
        .frame(width: size, height: size)
    }
}

/// 卡头：图标 + 工具名，右边放分段控件或套餐。
private struct ToolCardHeader<Trailing: View>: View {
    var mark: AccountToolMark
    var name: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 8) {
            AccountToolIcon(mark: mark, size: 18)
            Text(name).font(.system(size: Theme.fontSize(14), weight: .semibold)).lineLimit(1).fixedSize()
            Spacer(minLength: 6)
            trailing()
        }
        .frame(minHeight: 22)
    }
}

/// 账号那一行：邮箱 + 套餐胶囊，右边是登录状态。
private struct AccountIdentityLine: View {
    var identity: String?
    var plan: String?
    var tint: Color
    var status: (text: String, color: Color)? = nil
    @Environment(\.maskPersonalInfo) private var mask

    var body: some View {
        HStack(spacing: 6) {
            if let identity, !identity.isEmpty {
                Text(mask ? Privacy.mask(identity) : identity)
                    .lineLimit(1).truncationMode(.middle)
            }
            if let plan, !plan.isEmpty {
                AccountChip(text: plan.uppercased(), color: tint)
            }
            Spacer(minLength: 4)
            if let status {
                HStack(spacing: 4) {
                    Circle().fill(status.color).frame(width: 6, height: 6)
                    Text(status.text).lineLimit(1).fixedSize()
                }
            }
        }
        .font(.system(size: Theme.fontSize(11.5)))
        .foregroundStyle(Theme.tSecondary)
    }
}

/// 一个额度窗口（与工具无关）。`remaining` 是剩余百分比；`minutes` 是窗口总长，算配速用，未知就是 nil。
struct AccountWindow: Identifiable {
    var id: String
    var title: String
    var remaining: Double?
    var reset: Int?
    var tier: Int
    var stale: Bool
    var minutes: Double?
    /// 没登录的账号：脚注写「读于 …」。
    var readAt: Int? = nil
    /// 特殊窗口另用颜色（如 Fable 用橙色，和总览一致）。
    var tint: Color? = nil

    var resetSinceReading: Bool {
        if let reset, TimeInterval(reset) <= Date().timeIntervalSince1970 { return true }
        return SubscriptionQuotaPresentation.hasResetSinceReading(stale: stale, reset: reset)
    }

    var footLeft: String {
        let seconds = reset.map { TimeInterval($0) - Date().timeIntervalSince1970 }
        switch AccountWindowFoot.resolve(hasValue: remaining != nil, stale: stale, resetSinceReading: resetSinceReading,
                                         secondsToReset: seconds, hasReadAt: readAt != nil) {
        case .countdown: return L("%@ 后重置", Fmt.countdown(reset))
        case .resetting: return L("即将重置")
        case .readAt: return L("读于") + " " + Fmt.reset(readAt)
        case .stale: return L("读数已过期")
        case .newWindowPending: return L("还没读到新窗口的额度")
        case .blank: return " "
        }
    }

    var footRight: String? { reset != nil && !resetSinceReading ? Fmt.reset(reset) : nil }
}

private func remainingPercent(_ used: Double?) -> Double? { used.map { 100 - $0 } }

/// 大号窗口：标签 → 细体大数字 → 细条 → 「倒计时 … 重置时刻」。两个并排时每一行等高，左右对齐。
private struct AccountBigMeter: View {
    var window: AccountWindow
    var tint: Color

    var body: some View {
        let base = window.tint ?? tint
        let value = window.remaining.map { min(100, max(0, $0)) }
        let resetSince = window.resetSinceReading
        let color = resetSince
            ? Theme.tTertiary
            : Theme.quotaBarColor(remaining: value ?? 100, base: base, tier: window.tier, stale: window.stale)
        let alert = value.map { !window.stale && WindowTier.isAlert(remaining: $0) } ?? false
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(window.title).font(.system(size: Theme.fontSize(11.5))).foregroundStyle(Theme.tSecondary).lineLimit(1)
            }
            .frame(height: 16)
            valueView(value, resetSince: resetSince, alert: alert)
                .frame(height: 30, alignment: .bottomLeading)
            Group {
                if let value, !resetSince {
                    MiniBar(value: value, tint: color)
                } else {
                    Capsule().fill(Theme.trackFill).frame(height: 5)
                }
            }
            .frame(height: 5)
            HStack(spacing: 4) {
                Text(window.footLeft).lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 2)
                if let right = window.footRight { Text(right).lineLimit(1) }
            }
            .font(.num(Theme.fontSize(10)))
            .foregroundStyle(Theme.tTertiary)
            .frame(height: 14)
        }
        .opacity(window.stale ? 0.85 : 1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func valueView(_ value: Double?, resetSince: Bool, alert: Bool) -> some View {
        if resetSince {
            Text(L("已重置")).font(.system(size: Theme.fontSize(15), weight: .medium)).foregroundStyle(Theme.tTertiary)
        } else if let value {
            let label = SubscriptionQuotaPresentation.remainingLabel(value)
            let ink: Color = alert ? Theme.quotaTint(remaining: value, base: Theme.tPrimary)
                : (window.stale ? Theme.tTertiary : Theme.tPrimary)
            if label.hasSuffix("%") {
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    Text(String(label.dropLast()))
                        .font(.system(size: Theme.fontSize(25), weight: .light).monospacedDigit())
                        .foregroundStyle(ink)
                    Text("%").font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tTertiary)
                }
            } else {
                Text(label).font(.system(size: Theme.fontSize(15), weight: .medium)).foregroundStyle(ink)
            }
        } else {
            Text("—").font(.system(size: Theme.fontSize(22), weight: .light)).foregroundStyle(Theme.tTertiary)
        }
    }
}

/// 第三个起的窗口（如 Fable）：一行小字，不和主窗口抢。
private struct AccountSmallMeter: View {
    var window: AccountWindow
    var tint: Color

    var body: some View {
        let base = window.tint ?? tint
        let value = window.remaining.map { min(100, max(0, $0)) }
        let resetSince = window.resetSinceReading
        let color = resetSince
            ? Theme.tTertiary
            : Theme.quotaBarColor(remaining: value ?? 100, base: base, tier: window.tier, stale: window.stale)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 6, height: 6)
                Text(window.title).font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tSecondary).lineLimit(1)
                Spacer(minLength: 4)
                Text(resetSince ? L("已重置") : (value.map { SubscriptionQuotaPresentation.remainingLabel($0) } ?? "—"))
                    .font(.num(Theme.fontSize(11.5), .semibold))
                    .foregroundStyle(window.stale || resetSince ? Theme.tTertiary : Theme.tPrimary)
            }
            if let value, !resetSince {
                MiniBar(value: value, tint: color).frame(height: 4)
            }
            HStack(spacing: 4) {
                Text(window.footLeft).lineLimit(1)
                Spacer(minLength: 2)
                if let right = window.footRight { Text(right).lineLimit(1) }
            }
            .font(.num(Theme.fontSize(10)))
            .foregroundStyle(Theme.tTertiary)
        }
    }
}

/// 一组窗口：前两个大号并排，其余小字逐行。
private struct AccountWindowsView: View {
    var windows: [AccountWindow]
    var tint: Color

    var body: some View {
        let main = Array(windows.prefix(2))
        let rest = Array(windows.dropFirst(2))
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 16) {
                ForEach(main) { AccountBigMeter(window: $0, tint: tint) }
            }
            ForEach(rest) { AccountSmallMeter(window: $0, tint: tint) }
        }
    }
}

/// 配速预警：按现在的速度撑不到重置时才出现一行（与总览「预计 X 后用尽」同一套算法）。
private struct AccountPaceLine: View {
    var windows: [AccountWindow]

    static func warning(_ windows: [AccountWindow], now: Double = Date().timeIntervalSince1970)
        -> (title: String, minutes: Double, tone: QuotaPace.Tone)? {
        for w in windows where !w.stale {
            guard let remaining = w.remaining, let reset = w.reset, let total = w.minutes else { continue }
            let minutesToReset = (Double(reset) - now) / 60
            guard let pace = QuotaPace.evaluate(remainingPct: remaining, minutesToReset: minutesToReset, windowMinutes: total),
                  !pace.lastsUntilReset, let left = pace.minutesUntilDepleted else { continue }
            return (w.title, left, pace.tone)
        }
        return nil
    }

    var body: some View {
        if let w = Self.warning(windows) {
            HStack(spacing: 5) {
                Image(systemName: "speedometer").font(.system(size: Theme.fontSize(10.5)))
                Text(L("%@ · 预计 %@ 后用尽", w.title, QuotaPace.duration(minutes: w.minutes)))
            }
            .font(.system(size: Theme.fontSize(11)))
            .foregroundStyle(w.tone == .crit ? Theme.warnRed : Theme.warnOrange)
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

/// 离屏截图开关（不改用户设置）。
enum AccountsShot {
    static let expand = ProcessInfo.processInfo.environment["TOKEI_ACCOUNT_EXPAND"] == "1"
}

/// 可展开的一行：图标 + 标题 + 右侧摘要 + 箭头（收起朝右、展开朝下，和系统的展开三角一致）。整行可点。
struct AccountDisclosureRow<Summary: View>: View {
    var icon: String
    var iconColor: Color
    var title: String
    @Binding var expanded: Bool
    @ViewBuilder var summary: () -> Summary

    var body: some View {
        // 统一折叠组件的标题行（Disclosure.swift）：整行可点、悬停 / 按下有底色，箭头同一种。
        Button { Disclosure.toggle($expanded) } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: Theme.fontSize(11.5), weight: .semibold))
                    .foregroundStyle(iconColor)
                    // 两行图标放在同一宽度的格子里居中，标题左边对齐（原 16pt 放不下较宽的符号，会贴到文字上）。
                    .frame(width: Theme.fontSize(18))
                Text(title).font(.system(size: Theme.fontSize(12.5), weight: .semibold)).foregroundStyle(Theme.tPrimary)
                Spacer(minLength: 6)
                summary()
                DisclosureChevron(open: expanded)
            }
            .frame(minHeight: 30)
        }
        .buttonStyle(DisclosureHeaderStyle())
    }
}

/// 卡片里的分组：浅底圆角容器，行之间细分隔线；内容左右和卡片内容对齐（不再缩进）。
struct AccountInsetGroup<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.controlFill.opacity(0.7)))
    }
}

private struct CardDivider: View {
    var body: some View { Rectangle().fill(Theme.separator).frame(height: 0.5) }
}

// MARK: - Codex

struct CodexAccountCard: View {
    var codex: CodexStat
    var now: Int = Int(Date().timeIntervalSince1970)

    /// 有任何可显示的东西才出这张卡（没装 Codex 的人不用看到一张空卡）。
    static func hasContent(_ c: CodexStat) -> Bool {
        c.p5 != nil || c.pw != nil || c.account != nil || c.plan != nil
    }

    private var windows: [AccountWindow] {
        [AccountWindow(id: "5h", title: "5h", remaining: remainingPercent(codex.p5), reset: codex.r5, tier: 0,
                       stale: codex.p5_stale == true, minutes: 300),
         AccountWindow(id: "week", title: L("周"), remaining: remainingPercent(codex.pw), reset: codex.rw, tier: 1,
                       stale: codex.pw_stale == true, minutes: 10_080)]
    }

    var body: some View {
        Card(tint: Theme.codex) {
            VStack(alignment: .leading, spacing: 10) {
                ToolCardHeader(mark: .tool(.codex), name: "Codex") { EmptyView() }
                AccountIdentityLine(identity: codex.account?.email, plan: codex.plan, tint: Theme.codex,
                                    status: (L("当前"), Theme.okGreen))
                if codex.p5 == nil && codex.pw == nil {
                    CardNote(text: L("还没读到额度"))
                } else {
                    AccountWindowsView(windows: windows, tint: Theme.codex)
                    AccountPaceLine(windows: windows)
                }
                if let state = CodexSubscriptionState.resolve(until: codex.account?.subscription_until, now: now,
                                                  quotaFresh: (codex.p5 != nil && codex.p5_stale != true) || (codex.pw != nil && codex.pw_stale != true)),
                   let until = codex.account?.subscription_until {
                    SubscriptionStrip(state: state, until: until)
                }
                UpdatedLine(updated: codex.q_updated)
                CardDivider()
                CodexWakeRows(email: codex.account?.email)
            }
        }
    }
}

/// 订阅有效期条：绿（正常）、橙（≤3 天）、红（已过期）。天数和到期日都显示。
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
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(color.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(color.opacity(0.28), lineWidth: 0.5))
    }

    private static func format(_ epoch: Int) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(epoch)))
    }
}

// MARK: - Claude（多账号：卡头分段控件；自动唤醒与会话同步跟着所选账号走）

struct ClaudeAccountsCard: View {
    var claude: ClaudeStat
    @ObservedObject var sync: AccountSync
    /// 对调编号、改了邮箱 / 套餐之后让面板重读一次。
    var onChange: () -> Void = {}
    /// 离屏截图用 `TOKEI_ACCOUNT_SEGMENT=1` 预先选中某个账号（看没登录那一页的样子）；平时为 nil，跟随当前登录。
    @State private var picked: Int? = ProcessInfo.processInfo.environment["TOKEI_ACCOUNT_SEGMENT"].flatMap { Int($0) }
    /// 自动唤醒、会话同步两行默认收起（方案 C）；离屏截图用 `TOKEI_ACCOUNT_EXPAND=1` 看展开的样子。
    @AppStorage("accountsClaudeWakeExpanded") private var wakeExpanded = AccountsShot.expand
    @AppStorage("accountsClaudeSyncExpanded") private var syncExpanded = AccountsShot.expand
    @AppStorage("accountsClaudeManageExpanded") private var manageExpanded = AccountsShot.expand

    var body: some View {
        // 当前登录的账号排第一（最左边），其余按编号；换号后新登录的自动挪到第一个。
        let all = claude.accounts ?? []
        let order = AccountSegment.order(numbers: all.map(\.number), live: all.filter(\.live).map(\.number))
        let accounts = order.compactMap { n in all.first { $0.number == n } }
        let shown = AccountSegment.shown(numbers: accounts.map(\.number),
                                         live: accounts.filter(\.live).map(\.number), picked: picked)
        Card(tint: Theme.claude) {
            VStack(alignment: .leading, spacing: 10) {
                ToolCardHeader(mark: .tool(.claude), name: "Claude") {
                    if accounts.count >= 2, let shown {
                        ChoiceSegmented(options: accounts.map { ($0.number, $0.live ? L("当前") : L("未登录")) },
                                        selection: Binding(get: { shown }, set: { v in withAnimation(Motion.page) { picked = v } }),
                                        badge: { $0 })
                            .frame(width: 168)
                    } else {
                        Text(L("读自本机缓存")).font(.system(size: Theme.fontSize(10.5))).foregroundStyle(Theme.tTertiary)
                    }
                }
                if accounts.count >= 2, let account = accounts.first(where: { $0.number == shown }) {
                    accountBody(account)
                        .id(account.number)
                        .transition(.opacity)
                    // 下面两行属于整个 Claude（两个账号共用），切换账号时不动。
                    CardDivider()
                    sharedRows(accounts)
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

    private func accountBody(_ a: ClaudeAccountStat) -> some View {
        let list = windows(q5: a.q5, r5: a.q5_reset, s5: a.q5_stale == true,
                           q7: a.q7, r7: a.q7_reset, s7: a.q7_stale == true,
                           qf: a.qf, rf: a.qf_reset, sf: a.qf_stale == true,
                           readAt: a.live ? nil : a.q_updated)
        return VStack(alignment: .leading, spacing: 10) {
            AccountIdentityLine(identity: a.email ?? L("账号 %@", "\(a.number)"), plan: a.plan, tint: Theme.claude,
                                status: a.live ? (L("当前登录"), Theme.okGreen) : (L("未登录"), Theme.warnOrange))
            AccountWindowsView(windows: list, tint: Theme.claude)
            if a.live { AccountPaceLine(windows: list) }
            UpdatedLine(updated: a.q_updated)
        }
    }

    /// 方案 C：「自动唤醒」「会话同步」各收成一行摘要，点开是对齐两边的分组（苹果分组列表的写法：组 + 组下说明）。
    /// 同步进行中、完成或失败时会话同步自动展开，进度不会被收起来。
    @ViewBuilder
    private func sharedRows(_ accounts: [ClaudeAccountStat]) -> some View {
        let slots = accounts.compactMap { AutoWakeAccountRow.slot(forOrg: $0.org, number: $0.number) }
        let target = accounts.first { !$0.live }?.number
        let syncBusy = sync.phase != .idle
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 0) {
                AccountDisclosureRow(icon: "clock.arrow.circlepath", iconColor: .teal, title: L("自动唤醒"),
                                     expanded: $wakeExpanded) {
                    AutoWakeSummary(slots: slots)
                }
                DisclosureReveal(open: wakeExpanded) {
                    AutoWakeGroup(slots: slots).padding(.top, 4).padding(.bottom, 4)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                AccountDisclosureRow(icon: "arrow.triangle.2.circlepath", iconColor: .indigo, title: L("会话同步"),
                                     expanded: Binding(get: { syncExpanded || syncBusy }, set: { syncExpanded = $0 })) {
                    ClaudeSessionSyncChip(sync: sync)
                }
                DisclosureReveal(open: syncExpanded || syncBusy) {
                    ClaudeSessionSyncSection(sync: sync, target: target, showsHeader: false)
                        .padding(.top, 8)
                }
            }
            // 账号管理：编号、邮箱 / 套餐、总览里隐藏未登录（2026-11-26 从设置页「Claude 账号」搬来，一样东西只有一个家）。
            VStack(alignment: .leading, spacing: 0) {
                AccountDisclosureRow(icon: "person.text.rectangle", iconColor: .blue, title: L("账号管理"),
                                     expanded: $manageExpanded) {
                    Text(L("编号、邮箱 / 套餐")).font(.system(size: Theme.fontSize(10.5))).foregroundStyle(Theme.tTertiary)
                }
                DisclosureReveal(open: manageExpanded) {
                    ClaudeAccountManageGroup(accounts: accounts, onChange: onChange).padding(.top, 4).padding(.bottom, 4)
                }
            }
        }
    }

    @ViewBuilder
    private var singleAccountBody: some View {
        if claude.q5 != nil || claude.q7 != nil {
            let list = windows(q5: claude.q5, r5: claude.q5_reset, s5: claude.q5_stale == true,
                               q7: claude.q7, r7: claude.q7_reset, s7: claude.q7_stale == true,
                               qf: claude.qf, rf: claude.qf_reset, sf: claude.qf_stale == true, readAt: nil)
            AccountWindowsView(windows: list, tint: Theme.claude)
            AccountPaceLine(windows: list)
            UpdatedLine(updated: claude.q_updated)
        } else {
            CardNote(text: L("还没读到额度"))
        }
        CardDivider()
        AutoWakeCardBlock()
        CardDivider()
        ClaudeSessionSyncSection(sync: sync, target: nil)
    }
}

/// Claude 卡「账号管理」展开后的内容：每个账号一行（编号、登录状态、邮箱 / 套餐，可编辑），两个账号时可对调编号，
/// 加上「总览里隐藏未登录的账号」。存储和副作用与原来设置页的「Claude 账号」完全一样。
struct ClaudeAccountManageGroup: View {
    var accounts: [ClaudeAccountStat]
    var onChange: () -> Void
    @AppStorage("claudeHideSignedOut") private var hideSignedOut = false

    var body: some View {
        let sorted = accounts.sorted { $0.number < $1.number }
        VStack(alignment: .leading, spacing: 6) {
            AccountInsetGroup {
                ForEach(Array(sorted.enumerated()), id: \.element.id) { index, a in
                    if index > 0 { Rectangle().fill(Theme.separator).frame(height: 0.5).padding(.leading, 24) }
                    HStack(spacing: 8) {
                        AccountBadge(number: a.number, tint: Theme.claude, size: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(a.live ? L("当前登录") : L("未登录"))
                                .font(.system(size: Theme.fontSize(11.5)))
                                .foregroundStyle(a.live ? Theme.okGreen : Theme.warnOrange)
                            Text(Self.profileLine(a))
                                .font(.num(Theme.fontSize(9.5)))
                                .foregroundStyle(Theme.tTertiary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        PanelView.settingsActionButton(icon: "pencil", title: L("邮箱 / 套餐")) {
                            ClaudeAccountProfileEditor.present(for: a) { onChange() }
                        }
                    }
                    .padding(.vertical, 8)
                }
                if sorted.count == 2 {
                    Rectangle().fill(Theme.separator).frame(height: 0.5)
                    HStack {
                        Text(L("编号按第一次读到的先后排"))
                            .font(.system(size: Theme.fontSize(10)))
                            .foregroundStyle(Theme.tSecondary)
                        Spacer(minLength: 8)
                        PanelView.settingsActionButton(icon: "arrow.left.arrow.right", title: L("对调编号")) {
                            let swapped = ClaudeAccounts.mutate { registry in
                                ClaudeAccounts.swapNumbers(sorted[0].org, sorted[1].org, in: &registry)
                            }
                            if swapped { onChange() }
                        }
                    }
                    .padding(.vertical, 8)
                }
                Rectangle().fill(Theme.separator).frame(height: 0.5)
                HStack {
                    Text(L("总览里隐藏未登录的账号"))
                        .font(.system(size: Theme.fontSize(11)))
                        .foregroundStyle(Theme.tPrimary)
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

    /// 账号行的第二行：填了邮箱 / 套餐就显示它们，没填显示组织 ID 前 8 位。
    static func profileLine(_ a: ClaudeAccountStat) -> String {
        let parts = [a.email, a.plan?.uppercased()].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? L("组织 %@", String(a.org.prefix(8)) + "…") : parts.joined(separator: " · ")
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
                ToolCardHeader(mark: .mask("grok", Theme.tPrimary), name: "Grok") {
                    switch state {
                    case .reading:
                        if let plan = grok.plan, !plan.isEmpty { AccountChip(text: plan, color: Theme.grok) }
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
                    let list = [AccountWindow(id: "cycle", title: L("本周期额度"), remaining: remainingPercent(grok.pct),
                                              reset: grok.reset, tier: 0, stale: grok.stale == true, minutes: nil)]
                    AccountWindowsView(windows: list, tint: Theme.grok)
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

    private func statusText(_ text: String, color: Color) -> some View {
        Text(text).font(.system(size: Theme.fontSize(11.5), weight: .medium)).foregroundStyle(color)
    }

    private var openSettingsButton: some View {
        Button(action: onOpenSettings) {
            Text(L("去设置开启"))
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
        let list = windows.enumerated().map { i, w in
            AccountWindow(id: w.id.isEmpty ? "w\(i)" : w.id, title: w.title, remaining: remainingPercent(w.used_pct),
                          reset: w.reset, tier: i, stale: quota.stale, minutes: w.window_minutes.map(Double.init))
        }
        Card(tint: Theme.grokBot) {
            VStack(alignment: .leading, spacing: 10) {
                ToolCardHeader(mark: .mask("grok", Theme.grokBot), name: "Grok Bot") {
                    if let plan = quota.plan, !plan.isEmpty { AccountChip(text: plan, color: Theme.grokBot) }
                }
                if let account = quota.account, !account.isEmpty {
                    AccountIdentityLine(identity: account, plan: nil, tint: Theme.grokBot)
                }
                if list.isEmpty {
                    CardNote(text: quota.available ? L("还没读到额度")
                                                   : L("官方数据暂时不可用，Tokei 将自动重试"))
                } else {
                    AccountWindowsView(windows: list, tint: Theme.grokBot)
                    AccountPaceLine(windows: list)
                }
                UpdatedLine(updated: quota.updated)
            }
        }
    }
}

// MARK: - Antigravity 账号卡（agy 命令行 / 桌面版）

/// 两组模型（Gemini；Claude · GPT）各有 5h 与周两个窗口：分两小组，组内 5h 在左、周在右。
struct AntigravityAccountCard: View {
    var quota: ProviderQuotaStat

    /// 读到过额度、或有账号信息才出这张卡（没装 Antigravity 的人不用看到空卡）。
    static func isVisible(_ q: ProviderQuotaStat) -> Bool {
        q.available || q.account != nil || q.plan != nil
    }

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
            let matching = quota.windows.filter { w in
                w.id.hasPrefix(spec.prefix) && w.usage_known && w.used_pct != nil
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
                guard let used = w.used_pct else { return nil }
                let is5h = w.id.hasSuffix("-5h")
                let title: String = w.id == "antigravity-gemini-argon-weekly"
                    ? L("Gemini 4 Argon 周")
                    : (is5h ? "5h" : L("周"))
                let minutes = Double(w.window_minutes ?? (is5h ? 300 : 10_080))
                return AccountWindow(id: w.id, title: title, remaining: remainingPercent(used), reset: w.reset,
                                     tier: is5h ? 0 : 1, stale: quota.stale, minutes: minutes)
            }
            if !list.isEmpty {
                result.append(Group(id: spec.key, title: spec.title, windows: list))
            }
        }
        return result
    }

    var body: some View {
        let groups = groups
        Card(tint: Theme.gemini) {
            VStack(alignment: .leading, spacing: 10) {
                ToolCardHeader(mark: .tool(.antigravity), name: "Antigravity") {
                    if let plan = quota.plan, !plan.isEmpty { AccountChip(text: plan, color: Theme.gemini) }
                }
                if let account = quota.account, !account.isEmpty {
                    AccountIdentityLine(identity: account, plan: nil, tint: Theme.gemini,
                                        status: quota.stale ? (L("读数已过期"), Theme.warnOrange) : (L("当前"), Theme.okGreen))
                }
                if groups.isEmpty {
                    CardNote(text: quota.available ? L("还没读到额度")
                                                   : L("还没读到额度。agy 没在运行，或本机服务暂时读不到；打开 agy 后会自动读取。"))
                } else {
                    ForEach(groups) { group in
                        Text(group.title)
                            .font(.system(size: Theme.fontSize(11.5), weight: .semibold))
                            .foregroundStyle(Theme.tSecondary)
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
                UpdatedLine(updated: quota.updated)
            }
        }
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
