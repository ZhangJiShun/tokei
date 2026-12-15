import Charts
import SwiftUI

// 统计 → 额度。上半是额度周期卡（QuotaCycleSection），下半是额度轨迹（QuotaTrajectorySection）；
// 选 1月 / 1年时下半换成每日真实 token（QuotaUsageTrendCard）。几块都在本文件里，口径见 docs/app-spec/stats.md 第 2~4 节。

/// 额度轨迹的时间范围，原始值是小时数。
enum QuotaHistorySpan: Int, CaseIterable, Identifiable {
    case hour = 1, sixHours = 6, day = 24, week = 168, month = 720, year = 8760

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .hour: "1h"
        case .sixHours: "6h"
        case .day: "24h"
        case .week: L("1周")
        case .month: L("1月")
        case .year: L("1年")
        }
    }

    /// 横轴每隔几小时一个刻度。
    var axisStride: Int {
        switch self {
        case .hour: 1
        case .sixHours: 2
        case .day: 6
        case .week, .month, .year: 24
        }
    }

    /// 一周以上的跨度每个刻度都是 00:00，改标日期。
    var axisShowsDate: Bool { self == .week || self == .month || self == .year }

    /// 额度快照只留 7 天，1月 / 1年没有曲线可画，改画账本里的每日 token。
    var showsDailyTokens: Bool { self == .month || self == .year }

    var days: Int { max(rawValue / 24, 1) }
}

/// 页面上的选择（工具、账号、跨度、周期卡筛选、展开的历史周期），换页回来还在。
final class QuotaHistorySelectionState: ObservableObject {
    @Published var tool: QuotaHistoryTool = .claude
    @Published var account: String?
    @Published var span: QuotaHistorySpan = .day
    @Published var cycleTool: String?
    @Published var expandedCycleHistory: Set<String> = []
}

/// 曲线要的东西一次算好。
struct QuotaHistoryFrame {
    var key: String
    var now: Date
    var start: Date
    var projection: QuotaHistoryProjection
    var latestRecovery: QuotaChangeEvent?
    /// 每天用了多少额度：取本机留着的全部快照（最多 7 天），不跟着跨度走，否则选 24h 时只剩一天半。
    var daily: [QuotaDailyConsumption]
}

struct QuotaHistoryView: View, Equatable {
    static func == (lhs: QuotaHistoryView, rhs: QuotaHistoryView) -> Bool {
        lhs.history === rhs.history && lhs.accounts == rhs.accounts && lhs.selection === rhs.selection
    }

    @ObservedObject var history: QuotaHistoryStore
    /// 桌面版登录了两个以上 Claude 账号时的账号列表；周期卡、轨迹按它拆开。
    var accounts: [ClaudeAccountStat] = []
    @ObservedObject private var selection: QuotaHistorySelectionState
    let onLoad: () -> Void
    @ObservedObject private var detail = QuotaDetailRepository.shared
    /// 上次因为页面显示出来而去拉明细的时间。
    @State private var loadRequestedAt = Date.distantPast
    @State private var frameCache = FrameCache()

