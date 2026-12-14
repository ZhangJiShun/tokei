import SwiftUI

private struct HeatToolCell: View {
    let name: String
    let tint: Color
    let tokens: Int
    let cost: Double
    var cny: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Circle().fill(tint).frame(width: 6, height: 6)
                Text(name)
                    .font(.system(size: Theme.fontSize(11), weight: .medium))
                    .foregroundStyle(tint)
            }
            Text("\(Fmt.human(tokens)) tok")
                .font(.num(Theme.fontSize(11)))
                .foregroundStyle(Theme.tTertiary)
            moneyText(cost, cny)
                .font(.num(Theme.fontSize(12), .semibold))
                .foregroundStyle(Theme.tSecondary)
                .moneyTip(cost, cny)
        }
    }
}


struct HeatDetailCard: View {
    let day: DailyCost
    var onClose: () -> Void

    private var waTokens: Int {
        (day.wa_in ?? 0) + (day.wa_out ?? 0) + (day.wa_cr ?? 0) + (day.wa_cw ?? 0)
    }
    private var dTokens: Int {
        (day.d_in ?? 0) + (day.d_out ?? 0) + (day.d_cr ?? 0) + (day.d_cw ?? 0) + (day.d_reason ?? 0)
    }
    private var gTokens: Int {
        (day.g_in ?? 0) + (day.g_out ?? 0) + (day.g_cr ?? 0) + (day.g_cw ?? 0) + (day.g_reason ?? 0)
    }
    private var wTokens: Int {
        (day.w_in ?? 0) + (day.w_out ?? 0) + (day.w_cr ?? 0) + (day.w_cw ?? 0)
    }
    private var qTokens: Int {
        (day.q_in ?? 0) + (day.q_out ?? 0) + (day.q_cr ?? 0) + (day.q_reason ?? 0)
    }
    private var cbTokens: Int {
        (day.cb_in ?? 0) + (day.cb_out ?? 0) + (day.cb_cr ?? 0) + (day.cb_cw ?? 0)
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
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 12)],
                      alignment: .leading, spacing: 8) {
                HeatToolCell(name: "Claude", tint: Theme.claude,
                             tokens: day.c_in + day.c_out + day.c_cr + day.c_cw, cost: day.claude)
                HeatToolCell(name: "Codex", tint: Theme.codex,
                             tokens: day.x_in + day.x_out, cost: day.codex)
                let reserveTokens = (day.xr_in ?? 0) + (day.xr_out ?? 0)
                if reserveTokens > 0 || (day.codex_reserve ?? 0) > 0 {
                    HeatToolCell(name: "Luna Reserve", tint: Theme.codex,
                                 tokens: reserveTokens, cost: day.codex_reserve ?? 0)
                }
                HeatToolCell(name: "Pi", tint: Theme.pi,
                             tokens: day.p_in + day.p_out + day.p_cr + day.p_cw + day.p_reason,
                             cost: day.pi)
                HeatToolCell(name: "Prime Agent", tint: Theme.primeAgent,
                             tokens: day.pa_in + day.pa_out + day.pa_cr + day.pa_cw + day.pa_reason,
                             cost: day.prime_agent ?? 0)
                HeatToolCell(name: "WorkBuddy", tint: Theme.workbuddy,
                             tokens: wTokens, cost: day.workbuddy ?? 0)
                if waTokens > 0 {
                    HeatToolCell(name: "WorkBuddy Intl.", tint: Theme.workbuddyAI,
                                 tokens: waTokens, cost: day.workbuddy_ai ?? 0)
                }
                if dTokens > 0 {
                    HeatToolCell(name: "DeepSeek Harness", tint: Theme.deepseekHarness,
                                 tokens: dTokens, cost: day.deepseek_harness ?? 0,
                                 cny: day.cny_by_tool?["deepseek_harness"])
                }
                if cbTokens > 0 || (day.cb_credits ?? 0) > 0 {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Circle().fill(Theme.codebuddy).frame(width: 6, height: 6)
                            Text("CodeBuddy")
                                .font(.system(size: Theme.fontSize(11), weight: .medium))
                                .foregroundStyle(Theme.codebuddy)
                        }
                        Text("\(Fmt.human(cbTokens)) tok")
                            .font(.num(Theme.fontSize(11)))
                            .foregroundStyle(Theme.tTertiary)
                        if (day.cb_credits ?? 0) > 0 {
                            Text("\(Fmt.credits(day.cb_credits ?? 0)) Credits")
                                .font(.num(Theme.fontSize(12), .semibold))
                                .foregroundStyle(Theme.tSecondary)
                        }
                    }
                }
                HeatToolCell(name: "Qwen Code", tint: Theme.qwencode,
                             tokens: qTokens, cost: day.qwencode ?? 0)
                if gTokens > 0 {
                    HeatToolCell(name: "Grok Build", tint: Theme.grok,
                                 tokens: gTokens, cost: day.grok ?? 0)
                }
            }
        }
        .padding(12)
        .background(CardChrome(radius: Theme.subCardRadius))
    }
}

