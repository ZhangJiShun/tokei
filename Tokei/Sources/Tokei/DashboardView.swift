import SwiftUI

// 统计 → 用量（docs/app-spec/stats.md 第 5 节）：回顾、模型用量、账号 Provider 模型、项目排行、活跃热力。
// 数据从 DashboardRepository 来（跑一次 --dashboard 采集），按「所有设备」开关换算见 DashboardScope。
// 这里管加载和刷新时机；排行在 DashboardRankings.swift，热力图在 ActivityHeatmapView.swift。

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

    /// 同一个 Store、同一份选择就是同一页，父视图重画时不必跟着重算。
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
    /// 用量页此刻是否正在显示（统计页和「用量」这一半都在前面）。藏着时不跑 --dashboard 采集，
    /// 只记下数据过期，换上来再补（见 `onPageShown`）。
    @State private var pageShown = false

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
        return page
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
            .onChange(of: [store.showAllDevices, store.syncEnabled]) { _ in applyCachedScope(animated: true) }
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
                if !store.popoverVisible { clearLocalCache() }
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

    // MARK: - 页面

    /// 读取中：骨架屏，读到后淡出、内容依次浮现。读失败又没有旧数据：一行「加载失败」，等仓库自动重试。
    private var page: some View {
        VStack(alignment: .leading, spacing: 14) {
            if loading && !loadFailed {
                skeleton.transition(.opacity)
            } else if loading {
                Text(L("加载失败"))
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.tTertiary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 120)
            } else {
                sections
            }
        }
    }

    private var skeleton: some View {
        VStack(spacing: 10) {
            SkeletonBlock(height: 150, radius: Theme.cardRadius)
            HStack(spacing: 8) {
                ForEach(0..<3, id: \.self) { _ in SkeletonBlock(height: 58) }
            }
            ForEach(0..<3, id: \.self) { _ in SkeletonBlock(height: 40) }
        }
    }

    /// 各块按顺序依次浮现，块与块之间一条细线。
    @ViewBuilder
    private var sections: some View {
        if let wrapped = shown.wrapped, wrapped.total_tokens > 0 {
            WrappedView(data: wrapped, period: $selection.wrappedPeriod) { loadWrapped($0) }
                .staggerIn(0)
        }
        if !shown.models.isEmpty {
            divider.staggerIn(1)
            ModelRanking(title: L("模型用量"), note: nil, models: shown.models, showsCNY: true)
                .staggerIn(1)
        }
        if !shown.providerModels.isEmpty {
            divider.staggerIn(2)
            ModelRanking(title: L("账号 Provider 模型"), note: L("账号级统计单独展示，不并入本地工具总计"),
                         models: shown.providerModels, showsCNY: false)
                .staggerIn(2)
        }
        if !shown.daily.isEmpty {
            if let projects = shown.wrapped?.projects, !projects.isEmpty {
                divider.staggerIn(3)
                ProjectRanking(projects: projects).staggerIn(3)
            }
            divider.staggerIn(4)
            ActivityHeatmap(daily: shown.daily, range: $selection.heatRange).staggerIn(4)
        }
    }

    private var divider: some View {
        Rectangle().fill(Theme.separator).frame(height: 0.5)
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

    /// 按当前设备范围重算页面上的一份；有内容了就收起骨架。
    private func applyCachedScope(animated: Bool) {
        let recompute = {
            let grokBot = grokBotModelsForCurrentScope(usage: DashboardScope.providerUsage(store))
            shown = DashboardScope.resolve(store: store, period: wrappedPeriod, base: base, grokBot: grokBot)
            if !shown.isEmpty { withAnimation(Motion.page) { loading = false } }
        }
        if animated {
            withAnimation(Motion.value, recompute)
        } else {
            recompute()
        }
    }

    /// Grok Bot 按账号算：用同步过来的额度明细，不用本机采集脚本的那份。
    private func grokBotModelsForCurrentScope(usage: UsageSnapshot?) -> [ModelCost] {
        DashboardScope.grokBotModels(DashboardAggregator.rangeKey(for: wrappedPeriod), usage: usage, base: base.models)
    }
}