    init(history: QuotaHistoryStore,
         accounts: [ClaudeAccountStat] = [],
         selection: QuotaHistorySelectionState = QuotaHistorySelectionState(),
         onLoad: @escaping () -> Void) {
        self.history = history
        self.accounts = accounts
        _selection = ObservedObject(wrappedValue: selection)
        self.onLoad = onLoad
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            QuotaCycleSection(detail: detail, accounts: accounts, selection: selection).staggerIn(0)
            pickers.staggerIn(1)
            if selection.span.showsDailyTokens {
                QuotaUsageTrendCard(points: trendPoints).staggerIn(2)
            } else {
                QuotaTrajectorySection(frame: makeFrame(), tool: selection.tool,
                                       span: $selection.span, accountScoped: effectiveAccount != nil,
                                       pools: antigravityPools.map(\.title)).staggerIn(2)
            }
            footnote.staggerIn(3)
        }
        // 页面真正显示出来才拉明细（会跑一次采集脚本），最多 30 秒一次：来回切页不必每次都跑，明细最多旧 30 秒。
        .onPageShown {
            guard Date().timeIntervalSince(loadRequestedAt) > 30 else { return }
            loadRequestedAt = Date()
            onLoad()
        }
    }

    // MARK: - 选项

    /// 轨迹选项里的一项：一个工具，或多账号时的某个 Claude 账号。
    private enum Trajectory: Hashable {
        case tool(QuotaHistoryTool)
        case claudeAccount(String)
    }

    private var pickers: some View {
        let daily = selection.span.showsDailyTokens
        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(daily ? L("用量趋势") : L("额度轨迹"))
                    .font(.system(size: Theme.fontSize(14), weight: .bold))
                    .foregroundStyle(Theme.tPrimary)
                Text(daily ? L("按天聚合 · 真实 token 消耗") : L("按分钟聚合 · 剩余额度"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
            // 380 宽放不下两组选项并排：工具一行、时间范围一行，各占满宽度。
            if !daily {
                ChoiceSegmented(options: trajectoryOptions, selection: trajectoryBinding, badge: { choice in
                    guard case let .claudeAccount(org) = choice else { return nil }
                    return accounts.first { $0.org == org }?.number
                })
            }
            ChoiceSegmented(options: spanOptions, selection: $selection.span)
        }
    }

    /// Antigravity 的快照只留 7 天，没有 1月 / 1年。
    private var spanOptions: [(id: QuotaHistorySpan, label: String)] {
        QuotaHistorySpan.allCases
            .filter { selection.tool != .antigravity || !$0.showsDailyTokens }
            .map { (id: $0, label: $0.label) }
    }

    private var trajectoryOptions: [(id: Trajectory, label: String)] {
        QuotaHistoryTool.allCases.flatMap { tool -> [(id: Trajectory, label: String)] in
            guard tool == .claude, accounts.count >= 2 else { return [(id: .tool(tool), label: tool.rawValue)] }
            return accounts.liveFirst.map { (id: .claudeAccount($0.org), label: "Claude") }
        }
    }

    private var trajectoryBinding: Binding<Trajectory> {
        Binding(
            get: { effectiveAccount.map { .claudeAccount($0) } ?? .tool(selection.tool) },
            set: { choice in
                switch choice {
                case let .tool(tool):
                    selection.tool = tool
                    selection.account = nil
                case let .claudeAccount(org):
                    selection.tool = .claude
                    selection.account = org
                }
            })
    }

    /// 轨迹在看哪个 Claude 账号：选过的，否则当前登录的，再否则编号最小的；不是 Claude 或只有一个账号时为 nil。
    private var effectiveAccount: String? {
        guard selection.tool == .claude, accounts.count >= 2 else { return nil }
        if let chosen = selection.account, accounts.contains(where: { $0.org == chosen }) { return chosen }
        return (accounts.first(where: \.live) ?? accounts.min { $0.number < $1.number })?.org
    }

    /// 轨迹里有读数的 Antigravity 模型组；一个都没有时用 Gemini、Claude/GPT 两组占位。
    private var antigravityPools: [AntigravityHistoryWindow] {
        let seen = AntigravityHistoryWindow.allCases.filter { pool in
            history.points.contains { $0.antigravityRemaining?[pool.rawValue] != nil }
        }
        return seen.isEmpty ? [.geminiWeek, .thirdPartyWeek] : seen
    }

    // MARK: - 曲线数据

    /// 同一组输入只算一次：换上这一页时 body 会算好几遍（每遍都要扫全部快照，看账号时还要读换号记录）。
    /// 时间按 30 秒一档，曲线右端照样往前走。
    private final class FrameCache {
        var key = ""
        var frame: QuotaHistoryFrame?
    }

    private func makeFrame() -> QuotaHistoryFrame {
        let tool = selection.tool, span = selection.span
        let key = "\(history.revision)|\(tool)|\(span)|\(effectiveAccount ?? "")|\(Int(Date().timeIntervalSince1970 / 30))"
        if frameCache.key == key, let cached = frameCache.frame { return cached }
        var frame = buildFrame()
        frame.key = key
        frameCache.key = key
        frameCache.frame = frame
        return frame
    }

    private func buildFrame() -> QuotaHistoryFrame {
        let tool = selection.tool, span = selection.span
        let now = Date()
        let start = now.addingTimeInterval(-TimeInterval(span.rawValue) * 3600)
        let pools = tool == .antigravity ? antigravityPools.map(\.title) : nil
        let timeline = effectiveAccount == nil ? nil : ClaudeAccounts.load().timeline
        let everything = forViewedAccount(history.points, timeline: timeline)
        return QuotaHistoryFrame(
            key: "", now: now, start: start,
            projection: QuotaHistoryProjection(points: forViewedAccount(history.points(since: start), timeline: timeline),
                                               tool: tool, selectedWindows: pools),
            latestRecovery: QuotaHistoryProjection.latestRecovery(from: everything, tool: tool, selectedWindows: pools),
            // 看某个账号时没登录的空档是常态，不算「说不清归属」，容差放宽到不会触发。
            daily: QuotaHistoryProjection.dailyConsumption(
                from: everything, tool: tool, edgeTolerance: effectiveAccount == nil ? 2 * 3600 : 400 * 86_400))
    }

    /// 看某个账号时只留它登录期间的快照：点上有账号标记就用标记，没有就按换号记录推断（只读，不改历史文件）。
    private func forViewedAccount(_ points: [QuotaHistoryPoint], timeline: [ClaudeAccountSwitch]?) -> [QuotaHistoryPoint] {
        guard let org = effectiveAccount else { return points }
        let switches = timeline ?? ClaudeAccounts.load().timeline
        return points.filter { ($0.claudeOrg ?? ClaudeAccounts.org(at: $0.timestamp, in: switches)) == org }
    }

    /// 长跨度用的每日账本：按日期截断（账本只存有用量的日子，按条数取会跨出区间）。
    private var trendPoints: [QuotaDailyPoint] {
        let first = Calendar.current.date(byAdding: .day, value: 1 - selection.span.days, to: Date()) ?? Date()
        let firstKey = Fmt.ymdFormatter.string(from: first)
        return (detail.payload?.daily ?? []).filter { $0.d >= firstKey }
    }

    // MARK: - 脚注

    private var footnote: some View {
        let text: String
        if selection.span.showsDailyTokens {
            text = L("长跨度画的是每日真实 token 消耗，已合并所有设备的账本（CLI 清理旧日志也不缩水）；额度百分比快照只保留 7 天，画不了这么长。")
        } else if selection.tool == .antigravity {
            text = L("Antigravity 额度来自本机定时快照；不同额度窗口分别记录，缺失或过期读数会跳过。历史从开始采集后逐步积累。")
        } else {
            text = L("额度曲线来自本机定时快照；每日用量是当天剩余额度下降之和，回升不抵扣，当天有一头没采到的标「约」；模型标记来自同一分钟内本地会话 token 增量，仅表示相关活动，不等同于官方逐模型扣费归因。")
                + (effectiveAccount == nil ? "" : " " + L("多账号时每个账号只有它登录期间的采样，没登录的时段曲线保持最后一次读数。"))
        }
        return Text(text)
            .font(.system(size: Theme.fontSize(9.5)))
            .foregroundStyle(Theme.tTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension ActivityTool {
    /// 面板里这个工具的颜色（统一走 ToolRegistry / Theme）。
    var panelTint: Color {
        Theme.toolColor(for: id, fallback: Color(nsColor: nsColor))
    }
}

// MARK: - 额度周期卡

/// 统计 → 额度的上半：一个额度周期用了多少（docs/app-spec/stats.md 第 3 节）。
/// 每个工具一块卡，当前周期和过去几个周期在同一张卡里；Antigravity 每个模型组一块，Claude 多账号每个账号一块。
struct QuotaCycleSection: View {
    @ObservedObject var detail: QuotaDetailRepository
    var accounts: [ClaudeAccountStat]
    @ObservedObject var selection: QuotaHistorySelectionState

    /// 过去的周期默认列几个，更早的折起来。
    private static let shownPastCycles = 8

    private var cycles: [QuotaCycle] { detail.payload?.cycles ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if detail.payload == nil {
                // 周额度还在读：先占住位置，读到后骨架淡出、卡片浮现。
                SkeletonBlock(height: 124, radius: Theme.cardRadius).transition(.opacity)
                SkeletonBlock(height: 124, radius: Theme.cardRadius).transition(.opacity)
            } else if shownKeys.isEmpty {
                Card(tint: Theme.codex) {
                    HStack {
                        Spacer()
                        Text(L("所有订阅的额度重置时间都拿不到，定位不了周期"))
                            .font(.system(size: Theme.fontSize(11)))
                            .foregroundStyle(Theme.tTertiary)
                        Spacer()
                    }
                    .frame(height: 58)
                }
            } else {
                // 卡片按位置认：切工具时第 1 张原地换内容，进出「全部」时多出 / 少掉的卡直接到位。
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(shownKeys.enumerated()), id: \.offset) { _, key in
                        cards(for: key)
                    }
                }
            }
            if selection.cycleTool == nil {
                ForEach(detail.payload?.missing ?? [], id: \.self) { tool in
                    Text(recoveryHint(for: tool))
                        .font(.system(size: Theme.fontSize(9)))
                        .foregroundStyle(Theme.tTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .animation(Motion.page, value: detail.payload == nil)
    }

    // MARK: - 哪些卡

    /// 周期属于哪块卡。普通周期就是工具 id；Claude 多账号按账号编号（claude#1），编号对不上用组织 ID 前 8 位。
    private func cardKey(_ cycle: QuotaCycle) -> String {
        guard let org = cycle.account else { return cycle.tool }
        if let account = accounts.first(where: { $0.org == org }) { return "\(cycle.tool)#\(account.number)" }
        return "\(cycle.tool)@\(org.prefix(8))"
    }

    private func accountNumber(_ key: String) -> Int? {
        key.split(separator: "#", maxSplits: 1).dropFirst().first.flatMap { Int($0) }
    }

    private func account(_ key: String) -> ClaudeAccountStat? {
        accountNumber(key).flatMap { number in accounts.first { $0.number == number } }
    }

    /// 卡片键去掉账号后缀就是工具 id。
    private func toolID(_ key: String) -> String {
        String(key.prefix { $0 != "#" && $0 != "@" })
    }

    /// 有周期的卡，顺序固定（刷新一次不换位置）：Antigravity 在前，其余按工具登记表；Claude 多账号当前登录的在前。
    private var allKeys: [String] {
        let present = Set(cycles.map(cardKey))
        return (["antigravity"] + ActivityTool.cycleTools.map(\.id)).flatMap { id -> [String] in
            guard id == "claude" else { return present.contains(id) ? [id] : [] }
            return present
                .filter { $0 == "claude" || $0.hasPrefix("claude#") || $0.hasPrefix("claude@") }
                .sorted { (account($0)?.live == true ? 0 : 1, $0) < (account($1)?.live == true ? 0 : 1, $1) }
        }
    }

    private var shownKeys: [String] {
        let keys = allKeys
        if let picked = selection.cycleTool, keys.contains(picked) { return [picked] }
        return keys
    }

    private func current(_ key: String, pool: String?) -> QuotaCycle? {
        cycles.first { cardKey($0) == key && $0.current && (pool == nil || $0.window_id == pool) }
    }

    private func past(_ key: String, pool: String?) -> [QuotaCycle] {
        cycles.filter { cardKey($0) == key && !$0.current && (pool == nil || $0.window_id == pool) }
            .sorted { $0.start > $1.start }
    }

    // MARK: - 标题

    private var header: some View {
        let keys = allKeys
        return VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("一个额度周期用了多少"))
                    .font(.system(size: Theme.fontSize(14), weight: .bold))
                    .foregroundStyle(Theme.tPrimary)
                Text(subtitle)
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
            if keys.count > 1 {
                ChoiceSegmented(options: [(id: String?.none, label: L("全部"))] + keys.map { (id: String?.some($0), label: name($0)) },
                                selection: $selection.cycleTool, capsule: true,
                                badge: { $0.flatMap(accountNumber) })
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var subtitle: String {
        var text = L("从上次额度重置算到下次重置")
        if let devices = detail.payload?.devices, devices.count > 1, selection.cycleTool != "antigravity" {
            text += L(" · %@ 台设备已合并", devices.count)
        }
        // 首屏是上次落盘的缓存，刷新完会变：标出来，免得当成实时值。
        if detail.refreshing && detail.payload != nil { text += L(" · 更新中") }
        return text
    }

    // MARK: - 卡

    @ViewBuilder
    private func cards(for key: String) -> some View {
        if key == "antigravity" {
            let pools = Set(cycles.filter { $0.tool == "antigravity" }.compactMap(\.window_id))
            VStack(alignment: .leading, spacing: 10) {
                ForEach(AntigravityHistoryWindow.allCases.filter { pools.contains($0.rawValue) }) { pool in
                    card(key, pool: pool)
                }
            }
        } else {
            card(key, pool: nil)
        }
    }

    @ViewBuilder
    private func card(_ key: String, pool: AntigravityHistoryWindow?) -> some View {
        let history = past(key, pool: pool?.rawValue)
        let tint = pool.map(poolTint) ?? self.tint(key)
        let expandKey = pool.map { "\(key):\($0.rawValue)" } ?? key
        let historyName = pool.map { "Antigravity · \(L($0.title))" } ?? name(key)
        if let cycle = current(key, pool: pool?.rawValue) {
            Card(tint: tint) {
                VStack(alignment: .leading, spacing: 12) {
                    currentCycle(cycle)
                    if !history.isEmpty {
                        Divider().overlay(tint.opacity(0.18))
                        pastCycles(key, history, compactTitle: true, expandKey: expandKey, name: historyName)
                    }
                }
            }
        } else if !history.isEmpty {
            Card(tint: tint) {
                pastCycles(key, history, compactTitle: false, expandKey: expandKey, name: historyName)
            }
        }
    }

    /// Antigravity 的 Claude/GPT 模型组用 Claude 色，和轨迹里那条线一致。
    private func poolTint(_ pool: AntigravityHistoryWindow) -> Color {
        pool == .thirdPartyWeek ? Theme.claude : tint("antigravity")
    }

    private func name(_ key: String) -> String {
        let id = toolID(key)
        return id == "antigravity" ? "Antigravity" : ActivityTool(rawValue: id)?.displayName ?? id
    }

    private func tint(_ key: String) -> Color {
        let id = toolID(key)
        return id == "antigravity" ? Theme.gemini : ActivityTool(rawValue: id)?.panelTint ?? Theme.codex
    }

    /// 拿不到额度读数的工具怎么找回来；没有专门说法的用通用一句，新工具不用改这里。
    private func recoveryHint(for tool: String) -> String {
        switch tool {
        case "claude": L("Claude Code 还没有周额度卡片：可打开 Claude Desktop 的 Usage 页面，") + L("或在「账号」页完成命令行登录。")
        case "grok": L("Grok 还没有额度卡片：登录一次 grok.com 让 Tokei 抓到额度读数。")
        case "codex": L("Codex 还没有周额度卡片：跑一次 codex 让它刷新额度读数。")
        default: L("%@ 还没有周额度卡片：用一次它，让 Tokei 读到额度。", name(tool))
        }
    }

    // MARK: - 当前周期

    private func currentCycle(_ cycle: QuotaCycle) -> some View {
        let key = cardKey(cycle)
        let signedIn = account(key)
        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 8) {
                let title = cycle.tool == "antigravity" ? "Antigravity · \(L10n.data(cycle.window_title ?? ""))"
                    : L(cycle.isMonthly ? "%@ 月额度" : "%@ 周额度", name(cycle.tool))
                Text(title)
                    .font(.system(size: Theme.fontSize(12), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                    .swapTransition(title)
                if let number = accountNumber(key) {
                    AccountBadge(number: number, tint: tint(cycle.tool))
                    if let signedIn {
                        Text(signedIn.live ? L("当前登录") : L("未登录"))
                            .font(.system(size: Theme.fontSize(10), weight: .medium))
                            .foregroundStyle(signedIn.live ? Theme.okGreen : Theme.warnOrange)
                    }
                }
                Spacer()
                let countdown = Fmt.countdown(cycle.end)
                Text(L("%@ 后重置", countdown))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .swapTransition(countdown)
            }
            HStack(alignment: .center, spacing: 16) {
                if let used = cycle.used_pct {
                    UsedRing(used: used, tint: cycle.window_id == AntigravityHistoryWindow.thirdPartyWeek.rawValue
                             ? Theme.claude : tint(cycle.tool))
                }
                spentColumn(cycle)
                if let projected = cycle.projectedTotal { fullQuotaColumn(projected, cost: cycle.projectedCost) }
                Spacer(minLength: 0)
            }
            HStack(spacing: 0) {
                let lead = cycle.tokensKnown ? " · " : ""
                if cycle.tokensKnown {
                    Text(Fmt.human(cycle.tokens) + " tokens").swapTransition(cycle.tokens)
                }
                if let used = cycle.used_pct {
                    Text(lead + L("已用 %@%%", String(format: "%.0f", used))).swapTransition(used)
                } else {
                    Text(lead + L("暂未获取到额度数据"))
                }
                if let readAt = cycle.cached_reading_at {
                    Text(" · " + L("上次读到 · %@", Fmt.reset(readAt)))
                }
            }
            .font(.num(Theme.fontSize(9.5)))
            .foregroundStyle(Theme.tTertiary)
            if let signedIn {
                if !signedIn.live {
                    Text(L("未登录：额度读数停在 %@，重置倒计时照常走；登录这个账号后自动更新。",
                           signedIn.q_updated.map { Fmt.reset($0) } ?? "—"))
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
            let devices = cycle.deviceBreakdown
            if devices.count > 1 {
                Text(devices.map { "\(L10n.data($0.name)) \(Fmt.human($0.tokens))" }.joined(separator: "  ·  "))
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

    /// 这个周期已经用了多少 token（估算的带「≈」，分不到账号时写「—」）和约合多少钱。
    private func spentColumn(_ cycle: QuotaCycle) -> some View {
        let tokens = cycle.tokensKnown ? (cycle.approx ? "≈" : "") + Fmt.human(cycle.tokens) : "—"
        return VStack(alignment: .leading, spacing: 2) {
            Text(L("这个周期已经用了"))
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tTertiary)
            Text(tokens)
                .font(.num(Theme.fontSize(22), .medium))
                .foregroundStyle(cycle.tokensKnown ? Theme.tPrimary : Theme.tTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .swapTransition(tokens)
            if let cost = cycle.costLabel {
                Text("≈ \(cost)")
                    .font(.num(Theme.fontSize(11), .semibold))
                    .foregroundStyle(Theme.tSecondary)
                    .swapTransition(cost)
                    .help(L("按 API 价估算；缺少完整明细时，周期首尾按 token 占比分摊"))
            }
        }
    }

    /// 用满额度约多少 token / 多少钱（按已用 token ÷ 已用 % 折算）。
    private func fullQuotaColumn(_ projected: Int, cost: Double?) -> some View {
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
            if let cost {
                Text(String(format: "≈ $%.0f", cost))
                    .font(.num(Theme.fontSize(10)))
                    .foregroundStyle(Theme.tTertiary)
                    .swapTransition(cost)
            }
        }
        .help(L("按本周期已记录用量与额度比例折算，估算随模型组合和设备覆盖变化。"))
    }

    // MARK: - 过去的周期

    private func pastCycles(_ key: String, _ all: [QuotaCycle], compactTitle: Bool,
                            expandKey: String, name historyName: String) -> some View {
        let tint = toolID(key) == "antigravity" && expandKey.hasSuffix(AntigravityHistoryWindow.thirdPartyWeek.rawValue)
            ? Theme.claude : self.tint(key)
        // 不足 1 天的碎片周期（多半是重置时间被反复重锚）不列，只在底部注明数量。
        let rows = all.filter { $0.durationDays >= 1.0 }
        let fragments = all.count - rows.count
        let peak = max(rows.map(\.tokens).max() ?? 1, 1)
        let expanded = selection.expandedCycleHistory.contains(expandKey)
        let folded = max(0, rows.count - Self.shownPastCycles)
        return VStack(alignment: .leading, spacing: 6) {
            Text(compactTitle ? L("过去几个周期") : L("%@ 过去几个周期", historyName))
                .font(.system(size: Theme.fontSize(11), weight: .semibold))
                .foregroundStyle(Theme.tSecondary)
            if rows.contains(where: { !$0.isMonthly && $0.durationDays < 6.5 }) {
                Text(L("不足 7 天的是重置时间被提前重锚，额度提前重置，长度不一样不能直接比。"))
                    .font(.system(size: Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // 按行号认行：切工具时同一行原地换内容；更早的周期收在统一折叠组件里。
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, cycle in
                    DisclosureReveal(open: index < Self.shownPastCycles || expanded) {
                        PastCycleRow(cycle: cycle, peak: peak, tint: tint).padding(.top, index == 0 ? 0 : 6)
                    }
                }
            }
            if folded > 0 {
                Button {
                    Disclosure.toggle(expandKey, in: $selection.expandedCycleHistory)
                } label: {
                    HStack(spacing: 5) {
                        DisclosureChevron(open: expanded, size: 8.5, color: tint.opacity(0.9))
                        Text(expanded ? L("收起更早周期") : L("查看更早的 %@ 个周期", folded))
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: Theme.fontSize(9.5), weight: .semibold))
                    .foregroundStyle(tint.opacity(0.9))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
            if fragments > 0 {
                Text(L("已隐藏 %@ 个不足 1 天的碎片周期", "\(fragments)"))
                    .font(.system(size: Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
            }
        }
    }
}

/// 过去一个周期的一行：起止日期、天数、token 条、token 和金额、用到多少。
private struct PastCycleRow: View {
    let cycle: QuotaCycle
    let peak: Int
    let tint: Color

    var body: some View {
        HStack(spacing: 8) {
            Text("\(Fmt.day(cycle.start)) → \(Fmt.day(cycle.end))")
                .font(.num(Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tTertiary)
                .frame(width: 92, alignment: .leading)
            Text(L("%@天", String(format: "%.1f", cycle.durationDays)))
                .font(.num(Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tTertiary)
                .frame(width: 38, alignment: .trailing)
            GeometryReader { geometry in
                Capsule()
                    .fill(tint.opacity(0.55))
                    .frame(width: geometry.size.width * CGFloat(cycle.tokensKnown ? cycle.tokens : 0) / CGFloat(peak))
            }
            .frame(height: 7)
            // token 在上、金额在下：一行放不下五列，叠起来不挤掉条的宽度。
            VStack(alignment: .trailing, spacing: 1) {
                Text(cycle.tokensKnown ? (cycle.approx ? "≈" : "") + Fmt.human(cycle.tokens) : "—")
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
            // 列宽按最宽的「用到100%」留（译文更长，写死会截成「…」）。
            ZStack(alignment: .trailing) {
                Text(L("用到%@%%", "100")).hidden()
                Text(cycle.used_pct.map { L("用到%@%%", String(format: "%.0f", $0)) } ?? "—")
            }
            .font(.num(Theme.fontSize(9)))
            .foregroundStyle(Theme.tTertiary)
            .lineLimit(1)
            .fixedSize()
            .frame(minWidth: 52, alignment: .trailing)
        }
    }
}

/// 周期已用比例的环：已用 ≥70% 变橙、≥85% 变红，和额度行同一规则。
private struct UsedRing: View {
    let used: Double
    let tint: Color

    var body: some View {
        let fraction = min(max(used, 0), 100) / 100
        ZStack {
            Circle().stroke(Theme.trackFill, lineWidth: 5)
            Circle()
                .trim(from: 0, to: max(0.001, fraction))
                .stroke(Theme.quotaTint(remaining: 100 - used, base: tint),
                        style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .ringTransition(fraction)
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
}

// MARK: - 额度轨迹

/// 统计 → 额度的下半：剩余额度曲线、最近回升、每天用了多少额度、最近额度变化、模型活动标记
/// （docs/app-spec/stats.md 第 2 节）。body 是几块并列的内容，放进页面的 VStack 后各占一格。
struct QuotaTrajectorySection: View {
    let frame: QuotaHistoryFrame
    let tool: QuotaHistoryTool
    @Binding var span: QuotaHistorySpan
    /// 正在看多账号里的某个 Claude 账号（空状态说明不一样）。
    let accountScoped: Bool
    /// Antigravity 要列「每天用了多少额度」的模型组。
    let pools: [String]

    var body: some View {
        Card(tint: tool.tint) {
            VStack(alignment: .leading, spacing: 12) {
                summary
                if let recovery = frame.latestRecovery {
                    recoveryNotice(recovery)
                }
                if frame.projection.lineData.isEmpty {
                    emptyState
                } else {
                    QuotaHistoryChart(frameKey: frame.key, projection: frame.projection,
                                      start: frame.start, end: frame.now, span: span,
                                      colors: Dictionary(uniqueKeysWithValues: frame.projection.windowNames.map {
                                          ($0, QuotaSeriesColor.of($0, tool: tool))
                                      }))
                        .equatable()
                }
            }
        }
        ForEach(dailyWindows, id: \.self) { window in
            dailyConsumption(window)
        }
        changes
        if tool != .antigravity { activityList }
    }

    private func color(_ window: String) -> Color { QuotaSeriesColor.of(window, tool: tool) }

    // MARK: - 曲线卡

    /// 每条线的当前剩余、采样点数、最大一段下降；窄面板放不下就折行。
    private var summary: some View {
        let projection = frame.projection
        return FlowRow(spacing: 18) {
            ForEach(projection.windowNames, id: \.self) { window in
                let value = projection.latestValues[window]
                VStack(alignment: .leading, spacing: 3) {
                    Text(window == "5 小时" ? L("5h 剩余") : L("%@ 剩余", L(window))) // l10n-ignore
                        .font(.system(size: Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                        .lineLimit(1)
                    Text(value.map { String(format: "%.1f%%", $0) } ?? "—")
                        .font(.system(size: Theme.fontSize(15), weight: .bold, design: .rounded))
                        .foregroundStyle(value.map { $0 <= 15 ? Color.red : color(window) } ?? Theme.tTertiary)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(L("采样点"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
                Text("\(projection.points.count)")
                    .font(.system(size: Theme.fontSize(15), weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.tPrimary)
            }
            if let biggest = projection.dropEvents.max(by: { $0.drop < $1.drop }) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L("最大区间下降"))
                        .font(.system(size: Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                    Text(String(format: "-%.1f%% / %dmin", biggest.drop, biggest.durationMinutes))
                        .font(.num(Theme.fontSize(12), .semibold))
                        .foregroundStyle(color(biggest.window))
                }
            }
        }
    }

    /// 最近一次回升 / 回满；发生在当前跨度之前时给个「查看曲线」切到 1 周。
    private func recoveryNotice(_ event: QuotaChangeEvent) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.up.circle.fill")
                .foregroundStyle(color(event.window))
            VStack(alignment: .leading, spacing: 3) {
                Text(event.isFullRecovery ? L("最近回满") : L("最近回升"))
                    .font(.system(size: Theme.fontSize(10.5), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                Text("\(Fmt.mdhmFormatter.string(from: event.timestamp)) · \(L(event.window)) · \(String(format: "%.0f%% → %.0f%%", event.previousRemaining, event.remaining))")
                    .font(.num(Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tSecondary)
            }
            Spacer(minLength: 4)
            if event.timestamp < frame.start {
                Button(L("查看曲线")) { span = .week }
                    .font(.system(size: Theme.fontSize(10), weight: .semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(tool.tint)
            }
        }
        .padding(10)
        .background(tool.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.xyaxis.line")
                .font(.system(size: Theme.fontSize(24)))
                .foregroundStyle(tool.tint.opacity(0.8))
            Text(L("正在开始记录额度轨迹"))
                .font(.system(size: Theme.fontSize(12), weight: .semibold))
                .foregroundStyle(Theme.tSecondary)
            Text(accountScoped
                 ? L("曲线只在这个账号登录时记录；换号之前的记录没有账号标记，画不进来。")
                 : L("Tokei 每 30 秒刷新，曲线按分钟聚合。保持应用运行后，这里会逐步出现数据。"))
                .font(.system(size: Theme.fontSize(10)))
                .foregroundStyle(Theme.tTertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 210)
    }

    // MARK: - 每天用了多少额度

    /// 列哪几个窗口：Claude 看「周 · 全部」（窗口表里的第二个），其余工具只有一个窗口取第一个，
    /// Antigravity 每个模型组各一份。Grok 只有一个窗口，所以不能写死取第几个。
    private var dailyWindows: [String] {
        if tool == .antigravity { return pools }
        let names = tool.windowNames
        let pick = tool == .claude ? names.dropFirst().first ?? names.first : names.first
        return [pick ?? ""]
    }

    @ViewBuilder
    private func dailyConsumption(_ window: String) -> some View {
        let rows = Array(frame.daily.filter { $0.window == window }.prefix(7))
        if !rows.isEmpty {
            let longest = max(rows.map(\.consumed).max() ?? 0, 0.1)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(L("每天用了多少额度"))
                        .font(.system(size: Theme.fontSize(12), weight: .bold))
                        .foregroundStyle(Theme.tPrimary)
                    Text(L(window))
                        .font(.system(size: Theme.fontSize(9.5), weight: .semibold))
                        .foregroundStyle(color(window))
                }
                ForEach(rows) { day in
                    HStack(spacing: 8) {
                        Text(Calendar.current.isDateInToday(day.dayStart) ? L("今天") : Fmt.mdFormatter.string(from: day.dayStart))
                            .font(.num(Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tTertiary)
                            .frame(width: 40, alignment: .leading)
                        GeometryReader { proxy in
                            Capsule()
                                .fill(color(day.window).opacity(day.isComplete ? 0.85 : 0.4))
                                .frame(width: max(2, proxy.size.width * CGFloat(day.consumed / longest)))
                        }
                        .frame(width: 96, height: 7)
                        let amount = String(format: "%.1f%%", day.consumed)
                        Text(day.isComplete ? amount : L("约 %@", amount))
                            .font(.num(Theme.fontSize(10.5), .semibold))
                            .foregroundStyle(Theme.tPrimary)
                            .frame(width: 64, alignment: .trailing)
                        if day.refills > 0 {
                            Text(L("回升 ×%@", day.refills))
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

    // MARK: - 最近额度变化 / 模型活动

    private var changes: some View {
        let events = frame.projection.changeEvents
        let withDate = span.axisShowsDate
        return VStack(alignment: .leading, spacing: 8) {
            Text(L("最近额度变化"))
                .font(.system(size: Theme.fontSize(12), weight: .bold))
                .foregroundStyle(Theme.tPrimary)
            if events.isEmpty {
                Text(L("当前时间范围内还没有检测到明显额度变化"))
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tTertiary)
            } else {
                ForEach(Array(events.prefix(8))) { event in
                    HStack(spacing: 8) {
                        Text((withDate ? Fmt.mdhmFormatter : Fmt.hmFormatter).string(from: event.timestamp))
                            .font(.num(Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tTertiary)
                            .frame(width: withDate ? 78 : 40, alignment: .leading)
                        // 列宽按这个工具最长的窗口名留，译文折行时各行也对齐。
                        ZStack(alignment: .leading) {
                            ForEach(tool.windowNames, id: \.self) { Text(L($0)).hidden() }
                            Text(L(event.window))
                                .foregroundStyle(color(event.window))
                        }
                        .font(.system(size: Theme.fontSize(9.5), weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .frame(minWidth: 62, alignment: .leading)
                        Text(String(format: "%+.1f%%", event.change))
                            .font(.num(Theme.fontSize(10.5), .semibold))
                            .foregroundStyle(event.isRecovery ? color(event.window) : Theme.tPrimary)
                            .frame(width: 62, alignment: .trailing)
                        Text(event.isRecovery ? (event.isFullRecovery ? L("回满") : L("回升")) : L("%@ 分钟", event.durationMinutes))
                            .font(.system(size: Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tTertiary)
                        ModelActivityText(activity: event.activity)
                        Spacer()
                    }
                }
            }
        }
    }

    private var activityList: some View {
        let events = frame.projection.activityEvents
        return VStack(alignment: .leading, spacing: 8) {
            Text(L("模型活动标记"))
                .font(.system(size: Theme.fontSize(12), weight: .bold))
                .foregroundStyle(Theme.tPrimary)
            if events.isEmpty {
                Text(L("尚未检测到该工具的模型 token 增量"))
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tTertiary)
            } else {
                ForEach(Array(events.prefix(8))) { event in
                    HStack(spacing: 8) {
                        Text(Fmt.hmFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(event.timestamp))))
                            .font(.num(Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tTertiary)
                            .frame(width: 40, alignment: .leading)
                        ModelActivityText(activity: event.activity)
                        Spacer()
                    }
                }
            }
        }
    }
}

/// 同一分钟里各模型多了多少 token，一行写完。
private struct ModelActivityText: View {
    let activity: [QuotaModelActivity]

    var body: some View {
        Text(activity.map { "\($0.model) +\(Fmt.human($0.tokenDelta))" }.joined(separator: " · "))
            .font(.num(Theme.fontSize(9.5)))
            .foregroundStyle(Theme.tSecondary)
            .lineLimit(1)
    }
}

/// 每条额度线的颜色：Claude 三条各有专色，其余工具的窗口用工具色。
enum QuotaSeriesColor {
    static func of(_ window: String, tool: QuotaHistoryTool) -> Color {
        switch (tool, window) {
        case (.claude, "5 小时"): // l10n-ignore
            Color(light: Color(red: 0.92, green: 0.36, blue: 0.20), dark: Color(red: 1.00, green: 0.43, blue: 0.28))
        case (.claude, "周 · 全部"): // l10n-ignore
            Color(light: Color(red: 0.52, green: 0.38, blue: 0.92), dark: Color(red: 0.66, green: 0.55, blue: 1.00))
        case (.claude, "周 · Fable"): // l10n-ignore
            // 浅色玻璃上亮黄发虚，浅色下用深一点的琥珀。
            Color(light: Color(red: 0.80, green: 0.50, blue: 0.00), dark: Color(red: 1.00, green: 0.72, blue: 0.16))
        case (.codex, "周"): // l10n-ignore
            Theme.codex
        case (.grok, "额度"): // l10n-ignore
            Theme.grok
        case (.antigravity, "Claude/GPT 周"): // l10n-ignore
            Theme.claude
        default:
            tool.tint
        }
    }
}

/// 剩余额度曲线。自己管悬停状态：鼠标移动只重画图，不重算整页。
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

    private func color(_ window: String) -> Color { colors[window] ?? Theme.claude }

    var body: some View {
        let recoveries = Set(projection.recoveryEvents.map(\.id))
        Chart {
            ForEach(projection.lineData) { datum in
                LineMark(x: .value(L("时间"), datum.timestamp),
                         y: .value(L("剩余额度"), datum.remaining),
                         series: .value(L("额度窗口"), L(datum.window)))
                    .foregroundStyle(by: .value(L("额度窗口"), L(datum.window)))
                    .interpolationMethod(.stepEnd)
                    .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
            }
            ForEach(projection.markerData) { datum in
                let newest = projection.latestDatumIDs.contains(datum.id)
                let recovery = recoveries.contains(datum.id)
                PointMark(x: .value(L("活动时间"), datum.timestamp),
                          y: .value(L("活动额度"), datum.remaining))
                    .foregroundStyle(by: .value(L("额度窗口"), L(datum.window)))
                    .symbol(recovery ? .diamond : .circle)
                    .symbolSize(recovery ? 64 : (newest ? 16 : 8))
                    .opacity(recovery || newest ? 1 : 0.62)
            }
            if let recovery = projection.recoveryEvents.first {
                let tint = colors[recovery.window] ?? Theme.codex
                RuleMark(x: .value(L("时间"), recovery.timestamp))
                    .foregroundStyle(tint.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .annotation(position: .top, alignment: .center) {
                        Text(recovery.isFullRecovery ? L("回满") : L("回升"))
                            .font(.system(size: Theme.fontSize(9), weight: .semibold))
                            .foregroundStyle(tint)
                    }
            }
        }
        .chartXScale(domain: start ... end)
        .chartYScale(domain: 0 ... 100, range: .plotDimension(padding: 5))
        // 图例写译名，颜色按窗口标识取，两边同一顺序。
        .chartForegroundStyleScale(domain: projection.windowNames.map { L($0) },
                                   range: projection.windowNames.map(color))
        .chartLegend(position: .top, alignment: .trailing, spacing: 10)
        .chartXAxis {
            AxisMarks(values: .stride(by: .hour, count: span.axisStride)) { _ in
                AxisGridLine().foregroundStyle(Theme.gridLine)
                AxisTick().foregroundStyle(Color.primary.opacity(0.2))
                AxisValueLabel(format: span.axisShowsDate
                               ? .dateTime.month(.twoDigits).day(.twoDigits)
                               : .dateTime.hour().minute())
                    .font(.num(Theme.fontSize(8.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: [0, 25, 50, 75, 100]) { value in
                AxisGridLine().foregroundStyle(Theme.gridLine)
                AxisValueLabel {
                    if let percent = value.as(Int.self) { Text("\(percent)%") }
                }
                .font(.num(Theme.fontSize(8.5)))
                .foregroundStyle(Theme.tTertiary)
            }
        }
        .frame(height: 235)
        .chartOverlay { proxy in
            ChartHoverLayer(proxy: proxy) { location, plot in
                if let location, plot.contains(location),
                   let date: Date = proxy.value(atX: location.x - plot.minX),
                   let sample = projection.nearestHoverSample(to: date),
                   let x = proxy.position(forX: sample.timestamp) {
                    hover = (sample: sample, x: x + plot.minX)
                } else {
                    hover = nil
                }
            } bubble: { plot in
                if let hover, !hover.sample.rows.isEmpty {
                    bubble(hover.sample, x: hover.x, plot: plot)
                }
            }
        }
    }

    /// 竖线 + 这一刻各窗口的剩余；气泡跟着竖线走，碰到左右边就停住。
    private func bubble(_ sample: QuotaHoverSample, x: CGFloat, plot: CGRect) -> some View {
        let width: CGFloat = 154
        let left = min(max(x - width / 2, plot.minX), max(plot.minX, plot.maxX - width))
        return ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(Color.primary.opacity(0.3))
                .frame(width: 1, height: plot.height)
                .position(x: x, y: plot.midY)
            VStack(alignment: .leading, spacing: 3) {
                Text(Fmt.hmFormatter.string(from: sample.timestamp))
                    .font(.num(Theme.fontSize(9.5), .semibold))
                    .foregroundStyle(Theme.tPrimary)
                ForEach(sample.rows) { row in
                    HStack(spacing: 4) {
                        Circle().fill(color(row.window)).frame(width: 5, height: 5)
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
                if !sample.activity.isEmpty {
                    Text(sample.activity.map { "\($0.model) +\(Fmt.human($0.tokenDelta))" }.joined(separator: " · "))
                        .font(.num(Theme.fontSize(8.5)))
                        .foregroundStyle(Theme.tTertiary)
                        .lineLimit(1)
                }
            }
            .chartBubble(width: width)
            .offset(x: left, y: plot.minY + 4)
            .allowsHitTesting(false)
        }
    }
}

extension View {
    /// 图表悬停气泡的底和边（额度曲线、每日用量柱共用）。
    func chartBubble(width: CGFloat) -> some View {
        padding(.horizontal, 7)
            .padding(.vertical, 6)
            .frame(width: width, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Theme.bubbleFill)
                    .shadow(color: Color.black.opacity(0.22), radius: 5, y: 2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Theme.bubbleEdge, lineWidth: 0.75)
            )
    }
}

private extension QuotaHistoryTool {
    /// 这条轨迹的主色：和面板里这个工具的颜色一致。
    var tint: Color { Theme.toolColor(for: rawValue) }
}

// MARK: - 长跨度用量趋势

/// 额度页选 1月 / 1年时的下半：每日真实 token（docs/app-spec/stats.md 第 4 节）。
/// 额度百分比快照只留 7 天，长跨度没有曲线可画，改用合并了所有设备的每日账本。
struct QuotaUsageTrendCard: View {
    let points: [QuotaDailyPoint]

    /// 有周额度的工具一律列出；只有趋势的（如 WorkBuddy）这段时间用过才列，没用过的人不会看到一列 0。
    private var tools: [ActivityTool] {
        ActivityTool.trendTools.filter { tool in
            tool.quotaPage == .full || points.contains { $0.tokens(for: tool.id) > 0 }
        }
    }

    var body: some View {
        let tools = self.tools
        let sums = tools.map { tool in
            (tool: tool,
             tokens: points.reduce(0) { $0 + $1.tokens(for: tool.id) },
             credits: points.reduce(0.0) { $0 + $1.credits(for: tool.id) })
        }
        Card(tint: Theme.codex) {
            VStack(alignment: .leading, spacing: 12) {
                // 一行最多 4 个工具，多的折到下一行；合计单独一行。
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .topLeading), count: 4),
                          alignment: .leading, spacing: 10) {
                    ForEach(sums, id: \.tool.id) { sum in
                        TrendStat(title: sum.tool.displayName, tokens: sum.tokens, tint: sum.tool.panelTint,
                                  credits: sum.tool.metric == .credits ? sum.credits : nil)
                    }
                }
                TrendStat(title: L("合计"), tokens: sums.reduce(0) { $0 + $1.tokens }, tint: Theme.tPrimary, credits: nil)
                if points.isEmpty {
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
                } else {
                    QuotaDailyChart(points: points, tools: tools)
                }
            }
        }
    }
}

/// 一个工具这段时间的 token：大字缩写、小字完整数，按积分计费的再加一行积分。
private struct TrendStat: View {
    let title: String
    let tokens: Int
    let tint: Color
    let credits: Double?

    var body: some View {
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
            if let credits, credits > 0 {
                Text(L("%@ 积分", Fmt.credits(credits)))
                    .font(.num(Theme.fontSize(8.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 每日 token 堆叠柱，悬停看当天各工具的数。
private struct QuotaDailyChart: View {
    let points: [QuotaDailyPoint]
    let tools: [ActivityTool]

    @State private var hovered: QuotaDailyPoint?

    private struct Bar: Identifiable {
        let day: Date
        let tool: String
        let tokens: Int
        var id: String { "\(day.timeIntervalSince1970)-\(tool)" }
    }

    private var bars: [Bar] {
        points.flatMap { point -> [Bar] in
            guard let day = Fmt.ymdFormatter.date(from: point.d) else { return [] }
            return tools.map { Bar(day: day, tool: $0.displayName, tokens: point.tokens(for: $0.id)) }
        }
    }

    var body: some View {
        Chart(bars) { bar in
            BarMark(x: .value(L("日期"), bar.day, unit: .day), y: .value("Token", bar.tokens))
                .foregroundStyle(by: .value(L("工具"), bar.tool))
        }
        .chartForegroundStyleScale(domain: tools.map(\.displayName), range: tools.map(\.panelTint))
        .chartLegend(position: .top, alignment: .trailing, spacing: 10)
        .chartXAxis {
            // 大约 8 个刻度。
            AxisMarks(values: .stride(by: .day, count: max(points.count / 8, 1))) { _ in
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
                    if let tokens = value.as(Int.self) { Text(Fmt.human(tokens)) }
                }
                .font(.num(Theme.fontSize(8.5)))
                .foregroundStyle(Theme.tTertiary)
            }
        }
        .frame(height: 235)
        .chartOverlay { proxy in
            ChartHoverLayer(proxy: proxy) { location, plot in
                if let location, plot.contains(location), let date: Date = proxy.value(atX: location.x - plot.minX) {
                    let key = Fmt.ymdFormatter.string(from: date)
                    hovered = points.first { $0.d == key }
                } else {
                    hovered = nil
                }
            } bubble: { plot in
                if let hovered {
                    bubble(hovered).offset(x: plot.minX + 6, y: plot.minY + 4).allowsHitTesting(false)
                }
            }
        }
    }

    private func bubble(_ point: QuotaDailyPoint) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(point.d)
                .font(.num(Theme.fontSize(9.5), .semibold))
                .foregroundStyle(Theme.tPrimary)
            ForEach(tools, id: \.id) { tool in
                let credits = tool.metric == .credits ? point.credits(for: tool.id) : 0
                HStack(spacing: 4) {
                    Circle().fill(tool.panelTint).frame(width: 5, height: 5)
                    Text(tool.displayName)
                        .font(.system(size: Theme.fontSize(9)))
                        .foregroundStyle(Theme.tSecondary)
                    Spacer(minLength: 4)
                    Text(Fmt.human(point.tokens(for: tool.id)) + (credits > 0 ? " · " + L("%@ 积分", Fmt.credits(credits)) : ""))
                        .font(.num(Theme.fontSize(9.5), .semibold))
                        .foregroundStyle(Theme.tPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            Text(L("合计 %@", Fmt.grouped(tools.reduce(0) { $0 + point.tokens(for: $1.id) })))
                .font(.num(Theme.fontSize(8.5)))
                .foregroundStyle(Theme.tTertiary)
        }
        .chartBubble(width: 200)
    }
}
