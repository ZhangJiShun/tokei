import SwiftUI

// 统计 → 用量最上面的回顾卡片：总 token、花费、连续天、峰值日、本命模型、巅峰日、成就、活跃时段
// （docs/app-spec/stats.md 第 6 节）。切时间范围时卡片不动，里面的值原地换。
struct WrappedView: View {
    let data: WrappedData
    @Binding var period: WrappedPeriod
    var onPeriodChange: (WrappedPeriod) -> Void = { _ in }
    @State private var achievementsExpanded = false
    /// 花费换算彩蛋这次说哪一句（咖啡 / 火锅 / 码字），出现时随机挑。
    @State private var funSeed = 0
    @State private var showConfetti = false

    /// 成就默认列几个，其余折起来。
    private static let shownAchievements = 10

    var body: some View {
        let d = data
        VStack(alignment: .leading, spacing: 12) {
            hero(d)
            statChips(d)
            if let peaks = d.peak_days, !peaks.isEmpty { peakDays(peaks) }
            if !d.achievements.isEmpty { achievements(d.achievements) }
            Rectangle().fill(Theme.separator).frame(height: 0.5)
            RhythmChart(hours: d.hours)
        }
        .overlay(alignment: .top) {
            if showConfetti { ConfettiView().frame(height: 220).allowsHitTesting(false) }
        }
        .onAppear { funSeed = Int.random(in: 0...2) }
        // 撒花、把成就记成看过：等这一页真正显示出来再做——用量页可能在后面预搭着（看不见），那时记了就错过了。
        .onPageShown {
            if Self.checkMilestone(data.total_tokens) {
                showConfetti = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { showConfetti = false }
            }
            let titles = data.achievements.map(\.title)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { Self.markSeen(titles) }
        }
    }

    // MARK: - 看过的成就、token 里程碑（存在本机，驱动金光和撒花）

    private static let seenKey = "seenAchievements"
    private static let milestoneKey = "lastTokenMilestone"

