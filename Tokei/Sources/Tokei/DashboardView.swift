import SwiftUI

// 统计 → 用量：回顾卡片、模型用量、账号 Provider 模型、项目排行、活跃热力（docs/app-spec/stats.md 第 5 节）。
// 数据从 DashboardRepository 来（跑一次 --dashboard 采集），按「所有设备」开关换算见 DashboardScope。

/// 用量页的选择（回顾的时间范围、热力图跨度），换页回来还在。
final class DashboardSelectionState: ObservableObject {
    @Published var wrappedPeriod: WrappedPeriod = .all
    /// 热力图：0 周、1 月、2 年。
    @Published var heatRange: Int = 2
}

struct DashboardView: View, Equatable {
    let store: Store
    /// 观察面板闸门而不是 Store：面板收起时不随后台刷新重算（见 StoreGate）。
    @ObservedObject private var gate: StoreGate
    @ObservedObject private var selection: DashboardSelectionState
    @ObservedObject private var dashboardRepository = DashboardRepository.shared

    static func == (lhs: DashboardView, rhs: DashboardView) -> Bool {
        lhs.store === rhs.store && lhs.selection === rhs.selection
    }

    /// 采集给的原始一份，和按设备范围换算后页面上画的一份。
    @State private var base = DashboardScope.Base()
    @State private var shown = DashboardScope.Shown()
    @State private var loading = true
    @State private var loadFailed = false
    /// 数据在页面藏着时变了，换上来要重算一遍。
    @State private var scopeStale = false
    /// 用量页此刻是不是正在显示（统计页和「用量」这一半都在前面）。藏着的时候不跑 --dashboard 采集，
    /// 只记下数据过期，换上来再补（见 `onPageShown`）。
    @State private var pageShown = false
    @AppStorage("hideProjects") private var hideProjects = false

    init(store: Store, selection: DashboardSelectionState = DashboardSelectionState()) {
        self.store = store
        _gate = ObservedObject(wrappedValue: store.gate)
        _selection = ObservedObject(wrappedValue: selection)
        // 有缓存就第一帧直接画出来，不闪骨架。
        let period = selection.wrappedPeriod
        if let cached = DashboardRepository.shared.payload(for: period) {
            let base = DashboardScope.Base(cached)
            _base = State(initialValue: base)
            _shown = State(initialValue: DashboardScope.resolve(store: store, period: period, base: base))
            _loading = State(initialValue: false)
        }
    }

