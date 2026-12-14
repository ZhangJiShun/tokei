import Charts
import SwiftUI

private extension QuotaHistoryTool {
    var tint: Color {
        Theme.toolColor(for: rawValue)
    }
}

enum QuotaHistorySpan: Int, CaseIterable, Identifiable {
    case hour = 1
    case sixHours = 6
    case day = 24
    case week = 168
    case month = 720
    case year = 8760

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .hour: return "1h"
        case .sixHours: return "6h"
        case .day: return "24h"
        case .week: return L("1周")
        case .month: return L("1月")
        case .year: return L("1年")
        }
    }
    var axisStride: Int {
        switch self {
        case .hour: return 1
        case .sixHours: return 2
        case .day: return 6
        case .week: return 24
        default: return 24
        }
    }
    /// 跨度超过一天时,每个刻度都写 HH:mm 会重复出现 00:00,改标日期。
    var axisShowsDate: Bool { rawValue >= 168 }
    /// 额度% 快照只留 7 天,再长的跨度没有曲线可画,改用账本里的每日消耗。
    var showsDailyTokens: Bool { self == .month || self == .year }
    var days: Int { max(rawValue / 24, 1) }
}

private struct QuotaHistoryFrame {
    var key: String
    var now: Date
    var start: Date
    var projection: QuotaHistoryProjection
    var latestRecovery: QuotaChangeEvent?
    /// 每天用了多少额度。取本机留着的全部快照（最多 7 天），不跟着上面的跨度走，
    /// 否则选 24h 时只剩今天和半个昨天。
    var daily: [QuotaDailyConsumption]
}

final class QuotaHistorySelectionState: ObservableObject {
    @Published var tool: QuotaHistoryTool = .claude
    @Published var account: String?
    @Published var span: QuotaHistorySpan = .day
    @Published var cycleTool: String?
    @Published var expandedCycleHistory: Set<String> = []
}

struct QuotaHistoryView: View, Equatable {
    static func == (lhs: QuotaHistoryView, rhs: QuotaHistoryView) -> Bool {
        lhs.history === rhs.history && lhs.accounts == rhs.accounts && lhs.selection === rhs.selection
    }
    private static let collapsedCycleLimit = 8

    @ObservedObject var history: QuotaHistoryStore
    /// 桌面版登录了多个 Claude 账号时的账号列表（两个以上才有）；周期卡、轨迹按它拆开。
    var accounts: [ClaudeAccountStat] = []
    @ObservedObject private var selection: QuotaHistorySelectionState
    let onLoad: () -> Void
    @ObservedObject private var detail = QuotaDetailRepository.shared
    /// 上次因为页面显示出来而去拉明细的时间（见 body 末尾的 onPageShown）。
    @State private var loadRequestedAt = Date.distantPast
    @State private var frameCache = FrameCache()

    init(history: QuotaHistoryStore,
         accounts: [ClaudeAccountStat] = [],
         selection: QuotaHistorySelectionState = QuotaHistorySelectionState(),
         onLoad: @escaping () -> Void) {
        self.history = history
        self.accounts = accounts
        self._selection = ObservedObject(wrappedValue: selection)
        self.onLoad = onLoad
    }

    private var tool: QuotaHistoryTool {
        get { selection.tool }
        nonmutating set { selection.tool = newValue }
    }

    private var account: String? {
        get { selection.account }
        nonmutating set { selection.account = newValue }
    }

    private var span: QuotaHistorySpan {
        get { selection.span }
        nonmutating set { selection.span = newValue }
    }

    private var cycleTool: String? {
        get { selection.cycleTool }
        nonmutating set { selection.cycleTool = newValue }
    }

    private var expandedCycleHistory: Set<String> {
        get { selection.expandedCycleHistory }
        nonmutating set { selection.expandedCycleHistory = newValue }
    }

    /// `makeFrame` 的结果按输入记一份：换上这一页时 body 会算好几遍（2026-12-03 采样：每遍要扫一遍全部额度快照，
    /// 选了账号时还要读一次换号记录文件），输入没变就直接用。时间按 30 秒一档，曲线右端照样跟着走。
    private final class FrameCache {
        var key = ""
        var frame: QuotaHistoryFrame?
    }

    /// 有周期数据的工具,固定顺序 —— 免得刷新一次卡片就换个位置。
    private var cycleTools: [String] {
        let present = Set((detail.payload?.cycles ?? []).map(cycleKey))
        var keys: [String] = []
        for id in ["antigravity"] + ActivityTool.cycleTools.map(\.id) {
            if id == "claude" {
                // 多账号：每个账号一个键（claude#1、claude#2…），按编号排。
                // 当前登录的账号排最前，其余按编号。
                keys += present.filter { $0 == "claude" || $0.hasPrefix("claude#") || $0.hasPrefix("claude@") }
                    .sorted { lhs, rhs in
                        let l = (accountStat(forKey: lhs)?.live == true ? 0 : 1, lhs)
                        let r = (accountStat(forKey: rhs)?.live == true ? 0 : 1, rhs)
                        return l < r
                    }
            } else if present.contains(id) {
                keys.append(id)
            }
        }
        return keys
    }

    /// 周期属于哪块卡：普通周期就是工具 id；Claude 多账号的周期按账号编号分（claude#1），编号对不上用组织 ID 前缀。
    private func cycleKey(_ cycle: QuotaCycle) -> String {
        guard let org = cycle.account else { return cycle.tool }
        if let number = accounts.first(where: { $0.org == org })?.number { return "\(cycle.tool)#\(number)" }
        return "\(cycle.tool)@\(org.prefix(8))"
    }

    private func accountNumber(forKey key: String) -> Int? {
        guard let hash = key.firstIndex(of: "#") else { return nil }
        return Int(key[key.index(after: hash)...])
    }

    private func accountStat(forKey key: String) -> ClaudeAccountStat? {
        accountNumber(forKey: key).flatMap { number in accounts.first { $0.number == number } }
    }

    private var visibleCycleTools: [String] {
        guard let cycleTool, cycleTools.contains(cycleTool) else { return cycleTools }
        return [cycleTool]
    }

    /// window：Antigravity 按模型组（窗口 id）分开取；其余工具传 nil。
    private func currentCycle(_ tool: String, window: String? = nil) -> QuotaCycle? {
        (detail.payload?.cycles ?? []).first {
            cycleKey($0) == tool && $0.current && (window == nil || $0.window_id == window)
        }
    }

    private func completedCycles(_ tool: String, window: String? = nil) -> [QuotaCycle] {
        (detail.payload?.cycles ?? [])
            .filter { cycleKey($0) == tool && !$0.current && (window == nil || $0.window_id == window) }
            .sorted { $0.start > $1.start }
    }