    static func seenSet() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: seenKey) ?? [])
    }

    static func markSeen(_ titles: [String]) {
        UserDefaults.standard.set(Array(seenSet().union(titles)), forKey: seenKey)
    }

    /// 每 10 亿 token 一档；跨进新的一档返回 true（并记下），撒一次花。
    static func checkMilestone(_ tokens: Int) -> Bool {
        let level = tokens / 1_000_000_000
        guard level > UserDefaults.standard.integer(forKey: milestoneKey) else { return false }
        UserDefaults.standard.set(level, forKey: milestoneKey)
        return true
    }

    // MARK: - 头部

    private func hero(_ d: WrappedData) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "sparkles").font(.system(size: Theme.fontSize(11), weight: .bold))
                    .foregroundStyle(Theme.tSecondary)
                Text(L("回顾")).font(.system(size: Theme.fontSize(11), weight: .bold)).tracking(1.5)
                    .foregroundStyle(Theme.tSecondary)
                Spacer()
                PeriodPicker(period: period, select: selectPeriod)
            }
            HStack(spacing: 4) {
                if !d.first_day.isEmpty {
                    Text(period == .all ? L("自 %@", d.first_day) : d.first_day)
                        .font(.num(Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
                        .swapTransition(d.first_day + period.rawValue)
                }
                if d.active_days > 0 {
                    Text(L("· %@ 天活跃", d.active_days))
                        .font(.num(Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
                        .swapTransition(d.active_days)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                let total = Fmt.human(d.total_tokens)
                Text(total)
                    .font(.num(Theme.fontSize(38), .semibold))
                    .tracking(-1)
                    .foregroundStyle(Theme.tPrimary)
                    .numberTransition(total)
                Text("tokens").font(.system(size: Theme.fontSize(10.5))).foregroundStyle(Theme.tTertiary)
            }
            if d.total_cost > 0 {
                let fact = funFact(d)
                Text("💡 " + fact)
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tSecondary)
                    .swapTransition(fact)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.outerPad)
        .background(CardChrome(radius: Theme.cardRadius, gradientEdge: true))
    }

    private func selectPeriod(_ next: WrappedPeriod) {
        guard next != period else { return }
        period = next
        onPeriodChange(next)
    }

    /// 花费换算成生活里的东西：一杯咖啡 4 美元、一顿火锅 40 美元；或者 token 折成字数（0.6 字 / token）。
    private func funFact(_ d: WrappedData) -> String {
        switch funSeed {
        case 0: L("这些花费 ≈ %@ 杯咖啡 ☕", Int((d.total_cost / 4).rounded()).formatted())
        case 1: L("这些花费 ≈ %@ 顿火锅 🍲", Int((d.total_cost / 40).rounded()).formatted())
        default: L("这些 token ≈ 码了 %@ 字 ✍️", Fmt.human(Int(Double(d.total_tokens) * 0.6)))
        }
    }

    // MARK: - 数字格

    /// 3 + 2 的网格：第二行的「本命模型」占两格（名字长），每格等宽等高，文字不被挤成省略号。
    private func statChips(_ d: WrappedData) -> some View {
        let perDay = d.active_days > 0 ? d.total_cost / Double(d.active_days) : 0
        let perDayCNY = (d.cost_cny ?? 0) / Double(max(d.active_days, 1))
        return Grid(horizontalSpacing: 7, verticalSpacing: 7) {
            GridRow {
                StatChip(money: L("总成本"), d.total_cost, d.cost_cny, tint: Theme.claude)
                    .moneyTip(d.total_cost, d.cost_cny)
                StatChip(label: L("当前连续"), value: L("%@ 天", d.streak_cur), tint: Theme.hermes, icon: "flame.fill")
                StatChip(money: L("日均"), perDay, perDayCNY, tint: Theme.gemini)
                    .moneyTip(perDay, perDayCNY)
            }
            GridRow {
                StatChip(label: L("峰值日"), value: peakDate(d.busiest.date), tint: Theme.warnRed)
                StatChip(label: L("本命模型"), value: L10n.data(d.top_model.name), tint: Theme.codex)
                    .gridCellColumns(2)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - 巅峰日

    /// token 最多的 3 天（现存日志和持久账本合起来算），后面跟当天做过的项目。
    private func peakDays(_ peaks: [WrappedPeakDay]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(L("巅峰日")).font(.system(size: Theme.fontSize(13), weight: .bold)).foregroundStyle(Theme.tPrimary)
            VStack(spacing: 5) {
                ForEach(Array(peaks.prefix(3).enumerated()), id: \.element.date) { rank, p in
                    let first = rank == 0
                    HStack(spacing: 8) {
                        Text("\(rank + 1)")
                            .font(.num(Theme.fontSize(10), .semibold))
                            .foregroundStyle(first ? AnyShapeStyle(Color.white) : AnyShapeStyle(Theme.tPrimary))
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(first ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.controlFillStrong)))
                        Text(peakDate(p.date))
                            .font(.system(size: Theme.fontSize(11.5), weight: .semibold))
                            .foregroundStyle(Theme.tPrimary)
                            .lineLimit(1)
                        Text(Fmt.human(p.tokens))
                            .font(.num(Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tSecondary)
                        Spacer(minLength: 6)
                        let projects = readableProjects(p.projects)
                        if !projects.isEmpty {
                            Text(projects.joined(separator: " · "))
                                .font(.system(size: Theme.fontSize(9)))
                                .foregroundStyle(Theme.tTertiary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
                }
            }
        }
    }

    /// 名字里夹着原始会话 ID（`2026-10-03` 这样的日期，或连续 10 位以上数字）的项目不展示：看不懂，还会被截断。
    private func readableProjects(_ names: [String]?) -> [String] {
        (names ?? []).filter { name in
            [#"\d{4}-\d{2}-\d{2}"#, #"\d{10,}"#].allSatisfy { name.range(of: $0, options: .regularExpression) == nil }
        }
    }

    /// "2026-07-21" → "7月21日"；不是这个格式的原样返回。
    private func peakDate(_ date: String) -> String {
        let parts = date.split(separator: "-").map { Int($0) }
        guard parts.count == 3, let month = parts[1], let day = parts[2] else { return date }
        return L("%@月%@日", month, day)
    }

    // MARK: - 成就

    private func achievements(_ all: [WrappedAchievement]) -> some View {
        let folds = all.count > Self.shownAchievements
        let seen = Self.seenSet()
        let columns = [GridItem(.flexible(), spacing: 7), GridItem(.flexible(), spacing: 7)]
        let badges = { (list: ArraySlice<WrappedAchievement>, stagger: Double) in
            LazyVGrid(columns: columns, spacing: 7) {
                ForEach(Array(list.enumerated()), id: \.element.id) { index, achievement in
                    BadgeView(a: achievement, isNew: !seen.contains(achievement.title), delay: Double(index) * stagger)
                }
            }
        }
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Text(L("成就")).font(.system(size: Theme.fontSize(13), weight: .bold)).foregroundStyle(Theme.tPrimary)
                Text("\(all.count)")
                    .font(.system(size: Theme.fontSize(9.5), weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.claude)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Theme.claude.opacity(0.14)))
                Spacer()
                if folds {
                    Button {
                        Disclosure.toggle($achievementsExpanded)
                    } label: {
                        HStack(spacing: 3) {
                            Text(achievementsExpanded ? L("收起") : L("展开全部"))
                                .font(.system(size: Theme.fontSize(10), weight: .medium))
                            DisclosureChevron(open: achievementsExpanded, size: 8, color: Theme.tTertiary)
                        }
                        .foregroundStyle(Theme.tTertiary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            // 前 10 个常驻，其余在下面长开 / 收起。
            VStack(alignment: .leading, spacing: 0) {
                badges(all.prefix(Self.shownAchievements), 0.07)
                if folds {
                    DisclosureReveal(open: achievementsExpanded) {
                        badges(all.dropFirst(Self.shownAchievements), 0.04).padding(.top, 7)
                    }
                }
            }
        }
    }
}

/// 回顾里的一格：标题、值（可带图标），金额的人民币部分灰色跟在后面。
/// 美元和人民币拆成两段文字各自淡换：拼成一个 `Text + Text` 加内容过渡时系统会卡在旧值。
private struct StatChip: View {
    let label: String
    let value: String
    let tint: Color
    var icon: String?
    var secondary: String?

    init(label: String, value: String, tint: Color, icon: String? = nil) {
        self.label = label
        self.value = value
        self.tint = tint
        self.icon = icon
    }

    init(money label: String, _ usd: Double, _ cny: Double?, tint: Color) {
        let parts = nativeMoneyParts(usd, cny)
        self.label = label
        value = parts.primary
        secondary = parts.secondary
        self.tint = tint
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: Theme.fontSize(9.5))).foregroundStyle(Theme.tSecondary)
            HStack(spacing: 3) {
                if let icon {
                    Image(systemName: icon).font(.system(size: Theme.fontSize(10), weight: .bold)).foregroundStyle(tint)
                }
                Text(value).font(.num(Theme.fontSize(12.5), .semibold))
                    .foregroundStyle(Theme.tPrimary)
                    .swapTransition(value)
                if let secondary {
                    Text(secondary).font(.num(Theme.fontSize(12.5)))
                        .foregroundStyle(Theme.tSecondary)
                        .swapTransition(secondary)
                }
            }
            .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        .padding(.vertical, 7).padding(.horizontal, 9)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Theme.controlFill))
    }
}

/// 24 小时各时段用了多少，最高的那一小时实色。
private struct RhythmChart: View {
    let hours: [Int]

    var body: some View {
        let top = max(hours.max() ?? 1, 1)
        let peak = hours.firstIndex(of: hours.max() ?? 0)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("活跃时段")).font(.system(size: Theme.fontSize(13), weight: .bold))
                Spacer()
                if let peak {
                    Text(L("高峰 %@", String(format: "%02d:00", peak)))
                        .font(.num(Theme.fontSize(9.5))).foregroundStyle(Theme.tTertiary)
                }
            }
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<24, id: \.self) { hour in
                    let value = hour < hours.count ? hours[hour] : 0
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(hour == peak ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.accent.opacity(0.38)))
                        .frame(maxWidth: .infinity)
                        .frame(height: max(2, 48 * CGFloat(value) / CGFloat(top)))
                }
            }
            .frame(height: 48, alignment: .bottom)
            HStack(spacing: 0) {
                ForEach([0, 6, 12, 18, 23], id: \.self) { hour in
                    Text("\(hour)").font(.num(Theme.fontSize(8))).foregroundStyle(Theme.tTertiary)
                    if hour != 23 { Spacer() }
                }
            }
        }
    }
}