final class DashboardSelectionState: ObservableObject {
    @Published var wrappedPeriod: WrappedPeriod = .all
    @Published var heatRange: Int = 2
}

struct DashboardView: View, Equatable {
    let store: Store
    /// 观察面板闸门而不是 Store：面板收起时不随后台刷新重算（见 StoreGate）。
    @ObservedObject private var gate: StoreGate
    @ObservedObject private var selection: DashboardSelectionState

    static func == (lhs: DashboardView, rhs: DashboardView) -> Bool {
        lhs.store === rhs.store && lhs.selection === rhs.selection
    }

    init(store: Store, selection: DashboardSelectionState = DashboardSelectionState()) {
        self.store = store
        self._gate = ObservedObject(wrappedValue: store.gate)
        self._selection = ObservedObject(wrappedValue: selection)
        let period = selection.wrappedPeriod
        if let cached = DashboardRepository.shared.payload(for: period) {
            let resolved = Self.resolveScope(
                store: store,
                period: period,
                rangeKey: Self.rangeKey(for: period),
                baseDaily: cached.daily,
                baseModels: cached.models,
                baseProviderModels: cached.provider_models ?? [],
                baseWrapped: cached.wrapped
            )
            _baseDaily = State(initialValue: cached.daily)
            _baseModels = State(initialValue: cached.models)
            _baseProviderModels = State(initialValue: cached.provider_models ?? [])
            _baseWrapped = State(initialValue: cached.wrapped)
            _daily = State(initialValue: resolved.daily)
            _models = State(initialValue: resolved.models)
            _providerModels = State(initialValue: resolved.providerModels)
            _wrapped = State(initialValue: resolved.wrapped)
            _loading = State(initialValue: false)
        }
    }
    @ObservedObject private var dashboardRepository = DashboardRepository.shared
    @State private var scopeStale = false
    /// 用量页此刻是不是正在显示（统计页和「用量」这一半都在前面）。2026-12-04 起统计页切走只是藏起来：
    /// 藏着的时候不跑 --dashboard 采集，只记下数据过期，换上来再补（见 `onPageShown`）。
    @State private var pageShown = false
    @State private var daily: [DailyCost] = []
    @State private var models: [ModelCost] = []
    @State private var providerModels: [ModelCost] = []
    @State private var wrapped: WrappedData? = nil
    @State private var baseDaily: [DailyCost] = []
    @State private var baseModels: [ModelCost] = []
    @State private var baseProviderModels: [ModelCost] = []
    @State private var baseWrapped: WrappedData? = nil
    @State private var loading = true
    @State private var loadFailed = false
    @AppStorage("hideProjects") private var hideProjects = false

    private var wrappedPeriod: WrappedPeriod {
        get { selection.wrappedPeriod }
        nonmutating set { selection.wrappedPeriod = newValue }
    }

    private var heatRange: Int {
        get { selection.heatRange }
        nonmutating set { selection.heatRange = newValue }
    }

    private static func rangeKey(for period: WrappedPeriod) -> RangeKey {
        switch period {
        case .day: return .today
        case .week: return .week
        case .month: return .month
        case .year: return .year
        case .all: return .all
        }
    }

