import SwiftUI

// 统计 → 用量最上面的回顾（docs/app-spec/stats.md 第 6 节）：头卡（总 token、花费彩蛋）、数字格、
// 巅峰日、成就墙、活跃时段。切时间范围时卡片不动，里面的值原地换。小零件在 WrappedPieces.swift。
struct WrappedView: View {
    let data: WrappedData
    @Binding var period: WrappedPeriod
    var onPeriodChange: (WrappedPeriod) -> Void = { (_: WrappedPeriod) in }

    @State private var showsEveryBadge = false
    /// 花费彩蛋这次说哪句（咖啡 / 火锅 / 码字），每次出现随机挑。
    @State private var funSeed: Int = 0
    @State private var celebrating = false

    /// 成就墙常驻几个，多出来的折起来。
    private static let pinnedBadges = 10

    private var sections: some View {
        VStack(alignment: .leading, spacing: CGFloat(12)) {
            headline
            numberGrid
            if let top = data.peak_days?.prefix(3), !top.isEmpty {
                peakDayList(Array(top))
            }
            if !data.achievements.isEmpty {
                badgeWall(data.achievements)
            }
            Rectangle().fill(Theme.separator).frame(height: 0.5)
            HourRhythm(hours: data.hours)
        }
    }

    private var confettiLayer: some View {
        ConfettiView().frame(height: 220).allowsHitTesting(false)
    }

    var body: some View {
        sections
            .overlay(alignment: .top) { if celebrating { confettiLayer } }
            .onAppear { funSeed = Int.random(in: 0...2) }
            // 撒花和「成就记成看过」要等这一页真正亮出来再做；用量页可能在后台预搭，那时做就白费了。
            .onPageShown {
                if Self.checkMilestone(data.total_tokens) { celebrate() }
                let titles = data.achievements.map(\.title)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { Self.recordViewed(titles) }
            }
    }

    private func celebrate() {
        celebrating = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { celebrating = false }
    }

    // MARK: - 本机记忆：看过哪些成就、到过第几个十亿

    private static let seenBadgesKey = "seenAchievements"
    private static let milestoneKey = "lastTokenMilestone"

    /// 已经看过的成就（按采集器给的中文原名记），没看过的才扫金光。
    static func viewedSet() -> Set<String> {
        let stored = UserDefaults.standard.stringArray(forKey: seenBadgesKey)
        return Set(stored ?? [])
    }

    static func recordViewed(_ titles: [String]) {
        var known = viewedSet()
        known.formUnion(titles)
        UserDefaults.standard.set(Array(known), forKey: seenBadgesKey)
    }

    /// 每满 10 亿 token 算一档；这次比记下的档位高就记下新档位、返回 true（撒一次花）。
    static func checkMilestone(_ total: Int) -> Bool {
        let tier = total / 1_000_000_000
        let store = UserDefaults.standard
        guard tier > store.integer(forKey: milestoneKey) else { return false }
        store.set(tier, forKey: milestoneKey)
        return true
    }

    // MARK: - 头卡

    private var headlineTitleRow: some View {
        let label = HStack(spacing: 5) {
            Image(systemName: "sparkles")
            Text(L("回顾")).tracking(1.5)
        }
        return HStack(spacing: 5) {
            label
                .font(.system(size: Theme.fontSize(11), weight: .bold))
                .foregroundStyle(Theme.tSecondary)
            Spacer()
            PeriodSwitch(period: period) { picked in
                if picked == period { return }
                period = picked
                onPeriodChange(picked)
            }
        }
    }

    private var headlineSpanRow: some View {
        HStack(spacing: 4) {
            if !data.first_day.isEmpty {
                let since = period == .all ? L("自 %@", data.first_day) : data.first_day
                Text(since).swapTransition(data.first_day + period.rawValue)
            }
            if data.active_days > 0 {
                Text(L("· %@ 天活跃", data.active_days)).swapTransition(data.active_days)
            }
        }
        .font(.num(Theme.fontSize(9)))
        .foregroundStyle(Theme.tTertiary)
    }