/// 回顾的时间范围：液态玻璃皮肤用可拖的镜片（`LiquidTrack`），经典皮肤用小分段。
private struct PeriodPicker: View {
    let period: WrappedPeriod
    let select: (WrappedPeriod) -> Void

    private let all = WrappedPeriod.allCases

    var body: some View {
        if Theme.liquid {
            LiquidTrack(count: all.count, selected: all.firstIndex(of: period) ?? 0, intensity: 0.5, cellUsesFX: false,
                        onSelect: { select(all[$0]) },
                        surface: { LiquidTrackSurface(shape: Capsule(style: .continuous)) },
                        lens: { fx in LiquidSelectionLens(shape: Capsule(style: .continuous), fx: fx) },
                        cell: { index, on, _ in label(all[index], on: on) })
                .fixedSize()
        } else {
            HStack(spacing: 0) {
                ForEach(all, id: \.rawValue) { option in
                    let on = option == period
                    Button { select(option) } label: {
                        label(option, on: on)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(on ? Theme.segmentThumb : Color.clear)
                                    .shadow(color: .black.opacity(on ? 0.12 : 0), radius: 1, y: 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.controlFill))
        }
    }

    private func label(_ option: WrappedPeriod, on: Bool) -> some View {
        Text(option.label)
            .font(.system(size: Theme.fontSize(9), weight: on ? .bold : .medium))
            .foregroundStyle(Theme.tPrimary)
            .padding(.horizontal, 9).padding(.vertical, 3.5)
    }
}

/// 成就徽章：新解锁的金光扫过一次、轻弹一下。
struct BadgeView: View {
    let a: WrappedAchievement
    let isNew: Bool
    let delay: Double
    @State private var bounce: CGFloat = 1
    @State private var shimmer: CGFloat = -1.3
    /// 金光、轻弹只播一次，而且等用量页真正显示出来再播（它可能在后面预搭着，见 `KeepAliveSwitch`；和 `StaggerIn` 同一个做法）。
    @State private var played = false
    @Environment(\.tokeiPageActive) private var pageActive

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: a.icon).font(.system(size: Theme.fontSize(12), weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(Circle().fill(LinearGradient(colors: [Theme.claude, Theme.claude.opacity(0.6)],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing)))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5))
                .shadow(color: Theme.claude.opacity(0.4), radius: 3, y: 1)
            VStack(alignment: .leading, spacing: 1) {
                // 成就名来自采集器（中文原文），「看过」也按原文记，只在显示时翻译。
                Text(L10n.data(a.title)).font(.system(size: Theme.fontSize(11.5), weight: .bold)).foregroundStyle(Theme.tPrimary)
                Text(a.displayDesc).font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
        .overlay {
            if isNew && !Motion.reduced {
                GeometryReader { geo in
                    LinearGradient(colors: [.clear, .white.opacity(0.55), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width * 0.45)
                        .offset(x: shimmer * geo.size.width)
                        .blendMode(.plusLighter)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .allowsHitTesting(false)
            }
        }
        .scaleEffect(bounce)
        .onAppear { start(active: pageActive) }
        .onChange(of: pageActive) { start(active: $0) }
    }

    private func start(active: Bool) {
        guard active, !played, isNew, !Motion.reduced else { return }
        played = true
        // 先不带动画缩到 0.7（换页那一刻外面可能正带着淡入动画），再弹回 1，金光随后扫过。
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) { bounce = 0.7 }
        withAnimation(Motion.pop.delay(delay)) { bounce = 1 }
        withAnimation(Motion.shine.delay(delay + 0.1)) { shimmer = 1.3 }
    }
}

/// 跨过 token 里程碑时从顶部落下的彩屑：30 片，位置、时长、起落时间按编号错开（不随机，每次一样）。
struct ConfettiView: View {
    @State private var fall = false
    private let palette: [Color] = [Theme.claude, Theme.qoder, Theme.qoderwork, Theme.qodercli, Theme.hermes,
                                    Theme.deepseekHarness, Theme.codex, Theme.gemini, Theme.zcode, Theme.mimocode,
                                    Theme.codebuddy, Theme.openclaw]

    var body: some View {
        if Motion.reduced {
            Color.clear
        } else {
            GeometryReader { geo in
                ZStack(alignment: .top) {
                    ForEach(0..<30, id: \.self) { piece in
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(palette[piece % palette.count])
                            .frame(width: 6, height: 9)
                            .rotationEffect(.degrees(Double(piece * 47)))
                            .offset(x: CGFloat((piece * 37) % 100) / 100 * geo.size.width,
                                    y: fall ? geo.size.height + 40 : -40)
                            .opacity(fall ? 0 : 1)
                            .animation(Motion.fall(duration: 1.5 + Double((piece * 13) % 10) / 10,
                                                   delay: Double((piece * 7) % 8) / 10), value: fall)
                    }
                }
            }
            .onAppear { fall = true }
            .allowsHitTesting(false)
        }
    }
}