    /// Antigravity 的额度按模型组分开算（Gemini 模型 / Claude·GPT 模型），每组一块卡，都直接放出来。
    private var antigravityCycleWindows: [AntigravityHistoryWindow] {
        let present = Set((detail.payload?.cycles ?? []).filter { $0.tool == "antigravity" }.compactMap(\.window_id))
        return AntigravityHistoryWindow.allCases.filter { present.contains($0.rawValue) }
    }

    /// 额度轨迹里有读数的 Antigravity 模型组；一个都没有时按 Gemini、Claude/GPT 两组占位。
    private var antigravityHistoryWindows: [AntigravityHistoryWindow] {
        let available = AntigravityHistoryWindow.allCases.filter { window in
            history.points.contains { $0.antigravityRemaining?[window.rawValue] != nil }
        }
        return available.isEmpty ? [.geminiWeek, .thirdPartyWeek] : available
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            cycleSection.staggerIn(0)
            controls.staggerIn(1)
            if span.showsDailyTokens {
                dailyTokensSection.staggerIn(2)
            } else {
                quotaCurveSection.staggerIn(2)
            }
            footnote.staggerIn(3)
        }
        // 额度页真正显示出来才去拉一遍明细（会跑一次采集脚本）：常驻页切回来不会再有 onAppear，还在后面先排着、没人看时也不拉。
        // 最多 30 秒拉一次：统计页里「用量 → 额度」来回切、从别的页很快切回来都算显示，不必每次都跑脚本，明细最多旧 30 秒。
        .onPageShown {
            guard Date().timeIntervalSince(loadRequestedAt) > 30 else { return }
            loadRequestedAt = Date()
            onLoad()
        }
    }

    @ViewBuilder
    private var quotaCurveSection: some View {
        let frame = makeFrame()
        Card(tint: tool.tint) {
            VStack(alignment: .leading, spacing: 12) {
                summary(frame.projection)
                if let recovery = frame.latestRecovery {
                    recoveryNotice(recovery, start: frame.start)
                }
                if frame.projection.lineData.isEmpty {
                    emptyState
                } else {
                    quotaChart(frame)
                }
            }
        }
        dailyConsumptionSection(frame.daily)
        changesSection(frame.projection)
        if tool != .antigravity { activitySection(frame.projection) }
    }

    private func recoveryNotice(_ event: QuotaChangeEvent, start: Date) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.up.circle.fill")
                .foregroundStyle(seriesColor(for: event.window))
            VStack(alignment: .leading, spacing: 3) {
                Text(event.isFullRecovery ? L("最近回满") : L("最近回升"))
                    .font(.system(size: Theme.fontSize(10.5), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                Text("\(Self.eventTimeFormatter.string(from: event.timestamp)) · \(L(event.window)) · \(String(format: "%.0f%% → %.0f%%", event.previousRemaining, event.remaining))")
                    .font(.num(Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tSecondary)
            }
            Spacer(minLength: 4)
            if event.timestamp < start {
                Button(L("查看曲线")) { span = .week }
                    .font(.system(size: Theme.fontSize(10), weight: .semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(tool.tint)
            }
        }
        .padding(10)
        .background(tool.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    /// 每天用掉了周额度的多少个百分点（issue #85）。Claude 看周 · 全部，其余工具只有一个窗口，取第一个。
    /// Grok 只有「额度」一个窗口，按下标 1 取会越界闪退，所以不能写死下标。
    /// Antigravity 每个模型组各列一份。
    @ViewBuilder
    private func dailyConsumptionSection(_ daily: [QuotaDailyConsumption]) -> some View {
        let names = tool.windowNames
        let windows = tool == .antigravity ? antigravityHistoryWindows.map(\.title)
            : [tool == .claude && names.count > 1 ? names[1] : (names.first ?? "")]
        ForEach(windows, id: \.self) { window in
            dailyConsumptionRows(daily, window: window)
        }
    }

    @ViewBuilder
    private func dailyConsumptionRows(_ daily: [QuotaDailyConsumption], window: String) -> some View {
        let rows = Array(daily.filter { $0.window == window }.prefix(7))
        if !rows.isEmpty {
            let largest = max(rows.map(\.consumed).max() ?? 0, 0.1)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(L("每天用了多少额度"))
                        .font(.system(size: Theme.fontSize(12), weight: .bold))
                        .foregroundStyle(Theme.tPrimary)
                    Text(L(window))
                        .font(.system(size: Theme.fontSize(9.5), weight: .semibold))
                        .foregroundStyle(seriesColor(for: window))
                }
                ForEach(rows) { row in
                    HStack(spacing: 8) {
                        Text(Calendar.current.isDateInToday(row.dayStart)
                             ? L("今天") : Self.dayFormatter.string(from: row.dayStart))
                            .font(.num(Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tTertiary)
                            .frame(width: 40, alignment: .leading)
                        GeometryReader { proxy in
                            Capsule()
                                .fill(seriesColor(for: row.window).opacity(row.isComplete ? 0.85 : 0.4))
                                .frame(width: max(2, proxy.size.width * CGFloat(row.consumed / largest)))
                        }
                        .frame(width: 96, height: 7)
                        Text(row.isComplete
                             ? String(format: "%.1f%%", row.consumed)
                             : L("约 %@", String(format: "%.1f%%", row.consumed)))
                            .font(.num(Theme.fontSize(10.5), .semibold))
                            .foregroundStyle(Theme.tPrimary)
                            .frame(width: 64, alignment: .trailing)
                        if row.refills > 0 {
                            Text(L("回升 ×%@", row.refills))
                                .font(.system(size: Theme.fontSize(9)))
                                .foregroundStyle(Theme.tTertiary)
                                .tip(L("当天额度回升的次数（滚动窗口里旧用量过期时会回升）"))
                        }
                        Spacer()
                    }
                }
            }
        }
    }

    private var footnote: some View {
        Text(span.showsDailyTokens
             ? L("长跨度画的是每日真实 token 消耗，已合并所有设备的账本（CLI 清理旧日志也不缩水）；额度百分比快照只保留 7 天，画不了这么长。")
             : tool == .antigravity
             ? L("Antigravity 额度来自本机定时快照；不同额度窗口分别记录，缺失或过期读数会跳过。历史从开始采集后逐步积累。")
             : L("额度曲线来自本机定时快照；每日用量是当天剩余额度下降之和，回升不抵扣，当天有一头没采到的标「约」；模型标记来自同一分钟内本地会话 token 增量，仅表示相关活动，不等同于官方逐模型扣费归因。")
                + (effectiveAccount != nil ? " " + L("多账号时每个账号只有它登录期间的采样，没登录的时段曲线保持最后一次读数。") : ""))
            .font(.system(size: Theme.fontSize(9.5)))
            .foregroundStyle(Theme.tTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - 额度周期消耗

    private var cycleSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            cycleHeader
            if detail.payload == nil {
                // 周额度还在读：先占住位置，读到后骨架淡出、卡片浮现。
                SkeletonBlock(height: 124, radius: Theme.cardRadius).transition(.opacity)
                SkeletonBlock(height: 124, radius: Theme.cardRadius).transition(.opacity)
            } else if visibleCycleTools.isEmpty {
                Card(tint: Theme.codex) {
                    cyclePlaceholder(L("所有订阅的额度重置时间都拿不到，定位不了周期"))
                }
            } else {
                // 卡片按位置认（第 1 张、第 2 张…）：切工具时第 1 张原地换内容——上半部分的值快速淡换、环长短；
                // 进出「全部」时多出来 / 少掉的卡直接到位，排版不做动画（2026-11-17 定稿「建议版」）。
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(visibleCycleTools.enumerated()), id: \.offset) { _, tool in
                        cycleGroup(tool)
                    }
                }
            }
            if cycleTool == nil {
                ForEach(missingTools, id: \.self) { tool in
                    Text(missingHint(tool))
                        .font(.system(size: Theme.fontSize(9)))
                        .foregroundStyle(Theme.tTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .animation(Motion.page, value: detail.payload == nil)
    }

    private var cycleHeader: some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("一个额度周期用了多少"))
                    .font(.system(size: Theme.fontSize(14), weight: .bold))
                    .foregroundStyle(Theme.tPrimary)
                Text(cycleSubtitle)
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
            if cycleTools.count > 1 {
                ChoiceSegmented(
                    options: [(id: String?.none, label: L("全部"))]
                        + cycleTools.map { (id: String?.some($0), label: cycleName($0)) },
                    selection: $selection.cycleTool, capsule: true,
                    badge: { $0.flatMap { accountNumber(forKey: $0) } })
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var cycleSubtitle: String {
        var text = L("从上次额度重置算到下次重置")
        if let devices = detail.payload?.devices, devices.count > 1, cycleTool != "antigravity" {
            text += L(" · %@ 台设备已合并", devices.count)
        }
        // 首屏是上次落盘的缓存,刷新完会自己变,标出来免得误当成实时值。
        if detail.refreshing && detail.payload != nil {
            text += L(" · 更新中")
        }
        return text
    }

    /// 一个 harness 一块:当前周期和历史周期共用同一张卡片。Antigravity 每个模型组一块，依次排开。
    @ViewBuilder
    private func cycleGroup(_ tool: String) -> some View {
        if tool == "antigravity" {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(antigravityCycleWindows) { window in
                    cycleWindowGroup(tool, window: window)
                }
            }
        } else {
            cycleWindowGroup(tool, window: nil)
        }
    }

    @ViewBuilder
    private func cycleWindowGroup(_ tool: String, window: AntigravityHistoryWindow?) -> some View {
        let past = completedCycles(tool, window: window?.rawValue)
        let tint = window.map(antigravityTint) ?? cycleTint(tool)
        let historyKey = window.map { "\(tool):\($0.rawValue)" } ?? tool
        let historyName = window.map { "Antigravity · \(L($0.title))" } ?? cycleName(tool)
        if let cycle = currentCycle(tool, window: window?.rawValue) {
            Card(tint: tint) {
                VStack(alignment: .leading, spacing: 12) {
                    cycleCard(cycle)
                    if !past.isEmpty {
                        Divider()
                            .overlay(tint.opacity(0.18))
                        completedCyclesSection(tool, past, compactTitle: true, key: historyKey, name: historyName)
                    }
                }
            }
        } else if !past.isEmpty {
            Card(tint: tint) {
                completedCyclesSection(tool, past, compactTitle: false, key: historyKey, name: historyName)
            }
        }
    }

    /// Antigravity 的 Claude/GPT 模型组用 Claude 色，和额度轨迹里那条线一致；其余用工具色。
    private func antigravityTint(_ window: AntigravityHistoryWindow) -> Color {
        window == .thirdPartyWeek ? Theme.claude : cycleTint("antigravity")
    }

    /// 拿不到额度读数的工具 —— 周期切不出来,得告诉用户怎么把它找回来。
    private var missingTools: [String] {
        detail.payload?.missing ?? []
    }

    /// 拿不到额度读数时怎么找回来。有专门说法的工具写在这里；没有的用通用一句，新工具不用改这里。
    private func missingHint(_ tool: String) -> String {
        switch tool {
        case "claude":
            return L("Claude Code 还没有周额度卡片：可打开 Claude Desktop 的 Usage 页面，")
                + L("或在「账号」页完成命令行登录。")
        case "grok":
            return L("Grok 还没有额度卡片：登录一次 grok.com 让 Tokei 抓到额度读数。")
        case "codex":
            return L("Codex 还没有周额度卡片：跑一次 codex 让它刷新额度读数。")
        default:
            return L("%@ 还没有周额度卡片：用一次它，让 Tokei 读到额度。", cycleName(tool))
        }
    }

    private func cycleCard(_ cycle: QuotaCycle) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 8) {
                let title = cycle.tool == "antigravity"
                    ? "Antigravity · \(L10n.data(cycle.window_title ?? ""))"
                    : cycle.isMonthly ? L("%@ 月额度", cycleName(cycle.tool))
                    : L("%@ 周额度", cycleName(cycle.tool))
                Text(title)
                    .font(.system(size: Theme.fontSize(12), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                    .swapTransition(title)
                if let number = accountNumber(forKey: cycleKey(cycle)) {
                    AccountBadge(number: number, tint: cycleTint(cycle.tool))
                    if let stat = accountStat(forKey: cycleKey(cycle)) {
                        Text(stat.live ? L("当前登录") : L("未登录"))
                            .font(.system(size: Theme.fontSize(10), weight: .medium))
                            .foregroundStyle(stat.live ? Theme.okGreen : Theme.warnOrange)
                    }
                }
                Spacer()
                Text(L("%@ 后重置", Fmt.countdown(cycle.end)))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .swapTransition(Fmt.countdown(cycle.end))
            }
            HStack(alignment: .center, spacing: 16) {
                if let used = cycle.used_pct {
                    cycleRing(used, tint: cycle.window_id == AntigravityHistoryWindow.thirdPartyWeek.rawValue ? Theme.claude : cycleTint(cycle.tool))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("这个周期已经用了"))
                        .font(.system(size: Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                    let usedText = cycle.tokensKnown ? (cycle.approx ? "≈" : "") + Fmt.human(cycle.tokens) : "—"
                    Text(usedText)
                        .font(.num(Theme.fontSize(22), .medium))
                        .foregroundStyle(cycle.tokensKnown ? Theme.tPrimary : Theme.tTertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .swapTransition(usedText)
                    if let cost = cycle.costLabel {
                        Text("≈ \(cost)")
                            .font(.num(Theme.fontSize(11), .semibold))
                            .foregroundStyle(Theme.tSecondary)
                            .swapTransition(cost)
                            .help(L("按 API 价估算；缺少完整明细时，周期首尾按 token 占比分摊"))
                    }
                }
                if let projected = cycle.projectedTotal {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("用满额度约"))
                            .font(.system(size: Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tTertiary)
                        Text(Fmt.human(projected))
                            .font(.num(Theme.fontSize(22), .medium))
                            .foregroundStyle(Theme.tSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                            .swapTransition(Fmt.human(projected))
                        if let projectedCost = cycle.projectedCost {
                            Text(String(format: "≈ $%.0f", projectedCost))
                                .font(.num(Theme.fontSize(10)))
                                .foregroundStyle(Theme.tTertiary)
                                .swapTransition(projectedCost)
                        }
                    }
                    .help(L("按本周期已记录用量与额度比例折算，估算随模型组合和设备覆盖变化。"))
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 0) {
                if cycle.tokensKnown {
                    Text(Fmt.human(cycle.tokens) + " tokens").swapTransition(cycle.tokens)
                }
                if let used = cycle.used_pct {
                    Text((cycle.tokensKnown ? " · " : "") + L("已用 %@%%", String(format: "%.0f", used)))
                        .swapTransition(used)
                } else {
                    Text((cycle.tokensKnown ? " · " : "") + L("暂未获取到额度数据"))
                }
                if let cachedAt = cycle.cached_reading_at {
                    Text(" · " + L("上次读到 · %@", Fmt.reset(cachedAt)))
                }
            }
            .font(.num(Theme.fontSize(9.5)))
            .foregroundStyle(Theme.tTertiary)
            if let stat = accountStat(forKey: cycleKey(cycle)) {
                if !stat.live {
                    Text(L("未登录：额度读数停在 %@，重置倒计时照常走；登录这个账号后自动更新。",
                           stat.q_updated.map { Fmt.reset($0) } ?? "—"))
                        .font(.system(size: Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.warnOrange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(cycle.tokensKnown
                     ? L("token 数按换号时间点分给账号（估算）；已用 % 来自官方额度读数，不受影响。")
                     : L("这个周期开始时还没有换号记录，token 分不到账号；已用 % 来自官方额度读数。"))
                    .font(.system(size: Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if cycle.deviceBreakdown.count > 1 {
                Text(cycle.deviceBreakdown
                        .map { "\(L10n.data($0.name)) \(Fmt.human($0.tokens))" }
                        .joined(separator: "  ·  "))
                    .font(.num(Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            if cycle.usage_scope == "local" {
                Text(L("Antigravity 的 Token 和成本来自本机会话，额度为账号级读数。"))
                    .font(.system(size: Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
            }
        }
    }

    /// 周期已用比例的环：已用 ≥70%（剩余 ≤30%）变橙、已用 ≥85%（剩余 ≤15%）变红，与额度行同一套规则。
    private func cycleRing(_ used: Double, tint: Color) -> some View {
        let ratio = min(max(used, 0), 100) / 100
        let color = Theme.quotaTint(remaining: 100 - used, base: tint)
        return ZStack {
            Circle().stroke(Theme.trackFill, lineWidth: 5)
            Circle()
                .trim(from: 0, to: max(0.001, ratio))
                .stroke(color, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .ringTransition(ratio)
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(String(format: "%.0f", used))
                    .font(.num(Theme.fontSize(17), .light))
                    .foregroundStyle(Theme.tPrimary)
                    .swapTransition(used)
                Text("%")
                    .font(.system(size: Theme.fontSize(8.5)))
                    .foregroundStyle(Theme.tSecondary)
            }
        }
        .frame(width: 60, height: 60)
    }

    private func completedCyclesSection(
        _ tool: String,
        _ cycles: [QuotaCycle],
        compactTitle: Bool,
        key: String? = nil,
        name: String? = nil
    ) -> some View {
        let key = key ?? tool
        let tint = tool == "antigravity"
            ? (key.hasSuffix(AntigravityHistoryWindow.thirdPartyWeek.rawValue) ? Theme.claude : cycleTint(tool))
            : cycleTint(tool)
        // 不足 1 天的碎片周期（多半是重置时间被反复重锚产生的）不展示，只在底部注明数量。
        let shownCycles = cycles.filter { $0.durationDays >= 1.0 }
        let fragmentCount = cycles.count - shownCycles.count
        let peak = max(shownCycles.map(\.tokens).max() ?? 1, 1)
        let uneven = shownCycles.contains { !$0.isMonthly && $0.durationDays < 6.5 }
        let expanded = expandedCycleHistory.contains(key)
        let hiddenCount = max(0, shownCycles.count - Self.collapsedCycleLimit)
        return VStack(alignment: .leading, spacing: 6) {
            Text(compactTitle ? L("过去几个周期") : L("%@ 过去几个周期", name ?? cycleName(tool)))
                .font(.system(size: Theme.fontSize(11), weight: .semibold))
                .foregroundStyle(Theme.tSecondary)
            if uneven {
                Text(L("不足 7 天的是重置时间被提前重锚，额度提前重置，长度不一样不能直接比。"))
                    .font(.system(size: Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // 按行号认行：切工具时同一行原地换内容，不是整行删了再插。
            // 行里的值不加单独动画：行的位置会跟着上面的卡片高度变，单独动画会和这一行错开。
            // 更早的周期收在统一折叠组件里：每行自己从 0 长开并裁切，下面的按钮按同一条曲线让位。
            VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(shownCycles.enumerated()), id: \.offset) { index, cycle in
                DisclosureReveal(open: index < Self.collapsedCycleLimit || expanded) {
                    HStack(spacing: 8) {
                        let span = "\(Fmt.day(cycle.start)) → \(Fmt.day(cycle.end))"
                        let days = L("%@天", String(format: "%.1f", cycle.durationDays))
                        Text(span)
                            .font(.num(Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tTertiary)
                            .frame(width: 92, alignment: .leading)
                        Text(days)
                            .font(.num(Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tTertiary)
                            .frame(width: 38, alignment: .trailing)
                        GeometryReader { geometry in
                            Capsule()
                                .fill(tint.opacity(0.55))
                                .frame(
                                    width: geometry.size.width
                                        * CGFloat(cycle.tokensKnown ? cycle.tokens : 0) / CGFloat(peak)
                                )
                        }
                        .frame(height: 7)
                        // token 在上、金额在下：一行放不下五列，叠起来不挤掉条的宽度。
                        VStack(alignment: .trailing, spacing: 1) {
                            let rowTokens = cycle.tokensKnown ? (cycle.approx ? "≈" : "") + Fmt.human(cycle.tokens) : "—"
                            Text(rowTokens)
                                .font(.system(size: Theme.fontSize(11), weight: .semibold, design: .rounded))
                                .foregroundStyle(Theme.tSecondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            if let cost = cycle.costLabel {
                                Text("≈ \(cost)")
                                    .font(.num(Theme.fontSize(9)))
                                    .foregroundStyle(Theme.tTertiary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                    .help(L("这个周期约花了 %@", cost))
                            }
                        }
                        .frame(width: 62, alignment: .trailing)
                        // 按最宽的「用到100%」留列宽：译文（使用率 100%）更长，写死会截成「…」
                        ZStack(alignment: .trailing) {
                            Text(L("用到%@%%", "100")).hidden()
                            let usedRow = cycle.used_pct.map { L("用到%@%%", String(format: "%.0f", $0)) } ?? "—"
                            Text(usedRow)
                        }
                        .font(.num(Theme.fontSize(9)))
                        .foregroundStyle(Theme.tTertiary)
                        .lineLimit(1)
                        .fixedSize()
                        .frame(minWidth: 52, alignment: .trailing)
                    }
                    .padding(.top, index == 0 ? 0 : 6)
                }
            }
            }
            if hiddenCount > 0 {
                Button {
                    Disclosure.toggle(key, in: $selection.expandedCycleHistory)
                } label: {
                    HStack(spacing: 5) {
                        DisclosureChevron(open: expanded, size: 8.5, color: tint.opacity(0.9))
                        Text(expanded ? L("收起更早周期") : L("查看更早的 %@ 个周期", hiddenCount))
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: Theme.fontSize(9.5), weight: .semibold))
                    .foregroundStyle(tint.opacity(0.9))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
            if fragmentCount > 0 {
                Text(L("已隐藏 %@ 个不足 1 天的碎片周期", "\(fragmentCount)"))
                    .font(.system(size: Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
            }
        }
    }

    /// 周期键（claude#2）去掉账号后缀就是工具 id。
    private func baseTool(_ key: String) -> String {
        String(key.prefix { $0 != "#" && $0 != "@" })
    }

    private func cycleName(_ tool: String) -> String {
        let id = baseTool(tool)
        if id == "antigravity" { return "Antigravity" }
        return ActivityTool(rawValue: id)?.displayName ?? id
    }

    private func cycleTint(_ tool: String) -> Color {
        if baseTool(tool) == "antigravity" { return Theme.gemini }
        return ActivityTool(rawValue: baseTool(tool))?.panelTint ?? Theme.codex
    }

    private func cyclePlaceholder(_ text: String) -> some View {
        HStack {
            Spacer()
            Text(text)
                .font(.system(size: Theme.fontSize(11)))
                .foregroundStyle(Theme.tTertiary)
            Spacer()
        }
        .frame(height: 58)
    }

    // MARK: - 长跨度每日消耗

    /// 趋势图里出现的工具：有周额度的一律显示（和以前一样）；只有趋势的（如 WorkBuddy）这个区间有用量才显示，
    /// 没用过它的人不会看到一列 0。
    private static func trendTools(in points: [QuotaDailyPoint]) -> [ActivityTool] {
        ActivityTool.trendTools.filter { tool in
            tool.quotaPage == .full || points.contains { $0.tokens(for: tool.id) > 0 }
        }
    }

    private var dailyTokensSection: some View {
        let points = recentDailyPoints
        let tools = Self.trendTools(in: points)
        let totals = tools.map { tool in
            (tool: tool,
             tokens: points.reduce(0) { $0 + $1.tokens(for: tool.id) },
             credits: points.reduce(0.0) { $0 + $1.credits(for: tool.id) })
        }
        let grand = totals.reduce(0) { $0 + $1.tokens }
        return Card(tint: Theme.codex) {
            VStack(alignment: .leading, spacing: 12) {
                // 一行最多 4 个工具，更多的自动折到下一行；合计单独一行。
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .topLeading), count: 4),
                          alignment: .leading, spacing: 10) {
                    ForEach(totals, id: \.tool.id) { item in
                        dailyStat(item.tool.displayName, item.tokens, item.tool.panelTint,
                                  credits: item.tool.metric == .credits ? item.credits : nil)
                    }
                }
                dailyStat(L("合计"), grand, Theme.tPrimary)
                if points.isEmpty {
                    dailyEmpty
                } else {
                    QuotaDailyChart(points: points, tools: tools)
                }
            }
        }
    }

    private var recentDailyPoints: [QuotaDailyPoint] {
        // 账本只存有用量的日子,按行数取后 N 条会跨出区间,必须按日期截断。
        let cutoff = Calendar.current.date(
            byAdding: .day, value: -(span.days - 1), to: Date()
        ) ?? Date()
        let key = Self.dayKeyFormatter.string(from: cutoff)
        return (detail.payload?.daily ?? []).filter { $0.d >= key }
    }

    private func dailyStat(_ title: String, _ tokens: Int, _ tint: Color, credits: Double? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tTertiary)
            Text(Fmt.human(tokens))
                .font(.system(size: Theme.fontSize(19), weight: .bold, design: .rounded))
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(Fmt.grouped(tokens))
                .font(.num(Theme.fontSize(9)))
                .foregroundStyle(Theme.tTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            // 按积分计费的工具：token 下面再写一行积分（token 是主，积分是小字）。
            if let credits, credits > 0 {
                Text(L("%@ 积分", Fmt.credits(credits)))
                    .font(.num(Theme.fontSize(8.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var dailyEmpty: some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: Theme.fontSize(24)))
                .foregroundStyle(Theme.codex.opacity(0.8))
            Text(L("账本里还没有这个区间的用量"))
                .font(.system(size: Theme.fontSize(12), weight: .semibold))
                .foregroundStyle(Theme.tSecondary)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 210)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(span.showsDailyTokens ? L("用量趋势") : L("额度轨迹"))
                    .font(.system(size: Theme.fontSize(14), weight: .bold))
                    .foregroundStyle(Theme.tPrimary)
                Text(span.showsDailyTokens ? L("按天聚合 · 真实 token 消耗") : L("按分钟聚合 · 剩余额度"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
            // 380 宽放不下「工具 + 时间范围」两组选项并排，分成两行，各占满宽度。
            if !span.showsDailyTokens {
                ChoiceSegmented(
                    options: trajectoryOptions,
                    selection: trajectoryChoice,
                    badge: { choice in
                        if case let .claudeAccount(org) = choice { return accounts.first { $0.org == org }?.number }
                        return nil
                    })
            }
            ChoiceSegmented(
                options: QuotaHistorySpan.allCases.filter { tool != .antigravity || !$0.showsDailyTokens }
                    .map { (id: $0, label: $0.label) },
                selection: $selection.span)
        }
    }

    /// 轨迹的选项：Claude 桌面版登录了多个账号时，每个账号一项（名字后带角标），否则和以前一样。
    fileprivate enum TrajectoryChoice: Hashable {
        case tool(QuotaHistoryTool)
        case claudeAccount(String)
    }

    private var trajectoryOptions: [(id: TrajectoryChoice, label: String)] {
        var rows: [(id: TrajectoryChoice, label: String)] = []
        for item in QuotaHistoryTool.allCases {
            if item == .claude, accounts.count >= 2 {
                for a in accounts.liveFirst {
                    rows.append((id: .claudeAccount(a.org), label: "Claude"))
                }
            } else {
                rows.append((id: .tool(item), label: item.rawValue))
            }
        }
        return rows
    }

    private var trajectoryChoice: Binding<TrajectoryChoice> {
        Binding(
            get: {
                if tool == .claude, let org = effectiveAccount { return .claudeAccount(org) }
                return .tool(tool)
            },
            set: { choice in
                switch choice {
                case let .tool(next): tool = next; account = nil
                case let .claudeAccount(org): tool = .claude; account = org
                }
            })
    }

    /// 轨迹正在看哪个 Claude 账号：自己选过的，否则当前登录的；不是 Claude 或只有一个账号时为 nil。
    private var effectiveAccount: String? {
        guard tool == .claude, accounts.count >= 2 else { return nil }
        if let account, accounts.contains(where: { $0.org == account }) { return account }
        return (accounts.first { $0.live } ?? accounts.min { $0.number < $1.number })?.org
    }

    private func summary(_ projection: QuotaHistoryProjection) -> some View {
        // 窄面板上一行放不下就折行，不让标题挤成两行。
        FlowRow(spacing: 18) {
            ForEach(projection.windowNames, id: \.self) { window in
                quotaSummary(
                    title: summaryTitle(for: window),
                    value: projection.latestValues[window],
                    tint: seriesColor(for: window)
                )
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(L("采样点"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
                Text("\(projection.points.count)")
                    .font(.system(size: Theme.fontSize(15), weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.tPrimary)
            }
            if let largest = projection.dropEvents.max(by: { $0.drop < $1.drop }) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L("最大区间下降"))
                        .font(.system(size: Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                    Text(String(format: "-%.1f%% / %dmin", largest.drop, largest.durationMinutes))
                        .font(.num(Theme.fontSize(12), .semibold))
                        .foregroundStyle(seriesColor(for: largest.window))
                }
            }
        }
    }

    private func quotaSummary(title: String, value: Double?, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tTertiary)
                .lineLimit(1)
            Text(value.map { String(format: "%.1f%%", $0) } ?? "—")
                .font(.system(size: Theme.fontSize(15), weight: .bold, design: .rounded))
                .foregroundStyle(value.map { $0 <= 15 ? Color.red : tint } ?? Theme.tTertiary)
        }
    }

    private func quotaChart(_ frame: QuotaHistoryFrame) -> some View {
        QuotaHistoryChart(
            frameKey: frame.key,
            projection: frame.projection,
            start: frame.start,
            end: frame.now,
            span: span,
            colors: Dictionary(
                uniqueKeysWithValues: frame.projection.windowNames.map {
                    ($0, seriesColor(for: $0))
                }
            )
        )
        .equatable()
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.xyaxis.line")
                .font(.system(size: Theme.fontSize(24)))
                .foregroundStyle(tool.tint.opacity(0.8))
            Text(L("正在开始记录额度轨迹"))
                .font(.system(size: Theme.fontSize(12), weight: .semibold))
                .foregroundStyle(Theme.tSecondary)
            Text(effectiveAccount != nil
                 ? L("曲线只在这个账号登录时记录；换号之前的记录没有账号标记，画不进来。")
                 : L("Tokei 每 30 秒刷新，曲线按分钟聚合。保持应用运行后，这里会逐步出现数据。"))
                .font(.system(size: Theme.fontSize(10)))
                .foregroundStyle(Theme.tTertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 210)
    }

    private func changesSection(_ projection: QuotaHistoryProjection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("最近额度变化"))
                .font(.system(size: Theme.fontSize(12), weight: .bold))
                .foregroundStyle(Theme.tPrimary)
            if projection.changeEvents.isEmpty {
                Text(L("当前时间范围内还没有检测到明显额度变化"))
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tTertiary)
            } else {
                ForEach(Array(projection.changeEvents.prefix(8))) { event in
                    HStack(spacing: 8) {
                        Text((span.axisShowsDate ? Self.eventTimeFormatter : Self.timeFormatter)
                            .string(from: event.timestamp))
                            .font(.num(Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tTertiary)
                            .frame(width: span.axisShowsDate ? 78 : 40, alignment: .leading)
                        // 列宽按这个工具最长的窗口名来定：中文 42 点够用，
                        // 译文（Semaine · Fable）会折成两行，各行也要对齐。
                        ZStack(alignment: .leading) {
                            ForEach(tool.windowNames, id: \.self) { Text(L($0)).hidden() }
                            Text(L(event.window))
                                .foregroundStyle(seriesColor(for: event.window))
                        }
                        .font(.system(size: Theme.fontSize(9.5), weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .frame(minWidth: 62, alignment: .leading)
                        Text(String(format: "%+.1f%%", event.change))
                            .font(.num(Theme.fontSize(10.5), .semibold))
                            .foregroundStyle(event.isRecovery ? seriesColor(for: event.window) : Theme.tPrimary)
                            .frame(width: 62, alignment: .trailing)
                        Text(event.isRecovery
                             ? (event.isFullRecovery ? L("回满") : L("回升"))
                             : L("%@ 分钟", event.durationMinutes))
                            .font(.system(size: Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tTertiary)
                        activityText(event.activity)
                        Spacer()
                    }
                }
            }
        }
    }

    private func activitySection(_ projection: QuotaHistoryProjection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("模型活动标记"))
                .font(.system(size: Theme.fontSize(12), weight: .bold))
                .foregroundStyle(Theme.tPrimary)
            if projection.activityEvents.isEmpty {
                Text(L("尚未检测到该工具的模型 token 增量"))
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tTertiary)
            } else {
                ForEach(Array(projection.activityEvents.prefix(8))) { event in
                    HStack(spacing: 8) {
                        Text(Self.timeFormatter.string(
                            from: Date(timeIntervalSince1970: TimeInterval(event.timestamp))
                        ))
                            .font(.num(Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tTertiary)
                            .frame(width: 40, alignment: .leading)
                        activityText(event.activity)
                        Spacer()
                    }
                }
            }
        }
    }

    private func activityText(_ activity: [QuotaModelActivity]) -> some View {
        Text(activity.map { "\($0.model) +\(Fmt.human($0.tokenDelta))" }.joined(separator: " · "))
            .font(.num(Theme.fontSize(9.5)))
            .foregroundStyle(Theme.tSecondary)
            .lineLimit(1)
    }

    private func makeFrame() -> QuotaHistoryFrame {
        let key = "\(history.revision)|\(tool)|\(span)|\(effectiveAccount ?? "")|\(Int(Date().timeIntervalSince1970 / 30))"
        if frameCache.key == key, let cached = frameCache.frame { return cached }
        var frame = buildFrame()
        frame.key = key
        frameCache.key = key
        frameCache.frame = frame
        return frame
    }

    private func buildFrame() -> QuotaHistoryFrame {
        let now = Date()
        let start = now.addingTimeInterval(TimeInterval(-span.rawValue * 60 * 60))
        let timeline = effectiveAccount != nil ? ClaudeAccounts.load().timeline : nil
        let allScoped = scoped(history.points, timeline: timeline)
        return QuotaHistoryFrame(
            key: "",
            now: now,
            start: start,
            projection: QuotaHistoryProjection(
                points: scoped(history.points(since: start), timeline: timeline),
                tool: tool,
                selectedWindows: tool == .antigravity ? antigravityHistoryWindows.map(\.title) : nil
            ),
            // 账号视图里没登录的空档是常态，不算「说不清归属」，别每天都标「约」。
            latestRecovery: QuotaHistoryProjection.latestRecovery(
                from: allScoped, tool: tool,
                selectedWindows: tool == .antigravity ? antigravityHistoryWindows.map(\.title) : nil),
            daily: QuotaHistoryProjection.dailyConsumption(
                from: allScoped, tool: tool,
                edgeTolerance: effectiveAccount == nil ? 2 * 3600 : 400 * 86400)
        )
    }

    /// 只留这个账号登录时记下的点；没有选账号时原样返回。
    private func scoped(_ points: [QuotaHistoryPoint], timeline: [ClaudeAccountSwitch]? = nil) -> [QuotaHistoryPoint] {
        guard let org = effectiveAccount else { return points }
        // 旧点位没有组织标记：按换号时间线推断（只读推断，不改历史文件）；时间线开始之前的归不了账号。
        let resolvedTimeline = timeline ?? ClaudeAccounts.load().timeline
        return points.filter { ($0.claudeOrg ?? ClaudeAccounts.org(at: $0.timestamp, in: resolvedTimeline)) == org }
    }

    private func seriesColor(for window: String) -> Color {
        switch (tool, window) {
        case (.claude, "5 小时"): // l10n-ignore
            return Color(light: Color(red: 0.92, green: 0.36, blue: 0.20), dark: Color(red: 1.00, green: 0.43, blue: 0.28))
        case (.claude, "周 · 全部"): // l10n-ignore
            return Color(light: Color(red: 0.52, green: 0.38, blue: 0.92), dark: Color(red: 0.66, green: 0.55, blue: 1.00))
        case (.claude, "周 · Fable"): // l10n-ignore
            // 浅色玻璃上亮黄会发虚，浅色下换成更深的琥珀。
            return Color(light: Color(red: 0.80, green: 0.50, blue: 0.00), dark: Color(red: 1.00, green: 0.72, blue: 0.16))
        case (.codex, "周"): // l10n-ignore
            return Theme.codex
        case (.grok, "额度"): // l10n-ignore
            return Theme.grok
        case (.antigravity, "Claude/GPT 周"): // l10n-ignore
            return Theme.claude
        default:
            return tool.tint
        }
    }

    private func summaryTitle(for window: String) -> String {
        window == "5 小时" ? L("5h 剩余") : L("%@ 剩余", L(window)) // l10n-ignore
    }

    private static var timeFormatter: DateFormatter { Fmt.hmFormatter }

    private static var dayFormatter: DateFormatter { Fmt.mdFormatter }

    private static var eventTimeFormatter: DateFormatter { Fmt.mdhmFormatter }

    private static var dayKeyFormatter: DateFormatter { Fmt.ymdFormatter }
}

/// 长跨度下画每日真实 token 消耗:额度% 快照只保留 7 天,月/年区间没有曲线可画。
private struct QuotaDailyChart: View {
    let points: [QuotaDailyPoint]
    /// 画哪些工具（颜色、名字都从登记表来）。
    let tools: [ActivityTool]

    @State private var hover: QuotaDailyPoint?

    private struct Bar: Identifiable {
        var id: String { "\(day.timeIntervalSince1970)-\(tool)" }
        var day: Date
        var tool: String
        var tokens: Int
    }

    private var bars: [Bar] {
        points.flatMap { point -> [Bar] in
            guard let day = Self.dayFormatter.date(from: point.d) else { return [] }
            return tools.map { Bar(day: day, tool: $0.displayName, tokens: point.tokens(for: $0.id)) }
        }
    }

    var body: some View {
        Chart(bars) { bar in
            BarMark(
                x: .value(L("日期"), bar.day, unit: .day),
                y: .value("Token", bar.tokens)
            )
            .foregroundStyle(by: .value(L("工具"), bar.tool))
        }
        .chartForegroundStyleScale(
            domain: tools.map(\.displayName),
            range: tools.map(\.panelTint)
        )
        .chartLegend(position: .top, alignment: .trailing, spacing: 10)
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: axisStrideDays)) { _ in
                AxisGridLine().foregroundStyle(Theme.gridLine)
                AxisValueLabel(format: .dateTime.month(.twoDigits).day(.twoDigits))
                    .font(.num(Theme.fontSize(8.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { value in
                AxisGridLine().foregroundStyle(Theme.gridLine)
                AxisValueLabel {
                    if let tokens = value.as(Int.self) {
                        Text(Fmt.human(tokens))
                    }
                }
                .font(.num(Theme.fontSize(8.5)))
                .foregroundStyle(Theme.tTertiary)
            }
        }
        .frame(height: 235)
        .chartOverlay { proxy in
            ChartHoverLayer(proxy: proxy) { location, plot in
                guard let location, plot.contains(location),
                      let date: Date = proxy.value(atX: location.x - plot.minX)
                else {
                    hover = nil
                    return
                }
                hover = nearestPoint(to: date)
            } bubble: { plot in
                if let hover {
                    hoverBubble(hover, plot: plot)
                }
            }
        }
    }

    private var axisStrideDays: Int {
        max(points.count / 8, 1)
    }

    private func nearestPoint(to date: Date) -> QuotaDailyPoint? {
        let key = Self.dayFormatter.string(from: date)
        return points.first { $0.d == key }
    }

    private func hoverBubble(_ point: QuotaDailyPoint, plot: CGRect) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(point.d)
                .font(.num(Theme.fontSize(9.5), .semibold))
                .foregroundStyle(Theme.tPrimary)
            ForEach(tools, id: \.id) { tool in
                hoverRow(tool.displayName, point.tokens(for: tool.id), tool.panelTint,
                         credits: tool.metric == .credits ? point.credits(for: tool.id) : nil)
            }
            Text(L("合计 %@", Fmt.grouped(tools.reduce(0) { $0 + point.tokens(for: $1.id) })))
                .font(.num(Theme.fontSize(8.5)))
                .foregroundStyle(Theme.tTertiary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 6)
        .frame(width: 200, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Theme.bubbleFill)
                .shadow(color: Color.black.opacity(0.22), radius: 5, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Theme.bubbleEdge, lineWidth: 0.75)
        )
        .offset(x: plot.minX + 6, y: plot.minY + 4)
        .allowsHitTesting(false)
    }

    private func hoverRow(_ title: String, _ tokens: Int, _ tint: Color, credits: Double? = nil) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(tint)
                .frame(width: 5, height: 5)
            Text(title)
                .font(.system(size: Theme.fontSize(9)))
                .foregroundStyle(Theme.tSecondary)
            Spacer(minLength: 4)
            Text(Fmt.human(tokens) + (credits.map { $0 > 0 ? " · " + L("%@ 积分", Fmt.credits($0)) : "" } ?? ""))
                .font(.num(Theme.fontSize(9.5), .semibold))
                .foregroundStyle(Theme.tPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    private static var dayFormatter: DateFormatter { Fmt.ymdFormatter }
}

/// Owns hover state so pointer movement redraws only the chart, not the parent
/// page and its complete history projection.
private struct QuotaHistoryChart: View, Equatable {
    let frameKey: String
    let projection: QuotaHistoryProjection
    let start: Date
    let end: Date
    let span: QuotaHistorySpan
    let colors: [String: Color]

    static func == (lhs: QuotaHistoryChart, rhs: QuotaHistoryChart) -> Bool {
        lhs.frameKey == rhs.frameKey && lhs.span == rhs.span && lhs.colors == rhs.colors
    }

    @State private var hover: (sample: QuotaHoverSample, x: CGFloat)?

    var body: some View {
        let recoveryIDs = Set(projection.recoveryEvents.map(\.id))
        Chart {
            ForEach(projection.lineData) { item in
                LineMark(
                    x: .value(L("时间"), item.timestamp),
                    y: .value(L("剩余额度"), item.remaining),
                    series: .value(L("额度窗口"), L(item.window))
                )
                .foregroundStyle(by: .value(L("额度窗口"), L(item.window)))
                .interpolationMethod(.stepEnd)
                .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
            }
            ForEach(projection.markerData) { item in
                let isLatest = projection.latestDatumIDs.contains(item.id)
                let isRecovery = recoveryIDs.contains(item.id)
                PointMark(
                    x: .value(L("活动时间"), item.timestamp),
                    y: .value(L("活动额度"), item.remaining)
                )
                .foregroundStyle(by: .value(L("额度窗口"), L(item.window)))
                .symbol(isRecovery ? .diamond : .circle)
                .symbolSize(isRecovery ? 64 : (isLatest ? 16 : 8))
                .opacity(isRecovery || isLatest ? 1 : 0.62)
            }
            if let recovery = projection.recoveryEvents.first {
                RuleMark(x: .value(L("时间"), recovery.timestamp))
                    .foregroundStyle((colors[recovery.window] ?? Theme.codex).opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .annotation(position: .top, alignment: .center) {
                        Text(recovery.isFullRecovery ? L("回满") : L("回升"))
                            .font(.system(size: Theme.fontSize(9), weight: .semibold))
                            .foregroundStyle(colors[recovery.window] ?? Theme.codex)
                    }
            }
        }
        .chartXScale(domain: start ... end)
        .chartYScale(domain: 0 ... 100, range: .plotDimension(padding: 5))
        // 图例显示译名；颜色仍按数据里的窗口标识取，两边同一个顺序对上。
        .chartForegroundStyleScale(
            domain: projection.windowNames.map { L($0) },
            range: projection.windowNames.map { colors[$0] ?? Theme.claude }
        )
        .chartLegend(position: .top, alignment: .trailing, spacing: 10)
        .chartXAxis {
            AxisMarks(values: .stride(by: .hour, count: span.axisStride)) { value in
                AxisGridLine().foregroundStyle(Theme.gridLine)
                AxisTick().foregroundStyle(Color.primary.opacity(0.2))
                AxisValueLabel(
                    format: span.axisShowsDate
                        ? .dateTime.month(.twoDigits).day(.twoDigits)
                        : .dateTime.hour().minute()
                )
                    .font(.num(Theme.fontSize(8.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: [0, 25, 50, 75, 100]) { value in
                AxisGridLine().foregroundStyle(Theme.gridLine)
                AxisValueLabel {
                    if let number = value.as(Int.self) {
                        Text("\(number)%")
                    }
                }
                .font(.num(Theme.fontSize(8.5)))
                .foregroundStyle(Theme.tTertiary)
            }
        }
        .frame(height: 235)
        .chartOverlay { proxy in
            ChartHoverLayer(proxy: proxy) { location, plot in
                guard let location, plot.contains(location),
                      let date: Date = proxy.value(atX: location.x - plot.minX),
                      let sample = projection.nearestHoverSample(to: date),
                      let x = proxy.position(forX: sample.timestamp)
                else {
                    hover = nil
                    return
                }
                hover = (sample: sample, x: x + plot.minX)
            } bubble: { plot in
                if let hover {
                    hoverBubble(at: hover, plot: plot)
                }
            }
        }
    }

    @ViewBuilder
    private func hoverBubble(
        at hover: (sample: QuotaHoverSample, x: CGFloat),
        plot: CGRect
    ) -> some View {
        if !hover.sample.rows.isEmpty {
            let bubbleWidth: CGFloat = 154
            let rightmost = max(plot.minX, plot.maxX - bubbleWidth)
            let anchor = min(
                max(hover.x - bubbleWidth / 2, plot.minX),
                rightmost
            )
            ZStack(alignment: .topLeading) {
                Rectangle()
                    .fill(Color.primary.opacity(0.3))
                    .frame(width: 1, height: plot.height)
                    .position(x: hover.x, y: plot.midY)
                VStack(alignment: .leading, spacing: 3) {
                    Text(Self.timeFormatter.string(from: hover.sample.timestamp))
                        .font(.num(Theme.fontSize(9.5), .semibold))
                        .foregroundStyle(Theme.tPrimary)
                    ForEach(hover.sample.rows) { row in
                        HStack(spacing: 4) {
                            Circle()
                                .fill(colors[row.window] ?? Theme.claude)
                                .frame(width: 5, height: 5)
                            Text(L(row.window))
                                .font(.system(size: Theme.fontSize(9)))
                                .foregroundStyle(Theme.tSecondary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text(String(format: "%.1f%%", row.remaining))
                                .font(.num(Theme.fontSize(9.5), .semibold))
                                .foregroundStyle(Theme.tPrimary)
                        }
                    }
                    if !hover.sample.activity.isEmpty {
                        Text(
                            hover.sample.activity
                                .map { "\($0.model) +\(Fmt.human($0.tokenDelta))" }
                                .joined(separator: " · ")
                        )
                        .font(.num(Theme.fontSize(8.5)))
                        .foregroundStyle(Theme.tTertiary)
                        .lineLimit(1)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 6)
                .frame(width: bubbleWidth, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Theme.bubbleFill)
                        .shadow(color: Color.black.opacity(0.22), radius: 5, y: 2)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Theme.bubbleEdge, lineWidth: 0.75)
                )
                .offset(x: anchor, y: plot.minY + 4)
                .allowsHitTesting(false)
            }
        }
    }

    private static var timeFormatter: DateFormatter { Fmt.hmFormatter }
}

extension ActivityTool {
    /// 面板里这个工具的颜色（统一走 ToolRegistry / Theme）。
    var panelTint: Color {
        Theme.toolColor(for: id, fallback: Color(nsColor: nsColor))
    }
}
