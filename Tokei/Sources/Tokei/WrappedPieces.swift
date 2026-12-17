import SwiftUI

// 回顾（WrappedView）用到的小零件：数字格、巅峰日一行、成就徽章、活跃时段、时间范围切换、撒花。

/// 回顾里的小节标题（巅峰日、成就）。
struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: Theme.fontSize(13), weight: .bold))
            .foregroundStyle(Theme.tPrimary)
    }
}

/// 数字格：上面一行小标题，下面是值（可带图标）。金额格的人民币部分灰色跟在美元后面，悬停有双币种说明。
/// 美元、人民币分成两段文字各自淡换：拼成一个 `Text + Text` 再做内容过渡时，系统会卡在旧值上。
struct NumberTile: View {
    private let title: String
    private let main: String
    private let trailing: String?
    private let tint: Color
    private let symbol: String?
    private let money: (usd: Double, cny: Double?)?

    init(_ title: String, text: String, tint: Color, symbol: String? = nil) {
        self.title = title
        main = text
        trailing = nil
        self.tint = tint
        self.symbol = symbol
        money = nil
    }

    init(_ title: String, usd: Double, cny: Double?, tint: Color) {
        let split = nativeMoneyParts(usd, cny)
        self.title = title
        main = split.primary
        trailing = split.secondary
        self.tint = tint
        symbol = nil
        money = (usd, cny)
    }

    var body: some View {
        if let money {
            tile.moneyTip(money.usd, money.cny)
        } else {
            tile
        }
    }

    private var tile: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tSecondary)
            HStack(spacing: 3) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: Theme.fontSize(10), weight: .bold))
                        .foregroundStyle(tint)
                }
                Text(main)
                    .font(.num(Theme.fontSize(12.5), .semibold))
                    .foregroundStyle(Theme.tPrimary)
                    .swapTransition(main)
                if let trailing {
                    Text(trailing)
                        .font(.num(Theme.fontSize(12.5)))
                        .foregroundStyle(Theme.tSecondary)
                        .swapTransition(trailing)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        .padding(.vertical, 7)
        .padding(.horizontal, 9)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Theme.controlFill))
    }
}

/// 巅峰日的一行：名次圆点（第一名实心强调色）、日期、token 数，右边是当天的项目。
struct PeakDayRow: View {
    let rank: Int
    let date: String
    let tokens: String
    let projects: [String]

    var body: some View {
        let champion = rank == 0
        HStack(spacing: 8) {
            Text("\(rank + 1)")
                .font(.num(Theme.fontSize(10), .semibold))
                .foregroundStyle(champion ? AnyShapeStyle(Color.white) : AnyShapeStyle(Theme.tPrimary))
                .frame(width: 18, height: 18)
                .background(Circle().fill(champion ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.controlFillStrong)))
            Text(date)
                .ink(11.5, Theme.tPrimary, weight: .semibold)
                .lineLimit(1)
            Text(tokens)
                .font(.num(Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tSecondary)
            Spacer(minLength: 6)
            if !projects.isEmpty {
                Text(projects.joined(separator: " · "))
                    .ink(9, Theme.tTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
    }
}

/// 成就标题旁的数量角标。
struct CountPill: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(.system(size: Theme.fontSize(9.5), weight: .bold, design: .rounded))
            .foregroundStyle(Theme.claude)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Theme.claude.opacity(0.14)))
    }
}

/// 「展开全部 / 收起」小按钮。
struct FoldToggle: View {
    let open: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text(open ? L("收起") : L("展开全部"))
                    .font(.system(size: Theme.fontSize(10), weight: .medium))
                DisclosureChevron(open: open, size: 8, color: Theme.tTertiary)
            }
            .foregroundStyle(Theme.tTertiary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 两列成就徽章；没看过的扫一次金光，按位置错开 `step` 秒依次播。
struct BadgeGrid: View {
    let badges: ArraySlice<WrappedAchievement>
    let seen: Set<String>
    let step: Double

    var body: some View {
        let twoColumns = Array(repeating: GridItem(.flexible(), spacing: 7), count: 2)
        LazyVGrid(columns: twoColumns, spacing: 7) {
            ForEach(Array(badges.enumerated()), id: \.element.id) { position, badge in
                BadgeView(a: badge, isNew: !seen.contains(badge.title), delay: Double(position) * step)
            }
        }
    }
}

/// 24 小时各用了多少：柱高按最高那小时算，最高那一柱实色，其余淡色。
struct HourRhythm: View {
    let hours: [Int]

    private static let chartHeight: CGFloat = 48
    private static let ticks = [0, 6, 12, 18, 23]

    var body: some View {
        let highest = hours.max()
        let scale = CGFloat(max(highest ?? 1, 1))
        let peakHour = hours.firstIndex(of: highest ?? 0)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("活跃时段")).font(.system(size: Theme.fontSize(13), weight: .bold))
                Spacer()
                if let peakHour {
                    Text(L("高峰 %@", String(format: "%02d:00", peakHour)))
                        .font(.num(Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tTertiary)
                }
            }
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<24, id: \.self) { hour in
                    let used = hours.indices.contains(hour) ? hours[hour] : 0
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(Theme.accent.opacity(hour == peakHour ? 1 : 0.38))
                        .frame(maxWidth: .infinity)
                        .frame(height: max(2, Self.chartHeight * CGFloat(used) / scale))
                }
            }
            .frame(height: Self.chartHeight, alignment: .bottom)
            HStack(spacing: 0) {
                ForEach(Self.ticks, id: \.self) { tick in
                    Text("\(tick)")
                        .font(.num(Theme.fontSize(8)))
                        .foregroundStyle(Theme.tTertiary)
                    if tick != Self.ticks.last { Spacer() }
                }
            }
        }
    }
}