    private func headlineTotalRow(_ shown: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(shown)
                .font(.num(Theme.fontSize(38), .semibold))
                .tracking(-1)
                .foregroundStyle(Theme.tPrimary)
                .numberTransition(shown)
            Text("tokens")
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.tTertiary)
        }
    }

    private var headline: some View {
        let stack = VStack(alignment: .leading, spacing: 5) {
            headlineTitleRow
            headlineSpanRow
            headlineTotalRow(Fmt.compactCount(data.total_tokens))
            if data.total_cost > 0 {
                let fact = funFact
                Text("💡 " + fact).ink(9.5, Theme.tSecondary).swapTransition(fact)
            }
        }
        return stack
            .frame(maxWidth: .infinity, alignment: Alignment.leading)
            .padding(Theme.outerPad)
            .background(CardChrome(radius: Theme.cardRadius, gradientEdge: true))
    }

    /// 把花费换成生活里的东西：咖啡一杯 4 美元、火锅一顿 40 美元；或者把 token 折成字数（每 token 0.6 字）。
    private var funFact: String {
        let cost = data.total_cost
        if funSeed == 0 { return L("这些花费 ≈ %@ 杯咖啡 ☕", Int((cost / 4).rounded()).formatted()) }
        if funSeed == 1 { return L("这些花费 ≈ %@ 顿火锅 🍲", Int((cost / 40).rounded()).formatted()) }
        return L("这些 token ≈ 码了 %@ 字 ✍️", Fmt.compactCount(Int(Double(data.total_tokens) * 0.6)))
    }

    // MARK: - 数字格

    /// 第一行三格（总成本、当前连续、日均），第二行两格（峰值日、占两格宽的本命模型）。每格等宽等高，不挤出省略号。
    private var numberGrid: some View {
        let d = data
        let days = Double(max(d.active_days, 1))
        let dailyUSD = d.active_days > 0 ? d.total_cost / Double(d.active_days) : 0
        let dailyCNY = (d.cost_cny ?? 0) / days
        return Grid(horizontalSpacing: 7, verticalSpacing: 7) {
            GridRow {
                NumberTile(L("总成本"), usd: d.total_cost, cny: d.cost_cny, tint: Theme.claude)
                NumberTile(L("当前连续"), text: L("%@ 天", d.streak_cur), tint: Theme.hermes, symbol: "flame.fill")
                NumberTile(L("日均"), usd: dailyUSD, cny: dailyCNY, tint: Theme.gemini)
            }
            GridRow {
                NumberTile(L("峰值日"), text: peakDate(d.busiest.date), tint: Theme.warnRed)
                NumberTile(L("本命模型"), text: L10n.data(d.top_model.name), tint: Theme.codex)
                    .gridCellColumns(2)
            }
        }
        .fixedSize(horizontal: false, vertical: true)  // 每格按内容定高，不被压扁
    }

    // MARK: - 巅峰日

    /// token 最多的三天（现存日志加持久账本一起算），每天后面跟当天做过的项目。
    private func peakDayList(_ peaks: [WrappedPeakDay]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionTitle(L("巅峰日"))
            VStack(spacing: 5) {
                ForEach(Array(peaks.enumerated()), id: \.element.date) { rank, p in
                    PeakDayRow(rank: rank, date: peakDate(p.date), tokens: Fmt.compactCount(p.tokens),
                               projects: readableProjects(p.projects))
                }
            }
        }
    }

    /// 名字里带原始会话 ID（`2026-10-03` 式日期，或连续 10 位以上数字）的项目不列：看不懂，还会被截断。
    private func readableProjects(_ names: [String]?) -> [String] {
        let rawIDs = [#"\d{4}-\d{2}-\d{2}"#, #"\d{10,}"#]
        return (names ?? []).filter { name in
            !rawIDs.contains { name.range(of: $0, options: .regularExpression) != nil }
        }
    }

    /// "2026-07-21" 写成 "7月21日"；别的格式原样返回。
    private func peakDate(_ date: String) -> String {
        let pieces = date.split(separator: "-")
        guard pieces.count == 3, let month = Int(pieces[1]), let day = Int(pieces[2]) else { return date }
        return L("%@月%@日", month, day)
    }

    // MARK: - 成就墙

    private func badgeWall(_ all: [WrappedAchievement]) -> some View {
        let seen = Self.viewedSet()
        let folding = all.count > Self.pinnedBadges
        let grid = { (badges: ArraySlice<WrappedAchievement>, step: Double) in
            BadgeGrid(badges: badges, seen: seen, step: step)
        }
        let header = HStack(spacing: 5) {
            SectionTitle(L("成就"))
            CountPill(count: all.count)
            Spacer()
            if folding {
                FoldToggle(open: showsEveryBadge) { Disclosure.toggle($showsEveryBadge) }
            }
        }
        return VStack(alignment: .leading, spacing: 7) {
            header
            // 前 10 个常驻，其余在下面长开 / 收起。
            VStack(alignment: .leading, spacing: 0) {
                grid(all.prefix(Self.pinnedBadges), 0.07)
                if folding {
                    DisclosureReveal(open: showsEveryBadge) {
                        grid(all.dropFirst(Self.pinnedBadges), 0.04).padding(.top, 7)
                    }
                }
            }
        }
    }
}