    private var wrappedPeriod: WrappedPeriod { selection.wrappedPeriod }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if loading && !loadFailed {
                // 数据还在读：骨架屏占位，读到后淡出，内容依次浮现。
                VStack(spacing: 10) {
                    SkeletonBlock(height: 150, radius: Theme.cardRadius)
                    HStack(spacing: 8) {
                        ForEach(0..<3, id: \.self) { _ in SkeletonBlock(height: 58) }
                    }
                    ForEach(0..<3, id: \.self) { _ in SkeletonBlock(height: 40) }
                }
                .transition(.opacity)
            } else if loading {
                // 读取失败、又没有旧数据：结束骨架屏，等自动重试。
                HStack {
                    Spacer()
                    Text(L("加载失败")).font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tTertiary)
                    Spacer()
                }
                .frame(height: 120)
            } else {
                content
            }
        }
        // 一出现先摆上缓存（没有就骨架）；真正去拉数据等这一页显示出来（还在后面排着、没人看时不跑采集）。
        .onAppear { loadData(showLoading: true, fetch: false) }
        .onDisappear { dashboardRepository.setVisible(false) }
        .onPageActivity { active in
            pageShown = active
            dashboardRepository.setVisible(store.popoverVisible && active)
        }
        .onPageShown {
            dashboardRepository.setVisible(store.popoverVisible && pageShown)
            catchUpIfStale()
            dashboardRepository.load(wrappedPeriod)
        }
        .onChange(of: store.showAllDevices) { _ in applyCachedScope(animated: true) }
        .onChange(of: store.syncEnabled) { _ in applyCachedScope(animated: true) }
        .onReceive(store.$usage) { _ in
            // 面板收起或用量页藏在后面时视图树还在：不重算、不跑 --dashboard 采集，只记 scopeStale，
            // 换上来时由 onPageShown / popoverVisible 补。
            if store.popoverVisible && pageShown {
                applyCachedScope(animated: false)
                dashboardRepository.load(wrappedPeriod, force: true)
            } else {
                scopeStale = true
            }
        }
        .onChange(of: store.popoverVisible) { visible in
            // 重新打开面板不一定有 onAppear；force: false 让仓库的 30 秒新鲜期挡掉刚关又开的重拉。
            dashboardRepository.setVisible(visible && pageShown)
            if visible && pageShown {
                if scopeStale {
                    scopeStale = false
                    applyCachedScope(animated: false)
                }
                dashboardRepository.load(wrappedPeriod, force: false)
            }
        }
        .onReceive(store.panelTrimModel.$token) { _ in
            // 面板静置回收：收起时丢掉这一页的本地副本，下次打开从缓存重摆。
            guard !store.popoverVisible else { return }
            clearLocalCache()
        }
        .onReceive(dashboardRepository.$payloads) { payloads in
            if let payload = payloads[wrappedPeriod.rawValue] { apply(payload, animated: false) }
        }
        .onReceive(dashboardRepository.$failedPeriods) { failed in
            // 有旧数据就继续显示旧数据；没有才显示失败状态。
            loadFailed = failed.contains(wrappedPeriod.rawValue)
        }
    }

    // MARK: - 内容

    @ViewBuilder
    private var content: some View {
        if let wrapped = shown.wrapped, wrapped.total_tokens > 0 {
            WrappedView(data: wrapped, period: $selection.wrappedPeriod) { loadWrapped($0) }
                .staggerIn(0)
        }
        if !shown.models.isEmpty {
            separator.staggerIn(1)
            ModelRanking(title: L("模型用量"), note: nil, models: shown.models, showsCNY: true).staggerIn(1)
        }
        if !shown.providerModels.isEmpty {
            separator.staggerIn(2)
            ModelRanking(title: L("账号 Provider 模型"), note: L("账号级统计单独展示，不并入本地工具总计"),
                         models: shown.providerModels, showsCNY: false).staggerIn(2)
        }
        if !shown.daily.isEmpty {
            if let projects = shown.wrapped?.projects, !projects.isEmpty {
                separator.staggerIn(3)
                projectRanking(projects).staggerIn(3)
            }
            separator.staggerIn(4)
            ActivityHeatmap(daily: shown.daily, range: $selection.heatRange).staggerIn(4)
        }
    }

    private var separator: some View {
        Rectangle().fill(Theme.separator).frame(height: 0.5)
    }

    /// 项目排行：标题行点一下收起 / 展开；收起后留一行「已隐藏 N 个项目」。
    private func projectRanking(_ projects: [WrappedProject]) -> some View {
        let longest = Double(projects.first?.tokens ?? 1)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                Disclosure.set($hideProjects, !hideProjects)
            } label: {
                HStack(spacing: 5) {
                    Text(L("项目排行")).font(.system(size: Theme.fontSize(13), weight: .bold))
                        .foregroundStyle(Theme.tPrimary)
                    Image(systemName: hideProjects ? "eye.slash.fill" : "eye")
                        .font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
                    Spacer()
                    DisclosureChevron(open: !hideProjects, size: 9)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            DisclosureReveal(open: hideProjects) {
                Text(L("已隐藏 %@ 个项目", projects.count))
                    .font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
                    .padding(.top, 9)
            }
            DisclosureReveal(open: !hideProjects) {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(projects) { project in
                        StatBar(name: project.name, tokens: project.tokens, cost_cny: project.cost_cny,
                                cost: project.cost, maxTokens: longest, tint: Theme.claude)
                    }
                }
                .padding(.top, 9)
            }
        }
    }

    // MARK: - 数据

    /// `fetch` 为 false 时只摆上缓存（没有就显示骨架），不去拉新数据。
    private func loadData(showLoading: Bool = false, fetch: Bool = true) {
        if let cached = dashboardRepository.payload(for: wrappedPeriod) {
            apply(cached, animated: false)
        } else if showLoading || shown.isEmpty {
            loading = true
        }
        if fetch { dashboardRepository.load(wrappedPeriod) }
    }

    /// 切回顾的时间范围：不包整页动画，排版直接到位，大数字逐位滚、其余值原地淡换（WrappedView 里各自处理）。
    /// 包整页动画时成就卡会斜着飞、新旧列表行叠影。
    private func loadWrapped(_ period: WrappedPeriod) {
        if let cached = dashboardRepository.payload(for: period) { apply(cached, animated: false) }
        dashboardRepository.load(period)
    }

    private func catchUpIfStale() {
        guard scopeStale else { return }
        scopeStale = false
        applyCachedScope(animated: false)
    }

    /// 只丢本地副本，不动选择（时间范围、热力图跨度）。
    private func clearLocalCache() {
        base = DashboardScope.Base()
        shown = DashboardScope.Shown()
        scopeStale = false
        loadFailed = false
        loading = true
    }

    private func apply(_ payload: DashboardPayload, animated: Bool) {
        base = DashboardScope.Base(payload)
        loadFailed = false
        applyCachedScope(animated: animated)
        withAnimation(Motion.page) { loading = false }
    }

    private func applyCachedScope(animated: Bool) {
        let update = {
            let grokBot = grokBotModelsForCurrentScope(usage: DashboardScope.providerUsage(store))
            shown = DashboardScope.resolve(store: store, period: wrappedPeriod, base: base, grokBot: grokBot)
            if !shown.isEmpty { withAnimation(Motion.page) { loading = false } }
        }
        if animated { withAnimation(Motion.value, update) } else { update() }
    }

    /// Grok Bot 按账号算：用同步过来的额度明细，不用本机采集脚本的那份。
    private func grokBotModelsForCurrentScope(usage: Usage?) -> [ModelCost] {
        DashboardScope.grokBotModels(DashboardAggregator.rangeKey(for: wrappedPeriod), usage: usage, base: base.models)
    }
}