    private var providerRangeKey: RangeKey {
        Self.rangeKey(for: wrappedPeriod)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if loading && !loadFailed {
                // 数据还在读：骨架屏占位，读到后淡出，内容依次浮现。
                VStack(spacing: 10) {
                    SkeletonBlock(height: 150, radius: Theme.cardRadius)
                    HStack(spacing: 8) {
                        SkeletonBlock(height: 58); SkeletonBlock(height: 58); SkeletonBlock(height: 58)
                    }
                    SkeletonBlock(height: 40); SkeletonBlock(height: 40); SkeletonBlock(height: 40)
                }
                .transition(.opacity)
            } else if loading && loadFailed {
                // 读取失败且没有旧数据：结束骨架屏，等待自动重试。
                HStack { Spacer(); Text(L("加载失败")).font(.system(size: Theme.fontSize(11))).foregroundStyle(Theme.tTertiary); Spacer() }
                    .frame(height: 120)
            } else {
                if let w = wrapped, w.total_tokens > 0 {
                    WrappedView(data: w, period: $selection.wrappedPeriod) { p in loadWrapped(p) }
                        .staggerIn(0)
                }
                if !models.isEmpty {
                    Rectangle().fill(Theme.separator).frame(height: 0.5).staggerIn(1)
                    modelSection.staggerIn(1)
                }
                if !providerModels.isEmpty {
                    Rectangle().fill(Theme.separator).frame(height: 0.5).staggerIn(2)
                    providerModelSection.staggerIn(2)
                }
                if !daily.isEmpty {
                    if let w = wrapped, !w.projects.isEmpty {
                        Rectangle().fill(Theme.separator).frame(height: 0.5).staggerIn(3)
                        projectsSection(w.projects).staggerIn(3)
                    }
                    Rectangle().fill(Theme.separator).frame(height: 0.5).staggerIn(4)
                    heatmapSection.staggerIn(4)
                }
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
            if scopeStale {
                scopeStale = false
                applyCachedScope(animated: false)
            }
            dashboardRepository.load(wrappedPeriod)
        }
        .onChange(of: store.showAllDevices) { _ in applyCachedScope(animated: true) }
        .onChange(of: store.syncEnabled) { _ in applyCachedScope(animated: true) }
        .onReceive(store.$usage) { _ in
            // The popover view tree stays alive while closed: skip the scope recompute and the
            // --dashboard collector unless the panel is actually visible; scopeStale makes the
            // recompute happen when it becomes visible again.
            // 2026-12-04：用量页藏在后面时同样不算，换上来时由 onPageShown 补。
            if store.popoverVisible && pageShown {
                applyCachedScope(animated: false)
                dashboardRepository.load(wrappedPeriod, force: true)
            } else {
                scopeStale = true
            }
        }
        .onChange(of: store.popoverVisible) { visible in
            // Reopening may skip onAppear. force: false lets the repository's
            // 30s freshness window skip a just-closed reload.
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
            guard !store.popoverVisible else { return }
            clearLocalCache()
        }
        .onReceive(dashboardRepository.$payloads) { payloads in
            guard let payload = payloads[wrappedPeriod.rawValue] else { return }
            apply(payload, animated: false)
        }
        .onReceive(dashboardRepository.$failedPeriods) { failed in
            // 有旧数据就继续显示旧数据；没有才显示失败状态。
            loadFailed = failed.contains(wrappedPeriod.rawValue)
        }
    }

    // MARK: - Summary

    // MARK: - Model Chart

    var modelSection: some View {
        let sorted = models.sorted { ($0.tokens ?? 0) > ($1.tokens ?? 0) }
        let top = Array(sorted.prefix(8))
        let maxTokens = Double(top.first?.tokens ?? 1)
        return VStack(alignment: .leading, spacing: 9) {
            Text(L("模型用量")).font(.system(size: Theme.fontSize(13), weight: .bold))
            ForEach(top) { m in
                StatBar(name: L10n.data(m.name),
                        tokens: m.tokens ?? ((m.in ?? 0) + (m.out ?? 0)),
                        cost_cny: m.cost_cny, cost: m.cost, maxTokens: maxTokens,
                        tint: modelTint(m.tool))
            }
        }
    }

    var providerModelSection: some View {
        let sorted = providerModels.sorted { ($0.tokens ?? 0) > ($1.tokens ?? 0) }
        let top = Array(sorted.prefix(8))
        let maxTokens = Double(top.first?.tokens ?? 1)
        return VStack(alignment: .leading, spacing: 9) {
            Text(L("账号 Provider 模型")).font(.system(size: Theme.fontSize(13), weight: .bold))
            Text(L("账号级统计单独展示，不并入本地工具总计"))
                .font(.system(size: Theme.fontSize(9)))
                .foregroundStyle(Theme.tTertiary)
            ForEach(top) { model in
                StatBar(
                    name: L10n.data(model.name),
                    tokens: model.tokens ?? ((model.in ?? 0) + (model.out ?? 0)),
                    cost: model.cost,
                    maxTokens: maxTokens,
                    tint: modelTint(model.tool)
                )
            }
        }
    }

