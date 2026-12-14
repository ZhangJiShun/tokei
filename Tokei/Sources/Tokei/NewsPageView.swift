import SwiftUI

// 底栏「资讯」页：AIHOT 热点榜 + 日报（2026-12-01 效果图 v4「头条榜 × 热度条」合并版）。
// 热点：第 1 名一张大卡（整张点一下展开）→ 第 2、3 名并排小卡 → 第 4–10 名一行一条，每条一根热度条。
// 日报：日期刊头 + ‹ › 翻天 → 头条大卡（整张点一下展开）→「今天共 N 条」分隔细线 + 分类筛选 → 条目。
// 热度只有「多少个账号在讨论」（AIHOT 的 participantCount：它盯的媒体和账号里有多少个不同的号报道 / 发帖 / 转发过，
// 同一个号只算 1 个，不是全网人数）；热度条长度 = 和第 1 名相比。

enum NewsSection: String { case hot, daily }

/// 一期日报的界面状态：分类筛选、头条展开、展开的行（见 `NewsPageView.dayUI`）。
struct DailyUI: Equatable {
    var filter: NewsCategory?
    var leadOpen = false
    var openItems: Set<String> = []
}

private enum NewsTone {
    static let hot = Color(light: Color(red: 0.894, green: 0.341, blue: 0.180), dark: Color(red: 1.0, green: 0.478, blue: 0.271))
    static let hotSoft = Color(light: Color(red: 0.961, green: 0.627, blue: 0.357), dark: Color(red: 1.0, green: 0.702, blue: 0.420))
    static let pick = Color(light: Color(red: 0.706, green: 0.325, blue: 0.035), dark: Color(red: 1.0, green: 0.839, blue: 0.039))
    static let pickFill = Color(light: Color(red: 0.851, green: 0.467, blue: 0.024).opacity(0.13), dark: Color(red: 1.0, green: 0.839, blue: 0.039).opacity(0.14))

    static func category(_ c: NewsCategory) -> Color {
        switch c {
        case .models:   return Color(light: Color(hex: 0x7C72F5), dark: Color(hex: 0x9D96FF))
        case .products: return Color(light: Color(hex: 0x1C84EE), dark: Color(hex: 0x4DA6FF))
        case .industry: return Color(light: Color(hex: 0x00919E), dark: Color(hex: 0x1DB5C4))
        case .papers:   return Color(light: Color(hex: 0xD16510), dark: Color(hex: 0xEC8B32))
        case .tips:     return Color(light: Color(hex: 0x20974A), dark: Color(hex: 0x39BA64))
        case .flash:    return Color(light: Color(hex: 0xEE426B), dark: Color(hex: 0xFF7393))
        case .other:    return Theme.tTertiary
        }
    }
}

struct NewsPageView: View {
    @ObservedObject var store: NewsStore
    var section: NewsSection
    /// 面板开着、而且资讯页正在显示（2026-12-04 起资讯页切走只是藏起来，见 `PanelView.keptPages`）：只有这时才联网、才算在看。
    var panelVisible: Bool
    var onScrollTop: (() -> Void)? = nil
    /// 热点 | 日报哪几边已经搭好（`KeepAliveSwitch` 报上来），顶部切换据此决定镜片按下当帧就走还是等搭好再滑。
    var onBuilt: (Set<NewsSection>) -> Void = { _ in }
    @Environment(\.openURL) private var openURL

    @State private var heroOpen = false
    @State private var duoOpen: Int?
    @State private var openRows: Set<String> = []
    /// nil = 最新一期。
    @State private var selectedDate: String?
    /// ‹ › 按了几次：每按一次，按钮上播一次液态玻璃的按下动效。
    @State private var dayPressCount = [0, 0]
    /// 每一期日报自己的界面状态（分类筛选、头条展开、展开的行），按日期分开存：翻天时旧一期淡出期间保持原样，
    /// 不会先被一下子收起再淡出；新的一期从头开始（2026-12-04 审查发现）。
    @State private var dayUI: [String: DailyUI] = [:]
    /// 热点页底部 ⓘ：点开一行小字解释排名和热度条（悬停提示在菜单栏面板里不一定出得来，所以用点按）。
    @State private var hotInfoOpen = false
    /// 点了「展开全文」的摘要（事件 id）：默认每条只显示前 3 条要点。
    @State private var fullDigests: Set<String> = []

