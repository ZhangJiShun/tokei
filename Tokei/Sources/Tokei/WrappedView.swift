import SwiftUI

struct WrappedAchievement: Codable, Identifiable {
    var icon: String; var title: String; var desc: String
    var tint: String = "coral"
    /// 带「亿」的描述另附原始数和模板：数字一律由 Fmt.human 重写（和回顾大数字同一个四舍五入），见 displayDesc。
    var tokens: Int? = nil
    var tokens_template: String? = nil
    var id: String { title }

    var displayDesc: String {
        // 采集器自己拼的是「217 亿 token」（取整、带空格），回顾大数字是「217.4亿」：
        // 有原始数和模板时，各语言都用 Fmt.human 重写，保证两处数字一致。
        if let tokens, let template = tokens_template {
            return L(template, Fmt.human(tokens))
        }
        // 老缓存里没有原始数时退回采集器的句子，至少去掉数字和单位之间的空格。
        return L10n.data(desc).replacingOccurrences(
            of: "(\\d) (亿|万)", with: "$1$2", options: .regularExpression) // l10n-ignore
    }
}

struct WrappedProject: Codable, Identifiable {
    var name: String; var tokens: Int; var cost: Double
    var cost_cny: Double? = nil
    var id: String { name }
}

struct WrappedBusiest: Codable { var date = ""; var tokens = 0 }
struct WrappedModel: Codable { var name = "-"; var tokens = 0 }
struct WrappedPeakDay: Codable { var date: String; var tokens: Int; var projects: [String]? }

struct WrappedData: Codable {
    var total_tokens = 0
    var cost_cny: Double? = nil
    var total_cost: Double = 0
    var active_days = 0
    var streak_max = 0
    var streak_cur = 0
    var busiest = WrappedBusiest()
    var peak_days: [WrappedPeakDay]?          // 可选:老 JSON 缺字段时为 nil
    var day_projects: [String: [String]]?     // 日期→当日项目(合并视图回填用)
    var top_model = WrappedModel()
    var hours: [Int] = []
    var weekday: [Int] = []
    var projects: [WrappedProject] = []
    var max_projs_day = 0
    var night_share: Double = 0
    var first_day = ""
    var achievements: [WrappedAchievement] = []
    var period: String = "all"
}

enum WrappedPeriod: String, CaseIterable {
    case day = "1d", week = "7d", month = "30d", year = "365d", all = "all"
    var label: String {
        switch self {
        case .day: return L("今日")
        case .week: return L("本周")
        case .month: return L("本月")
        case .year: return L("今年")
        case .all: return L("全部")
        }
    }
}

