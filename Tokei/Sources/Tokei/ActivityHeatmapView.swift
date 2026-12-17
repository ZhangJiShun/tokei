import SwiftUI

// 统计 → 用量最下面的活跃热力：每天用了多少 token。周（最近 7 天一列，旁边写日期和花费）、
// 月（5 周大格）、年（53 周小格）。点一格在下面长出当天各工具的明细，再点或点 ✕ 收起。

struct ActivityHeatmap: View {
    let daily: [DailyCost]
    /// 0 周、1 月、2 年。
    @Binding var range: Int
    @State private var selectedCell: String?
    /// 收起动画期间，详情卡还要画着刚才那天。
    @State private var lastCell: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("活跃热力")).font(.system(size: Theme.fontSize(13), weight: .bold))
                Spacer()
                ChoiceSegmented(options: [(id: 0, label: L("周")), (id: 1, label: L("月")), (id: 2, label: L("年"))],
                                selection: $range)
                    .frame(width: 130)
                    .onChange(of: range) { _ in selectedCell = nil }
            }
            // 详情卡从格子下面长开；换一天只换内容，不重新长。
            VStack(alignment: .leading, spacing: 0) {
                if range == 0 { weekStrip } else { heatmapGrid }
                dayDetail
            }
            .onChange(of: selectedCell) { picked in
                if let picked { lastCell = picked }
            }
            legend
        }
    }

    @ViewBuilder
    private var dayDetail: some View {
        let day = (selectedCell ?? lastCell).flatMap { date in daily.first { $0.date == date } }
        DisclosureReveal(open: selectedCell != nil && day != nil) {
            if let day {
                HeatDetailCard(day: day) {
                    withAnimation(Motion.disclose(opening: false)) { selectedCell = nil }
                }
                .padding(.top, 8)
            }
        }
    }

    /// 同一天出现多次时以最后一条为准。
    private var tokensByDate: [String: Double] {
        var table: [String: Double] = [:]
        for day in daily { table[day.date] = Double(day.tokens) }
        return table
    }

    /// 区间里最多的那天，颜色深浅按它算。
    private var busiest: Double { daily.lazy.map { Double($0.tokens) }.max() ?? 1 }

    private func toggle(_ date: String) {
        let next: String? = selectedCell == date ? nil : date
        withAnimation(Motion.disclose(opening: next != nil)) { selectedCell = next }
    }

    // MARK: - 周

    /// 最近 7 天自上而下一列，每格右边写月-日和当天花费。
    private var weekStrip: some View {
        let tokens = tokensByDate
        let top = busiest
        let calendar = Calendar.current
        let now = Date()
        let dates = (-6...0).map { back in
            Fmt.ymdFormatter.string(from: calendar.date(byAdding: .day, value: back, to: now)!)
        }
        return HStack(alignment: .top, spacing: 4) {
            VStack(spacing: 2) {
                ForEach(0..<7, id: \.self) { row in
                    Text(Fmt.weekdayInitials[row])
                        .ink(8, Theme.tTertiary, weight: .medium)
                        .frame(width: 14, height: 20)
                }
            }
            VStack(spacing: 2) {
                ForEach(dates, id: \.self) { date in
                    weekRow(date, fill: Self.color(tokens[date] ?? 0, busiest: top))
                }
            }
        }
    }

    private func weekRow(_ date: String, fill: Color) -> some View {
        let cell = RoundedRectangle(cornerRadius: 3, style: .continuous)
        let record = daily.first { $0.date == date }
        return HStack(spacing: 6) {
            cell.fill(fill)
                .frame(width: 20, height: 20)
                .overlay {
                    if selectedCell == date { cell.strokeBorder(Theme.tPrimary, lineWidth: 1.5) }
                }
                .contentShape(Rectangle())
                .onTapGesture { toggle(date) }
                .accessibilityElement()
                .accessibilityLabel(date)
                .accessibilityAddTraits(.isButton)
            Text(String(date.suffix(5)))
                .font(.num(Theme.fontSize(9)))
                .foregroundStyle(Theme.tTertiary)
                .frame(width: 38, alignment: .leading)
            if let record, record.total > 0 || (record.cost_cny ?? 0) > 0 {
                moneyText(record.total, record.cost_cny)
                    .font(.num(Theme.fontSize(10), .semibold))
                    .foregroundStyle(Theme.tSecondary)
            }
        }
    }

    // MARK: - 月 / 年

    /// 一列一周（周一在上），整块画在一张 Canvas 上，点击按坐标换算成哪一天；打开时滚到最右（今天）。
    /// 日期先按「列 × 行」排进 grid，画格子、点格子时直接取，不在几百天里逐格查找。
    var heatmapGrid: some View {
        let month = range == 1
        let dayCount = month ? 35 : 371
        let calendar = Calendar.current
        let first = calendar.date(byAdding: .day, value: 1 - dayCount, to: Date())!
        // 第一天前面空几格：周一空 0 格，周日空 6 格。
        let lead = (calendar.component(.weekday, from: first) + 5) % 7
        let cols = (lead + dayCount + 6) / 7
        var grid = [[String?]](repeating: [String?](repeating: nil, count: 7), count: cols)
        for offset in 0..<dayCount {
            guard let day = calendar.date(byAdding: .day, value: offset, to: first) else { continue }
            let slot = lead + offset
            grid[slot / 7][slot % 7] = Fmt.ymdFormatter.string(from: day)
        }
        let tokens = tokensByDate
        let top = busiest
        let palette = Self.heatColors
        let side: CGFloat = month ? 20 : 12
        let gap: CGFloat = month ? 3 : 2
        let radius: CGFloat = month ? 4 : 2.5
        let step = side + gap

        return HStack(alignment: .top, spacing: 4) {
            VStack(spacing: gap) {
                ForEach(0..<7, id: \.self) { row in
                    Text(Fmt.weekdayInitials[row])
                        .font(.system(size: range == 2 ? 8 : 10, weight: .medium))
                        .foregroundStyle(Theme.tTertiary)
                        .frame(width: 16, height: side)
                }
            }
            ScrollViewReader { scroller in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        Canvas { ctx, _ in
                            for c in 0..<cols {
                                for r in 0..<7 {
                                    let cell = grid[c][r]
                                    let box = CGRect(x: CGFloat(c) * step, y: CGFloat(r) * step, width: side, height: side)
                                    let amount = cell.flatMap { tokens[$0] } ?? 0
                                    ctx.fill(Path(roundedRect: box, cornerRadius: radius, style: .continuous),
                                             with: .color(Self.color(amount, busiest: top, palette: palette)))
                                    // 只给选中的那一格描边。
                                    guard let cell, cell == selectedCell else { continue }
                                    ctx.stroke(Path(roundedRect: box.insetBy(dx: 1, dy: 1),
                                                    cornerRadius: max(0, radius - 1), style: .continuous),
                                               with: .color(Theme.tPrimary), lineWidth: 2)
                                }
                            }
                        }
                        .frame(width: max(side, CGFloat(cols) * step - gap), height: 7 * step - gap)
                        .contentShape(Rectangle())
                        .gesture(SpatialTapGesture().onEnded { tap in
                            let c = Int(tap.location.x / step)
                            let r = Int(tap.location.y / step)
                            // 落在格间缝隙上不算，免得误点到相邻格子。
                            let insideCell = tap.location.x - CGFloat(c) * step <= side
                                && tap.location.y - CGFloat(r) * step <= side
                            guard grid.indices.contains(c), (0..<7).contains(r), insideCell,
                                  let date = grid[c][r] else { return }
                            toggle(date)
                        })
                        .accessibilityElement()
                        .accessibilityLabel(L("活跃热力图"))
                        Color.clear.frame(width: 1, height: 1).id(Self.endAnchor)
                    }
                }
                .onAppear { scrollToToday(scroller) }
                .onChange(of: range) { _ in scrollToToday(scroller) }
            }
        }
    }

    private static let endAnchor = "heatEnd"

    private func scrollToToday(_ scroller: ScrollViewProxy) {
        DispatchQueue.main.async { scroller.scrollTo(Self.endAnchor, anchor: .trailing) }
    }

    // MARK: - 颜色

    /// 单一色相（跟着当前皮肤的强调色）的 5 级深浅，浅 / 深色外观下都清楚。
    static var heatColors: [Color] {
        [Theme.controlFill] + [0.24, 0.46, 0.70].map { Theme.accent.opacity($0) } + [Theme.accent]
    }

    /// 按当天 token 占区间最多那天的比例分 5 级（0、<15%、<35%、<60%、其余）。
    /// `palette` 传一次算好的 `heatColors`，几百格不必各新建一遍。
    static func color(_ tokens: Double, busiest: Double, palette: [Color] = heatColors) -> Color {
        guard tokens > 0, busiest > 0 else { return palette[0] }
        let share = min(tokens / busiest, 1)
        let level = [0.15, 0.35, 0.60].firstIndex { share < $0 }.map { $0 + 1 } ?? 4
        return palette[level]
    }

    private var legend: some View {
        HStack(spacing: 5) {
            Spacer()
            legendWord(L("少"))
            ForEach(Self.heatColors.indices, id: \.self) { level in
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(Self.heatColors[level])
                    .frame(width: 12, height: 12)
            }
            legendWord(L("多"))
        }
    }

    private func legendWord(_ word: String) -> some View {
        Text(word).font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
    }
}