    var body: some View {
        // 热点 | 日报两边看过的都留着（切回来不重搭），换边也是「先在后面排好版、提交完再淡入」，
        // 新的那边卡片也等那一刻才依次浮现（见 `KeepAliveSwitch`；2026-12-03 实测切到日报一次占住界面线程 0.06–0.09 秒）。
        // 不预搭日报那一边：它一出现就会去拉当天那期（联网），没点进去就不该联网。
        KeepAliveSwitch(selection: section, ids: [NewsSection.hot, NewsSection.daily], onBuilt: onBuilt) { s in
            if s == .hot { hotPage } else { dailyPage }
        }
        // 资讯页的卡片只淡入、不从下方浮起：翻天、筛选、热点 | 日报切换都是原地淡换（2026-12-04 Jason 选「方案 1」，
        // 原来翻天时头条卡和列表从下方 10pt 升上来、日期却硬切，看着像文字在飘）。
        .environment(\.tokeiStaggerStill, true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { if panelVisible { store.beginViewing() } }
        .onDisappear { store.endViewing() }
        .onChange(of: panelVisible) { visible in
            if visible { store.beginViewing() } else { store.endViewing() }
        }
        // 新一期日报到达或归档更新导致当前日期切换时，清掉上一期的分类筛选与展开状态，避免旧分类在新一期里滤出空卡片。
        .onChange(of: currentDate) { date in
            if let date { dayUI[date] = nil }
        }
        // 只在资讯页开着、面板可见时联网；每分钟叫一次，节流在 NewsStore 里。
        .task(id: panelVisible) {
            guard panelVisible, !RenderMode.offscreen else { return }
            while !Task.isCancelled {
                store.refreshVisible()
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    // MARK: - 热点

    @ViewBuilder
    private var hotPage: some View {
        let now = Date()
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(L("AI 热点榜"))
                    .font(.system(size: Theme.fontSize(15), weight: .bold))
                    .foregroundStyle(Theme.tPrimary)
                Text(L("过去 48 小时讨论最多"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                hotStatus
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 9)

            if store.hot.isEmpty {
                if store.hotFailed || store.isRateLimited {
                    failureCard(L("暂时连不上 AIHOT，热点榜拿不到")) { store.retryHot() }
                } else {
                    VStack(spacing: 8) {
                        SkeletonBlock(height: 210, radius: 18)
                        HStack(spacing: 8) { SkeletonBlock(height: 146, radius: 16); SkeletonBlock(height: 146, radius: 16) }
                        SkeletonBlock(height: 300, radius: Theme.cardRadius)
                    }
                }
            } else {
                hero(store.hot[0], now: now).staggerIn(0)
                if store.hot.count >= 3 {
                    duo(now: now).padding(.top, 8).staggerIn(1)
                }
                if store.hot.count > 3 {
                    HStack(alignment: .firstTextBaseline) {
                        Text(L("继续看 No.04–%@", String(format: "%02d", store.hot.count)))
                            .font(.system(size: Theme.fontSize(10.5), weight: .semibold))
                            .foregroundStyle(Theme.tSecondary)
                        Spacer()
                        Text(L("讨论账号"))
                            .font(.system(size: Theme.fontSize(9.5)))
                            .foregroundStyle(Theme.tTertiary)
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 16)
                    .padding(.bottom, 7)
                    restList(now: now).staggerIn(2)
                }
                // 底部说明压成一行（2026-12-01）：长解释收进 ⓘ，点开才显示，不再挤成两行。
                footer(L("按讨论热度排名 · 数据来自"), url: URL(string: "https://aihot.news/hot")!,
                       info: L("排名看来源数和讨论热度；热度条 = 讨论账号数和第 1 名相比（同一个号只算 1 个）"),
                       infoOpen: $hotInfoOpen)
            }
        }
    }

    @ViewBuilder
    private var hotStatus: some View {
        if store.isRateLimited {
            statusBadge(icon: "hourglass", text: L("AIHOT 限流中，稍后自动恢复"))
        } else if store.hotFailed, let at = store.hotFetchedAt, !store.hot.isEmpty {
            statusBadge(icon: "wifi.slash", text: L("离线 · %@ 的内容", NewsText.clock(at)))
        } else if let at = store.hotFetchedAt {
            Text(L("%@ 更新", NewsText.clock(at)))
                .font(.system(size: Theme.fontSize(9.5)).monospacedDigit())
                .foregroundStyle(Theme.tTertiary)
        }
    }

    private func statusBadge(icon: String, text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: Theme.fontSize(8.5)))
            Text(text).font(.system(size: Theme.fontSize(9.5), weight: .medium)).lineLimit(1)
        }
        .foregroundStyle(Color.orange)
    }

    private func ratio(_ topic: HotTopic) -> Double {
        let top = max(store.hot.map(\.participantCount).max() ?? 1, 1)
        return min(Double(topic.participantCount) / Double(top), 1)
    }

    private func hero(_ topic: HotTopic, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                rankLabel(1, size: 10)
                if store.newIDs.contains(topic.id) { NewsNewTag() }
                Spacer()
                expandHint(open: heroOpen, closed: L("展开"))
            }
            Text(topic.title)
                .font(.system(size: Theme.fontSize(18), weight: .bold))
                .foregroundStyle(Theme.tPrimary)
                .lineSpacing(1)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 7)
            digest(topic, open: heroOpen, closedLines: 3)
                .padding(.top, 7)
            DisclosureReveal(open: heroOpen) {
                VStack(alignment: .leading, spacing: 0) {
                    sourceFooter(L("来源：%@", topic.sourceSummary()), links: topic.links, preferStory: true)
                }
                .padding(.top, 10)
            }
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "flame.fill")
                    .font(.system(size: Theme.fontSize(13)))
                    .foregroundStyle(NewsTone.hot)
                Text("\(topic.participantCount)")
                    .font(Font.num(Theme.fontSize(26), .bold))
                    .tracking(-0.8)
                    .foregroundStyle(Theme.tPrimary)
                Text(L("个账号在讨论"))
                    .font(.system(size: Theme.fontSize(10.5)))
                    .foregroundStyle(Theme.tSecondary)
                Spacer(minLength: 6)
                Text(L("%@ 个来源 · %@", topic.sourceCount, NewsText.ago(topic.latestAt, now: now)))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .lineLimit(1)
            }
            .padding(.top, 11)
            NewsHeatBar(ratio: ratio(topic), height: 6).padding(.top, 8)
        }
        .padding(.horizontal, 14)
        .padding(.top, 13)
        .padding(.bottom, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(glow(NewsTone.hot, radius: Theme.featureCardRadius))
        .glassCard(radius: Theme.featureCardRadius)
        .newsTapCard(radius: Theme.featureCardRadius) {
            Disclosure.toggle($heroOpen)
        }
    }

    private func duo(now: Date) -> some View {
        let pair = Array(store.hot[1...2])
        return VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                ForEach(pair) { topic in duoCard(topic) }
            }
            .fixedSize(horizontal: false, vertical: true)
            DisclosureReveal(open: duoOpen != nil) {
                if let rank = duoOpen, let topic = store.hot.first(where: { $0.rank == rank }) {
                    duoDetail(topic, now: now).padding(.top, 8)
                }
            }
        }
    }

    private func duoCard(_ topic: HotTopic) -> some View {
        let selected = duoOpen == topic.rank
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                rankLabel(topic.rank, size: 9)
                if store.newIDs.contains(topic.id) { NewsNewTag() }
            }
            Text(topic.title)
                .font(.system(size: Theme.fontSize(13), weight: .semibold))
                .foregroundStyle(Theme.tPrimary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            Spacer(minLength: 10)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text("\(topic.participantCount)")
                    .font(Font.num(Theme.fontSize(18), .bold))
                    .foregroundStyle(Theme.tPrimary)
                Text(L("个账号在讨论"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .lineLimit(1)
            }
            NewsHeatBar(ratio: ratio(topic), height: 4).padding(.top, 7)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, minHeight: 146, maxHeight: .infinity, alignment: .topLeading)
        .glassCard(radius: Theme.cardRadius)
        .overlay {
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(NewsTone.hot.opacity(selected ? 0.9 : 0), lineWidth: 1.5)
        }
        .newsTapCard(radius: Theme.cardRadius) {
            let opening = duoOpen != topic.rank
            if opening { store.loadDigest(topic.storyPublicId) }
            withAnimation(Motion.disclose(opening: opening)) { duoOpen = opening ? topic.rank : nil }
        }
    }

    private func duoDetail(_ topic: HotTopic, now: Date) -> some View {
        let agoText = NewsText.ago(topic.latestAt, now: now)
        // 上方小卡已经高亮显示标题；仅当标题较长、大字号下小卡 3 行可能截断时才在详情顶部补全完整标题。
        let showFullTitle = topic.title.count > 26
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if showFullTitle {
                    Text(topic.title)
                        .font(.system(size: Theme.fontSize(12.5), weight: .semibold))
                        .foregroundStyle(Theme.tPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        rankLabel(topic.rank, size: 9)
                        if !agoText.isEmpty {
                            Text("· \(agoText)")
                                .font(.system(size: Theme.fontSize(9.5)))
                                .foregroundStyle(Theme.tTertiary)
                        }
                    }
                }
                Spacer(minLength: 4)
                Button {
                    withAnimation(Motion.disclose(opening: false)) { duoOpen = nil }
                } label: {
                    Text(L("收起")).font(.system(size: Theme.fontSize(10))).foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
            }
            digest(topic, open: true, closedLines: nil).padding(.top, 7)
            let sourceText = showFullTitle && !agoText.isEmpty
                ? L("来源：%@ · %@", topic.sourceSummary(), agoText)
                : L("来源：%@", topic.sourceSummary())
            sourceFooter(sourceText, links: topic.links, preferStory: true)
                .padding(.top, 10)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(radius: Theme.cardRadius)
    }

    private func restList(now: Date) -> some View {
        let rest = Array(store.hot.dropFirst(3))
        return VStack(spacing: 0) {
            ForEach(Array(rest.enumerated()), id: \.element.id) { index, topic in
                if index > 0 { rule }
                restRow(topic, now: now)
            }
        }
        .padding(.horizontal, 12)
        .glassCard()
    }

    private func restRow(_ topic: HotTopic, now: Date) -> some View {
        let open = openRows.contains(topic.id)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if !open { store.loadDigest(topic.storyPublicId) }
                Disclosure.toggle(topic.id, in: $openRows)
            } label: {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 9) {
                        Text(String(format: "%02d", topic.rank))
                            .font(.system(size: Theme.fontSize(10.5), weight: .semibold, design: .monospaced))
                            .foregroundStyle(Theme.tTertiary)
                            .frame(width: 20, alignment: .leading)
                        HStack(spacing: 5) {
                            if store.newIDs.contains(topic.id) { NewsNewTag() }
                            Text(topic.title)
                                .font(.system(size: Theme.fontSize(12.5), weight: open ? .semibold : .regular))
                                .foregroundStyle(Theme.tPrimary)
                                .lineLimit(open ? nil : 1)
                                .fixedSize(horizontal: false, vertical: open)
                        }
                        Spacer(minLength: 6)
                        Text("\(topic.participantCount)")
                            .font(Font.num(Theme.fontSize(13), .bold))
                            .foregroundStyle(Theme.tPrimary)
                    }
                    NewsHeatBar(ratio: ratio(topic), height: 4).padding(.leading, 29)
                }
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(DisclosureHeaderStyle(bleed: 6, inset: 2))
            DisclosureReveal(open: open) {
                VStack(alignment: .leading, spacing: 0) {
                    digest(topic, open: true, closedLines: nil)
                    sourceFooter(L("%@ · %@", topic.sourceSummary(), NewsText.ago(topic.latestAt, now: now)),
                                 links: topic.links, preferStory: true)
                        .padding(.top, 10)
                }
                .padding(.leading, 29)
                .padding(.bottom, 11)
            }
        }
    }

    /// 事件摘要：收起时第一句限几行柔和导读，展开原地补全并接圆点要点；还没拉到时是两行骨架；AIHOT 没写摘要时给一句提示。
    @ViewBuilder
    private func digest(_ topic: HotTopic, open: Bool, closedLines: Int?) -> some View {
        let id = topic.storyPublicId ?? ""
        if let paragraphs = store.digests[id], !paragraphs.isEmpty {
            NewsOutline(paragraphs: paragraphs,
                        leadOnly: !open, leadLines: open ? nil : closedLines,
                        limit: open ? Self.outlineLimit : nil,
                        showAll: open ? fullBinding(id) : nil)
        } else if store.digests[id] != nil || topic.storyPublicId == nil {
            digestNote(L("这件事还没有摘要，可以先看原文。"))
        } else if store.isRateLimited && !store.isLoading(story: id) {
            digestNote(L("AIHOT 限流中，摘要稍后自动补上。"))
        } else if store.failedDigests.contains(id) && !store.isLoading(story: id) {
            digestNote(L("摘要暂时拿不到，可以先看原文，稍后会自动再试。"))
        } else {
            VStack(alignment: .leading, spacing: 6) {
                SkeletonBlock(height: 10, radius: 4)
                SkeletonBlock(height: 10, radius: 4).padding(.trailing, 60)
            }
        }
    }

    static let outlineLimit = 3

    private func fullBinding(_ id: String) -> Binding<Bool> {
        Binding(get: { fullDigests.contains(id) },
                set: { if $0 { fullDigests.insert(id) } else { fullDigests.remove(id) } })
    }

    private func digestNote(_ text: String) -> some View {
        Text(text)
            .font(.system(size: Theme.fontSize(11)))
            .foregroundStyle(Theme.tTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - 日报

    private var currentDate: String? {
        if let selectedDate, store.dates.contains(selectedDate) { return selectedDate }
        return store.dates.first
    }

    @ViewBuilder
    private var dailyPage: some View {
        let now = Date()
        VStack(alignment: .leading, spacing: 0) {
            if selectedDate == nil, let hint = dailyHint(now: now) {
                HStack(spacing: 5) {
                    Image(systemName: "clock").font(.system(size: Theme.fontSize(9.5)))
                    Text(hint).font(.system(size: Theme.fontSize(10)))
                }
                .foregroundStyle(Theme.tSecondary)
                .padding(.horizontal, 4)
                .padding(.bottom, 8)
            }
            if let date = currentDate {
                masthead(date, now: now)
                // 翻天：旧一期和新一期原地交叉淡换，不位移、不浮起（`CrossfadeSwitch`）。每一天是一棵新的内容树，
                // 不让上一期的十几行、头条卡、筛选胶囊逐个变形成下一期（2026-12-04 Jason 反馈翻天很卡）。
                // 前一天、后一天（已经拉到的）先在后面搭好：点 ‹ › 时直接拿来淡换，不用现搭（2026-12-04 Jason 反馈翻天仍卡）。
                CrossfadeSwitch(key: date, prewarm: neighborDays(of: date).filter { store.dailies[$0] != nil }) { day in
                    dayBody(day, now: now)
                }
            } else if store.dailyFailed || store.isRateLimited {
                failureCard(L("暂时连不上 AIHOT，日报拿不到")) { store.retryDaily(nil) }
            } else {
                VStack(spacing: 8) {
                    SkeletonBlock(height: 40, radius: 10)
                    SkeletonBlock(height: 170, radius: 18)
                    SkeletonBlock(height: 260, radius: Theme.cardRadius)
                }
            }
            footer(L("每天北京时间 08:00 发布 · 数据来自"), url: URL(string: "https://aihot.news/daily")!)
        }
    }

    /// 某一期日报的界面状态（没存过就是初始状态）。
    private func ui(_ date: String) -> Binding<DailyUI> {
        Binding(get: { dayUI[date] ?? DailyUI() }, set: { dayUI[date] = $0 })
    }

    /// 前一天、后一天（`store.dates` 新的在前）。
    private func neighborDays(of date: String) -> [String] {
        guard let i = store.dates.firstIndex(of: date) else { return [] }
        return [i + 1, i - 1].filter { store.dates.indices.contains($0) }.map { store.dates[$0] }
    }

    @ViewBuilder
    private func dayBody(_ date: String, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let report = store.dailies[date] {
                dailyContent(report, ui: ui(date), isToday: date == NewsText.shanghaiDate(now))
            } else if store.failedDailies.contains(date) || store.isRateLimited {
                failureCard(L("这期日报暂时拿不到")) { store.retryDaily(date) }
            } else {
                VStack(spacing: 8) {
                    SkeletonBlock(height: 170, radius: 18)
                    SkeletonBlock(height: 260, radius: Theme.cardRadius)
                }
                // 真正显示出来才去拉这一期（资讯页、日报那一边都可能藏在后面，见 `onPageShown`）。
                .onPageShown { if !RenderMode.offscreen { store.loadDaily(date) } }
            }
        }
        // 看着这一期时顺手把前一天、后一天的数据拉好（已有的不重拉）：点 ‹ › 不用等网络，也不会先出骨架再换正文。
        .onPageShown {
            guard !RenderMode.offscreen else { return }
            let neighbors = neighborDays(of: date)
            store.pinnedDailies = Set([date] + neighbors)
            for day in neighbors { store.loadDaily(day, prefetch: true) }
        }
    }

    private func dailyHint(now: Date) -> String? {
        guard let latest = store.dates.first, latest != NewsText.shanghaiDate(now) else { return nil }
        return NewsText.beforeDailyPublish(now) ? L("今天的日报 08:00 发布，先看上一期") : L("今天的日报还没出，先看上一期")
    }

    private func masthead(_ date: String, now: Date) -> some View {
        let index = store.dates.firstIndex(of: date) ?? 0
        let parts = NewsText.dayParts(date)
        return HStack(alignment: .center, spacing: 10) {
            // 日期逐位原地淡换：12.04 → 12.03 只有变了的那一位在换，别的字纹丝不动，不位移（`SwapIn`）。
            let digits = Array(parts.map { String(format: "%02d.%02d", $0.month, $0.day) } ?? date)
            HStack(spacing: -0.6) {
                ForEach(Array(digits.enumerated()), id: \.offset) { _, ch in
                    SwapIn(value: ch) { Text(String($0)) }
                }
            }
            .font(Font.num(Theme.fontSize(26), .bold))
            .foregroundStyle(Theme.tPrimary)
            // 拆成逐位以后，旁白仍按整串日期读，不一个字一个字念。
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(digits))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    SwapIn(value: L("%@ · 日报", parts?.weekday ?? "")) { Text($0) }
                        .font(.system(size: Theme.fontSize(12), weight: .semibold))
                        .foregroundStyle(Theme.tPrimary)
                    SwapIn(value: NewsText.relativeDay(date, now: now) ?? "") { rel in
                        if !rel.isEmpty {
                            Text(rel)
                                .font(.system(size: Theme.fontSize(9), weight: .semibold))
                                .foregroundStyle(Theme.tSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Theme.controlFill))
                        }
                    }
                }
                Text(L("08:00 发布"))
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
            Spacer(minLength: 6)
            dayButton(0, "chevron.left", enabled: index + 1 < store.dates.count, tip: L("前一天")) {
                go(to: store.dates[index + 1], latest: false)
            }
            dayButton(1, "chevron.right", enabled: index > 0, tip: L("后一天")) {
                go(to: store.dates[index - 1], latest: index - 1 == 0)
            }
        }
        .padding(.leading, 4)
        .padding(.trailing, 2)
        .padding(.bottom, 10)
    }

    /// 翻天：这一轮只换数据（不做动画，新一期在后面排好版），提交完下一轮新旧两期原地交叉淡换（见 `CrossfadeSwitch`），
    /// 日期变了的那几位同时原地淡换（`SwapIn`）。只动透明度，不插值高度和玻璃卡尺寸，也不位移。
    private func go(to date: String, latest: Bool) {
        store.loadDaily(date)
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) {
            selectedDate = latest ? nil : date
            // 新的一期从头开始；旧的一期留着自己的状态淡出。
            dayUI[date] = nil
        }
        onScrollTop?()
    }

    /// ‹ › 圆钮。液态玻璃皮肤：液态玻璃小面，按下时圆钮里的镜片鼓一下、发光、闪一圈彩虹边（和底栏同一套动效，幅度 0.5）；
    /// 经典皮肤：灰底圆钮。
    private func dayButton(_ slot: Int, _ icon: String, enabled: Bool, tip: String, action: @escaping () -> Void) -> some View {
        Button {
            dayPressCount[slot] &+= 1
            action()
        } label: {
            LiquidFXTimeline(trigger: dayPressCount[slot], enabled: Theme.liquid) { fx in
                let pop = fx.scaled(0.5)
                Image(systemName: icon)
                    .font(.system(size: Theme.fontSize(10), weight: .semibold))
                    .foregroundStyle(Theme.tSecondary)
                    .frame(width: 26, height: 26)
                    .background {
                        if Theme.liquid {
                            LiquidControlSurface(shape: Circle())
                        } else {
                            Circle().fill(Theme.controlFill)
                        }
                    }
                    .overlay {
                        if Theme.liquid { LiquidSelectionLens(shape: Circle(), fx: pop, filled: false) }
                    }
                    .scaleEffect(x: pop.lensScale.width, y: pop.lensScale.height)
                    .contentShape(Circle())
            }
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.32)
        .tip(tip)
    }

    @ViewBuilder
    private func dailyContent(_ report: DailyReport, ui: Binding<DailyUI>, isToday: Bool) -> some View {
        let entries = report.entries
        if entries.isEmpty {
            // 当天没有大事：AIHOT 会写一句「今日安静，无大事发生」。
            VStack(spacing: 7) {
                Image(systemName: "sparkles")
                    .font(.system(size: Theme.fontSize(18)))
                    .foregroundStyle(Theme.tTertiary)
                Text(report.lead?.title ?? L("这一天没有大事"))
                    .font(.system(size: Theme.fontSize(13.5), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                if let p = report.lead?.leadParagraph {
                    Text(p)
                        .font(.system(size: Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.tTertiary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 26)
            .frame(maxWidth: .infinity)
            .glassCard(radius: Theme.featureCardRadius)
        } else {
            let matchedLead = report.matchedLeadEntry
            let activeFilter = ui.wrappedValue.filter.flatMap { current in
                report.categoryCounts.contains(where: { $0.category == current }) ? current : nil
            }
            if let lead = report.lead {
                leadCard(report, lead: lead, matched: matchedLead, isToday: isToday, open: ui.leadOpen).staggerIn(0)
            }
            if !report.isSingleLeadOnly {
                categoryOverview(report, isToday: isToday).padding(.top, 14)
                chips(report, activeFilter: activeFilter, ui: ui).padding(.top, 10).padding(.bottom, 8)
                // 筛选后列表原地淡换（行多了少了直接到位，不做排版动画）。
                CrossfadeSwitch(key: activeFilter) { shownFilter in
                    itemList(entries, activeFilter: shownFilter, openItems: ui.openItems,
                             leadItemID: matchedLead?.item.id, highlightIDs: report.highlightIDs)
                }
                .staggerIn(1)
            }
        }
    }

    private func leadCard(_ report: DailyReport, lead: DailyLead,
                          matched: (category: NewsCategory, item: DailyItem)?, isToday: Bool,
                          open leadOpenBinding: Binding<Bool>) -> some View {
        let leadOpen = leadOpenBinding.wrappedValue
        let paragraphs = (lead.leadParagraph ?? "").components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let outline = NewsText.outline(paragraphs)
        let resolvedLinks = report.resolvedLeadLinks
        let hasLinks = resolvedLinks != nil
        let isShortSingle = outline.points.isEmpty && outline.lead.count <= 85
        let alwaysExpanded = report.isSingleLeadOnly && isShortSingle
        let canExpand = !alwaysExpanded && (!outline.points.isEmpty || outline.lead.count > 58 || hasLinks)
        let showFull = alwaysExpanded || leadOpen

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(isToday ? L("今日头条") : L("头条"))
                    .font(.system(size: Theme.fontSize(9.5), weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(Theme.accent)
                if report.isSingleLeadOnly, let category = matched?.category {
                    Text("· \(category.title)")
                        .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                        .foregroundStyle(Theme.tTertiary)
                }
                Spacer(minLength: 6)
                if canExpand {
                    expandHint(open: leadOpen, closed: L("展开"))
                }
            }
            Text(lead.title)
                .font(.system(size: Theme.fontSize(16), weight: .bold))
                .foregroundStyle(Theme.tPrimary)
                .lineSpacing(1)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 5)
            if !paragraphs.isEmpty {
                NewsOutline(paragraphs: paragraphs,
                            leadOnly: !showFull,
                            leadLines: (!showFull && outline.lead.count > 58) ? 3 : nil)
                    .padding(.top, 7)
            }
            if let links = resolvedLinks, hasLinks {
                if alwaysExpanded {
                    let src = matched?.item.sourceName
                    sourceFooter((src?.isEmpty == false) ? src : nil, links: links)
                        .padding(.top, 10)
                } else {
                    DisclosureReveal(open: leadOpen) {
                        let src = matched?.item.sourceName
                        sourceFooter((src?.isEmpty == false) ? src : nil, links: links)
                            .padding(.top, 10)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 13)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(glow(Theme.accent, radius: Theme.featureCardRadius))
        .glassCard(radius: Theme.featureCardRadius)
        .newsTapCard(radius: Theme.featureCardRadius) {
            if canExpand { Disclosure.toggle(leadOpenBinding) }
        }
    }

    private func categoryOverview(_ report: DailyReport, isToday: Bool) -> some View {
        HStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(isToday ? L("今天共") : L("这期共"))
                    .font(.system(size: Theme.fontSize(10.5), weight: .semibold))
                    .foregroundStyle(Theme.tSecondary)
                Text("\(report.entries.count)")
                    .font(Font.num(Theme.fontSize(15), .bold))
                    .foregroundStyle(Theme.tPrimary)
                Text(L("条"))
                    .font(.system(size: Theme.fontSize(10.5), weight: .semibold))
                    .foregroundStyle(Theme.tSecondary)
            }
            .fixedSize()
            rule
        }
        .padding(.horizontal, 4)
    }

    private func chips(_ report: DailyReport, activeFilter: NewsCategory?, ui: Binding<DailyUI>) -> some View {
        let options = [FilterChipRow<NewsCategory?>.Option(id: nil, title: L("全部"))]
            + report.categoryCounts.map { entry in
                FilterChipRow<NewsCategory?>.Option(id: entry.category, title: entry.category.title,
                                                    dot: NewsTone.category(entry.category), count: entry.count)
            }
        return FilterChipRow(options: options, selection: activeFilter) { category in
            // 列表行多了少了直接到位，不做排版动画（`Motion` 页内切换规则）；列表自己原地淡换（`CrossfadeSwitch`）。
            var quiet = Transaction()
            quiet.disablesAnimations = true
            withTransaction(quiet) {
                ui.wrappedValue.filter = category
                ui.wrappedValue.openItems = []
            }
        }
    }

    private func itemList(_ entries: [(category: NewsCategory, item: DailyItem)],
                          activeFilter: NewsCategory?, openItems: Binding<Set<String>>,
                          leadItemID: String?, highlightIDs: Set<String>) -> some View {
        // 「全部」视图下去掉已在顶部头条大卡展示的那一条；切到具体单分类时保留并标「头条」微标，看单分类不漏内容。
        let shown = Array(entries.enumerated()).filter { entry in
            if let activeFilter { return entry.element.category == activeFilter }
            if let leadItemID, entry.element.item.id == leadItemID { return false }
            return true
        }
        return VStack(spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.element.offset) { position, pair in
                if position > 0 { rule }
                let item = pair.element.item
                let isLead = leadItemID != nil && item.id == leadItemID
                let isPick = !isLead && highlightIDs.contains(item.id)
                itemRow(pair.element.category, item,
                        key: "\(pair.offset)-\(item.id)", openItems: openItems,
                        isLead: isLead, isPick: isPick)
            }
        }
        .padding(.horizontal, 12)
        .glassCard()
    }

    private enum DailyRowTrailing { case chevron(open: Bool), externalLink, none }

    @ViewBuilder
    private func itemRow(_ category: NewsCategory, _ item: DailyItem,
                         key: String, openItems: Binding<Set<String>>, isLead: Bool, isPick: Bool) -> some View {
        // 无摘要条目（主要是「快讯」）：有外链则右侧外链箭头点一下直达原文；无外链则做静态行，不画假展开空壳。
        if !item.hasSummary, let url = item.directURL {
            Button {
                openURL(url)
            } label: {
                dailyRowHeader(category: category, item: item, open: false, isLead: isLead, isPick: isPick, trailing: .externalLink)
            }
            .buttonStyle(DisclosureHeaderStyle(bleed: 6, inset: 2))
        } else if !item.hasSummary {
            dailyRowHeader(category: category, item: item, open: false, isLead: isLead, isPick: isPick, trailing: .none)
        } else {
            let open = openItems.wrappedValue.contains(key)
            let hasLinks = item.links.originalURL != nil || item.links.aihotURL != nil
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    Disclosure.toggle(key, in: openItems)
                } label: {
                    dailyRowHeader(category: category, item: item, open: open, isLead: isLead, isPick: isPick, trailing: .chevron(open: open))
                }
                .buttonStyle(DisclosureHeaderStyle(bleed: 6, inset: 2))
                DisclosureReveal(open: open) {
                    VStack(alignment: .leading, spacing: 0) {
                        if let summary = item.summary {
                            NewsOutline(paragraphs: summary.components(separatedBy: "\n"))
                        }
                        if hasLinks {
                            sourceFooter(nil, links: item.links).padding(.top, 8)
                        }
                    }
                    .padding(.leading, 33)
                    .padding(.bottom, 11)
                }
            }
        }
    }

    private func dailyRowHeader(category: NewsCategory, item: DailyItem, open: Bool,
                                isLead: Bool, isPick: Bool, trailing: DailyRowTrailing) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Text(category.title)
                .font(.system(size: Theme.fontSize(9), weight: .bold))
                .foregroundStyle(NewsTone.category(category))
                .frame(width: 24, alignment: .leading)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.system(size: Theme.fontSize(12.5), weight: .medium))
                    .foregroundStyle(Theme.tPrimary)
                    .lineLimit(open ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                if isLead || isPick || !item.sourceName.isEmpty {
                    HStack(spacing: 5) {
                        if isLead { NewsBadgeTag(title: L("头条"), tint: Theme.accent, fill: Theme.accent.opacity(0.15)) }
                        if isPick { NewsBadgeTag(title: L("精选"), tint: NewsTone.pick, fill: NewsTone.pickFill) }
                        if !item.sourceName.isEmpty {
                            Text(item.sourceName)
                                .font(.system(size: Theme.fontSize(9.5)))
                                .foregroundStyle(Theme.tTertiary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            Spacer(minLength: 4)
            switch trailing {
            case .externalLink:
                Image(systemName: "arrow.up.right")
                    .font(.system(size: Theme.fontSize(9), weight: .medium))
                    .foregroundStyle(Theme.tTertiary)
                    .padding(.top, 3)
            case .chevron(let isOpen):
                DisclosureChevron(open: isOpen, size: 9).padding(.top, 3)
            case .none:
                EmptyView()
            }
        }
        .padding(.vertical, 9)
        .contentShape(Rectangle())
    }

    // MARK: - 小部件

    private var rule: some View {
        Rectangle().fill(Theme.separator).frame(height: 0.5)
    }

    private func rankLabel(_ rank: Int, size: CGFloat) -> some View {
        Text(String(format: "NO.%02d", rank))
            .font(.system(size: Theme.fontSize(size), weight: .bold, design: .monospaced))
            .tracking(1.6)
            .foregroundStyle(NewsTone.hot)
    }

    private func expandHint(open: Bool, closed: String) -> some View {
        HStack(spacing: 4) {
            Text(open ? L("收起") : closed)
            DisclosureChevron(open: open, size: 8.5, color: Theme.accent)
        }
        .font(.system(size: Theme.fontSize(10)))
        .foregroundStyle(Theme.accent)
    }

    /// 正文最底下一行：左边浅色来源，右下角两个小文字链接「原文 ↗ · AIHOT ↗」，不再用按钮底色。
    /// 来源太长时自己换到第二行，链接始终贴着最后一行的右下角；热点优先跳事件聚合页（`preferStory`）。
    private func sourceFooter(_ text: String?, links: NewsLinks, preferStory: Bool = false) -> some View {
        let aihotURL = preferStory ? links.preferredAIHotURL : links.aihotURL
        return HStack(alignment: .lastTextBaseline, spacing: 8) {
            if let text {
                Text(text)
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .lineSpacing(2)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if let url = links.originalURL { NewsTextLink(title: L("原文"), url: url) }
                if links.originalURL != nil && aihotURL != nil {
                    Text("·").font(.system(size: Theme.fontSize(9.5))).foregroundStyle(Theme.tTertiary)
                }
                if let url = aihotURL { NewsTextLink(title: "AIHOT", url: url) }
            }
            .fixedSize()
        }
    }

    private func glow(_ color: Color, radius: CGFloat) -> some View {
        RadialGradient(colors: [color.opacity(0.18), color.opacity(0)], center: .topLeading,
                       startRadius: 0, endRadius: 260)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    /// 页面底部的来源说明：始终一行（放不下就略缩小字号，不换行），文字、AIHOT 链接、ⓘ 按同一条基线对齐；
    /// 底部多留一点距离，最后一行不贴着标签栏。
    private func footer(_ text: String, url: URL, info: String? = nil,
                        infoOpen: Binding<Bool>? = nil) -> some View {
        VStack(spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(text)
                Link(destination: url) {
                    Text("AIHOT").underline().foregroundStyle(Theme.tSecondary)
                }
                .buttonStyle(.plain)
                if let info, let infoOpen {
                    Button {
                        withAnimation(Motion.disclose(opening: !infoOpen.wrappedValue)) { infoOpen.wrappedValue.toggle() }
                    } label: {
                        Text(Image(systemName: infoOpen.wrappedValue ? "info.circle.fill" : "info.circle"))
                            .foregroundStyle(Theme.tSecondary)
                            .padding(.leading, 2)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .iconTip(info)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            if let info, infoOpen?.wrappedValue == true {
                Text(info)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
            }
        }
        .font(.system(size: Theme.fontSize(9)))
        .foregroundStyle(Theme.tTertiary)
        .frame(maxWidth: .infinity)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    private func failureCard(_ title: String, retry: @escaping () -> Void) -> some View {
        VStack(spacing: 8) {
            Image(systemName: store.isRateLimited ? "hourglass" : "wifi.slash")
                .font(.system(size: Theme.fontSize(18)))
                .foregroundStyle(Theme.tTertiary)
            Text(title)
                .font(.system(size: Theme.fontSize(12.5), weight: .semibold))
                .foregroundStyle(Theme.tPrimary)
            Text(store.isRateLimited ? L("AIHOT 限制了访问次数，过一会儿会自动恢复") : L("检查一下网络，或稍后再试"))
                .font(.system(size: Theme.fontSize(10)))
                .foregroundStyle(Theme.tTertiary)
            if !store.isRateLimited {
                SettingsActionButton(icon: "arrow.clockwise", title: L("重试"), action: retry)
                    .padding(.top, 2)
            }
        }
        .padding(.vertical, 26)
        .frame(maxWidth: .infinity)
        .glassCard(radius: Theme.featureCardRadius)
    }
}

/// 正文的「导读段 + 分条」排版（2026-12-01 细节优化版，热点和日报共用）：
/// 第一句用柔和的次文字色常规导读（去掉竖线与粗白样式，和上方标题拉开主次层级，兼容日报单句摘要）；
/// 其余按句拆成带圆点的短条目；导读与分条中的数字与金额统一加亮。`limit` 给了就默认只显示前几条，其余收进「展开全文」。
private struct NewsOutline: View {
    var paragraphs: [String]
    var leadOnly = false
    var leadLines: Int?
    var limit: Int?
    var showAll: Binding<Bool>?

    var body: some View {
        let outline = NewsText.outline(paragraphs)
        let expanded = limit == nil || showAll?.wrappedValue == true
        let points = expanded ? outline.points : Array(outline.points.prefix(limit ?? 0))
        VStack(alignment: .leading, spacing: 0) {
            Text(Self.highlighted(outline.lead))
                .font(.system(size: Theme.fontSize(11)))
                .foregroundStyle(Theme.tSecondary)
                .lineSpacing(3.5)
                .lineLimit(leadLines)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !leadOnly && !points.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(points.enumerated()), id: \.offset) { _, point in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("•")
                                .font(.system(size: Theme.fontSize(11)))
                                .foregroundStyle(Theme.tTertiary)
                            Text(Self.highlighted(point))
                                .font(.system(size: Theme.fontSize(11)))
                                .foregroundStyle(Theme.tSecondary)
                                .lineSpacing(3.5)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(.top, 8)
                .padding(.leading, 1)
            }
            if !leadOnly, let limit, let showAll, outline.points.count > limit {
                Button {
                    withAnimation(Motion.disclose(opening: !showAll.wrappedValue)) { showAll.wrappedValue.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text(showAll.wrappedValue ? L("收起全文") : L("展开全文 · 还有 %@ 条", outline.points.count - limit))
                        DisclosureChevron(open: showAll.wrappedValue, size: 8, color: Theme.accent)
                    }
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.accent)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 8)
                .padding(.leading, 13)
            }
        }
    }

    /// 带单位的数字与金额换成主文字色 + 半粗，其余保持正文样式。
    static func highlighted(_ text: String) -> AttributedString {
        var result = AttributedString()
        var cursor = text.startIndex
        for range in NewsText.numberRanges(in: text) {
            result += AttributedString(String(text[cursor..<range.lowerBound]))
            var number = AttributedString(String(text[range]))
            number.foregroundColor = Theme.tPrimary
            number.font = .system(size: Theme.fontSize(11), weight: .semibold)
            result += number
            cursor = range.upperBound
        }
        result += AttributedString(String(text[cursor...]))
        return result
    }
}

private struct NewsBadgeTag: View {
    var title: String
    var tint: Color
    var fill: Color

    var body: some View {
        Text(title)
            .font(.system(size: Theme.fontSize(8.5), weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4.5, style: .continuous).fill(fill))
    }
}

/// 热度条：长度 = 讨论账号数和第 1 名相比。
private struct NewsHeatBar: View {
    var ratio: Double
    var height: CGFloat

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.trackFill)
                Capsule()
                    .fill(LinearGradient(colors: [NewsTone.hotSoft, NewsTone.hot], startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(height, geo.size.width * ratio))
            }
        }
        .frame(height: height)
    }
}

private struct NewsNewTag: View {
    var body: some View {
        Text(L("新"))
            .font(.system(size: Theme.fontSize(8.5), weight: .bold))
            .foregroundStyle(NewsTone.hot)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(NewsTone.hot.opacity(0.16)))
            .tip(L("上次打开资讯页之后新进榜"))
    }
}

/// 来源行右下角的小文字链接：「原文 ↗」「AIHOT ↗」，悬停变亮。
private struct NewsTextLink: View {
    var title: String
    var url: URL
    @State private var hover = false

    var body: some View {
        Link(destination: url) {
            Text(title + " ↗")
                .font(.system(size: Theme.fontSize(9.5), weight: .medium))
                .foregroundStyle(hover ? Theme.tPrimary : Theme.tSecondary)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(Motion.hover, value: hover)
    }
}

/// 整张卡片可点（2026-12-01 用户要求：大卡在范围内随便点一下就展开，不必去点右上角）。
/// 卡里的链接按钮自己接点击，不会把卡片收起来。
private struct NewsTapCard: ViewModifier {
    var radius: CGFloat
    var action: () -> Void
    @State private var hover = false

    func body(content: Content) -> some View {
        content
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Theme.tPrimary.opacity(hover ? 0.03 : 0))
                    .allowsHitTesting(false)
                    .animation(Motion.hover, value: hover)
            }
            .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .onTapGesture(perform: action)
            .onHover { hover = $0 }
    }
}

private extension View {
    func newsTapCard(radius: CGFloat, action: @escaping () -> Void) -> some View {
        modifier(NewsTapCard(radius: radius, action: action))
    }
}