/// 回顾的时间范围：液态玻璃皮肤用可拖的镜片（`LiquidTrack`），经典皮肤用小分段。
struct PeriodSwitch: View {
    let period: WrappedPeriod
    let choose: (WrappedPeriod) -> Void

    private let options = WrappedPeriod.allCases

    var body: some View {
        if Theme.liquid {
            LiquidTrack(count: options.count, selected: options.firstIndex(of: period) ?? 0, intensity: 0.5, cellUsesFX: false,
                        onSelect: { choose(options[$0]) },
                        surface: { LiquidTrackSurface(shape: Capsule(style: .continuous)) },
                        lens: { fx in LiquidSelectionLens(shape: Capsule(style: .continuous), fx: fx) },
                        cell: { index, on, _ in caption(options[index], on: on) })
                .fixedSize()
        } else {
            classic
        }
    }

    private var classic: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.rawValue) { option in
                let on = option == period
                Button { choose(option) } label: {
                    caption(option, on: on).background(thumb(visible: on))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.controlFill))
    }

    private func thumb(visible: Bool) -> some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(visible ? Theme.segmentThumb : Color.clear)
            .shadow(color: .black.opacity(visible ? 0.12 : 0), radius: 1, y: 0.5)
    }

    private func caption(_ option: WrappedPeriod, on: Bool) -> some View {
        Text(option.label)
            .font(.system(size: Theme.fontSize(9), weight: on ? .bold : .medium))
            .foregroundStyle(Theme.tPrimary)
            .padding(.horizontal, 9)
            .padding(.vertical, 3.5)
    }
}

/// 成就徽章：新解锁的金光扫过一次、轻弹一下。
struct BadgeView: View {
    let a: WrappedAchievement
    let isNew: Bool
    let delay: Double
    @State private var scale: CGFloat = 1
    @State private var sweep: CGFloat = -1.3
    /// 只播一次，而且等用量页真的显示出来再播（它可能在后面预搭着，见 `KeepAliveSwitch`；和 `StaggerIn` 同一个做法）。
    @State private var played = false
    @Environment(\.tokeiPageActive) private var pageActive

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 10, style: .continuous) }

    var body: some View {
        HStack(spacing: 8) {
            medal
            VStack(alignment: .leading, spacing: 1) {
                // 成就名来自采集器（中文原文），「看过」也按原文记，只在显示时翻译。
                Text(Lingo.data(a.title))
                    .font(.system(size: Theme.fontSize(11.5), weight: .bold))
                    .foregroundStyle(Theme.tPrimary)
                Text(a.displayDesc)
                    .font(.system(size: Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(shape.fill(Color.primary.opacity(0.05)))
        .overlay { if isNew && !Motion.reduced { shine } }
        .scaleEffect(scale)
        .onAppear { start(active: pageActive) }
        .onChange(of: pageActive) { start(active: $0) }
    }

    private var medal: some View {
        Image(systemName: a.icon)
            .font(.system(size: Theme.fontSize(12), weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background(Circle().fill(LinearGradient(colors: [Theme.claude, Theme.claude.opacity(0.6)],
                                                     startPoint: .topLeading, endPoint: .bottomTrailing)))
            .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5))
            .shadow(color: Theme.claude.opacity(0.4), radius: 3, y: 1)
    }

    /// 斜着扫过的一道白光，宽度是徽章的 45%。
    private var shine: some View {
        GeometryReader { box in
            LinearGradient(colors: [.clear, .white.opacity(0.55), .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: box.size.width * 0.45)
                .offset(x: sweep * box.size.width)
                .blendMode(.plusLighter)
        }
        .clipShape(shape)
        .allowsHitTesting(false)
    }

    private func start(active: Bool) {
        guard active, !played, isNew, !Motion.reduced else { return }
        played = true
        // 先不带动画缩到 0.7（换页那一刻外面可能正带着淡入动画），再弹回 1，金光随后扫过。
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { scale = 0.7 }
        withAnimation(Motion.pop.delay(delay)) { scale = 1 }
        withAnimation(Motion.shine.delay(delay + 0.1)) { sweep = 1.3 }
    }
}

/// 跨过 token 里程碑时从顶部落下的彩屑：30 片，位置、角度、时长、起落时间都由编号算出（不随机，每次一样）。
struct ConfettiView: View {
    @State private var dropped = false

    private static let colors: [Color] = [Theme.claude, Theme.qoder, Theme.qoderwork, Theme.qodercli, Theme.hermes,
                                          Theme.deepseekHarness, Theme.codex, Theme.gemini, Theme.zcode, Theme.mimocode,
                                          Theme.codebuddy, Theme.openclaw]

    var body: some View {
        if Motion.reduced {
            Color.clear
        } else {
            GeometryReader { box in
                ZStack(alignment: .top) {
                    ForEach(0..<30, id: \.self) { n in
                        flake(n, in: box.size)
                    }
                }
            }
            .onAppear { dropped = true }
            .allowsHitTesting(false)
        }
    }

    private func flake(_ n: Int, in size: CGSize) -> some View {
        let column = CGFloat((n * 37) % 100) / 100
        let seconds = 1.5 + Double((n * 13) % 10) / 10
        let wait = Double((n * 7) % 8) / 10
        return RoundedRectangle(cornerRadius: 1.5)
            .fill(Self.colors[n % Self.colors.count])
            .frame(width: 6, height: 9)
            .rotationEffect(.degrees(Double(n * 47)))
            .offset(x: column * size.width, y: dropped ? size.height + 40 : -40)
            .opacity(dropped ? 0 : 1)
            .animation(Motion.fall(duration: seconds, delay: wait), value: dropped)
    }
}