/// 点开的某一天：当天总花费，和各工具的 token / 花费。
private struct HeatDetailCard: View {
    let day: DailyCost
    var onClose: () -> Void

    /// 花费：多数工具写钱；CodeBuddy 按积分计费，写积分。
    private enum Spend {
        case money(Double, cny: Double?)
        case credits(Double)
    }

    private struct Line {
        let name: String
        let tint: Color
        let tokens: Int
        let spend: Spend
        /// 这一行列不列：常用的几个一直列着，其余这天用过才列。
        let listed: Bool
    }

    private var lines: [Line] {
        let d = day
        func sum(_ parts: Int?...) -> Int { parts.reduce(0) { $0 + ($1 ?? 0) } }
        let reserve = sum(d.xr_in, d.xr_out)
        let workbuddyIntl = sum(d.wa_in, d.wa_out, d.wa_cr, d.wa_cw)
        let deepseek = sum(d.d_in, d.d_out, d.d_cr, d.d_cw, d.d_reason)
        let codebuddy = sum(d.cb_in, d.cb_out, d.cb_cr, d.cb_cw)
        let grok = sum(d.g_in, d.g_out, d.g_cr, d.g_cw, d.g_reason)
        let all = [
            Line(name: "Claude", tint: Theme.claude, tokens: sum(d.c_in, d.c_out, d.c_cr, d.c_cw),
                 spend: .money(d.claude, cny: nil), listed: true),
            Line(name: "Codex", tint: Theme.codex, tokens: sum(d.x_in, d.x_out),
                 spend: .money(d.codex, cny: nil), listed: true),
            Line(name: "Luna Reserve", tint: Theme.codex, tokens: reserve,
                 spend: .money(d.codex_reserve ?? 0, cny: nil), listed: reserve > 0 || (d.codex_reserve ?? 0) > 0),
            Line(name: "Pi", tint: Theme.pi, tokens: sum(d.p_in, d.p_out, d.p_cr, d.p_cw, d.p_reason),
                 spend: .money(d.pi, cny: nil), listed: true),
            Line(name: "Prime Agent", tint: Theme.primeAgent, tokens: sum(d.pa_in, d.pa_out, d.pa_cr, d.pa_cw, d.pa_reason),
                 spend: .money(d.prime_agent ?? 0, cny: nil), listed: true),
            Line(name: "WorkBuddy", tint: Theme.workbuddy, tokens: sum(d.w_in, d.w_out, d.w_cr, d.w_cw),
                 spend: .money(d.workbuddy ?? 0, cny: nil), listed: true),
            Line(name: "WorkBuddy Intl.", tint: Theme.workbuddyAI, tokens: workbuddyIntl,
                 spend: .money(d.workbuddy_ai ?? 0, cny: nil), listed: workbuddyIntl > 0),
            Line(name: "DeepSeek Harness", tint: Theme.deepseekHarness, tokens: deepseek,
                 spend: .money(d.deepseek_harness ?? 0, cny: d.cny_by_tool?["deepseek_harness"]), listed: deepseek > 0),
            Line(name: "CodeBuddy", tint: Theme.codebuddy, tokens: codebuddy,
                 spend: .credits(d.cb_credits ?? 0), listed: codebuddy > 0 || (d.cb_credits ?? 0) > 0),
            Line(name: "Qwen Code", tint: Theme.qwencode, tokens: sum(d.q_in, d.q_out, d.q_cr, d.q_reason),
                 spend: .money(d.qwencode ?? 0, cny: nil), listed: true),
            Line(name: "Grok Build", tint: Theme.grok, tokens: grok,
                 spend: .money(d.grok ?? 0, cny: nil), listed: grok > 0),
        ]
        return all.filter(\.listed)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(day.date)
                    .font(.num(Theme.fontSize(13), .bold))
                    .foregroundStyle(Theme.tPrimary)
                Spacer()
                moneyText(day.total, day.cost_cny)
                    .font(.num(Theme.fontSize(15), .semibold))
                    .foregroundStyle(Theme.tPrimary)
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: Theme.fontSize(12)))
                        .foregroundStyle(Theme.tTertiary)
                }
                .buttonStyle(.plain)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 12)], alignment: .leading, spacing: 8) {
                ForEach(lines, id: \.name) { toolCell($0) }
            }
        }
        .padding(12)
        .background(CardChrome(radius: Theme.subCardRadius))
    }

    private func toolCell(_ line: Line) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Circle().fill(line.tint).frame(width: 6, height: 6)
                Text(line.name)
                    .font(.system(size: Theme.fontSize(11), weight: .medium))
                    .foregroundStyle(line.tint)
            }
            Text("\(Fmt.compactCount(line.tokens)) tok")
                .font(.num(Theme.fontSize(11)))
                .foregroundStyle(Theme.tTertiary)
            spendText(line.spend)
        }
    }

    @ViewBuilder
    private func spendText(_ spend: Spend) -> some View {
        switch spend {
        case let .money(usd, cny):
            moneyText(usd, cny)
                .font(.num(Theme.fontSize(12), .semibold))
                .foregroundStyle(Theme.tSecondary)
                .moneyTip(usd, cny)
        case let .credits(credits) where credits > 0:
            Text("\(Fmt.credits(credits)) Credits")
                .font(.num(Theme.fontSize(12), .semibold))
                .foregroundStyle(Theme.tSecondary)
        case .credits:
            EmptyView()
        }
    }
}