    func modelTint(_ tool: String) -> Color {
        Theme.toolColor(for: tool, fallback: Theme.claude)
    }

    // MARK: - Projects
    func projectsSection(_ projects: [WrappedProject]) -> some View {
        let maxTok = Double(projects.first?.tokens ?? 1)
        // 统一折叠组件：项目列表从标题下长开 / 收起，收起后留一行「已隐藏 N 个项目」。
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
                    ForEach(projects) { p in
                        StatBar(name: p.name, tokens: p.tokens, cost_cny: p.cost_cny, cost: p.cost,
                                maxTokens: maxTok, tint: Theme.claude)
                    }
                }
                .padding(.top, 9)
            }
        }
    }

    // MARK: - Heatmap

    @State private var selectedCell: String? = nil
    /// 收起动画期间详情卡还要画着上一次选的那天。
    @State private var lastCell: String? = nil

    var heatmapSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("活跃热力"))
                    .font(.system(size: Theme.fontSize(13), weight: .bold))
                Spacer()
                ChoiceSegmented(options: [(id: 0, label: L("周")), (id: 1, label: L("月")), (id: 2, label: L("年"))],
                                selection: $selection.heatRange)
                    .frame(width: 130)
                    .onChange(of: selection.heatRange) { _ in selectedCell = nil }
            }
            // 统一折叠组件：点格子后详情卡从格子下面长开；换一天只换内容，不重新长。
            VStack(alignment: .leading, spacing: 0) {
                if heatRange == 0 { weekStrip } else { heatmapGrid }
                let day = (selectedCell ?? lastCell).flatMap { sel in daily.first(where: { $0.date == sel }) }
                DisclosureReveal(open: selectedCell != nil && day != nil) {
                    if let day { heatDetail(day).padding(.top, 8) }
                }
            }
            .onChange(of: selectedCell) { if let v = $0 { lastCell = v } }
            heatmapLegend
        }
    }

    func heatDetail(_ d: DailyCost) -> HeatDetailCard {
        HeatDetailCard(day: d) { withAnimation(Motion.disclose(opening: false)) { selectedCell = nil } }
    }

    var weekStrip: some View {
        let cal = Calendar.current
        let today = Date()
        let fmt = Fmt.ymdFormatter
        let dayLabels = Fmt.weekdayLabels
        let activityMap = Dictionary(uniqueKeysWithValues: daily.map { ($0.date, Double($0.tokens)) })
        let maxActivity = daily.map { Double($0.tokens) }.max() ?? 1

        return HStack(alignment: .top, spacing: 4) {
            VStack(spacing: 2) {
                ForEach(0..<7, id: \.self) { r in
                    Text(dayLabels[r])
                        .font(.system(size: Theme.fontSize(8), weight: .medium))
                        .foregroundStyle(Theme.tTertiary)
                        .frame(width: 14, height: 20)
                }
            }
            ForEach(0..<1, id: \.self) { _ in
                VStack(spacing: 2) {
                    ForEach(0..<7, id: \.self) { i in
                        let realD = cal.date(byAdding: .day, value: -(6 - i), to: today)!
                        let ds = fmt.string(from: realD)
                        let activity = activityMap[ds] ?? 0
                        let cost = daily.first { $0.date == ds }?.total ?? 0
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(heatColor(activity: activity, max: maxActivity))
                                .frame(width: 20, height: 20)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                                        .strokeBorder(selectedCell == ds ? Theme.tPrimary : .clear, lineWidth: 1.5)
                                )
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    let next = selectedCell == ds ? nil : ds
                                    withAnimation(Motion.disclose(opening: next != nil)) { selectedCell = next }
                                }
                                .accessibilityElement()
                                .accessibilityLabel(ds)
                                .accessibilityAddTraits(.isButton)
                            Text(String(ds.suffix(5)))
                                .font(.num(Theme.fontSize(9)))
                                .foregroundStyle(Theme.tTertiary)
                                .frame(width: 38, alignment: .leading)
                            if cost > 0 || (daily.first { $0.date == ds }?.cost_cny ?? 0) > 0 {
                                moneyText(cost, daily.first { $0.date == ds }?.cost_cny)
                                    .font(.num(Theme.fontSize(10), .semibold))
                                    .foregroundStyle(Theme.tSecondary)
                            }
                        }
                    }
                }
            }
        }
    }

    var heatmapGrid: some View {
        let cal = Calendar.current
        let today = Date()
        let totalDays: Int = heatRange == 1 ? 35 : 371
        let startDate = cal.date(byAdding: .day, value: -(totalDays - 1), to: today)!
        let activityMap = Dictionary(uniqueKeysWithValues: daily.map { ($0.date, Double($0.tokens)) })
        let maxActivity = daily.map { Double($0.tokens) }.max() ?? 1

        let fmt = Fmt.ymdFormatter
        let dayLabels = Fmt.weekdayLabels

        struct Cell: Identifiable {
            var id: Int; var row: Int; var col: Int; var activity: Double; var dateStr: String
        }

        var cells: [Cell] = []
        let startWeekday = (cal.component(.weekday, from: startDate) + 5) % 7
        for i in 0..<totalDays {
            guard let d = cal.date(byAdding: .day, value: i, to: startDate) else { continue }
            let ds = fmt.string(from: d)
            let offset = startWeekday + i
            let row = offset % 7
            let col = offset / 7
            cells.append(Cell(id: i, row: row, col: col, activity: activityMap[ds] ?? 0, dateStr: ds))
        }
        let cols = (cells.last?.col ?? 0) + 1
        // 按「列 × 行」一次排好，画格子时直接取（2026-12-03 采样：原来每格都在 371 天里从头找一遍，
        // 一次 body 约 7 万次比较，是看板换上来时最重的一块）。
        var grid = Array(repeating: [Cell?](repeating: nil, count: 7), count: cols)
        for cell in cells { grid[cell.col][cell.row] = cell }
        let palette = Self.heatColors
        let cellSize: CGFloat = heatRange == 1 ? 20 : 12
        let gap: CGFloat = heatRange == 1 ? 3 : 2
        let radius: CGFloat = heatRange == 1 ? 4 : 2.5

        return HStack(alignment: .top, spacing: 4) {
            VStack(spacing: gap) {
                ForEach(0..<7, id: \.self) { r in
                    Text(dayLabels[r])
                        .font(.system(size: heatRange == 2 ? 8 : 10, weight: .medium))
                        .foregroundStyle(Theme.tTertiary)
                        .frame(width: 16, height: cellSize)
                }
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    let step = cellSize + gap
                    let gridW = max(cellSize, CGFloat(cols) * step - gap)
                    let gridH = 7 * step - gap
                    HStack(spacing: 0) {
                        Canvas { ctx, _ in
                            for c in 0..<cols {
                                for r in 0..<7 {
                                    let cell = grid[c][r]
                                    let ds = cell?.dateStr ?? ""
                                    let activity = cell?.activity ?? 0
                                    let rect = CGRect(x: CGFloat(c) * step, y: CGFloat(r) * step, width: cellSize, height: cellSize)
                                    let path = Path(roundedRect: rect, cornerRadius: radius, style: .continuous)
                                    ctx.fill(path, with: .color(heatColor(activity: activity, max: maxActivity, palette: palette)))
                                    // 只有选中的那一格画描边：原来 378 格每格都叠一层透明描边。
                                    if !ds.isEmpty, selectedCell == ds {
                                        let inset = rect.insetBy(dx: 1, dy: 1)
                                        ctx.stroke(Path(roundedRect: inset, cornerRadius: max(0, radius - 1), style: .continuous),
                                                   with: .color(Theme.tPrimary), lineWidth: 2)
                                    }
                                }
                            }
                        }
                        .frame(width: gridW, height: gridH)
                        .contentShape(Rectangle())
                        .gesture(
                            SpatialTapGesture().onEnded { value in
                                let c = Int(value.location.x / step)
                                let r = Int(value.location.y / step)
                                guard c >= 0, c < cols, r >= 0, r < 7 else { return }
                                // 落在格间缝隙上不误触相邻格子。
                                let localX = value.location.x - CGFloat(c) * step
                                let localY = value.location.y - CGFloat(r) * step
                                guard localX <= cellSize, localY <= cellSize else { return }
                                let ds = grid[c][r]?.dateStr ?? ""
                                guard !ds.isEmpty else { return }
                                let next = selectedCell == ds ? nil : ds
                                withAnimation(Motion.disclose(opening: next != nil)) { selectedCell = next }
                            }
                        )
                        .accessibilityElement()
                        .accessibilityLabel(L("活跃热力图"))
                        Color.clear.frame(width: 1, height: 1).id("heatEnd")
                    }
                }
                .onAppear {
                    DispatchQueue.main.async {
                        proxy.scrollTo("heatEnd", anchor: .trailing)
                    }
                }
                .onChange(of: heatRange) { _ in
                    DispatchQueue.main.async {
                        proxy.scrollTo("heatEnd", anchor: .trailing)
                    }
                }
            }
        }
    }

    /// 热力图：单一色相（随当前皮肤强调色实时取值）的 5 级深浅，浅/深色外观下都清晰。
    static var heatColors: [Color] {
        [
            Theme.controlFill,                 // L0: 无活动
            Theme.accent.opacity(0.24),
            Theme.accent.opacity(0.46),
            Theme.accent.opacity(0.70),
            Theme.accent,
        ]
    }

    /// `palette` 传进来一次算好的 `heatColors`：它每次取都要新建 5 个颜色，几百个格子各取一遍不划算。
    func heatColor(activity: Double, max: Double, palette: [Color] = Self.heatColors) -> Color {
        if activity <= 0 || max <= 0 { return palette[0] }
        let ratio = min(activity / max, 1.0)
        if ratio < 0.15 { return palette[1] }
        if ratio < 0.35 { return palette[2] }
        if ratio < 0.60 { return palette[3] }
        return palette[4]
    }

    var heatmapLegend: some View {
        HStack(spacing: 5) {
            Spacer()
            Text(L("少")).font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
            ForEach(0..<5, id: \.self) { i in
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(Self.heatColors[i])
                    .frame(width: 12, height: 12)
            }
            Text(L("多")).font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.tTertiary)
        }
    }

    /// `fetch` 为 false 时只摆上缓存（没有就显示骨架），不去拉新数据。
    func loadData(showLoading: Bool = false, fetch: Bool = true) {
        if let cached = dashboardRepository.payload(for: wrappedPeriod) {
            apply(cached, animated: false)
        } else if showLoading || (daily.isEmpty && models.isEmpty && providerModels.isEmpty && wrapped == nil) {
            loading = true
        }
        if fetch { dashboardRepository.load(wrappedPeriod) }
    }

    func loadWrapped(_ period: WrappedPeriod) {
        // 切时间范围不包整页动画（2026-11-17 定稿「建议版」）：排版直接到位，
        // 大数字逐位滚、其余值原地快速淡换（WrappedView 里各自的 numberTransition / swapTransition）。
        // 包整页动画时成就卡会斜着飞、新旧列表行叠影（录屏复查）。
        if let cached = dashboardRepository.payload(for: period) {
            apply(cached, animated: false)
        }
        dashboardRepository.load(period)
    }

    private func clearLocalCache() {
        baseDaily = []
        baseModels = []
        baseProviderModels = []
        baseWrapped = nil
        daily = []
        models = []
        providerModels = []
        wrapped = nil
        selectedCell = nil
        lastCell = nil
        scopeStale = false
        loadFailed = false
        loading = true
    }

    func apply(_ payload: DashboardPayload, animated: Bool) {
        baseDaily = payload.daily
        baseModels = payload.models
        baseProviderModels = payload.provider_models ?? []
        baseWrapped = payload.wrapped
        loadFailed = false
        applyCachedScope(animated: animated)
        withAnimation(Motion.page) { loading = false }
    }

    func applyCachedScope(animated: Bool) {
        let update = {
            let scoped = Self.scopedUsage(for: store)
            let providerUsage = scoped ?? store.localUsage ?? store.usage
            let resolved = Self.resolveScope(
                store: store,
                period: wrappedPeriod,
                rangeKey: providerRangeKey,
                baseDaily: baseDaily,
                baseModels: baseModels,
                baseProviderModels: baseProviderModels,
                baseWrapped: baseWrapped,
                grokBotModels: grokBotModelsForCurrentScope(usage: providerUsage)
            )
            providerModels = resolved.providerModels
            daily = resolved.daily
            models = resolved.models
            wrapped = resolved.wrapped
            if !daily.isEmpty || !models.isEmpty || !providerModels.isEmpty
                || wrapped != nil {
                withAnimation(Motion.page) { loading = false }
            }
        }
        if animated {
            withAnimation(Motion.value, update)
        } else {
            update()
        }
    }

    private struct ResolvedScope {
        var daily: [DailyCost]
        var models: [ModelCost]
        var providerModels: [ModelCost]
        var wrapped: WrappedData?
    }

    private static func resolveScope(
        store: Store,
        period: WrappedPeriod,
        rangeKey: RangeKey,
        baseDaily: [DailyCost],
        baseModels: [ModelCost],
        baseProviderModels: [ModelCost],
        baseWrapped: WrappedData?,
        grokBotModels overrideGrokBotModels: [ModelCost]? = nil
    ) -> ResolvedScope {
        let fallback = DashboardData(daily: baseDaily, models: baseModels)
        let scoped = scopedUsage(for: store)
        let providerUsage = scoped ?? store.localUsage ?? store.usage
        let grokBotModels = overrideGrokBotModels ?? grokBotModels(for: rangeKey, usage: providerUsage, baseModels: baseModels)
        let providerModels = baseProviderModels.filter { $0.tool != "grok_bot" }
        if let scoped {
            let scopedDaily = allDeviceDaily(baseDaily: baseDaily, peers: store.peers, period: period)
            return ResolvedScope(
                daily: scopedDaily,
                models: dashboardData(from: scoped, period: period, fallback: fallback)
                    .models.filter { $0.tool != "grok_bot" } + grokBotModels,
                providerModels: providerModels,
                wrapped: allDeviceWrapped(from: scoped, period: period, daily: scopedDaily, baseWrapped: baseWrapped, peers: store.peers)
            )
        }
        return ResolvedScope(
            daily: baseDaily,
            models: baseModels.filter { $0.tool != "grok_bot" } + grokBotModels,
            providerModels: providerModels,
            wrapped: baseWrapped
        )
    }

    private func grokBotModelsForCurrentScope(usage: Usage?) -> [ModelCost] {
        Self.grokBotModels(for: providerRangeKey, usage: usage, baseModels: baseModels)
    }

    private static func grokBotModels(for rangeKey: RangeKey, usage: Usage?, baseModels: [ModelCost]) -> [ModelCost] {
        guard let range = usage?.grokBot.quota.usage?.ranges.get(rangeKey) else {
            return baseModels.filter { $0.tool == "grok_bot" }
        }
        return range.models.map { model in
            let tokens = model.tokens ?? (model.in + model.out + model.cr + model.cw + model.reason)
            let outputThousands = Double(model.out) / 1_000
            return ModelCost(
                name: model.name,
                cost: model.cost,
                tool: "grok_bot",
                input: model.in,
                out: model.out,
                cr: model.cr,
                cw: model.cw,
                reason: model.reason,
                tokens: tokens,
                cost_per_k: outputThousands > 0 ? model.cost / outputThousands : 0,
                out_ratio: tokens > 0 ? Double(model.out) / Double(tokens) * 100 : 0
            )
        }
    }

    private static func scopedUsage(for store: Store) -> Usage? {
        guard store.syncEnabled, store.showAllDevices, !store.peers.isEmpty else { return nil }
        return store.allDevicesUsage ?? store.usage
    }

    private static func allDeviceDaily(baseDaily: [DailyCost], peers: [PeerDevice], period: WrappedPeriod) -> [DailyCost] {
        var byDate: [String: DailyCost] = [:]
        for item in baseDaily {
            if let existing = byDate[item.date] {
                byDate[item.date] = DashboardAggregator.mergeDaily(existing, item)
            } else {
                byDate[item.date] = item
            }
        }
        for snapshot in peers.compactMap(\.dashboard) {
            for item in snapshot.daily where DashboardAggregator.includes(dateString: item.date, in: period) {
                if let existing = byDate[item.date] {
                    byDate[item.date] = DashboardAggregator.mergeDaily(existing, item)
                } else {
                    byDate[item.date] = item
                }
            }
        }
        return byDate.values.sorted { $0.date < $1.date }
    }

    private static func allDeviceWrapped(
        from usage: Usage,
        period: WrappedPeriod,
        daily scopedDaily: [DailyCost],
        baseWrapped: WrappedData?,
        peers: [PeerDevice]
    ) -> WrappedData {
        let peerWrapped = peers.compactMap { peer -> WrappedData? in
            guard let dashboard = peer.dashboard,
                  Self.rangeBoundsMatch(peer.rangeBounds, period: period) else { return nil }
            return dashboard.wrapped[period.rawValue]
        }
        var data = Self.wrappedData(from: usage, period: period, fallback: baseWrapped)

        data.hours = DashboardAggregator.sumArrays(([baseWrapped?.hours ?? []] + peerWrapped.map(\.hours)), count: 24)
        data.weekday = DashboardAggregator.sumArrays(([baseWrapped?.weekday ?? []] + peerWrapped.map(\.weekday)), count: 7)
        data.projects = DashboardAggregator.mergeProjects(([baseWrapped?.projects ?? []] + peerWrapped.map(\.projects)).flatMap { $0 })
        data.max_projs_day = ([baseWrapped?.max_projs_day ?? 0] + peerWrapped.map(\.max_projs_day)).max() ?? 0
        data.night_share = DashboardAggregator.nightShare(from: data.hours)

        let activeDays = scopedDaily.filter { $0.tokens > 0 || $0.total > 0 }.map(\.date).sorted()
        data.active_days = activeDays.count
        let streak = DashboardAggregator.streakInfo(activeDays)
        data.streak_max = streak.max
        data.streak_cur = streak.current
        if let busiest = scopedDaily.max(by: { $0.tokens < $1.tokens }) {
            data.busiest = WrappedBusiest(date: busiest.date, tokens: busiest.tokens)
        }
        // 巅峰日 Top 3 按设备维度从 scopedDaily 重算;项目名按日期从本机/peer 原始数据回填
        var peakProjects: [String: [String]] = [:]
        for payload in [baseWrapped] + peerWrapped.map({ Optional($0) }) {
            for (date, projs) in payload?.day_projects ?? [:] where !projs.isEmpty {
                peakProjects[date, default: []].append(contentsOf: projs)
            }
            for peak in payload?.peak_days ?? [] {
                guard let projs = peak.projects, !projs.isEmpty else { continue }
                peakProjects[peak.date, default: []].append(contentsOf: projs)
            }
        }
        data.peak_days = scopedDaily
            .filter { $0.tokens > 0 }
            .sorted { $0.tokens == $1.tokens ? $0.date < $1.date : $0.tokens > $1.tokens }
            .prefix(3)
            .map { day in
                let projs = peakProjects[day.date].map { Array(Set($0)).sorted().prefix(3).map { $0 } }
                return WrappedPeakDay(date: day.date, tokens: day.tokens, projects: projs)
            }

        let firstCandidates = ([baseWrapped?.first_day ?? ""] + peerWrapped.map(\.first_day) + activeDays)
            .filter { !$0.isEmpty }
        data.first_day = firstCandidates.min() ?? data.first_day
        data.period = period.rawValue
        return data
    }

    static func rangeBoundsMatch(_ peerBounds: [String: RangeBoundary], period: WrappedPeriod) -> Bool {
        if period == .all { return true }
        let key = DashboardAggregator.rangeKey(for: period)
        guard let peer = peerBounds[key.rawValue],
              let local = SyncManager.currentRangeBounds()[key] else { return false }
        return peer == local
    }

    static func dashboardData(from usage: Usage, period: WrappedPeriod, fallback: DashboardData?) -> DashboardData {
        DashboardData(daily: fallback?.daily ?? [], models: DashboardAggregator.usageModels(from: usage, period: period))
    }

    static func wrappedData(from usage: Usage, period: WrappedPeriod, fallback: WrappedData?) -> WrappedData {
        let key = DashboardAggregator.rangeKey(for: period)
        let totalTokens = DashboardAggregator.usageTotalTokens(usage, key)
        let totalCost = DashboardAggregator.usageTotalCost(usage, key)
        let modelList = DashboardAggregator.usageModels(from: usage, period: period)
        let top = modelList.max { ($0.tokens ?? 0) < ($1.tokens ?? 0) }
        var data = fallback ?? WrappedData()
        data.total_tokens = totalTokens
        data.total_cost = totalCost
        data.cost_cny = (usage.deepseekHarness.ranges.get(key).cost_cny ?? 0) + (usage.opencode.ranges.get(key).cost_cny ?? 0)
        data.top_model = WrappedModel(name: top?.name ?? "-", tokens: top?.tokens ?? 0)
        data.period = period.rawValue
        if data.first_day.isEmpty {
            data.first_day = DashboardAggregator.firstDay(for: period)
        }
        return data
    }

}
