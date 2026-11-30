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
struct ToolCardHeader<Trailing: View>: View {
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
struct AccountIdentityLine: View {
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

func remainingPercent(_ used: Double?) -> Double? { used.map { 100 - $0 } }

/// 大号窗口：标签 → 细体大数字 → 细条 → 「倒计时 … 重置时刻」。两个并排时每一行等高，左右对齐。
struct AccountBigMeter: View {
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
struct AccountSmallMeter: View {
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
struct AccountWindowsView: View {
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
struct AccountPaceLine: View {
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

struct UpdatedLine: View {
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

struct CardNote: View {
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