// Tokei 回顾 —— 作息 / 项目 / 连续 / 成就(Claude 数据)。
struct WrappedView: View {
    let data: WrappedData
    @Binding var period: WrappedPeriod
    var onPeriodChange: (WrappedPeriod) -> Void = { _ in }
    @State private var achievementsExpanded = false
    @State private var funSeed = 0
    @State private var showConfetti = false
    @State private var loadingPeriod = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            hero(data)
            statChips(data)
            if let peaks = data.peak_days, !peaks.isEmpty { peakDaysSection(peaks) }
            if !data.achievements.isEmpty { achievementsSection(data) }
            Rectangle().fill(Theme.separator).frame(height: 0.5)
            rhythmSection(data)
        }
        .overlay(alignment: .top) {
            if showConfetti { ConfettiView().frame(height: 220).allowsHitTesting(false) }
        }
        .onAppear {
            funSeed = Int.random(in: 0...2)
            if Self.checkMilestone(data.total_tokens) {
                showConfetti = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { showConfetti = false }
            }
            let titles = data.achievements.map { $0.title }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { Self.markSeen(titles) }
        }
    }

    // 成就"已见"集合 + token 里程碑档位(持久化,驱动金光/撒花)
    static func seenSet() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: "seenAchievements") ?? [])
    }
    static func markSeen(_ titles: [String]) {
        UserDefaults.standard.set(Array(seenSet().union(titles)), forKey: "seenAchievements")
    }
    static func checkMilestone(_ tokens: Int) -> Bool {
        let cur = tokens / 1_000_000_000          // 每 10 亿一档
        let last = UserDefaults.standard.integer(forKey: "lastTokenMilestone")
        if cur > last {
            UserDefaults.standard.set(cur, forKey: "lastTokenMilestone")
            return true
        }
        return false
    }

    // MARK: - Hero
    func hero(_ d: WrappedData) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "sparkles").font(.system(size: Theme.fontSize(11), weight: .bold))
                    .foregroundStyle(Theme.tSecondary)
                Text(L("回顾")).font(.system(size: Theme.fontSize(11), weight: .bold)).tracking(1.5)
                    .foregroundStyle(Theme.tSecondary)
                Spacer()
                periodPicker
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
                Text(Fmt.human(d.total_tokens))
                    .font(.num(Theme.fontSize(38), .semibold))
                    .tracking(-1)
                    .foregroundStyle(Theme.tPrimary)
                    .numberTransition(Fmt.human(d.total_tokens))
                Text("tokens").font(.system(size: Theme.fontSize(10.5))).foregroundStyle(Theme.tTertiary)
            }
            if d.total_cost > 0 {
                Text("💡 " + funFactText(d))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tSecondary)
                    .swapTransition(funFactText(d))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.outerPad)
        .background(CardChrome(radius: Theme.cardRadius, gradientEdge: true))
    }

    // MARK: - Stat chips
    func statChips(_ d: WrappedData) -> some View {
        let avg = d.active_days > 0 ? d.total_cost / Double(d.active_days) : 0
        // 3 + 2 的网格：第二行的「本命模型」占两格（名字长），每格等宽等高，文字不再被挤成省略号。
        return Grid(horizontalSpacing: 7, verticalSpacing: 7) {
            GridRow {
                moneyChip(L("总成本"), d.total_cost, d.cost_cny, Theme.claude)
                    .moneyTip(d.total_cost, d.cost_cny)
                chip(L("当前连续"), L("%@ 天", d.streak_cur), Theme.hermes, icon: "flame.fill")
                moneyChip(L("日均"), avg, (d.cost_cny ?? 0) / Double(max(d.active_days, 1)), Theme.gemini)
                    .moneyTip(avg, (d.cost_cny ?? 0) / Double(max(d.active_days, 1)))
            }
            GridRow {
                chip(L("峰值日"), peakDate(d.busiest.date), Theme.warnRed)
                chip(L("本命模型"), L10n.data(d.top_model.name), Theme.codex)
                    .gridCellColumns(2)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// 金额（美元 + 灰色人民币）：拆成两段文字各自淡换。
    /// 不能用拼接的 `Text + Text` 加内容过渡——系统会卡在旧值不更新（2026-11-17 录屏：切到「今日」仍显示全部的 $11695）。
    func moneyChip(_ label: String, _ usd: Double, _ cny: Double?, _ tint: Color) -> some View {
        let parts = nativeMoneyParts(usd, cny)
        return chip(label, parts.primary, tint, secondary: parts.secondary)
    }

    /// 切时间范围时卡片本身不动，里面的值原地快速淡换。
    func chip(_ label: String, _ value: String, _ tint: Color, icon: String? = nil,
              secondary: String? = nil) -> some View {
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
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Theme.controlFill)
        )
    }

    // MARK: - Achievements
    func achievementsSection(_ d: WrappedData) -> some View {
        let limit = 10
        let hasMore = d.achievements.count > limit
        let first = Array(d.achievements.prefix(limit))
        let rest = Array(d.achievements.dropFirst(limit))
        let seen = Self.seenSet()
        let columns = [GridItem(.flexible(), spacing: 7), GridItem(.flexible(), spacing: 7)]
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Text(L("成就")).font(.system(size: Theme.fontSize(13), weight: .bold)).foregroundStyle(Theme.tPrimary)
                Text("\(d.achievements.count)")
                    .font(.system(size: Theme.fontSize(9.5), weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.claude)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Theme.claude.opacity(0.14)))
                Spacer()
                if hasMore {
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
            // 前 10 个常驻，其余收在统一折叠组件里：从上面的成就下面长开并裁切。
            VStack(alignment: .leading, spacing: 0) {
                LazyVGrid(columns: columns, spacing: 7) {
                    ForEach(Array(first.enumerated()), id: \.element.id) { i, a in
                        BadgeView(a: a, isNew: !seen.contains(a.title), delay: Double(i) * 0.07)
                    }
                }
                if hasMore {
                    DisclosureReveal(open: achievementsExpanded) {
                        LazyVGrid(columns: columns, spacing: 7) {
                            ForEach(Array(rest.enumerated()), id: \.element.id) { i, a in
                                BadgeView(a: a, isNew: !seen.contains(a.title), delay: Double(i) * 0.04)
                            }
                        }
                        .padding(.top, 7)
                    }
                }
            }
        }
    }


    // MARK: - 巅峰日 Top 3(现存日志 + 持久账本合并的单日高峰)
    func peakDaysSection(_ peaks: [WrappedPeakDay]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(L("巅峰日")).font(.system(size: Theme.fontSize(13), weight: .bold)).foregroundStyle(Theme.tPrimary)
            VStack(spacing: 5) {
                ForEach(Array(peaks.prefix(3).enumerated()), id: \.element.date) { i, p in
                    HStack(spacing: 8) {
                        Text("\(i + 1)")
                            .font(.num(Theme.fontSize(10), .semibold))
                            .foregroundStyle(i == 0 ? AnyShapeStyle(Color.white) : AnyShapeStyle(Theme.tPrimary))
                            .frame(width: 18, height: 18)
                            .background(
                                Circle().fill(i == 0 ? AnyShapeStyle(Theme.accent)
                                                     : AnyShapeStyle(Theme.controlFillStrong))
                            )
                        Text(peakDate(p.date))
                            .font(.system(size: Theme.fontSize(11.5), weight: .semibold))
                            .foregroundStyle(Theme.tPrimary)
                            .lineLimit(1)
                        Text(Fmt.human(p.tokens))
                            .font(.num(Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tSecondary)
                        Spacer(minLength: 6)
                        let projs = readableProjects(p.projects)
                        if !projs.isEmpty {
                            Text(projs.joined(separator: " · "))
                                .font(.system(size: Theme.fontSize(9)))
                                .foregroundStyle(Theme.tTertiary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(0.05)))
                }
            }
        }
    }

    /// 项目名里带着原始会话 ID（含 `2026-10-03` 这样的日期、或连续 10 位以上数字）的不展示，看不懂又会被截断。
    func readableProjects(_ names: [String]?) -> [String] {
        (names ?? []).filter {
            $0.range(of: #"\d{4}-\d{2}-\d{2}"#, options: .regularExpression) == nil
                && $0.range(of: #"\d{10,}"#, options: .regularExpression) == nil
        }
    }

    // "2026-07-21" → "7月21日";异常输入原样返回。
    func peakDate(_ s: String) -> String {
        let parts = s.split(separator: "-")
        guard parts.count == 3, let m = Int(parts[1]), let d = Int(parts[2]) else { return s }
        return L("%@月%@日", m, d)
    }

    // MARK: - 24h rhythm
    func rhythmSection(_ d: WrappedData) -> some View {
        let maxH = max(d.hours.max() ?? 1, 1)
        let peak = d.hours.firstIndex(of: d.hours.max() ?? 0) ?? -1
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("活跃时段")).font(.system(size: Theme.fontSize(13), weight: .bold))
                Spacer()
                if peak >= 0 {
                    Text(L("高峰 %@", String(format: "%02d:00", peak)))
                        .font(.num(Theme.fontSize(9.5))).foregroundStyle(Theme.tTertiary)
                }
            }
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<24, id: \.self) { h in
                    let v = h < d.hours.count ? d.hours[h] : 0
                    let ratio = CGFloat(v) / CGFloat(maxH)
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(h == peak ? AnyShapeStyle(Theme.accent)
                                        : AnyShapeStyle(Theme.accent.opacity(0.38)))
                        .frame(maxWidth: .infinity)
                        .frame(height: max(2, 48 * ratio))
                }
            }
            .frame(height: 48, alignment: .bottom)
            HStack(spacing: 0) {
                ForEach([0, 6, 12, 18, 23], id: \.self) { h in
                    Text("\(h)").font(.num(Theme.fontSize(8)))
                        .foregroundStyle(Theme.tTertiary)
                    if h != 23 { Spacer() }
                }
            }
        }
    }

    // MARK: - Period picker
    @ViewBuilder
    var periodPicker: some View {
        if Theme.liquid { liquidPeriodPicker } else { classicPeriodPicker }
    }

    private func selectPeriod(_ p: WrappedPeriod) {
        guard p != period else { return }
        period = p
        loadingPeriod = true
        onPeriodChange(p)
    }

    /// 液态玻璃：和其他分段控件同一套可点、可拖的镜片（`LiquidTrack`）。
    private var liquidPeriodPicker: some View {
        let all = WrappedPeriod.allCases
        return LiquidTrack(count: all.count, selected: all.firstIndex(of: period) ?? 0, intensity: 0.5,
                           onSelect: { i in selectPeriod(all[i]) },
                           surface: { LiquidGlassSurface(shape: Capsule(style: .continuous), lift: 0.75) },
                           lens: { fx in LiquidSelectionLens(shape: Capsule(style: .continuous), fx: fx) },
                           cell: { i, on, _ in
                               Text(all[i].label)
                                   .font(.system(size: Theme.fontSize(9), weight: on ? .bold : .medium))
                                   .foregroundStyle(Theme.tPrimary)
                                   .padding(.horizontal, 9).padding(.vertical, 3.5)
                           })
        .fixedSize()
    }

    private var classicPeriodPicker: some View {
        HStack(spacing: 0) {
            ForEach(WrappedPeriod.allCases, id: \.rawValue) { p in
                Button {
                    selectPeriod(p)
                } label: {
                    Text(p.label)
                        .font(.system(size: Theme.fontSize(9), weight: p == period ? .bold : .medium))
                        .foregroundStyle(Theme.tPrimary)
                        .padding(.horizontal, 9).padding(.vertical, 3.5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(p == period ? Theme.segmentThumb : Color.clear)
                                .shadow(color: .black.opacity(p == period ? 0.12 : 0), radius: 1, y: 0.5)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.controlFill))
    }

    // MARK: - helpers
    // 成本换算彩蛋(随机:咖啡 / 火锅)
    func funFactText(_ d: WrappedData) -> String {
        let coffee = Int((d.total_cost / 4).rounded())
        let hotpot = Int((d.total_cost / 40).rounded())
        switch funSeed {
        case 0:  return L("这些花费 ≈ %@ 杯咖啡 ☕", coffee.formatted())
        case 1:  return L("这些花费 ≈ %@ 顿火锅 🍲", hotpot.formatted())
        default: return L("这些 token ≈ 码了 %@ 字 ✍️", Fmt.human(Int(Double(d.total_tokens) * 0.6)))
        }
    }
}

// 成就徽章:新解锁时金光扫过 + 轻弹入。
struct BadgeView: View {
    let a: WrappedAchievement
    let isNew: Bool
    let delay: Double
    @State private var bounce: CGFloat = 1
    @State private var shimmer: CGFloat = -1.3

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: a.icon).font(.system(size: Theme.fontSize(12), weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(
                    Circle().fill(LinearGradient(colors: [Theme.claude, Theme.claude.opacity(0.6)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
                )
                .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5))
                .shadow(color: Theme.claude.opacity(0.4), radius: 3, y: 1)
            VStack(alignment: .leading, spacing: 1) {
                // 成就名与描述来自采集器（中文原文），「已见」记录也按原文存，只在这里翻译。
                Text(L10n.data(a.title)).font(.system(size: Theme.fontSize(11.5), weight: .bold)).foregroundStyle(Theme.tPrimary)
                Text(a.displayDesc).font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.primary.opacity(0.05)))
        .overlay {
            GeometryReader { geo in
                LinearGradient(colors: [.clear, .white.opacity(0.55), .clear],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: geo.size.width * 0.45)
                    .offset(x: shimmer * geo.size.width)
                    .blendMode(.plusLighter)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .allowsHitTesting(false)
        }
        .scaleEffect(bounce)
        .onAppear {
            guard isNew else { return }
            bounce = 0.7
            withAnimation(Motion.pop.delay(delay)) {
                bounce = 1
            }
            withAnimation(Motion.shine.delay(delay + 0.1)) {
                shimmer = 1.3
            }
        }
    }
}

// 撒花:跨 token 里程碑时从顶部落下的彩屑。
struct ConfettiView: View {
    @State private var fall = false
    private let palette: [Color] = [Theme.claude, Theme.qoder, Theme.qoderwork, Theme.qodercli, Theme.hermes,
                                    Theme.deepseekHarness,
                                    Theme.codex, Theme.gemini, Theme.zcode, Theme.mimocode, Theme.codebuddy,
                                    Theme.openclaw]
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                ForEach(0..<30, id: \.self) { i in
                    let frac = CGFloat((i * 37) % 100) / 100
                    let dur = 1.5 + Double((i * 13) % 10) / 10
                    let dly = Double((i * 7) % 8) / 10
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(palette[i % palette.count])
                        .frame(width: 6, height: 9)
                        .rotationEffect(.degrees(Double(i * 47)))
                        .offset(x: frac * geo.size.width,
                                y: fall ? geo.size.height + 40 : -40)
                        .opacity(fall ? 0 : 1)
                        .animation(Motion.fall(duration: dur, delay: dly), value: fall)
                }
            }
        }
        .onAppear { fall = true }
        .allowsHitTesting(false)
    }
}