/// 模型用量 / 账号 Provider 模型：按 token 排前 8，条长按第一名算。
private struct ModelRanking: View {
    let title: String
    let note: String?
    let models: [ModelCost]
    /// 账号级的不写人民币。
    let showsCNY: Bool

    var body: some View {
        let top = Array(models.sorted { ($0.tokens ?? 0) > ($1.tokens ?? 0) }.prefix(8))
        let longest = Double(top.first?.tokens ?? 1)
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.system(size: Theme.fontSize(13), weight: .bold))
            if let note {
                Text(note)
                    .font(.system(size: Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
            }
            ForEach(top) { model in
                StatBar(name: L10n.data(model.name),
                        tokens: model.tokens ?? ((model.in ?? 0) + (model.out ?? 0)),
                        cost_cny: showsCNY ? model.cost_cny : nil,
                        cost: model.cost, maxTokens: longest,
                        tint: tint(model.tool))
            }
        }
    }

    private func tint(_ tool: String) -> Color {
        Theme.toolColor(for: tool, fallback: Theme.claude)
    }
}

// MARK: - 活跃热力

/// 每天用了多少 token 的热力格：周（最近 7 天一列）、月（5 周大格）、年（53 周小格）。点格子看当天各工具明细。
private struct ActivityHeatmap: View {
    let daily: [DailyCost]
    @Binding var range: Int
    @State private var selectedCell: String?
    /// 收起动画期间详情卡还要画着上一次选的那天。
    @State private var lastCell: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("活跃热力"))
                    .font(.system(size: Theme.fontSize(13), weight: .bold))
                Spacer()
                ChoiceSegmented(options: [(id: 0, label: L("周")), (id: 1, label: L("月")), (id: 2, label: L("年"))],
                                selection: $range)
                    .frame(width: 130)
                    .onChange(of: range) { _ in selectedCell = nil }
            }
            // 点格子后详情卡从格子下面长开；换一天只换内容，不重新长。
            VStack(alignment: .leading, spacing: 0) {
                if range == 0 { weekStrip } else { heatmapGrid }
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
            .onChange(of: selectedCell) { if let date = $0 { lastCell = date } }
            legend
        }
    }

    private var tokensByDate: [String: Double] {
        Dictionary(daily.map { ($0.date, Double($0.tokens)) }, uniquingKeysWith: { _, last in last })
    }

    private var busiest: Double { daily.map { Double($0.tokens) }.max() ?? 1 }

    private func toggle(_ date: String) {
        let next = selectedCell == date ? nil : date
        withAnimation(Motion.disclose(opening: next != nil)) { selectedCell = next }
    }

    /// 最近 7 天一列，每格旁边写日期和当天花费。
    private var weekStrip: some View {
        let today = Date()
        let tokens = tokensByDate
        let busiest = busiest
        let days = (0..<7).map { offset in
            Fmt.ymdFormatter.string(from: Calendar.current.date(byAdding: .day, value: offset - 6, to: today)!)
        }
        return HStack(alignment: .top, spacing: 4) {
            VStack(spacing: 2) {
                ForEach(0..<7, id: \.self) { row in
                    Text(Fmt.weekdayLabels[row])
                        .font(.system(size: Theme.fontSize(8), weight: .medium))
                        .foregroundStyle(Theme.tTertiary)
                        .frame(width: 14, height: 20)
                }
            }
            VStack(spacing: 2) {
                ForEach(days, id: \.self) { date in
                    let record = daily.first { $0.date == date }
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Self.color(tokens[date] ?? 0, busiest: busiest))
                            .frame(width: 20, height: 20)
                            .overlay {
                                if selectedCell == date {
                                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                                        .strokeBorder(Theme.tPrimary, lineWidth: 1.5)
                                }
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
            }
        }
    }

    /// 月 / 年：一列一周（周一在上），整块用一张 Canvas 画，点击按坐标换算成哪一天；打开时滚到最右（今天）。
    var heatmapGrid: some View {
        let month = range == 1
        let dayCount = month ? 35 : 371
        let calendar = Calendar.current
        let first = calendar.date(byAdding: .day, value: 1 - dayCount, to: Date())!
        // 第一天是星期几（周一 = 0），前面空出这么多格。
        let lead = (calendar.component(.weekday, from: first) + 5) % 7
        let cols = (lead + dayCount - 1) / 7 + 1
        let tokens = tokensByDate
        let busiest = busiest
        // 按「列 × 行」一次排好，画格子、点格子时直接取，不在几百天里逐格查找。
        var grid = Array(repeating: [String?](repeating: nil, count: 7), count: cols)
        for index in 0..<dayCount {
            guard let day = calendar.date(byAdding: .day, value: index, to: first) else { continue }
            grid[(lead + index) / 7][(lead + index) % 7] = Fmt.ymdFormatter.string(from: day)
        }
        let palette = Self.heatColors
        let side: CGFloat = month ? 20 : 12
        let gap: CGFloat = month ? 3 : 2
        let radius: CGFloat = month ? 4 : 2.5
        let step = side + gap

        return HStack(alignment: .top, spacing: 4) {
            VStack(spacing: gap) {
                ForEach(0..<7, id: \.self) { row in
                    Text(Fmt.weekdayLabels[row])
                        .font(.system(size: range == 2 ? 8 : 10, weight: .medium))
                        .foregroundStyle(Theme.tTertiary)
                        .frame(width: 16, height: side)
                }
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        Canvas { ctx, _ in
                            for c in 0..<cols {
                                for r in 0..<7 {
                                    let cell = grid[c][r]
                                    let rect = CGRect(x: CGFloat(c) * step, y: CGFloat(r) * step, width: side, height: side)
                                    ctx.fill(Path(roundedRect: rect, cornerRadius: radius, style: .continuous),
                                             with: .color(Self.color(cell.flatMap { tokens[$0] } ?? 0, busiest: busiest, palette: palette)))
                                    // 只给选中的那一格描边。
                                    if let cell, cell == selectedCell {
                                        ctx.stroke(Path(roundedRect: rect.insetBy(dx: 1, dy: 1),
                                                        cornerRadius: max(0, radius - 1), style: .continuous),
                                                   with: .color(Theme.tPrimary), lineWidth: 2)
                                    }
                                }
                            }
                        }
                        .frame(width: max(side, CGFloat(cols) * step - gap), height: 7 * step - gap)
                        .contentShape(Rectangle())
                        .gesture(SpatialTapGesture().onEnded { tap in
                            let c = Int(tap.location.x / step), r = Int(tap.location.y / step)
                            guard (0..<cols).contains(c), (0..<7).contains(r),
                                  // 落在格间缝隙上不误触相邻格子。
                                  tap.location.x - CGFloat(c) * step <= side,
                                  tap.location.y - CGFloat(r) * step <= side,
                                  let date = grid[c][r] else { return }
                            toggle(date)
                        })
                        .accessibilityElement()
                        .accessibilityLabel(L("活跃热力图"))
                        Color.clear.frame(width: 1, height: 1).id("heatEnd")
                    }
                }
                .onAppear { DispatchQueue.main.async { proxy.scrollTo("heatEnd", anchor: .trailing) } }
                .onChange(of: range) { _ in DispatchQueue.main.async { proxy.scrollTo("heatEnd", anchor: .trailing) } }
            }
        }
    }

    /// 单一色相（跟着当前皮肤的强调色）的 5 级深浅，浅 / 深色外观下都清楚。
    static var heatColors: [Color] {
        [Theme.controlFill, Theme.accent.opacity(0.24), Theme.accent.opacity(0.46), Theme.accent.opacity(0.70), Theme.accent]
    }

    /// 按当天 token 占区间最多那天的比例分 5 级；`palette` 传一次算好的 `heatColors`，几百格不必各新建一遍。
    static func color(_ tokens: Double, busiest: Double, palette: [Color] = heatColors) -> Color {
        guard tokens > 0, busiest > 0 else { return palette[0] }
        switch min(tokens / busiest, 1) {
        case ..<0.15: return palette[1]
        case ..<0.35: return palette[2]
        case ..<0.60: return palette[3]
        default: return palette[4]
        }
    }

    private var legend: some View {
        HStack(spacing: 5) {
            Spacer()
            Text(L("少")).font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
            ForEach(0..<5, id: \.self) { level in
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(Self.heatColors[level])
                    .frame(width: 12, height: 12)
            }
            Text(L("多")).font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
        }
    }
}

/// 点开某一天：当天总花费，和各工具的 token / 花费。
private struct HeatDetailCard: View {
    let day: DailyCost
    var onClose: () -> Void

    /// 一格工具。CodeBuddy 按积分计费，写积分不写钱。
    private struct Tool {
        enum Spend { case money(Double, cny: Double?), credits(Double) }
        let name: String
        let tint: Color
        let tokens: Int
        let spend: Spend
    }

    /// 常用的几个一直列着；其余这天用过才列。
    private var tools: [Tool] {
        let sum = { (parts: [Int?]) in parts.reduce(0) { $0 + ($1 ?? 0) } }
        let reserve = sum([day.xr_in, day.xr_out])
        let workbuddyIntl = sum([day.wa_in, day.wa_out, day.wa_cr, day.wa_cw])
        let deepseek = sum([day.d_in, day.d_out, day.d_cr, day.d_cw, day.d_reason])
        let codebuddy = sum([day.cb_in, day.cb_out, day.cb_cr, day.cb_cw])
        let grok = sum([day.g_in, day.g_out, day.g_cr, day.g_cw, day.g_reason])
        var list = [
            Tool(name: "Claude", tint: Theme.claude, tokens: day.c_in + day.c_out + day.c_cr + day.c_cw, spend: .money(day.claude, cny: nil)),
            Tool(name: "Codex", tint: Theme.codex, tokens: day.x_in + day.x_out, spend: .money(day.codex, cny: nil)),
        ]
        if reserve > 0 || (day.codex_reserve ?? 0) > 0 {
            list.append(Tool(name: "Luna Reserve", tint: Theme.codex, tokens: reserve, spend: .money(day.codex_reserve ?? 0, cny: nil)))
        }
        list += [
            Tool(name: "Pi", tint: Theme.pi, tokens: day.p_in + day.p_out + day.p_cr + day.p_cw + day.p_reason, spend: .money(day.pi, cny: nil)),
            Tool(name: "Prime Agent", tint: Theme.primeAgent, tokens: day.pa_in + day.pa_out + day.pa_cr + day.pa_cw + day.pa_reason,
                 spend: .money(day.prime_agent ?? 0, cny: nil)),
            Tool(name: "WorkBuddy", tint: Theme.workbuddy, tokens: sum([day.w_in, day.w_out, day.w_cr, day.w_cw]),
                 spend: .money(day.workbuddy ?? 0, cny: nil)),
        ]
        if workbuddyIntl > 0 {
            list.append(Tool(name: "WorkBuddy Intl.", tint: Theme.workbuddyAI, tokens: workbuddyIntl, spend: .money(day.workbuddy_ai ?? 0, cny: nil)))
        }
        if deepseek > 0 {
            list.append(Tool(name: "DeepSeek Harness", tint: Theme.deepseekHarness, tokens: deepseek,
                             spend: .money(day.deepseek_harness ?? 0, cny: day.cny_by_tool?["deepseek_harness"])))
        }
        if codebuddy > 0 || (day.cb_credits ?? 0) > 0 {
            list.append(Tool(name: "CodeBuddy", tint: Theme.codebuddy, tokens: codebuddy, spend: .credits(day.cb_credits ?? 0)))
        }
        list.append(Tool(name: "Qwen Code", tint: Theme.qwencode, tokens: sum([day.q_in, day.q_out, day.q_cr, day.q_reason]),
                         spend: .money(day.qwencode ?? 0, cny: nil)))
        if grok > 0 {
            list.append(Tool(name: "Grok Build", tint: Theme.grok, tokens: grok, spend: .money(day.grok ?? 0, cny: nil)))
        }
        return list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(day.date).font(.num(Theme.fontSize(13), .bold))
                    .foregroundStyle(Theme.tPrimary)
                Spacer()
                moneyText(day.total, day.cost_cny)
                    .font(.num(Theme.fontSize(15), .semibold))
                    .foregroundStyle(Theme.tPrimary)
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill").font(.system(size: Theme.fontSize(12)))
                        .foregroundStyle(Theme.tTertiary)
                }
                .buttonStyle(.plain)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 12)], alignment: .leading, spacing: 8) {
                ForEach(tools, id: \.name) { tool in
                    cell(tool)
                }
            }
        }
        .padding(12)
        .background(CardChrome(radius: Theme.subCardRadius))
    }

    private func cell(_ tool: Tool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Circle().fill(tool.tint).frame(width: 6, height: 6)
                Text(tool.name)
                    .font(.system(size: Theme.fontSize(11), weight: .medium))
                    .foregroundStyle(tool.tint)
            }
            Text("\(Fmt.human(tool.tokens)) tok")
                .font(.num(Theme.fontSize(11)))
                .foregroundStyle(Theme.tTertiary)
            switch tool.spend {
            case let .money(usd, cny):
                moneyText(usd, cny)
                    .font(.num(Theme.fontSize(12), .semibold))
                    .foregroundStyle(Theme.tSecondary)
                    .moneyTip(usd, cny)
            case let .credits(credits):
                if credits > 0 {
                    Text("\(Fmt.credits(credits)) Credits")
                        .font(.num(Theme.fontSize(12), .semibold))
                        .foregroundStyle(Theme.tSecondary)
                }
            }
        }
    }
}
