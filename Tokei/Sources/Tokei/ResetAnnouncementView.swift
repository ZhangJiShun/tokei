import SwiftUI

// AIHOT「额外重置」在面板里的四处（外观 2026-12-01 效果图 v4，出现时机 v5「有事才出现」）：
// 1. 标题栏胶囊 `ResetTitleCapsule`：只在 临近 / 进行中 / 新预告（没看过）/ 刚重置（没看过）时出现，四家里只说最急的一条；
//    控件玻璃底，颜色只留在小圆点上；放不下时逐级变短，绝不撑宽标题栏；
// 2. 点胶囊弹出四家一览 `ResetOverviewPopover`，收起时把看过的记下；点一行跳到那家工具卡的重置区；
// 3. 工具行角标 `ResetRowBadge`：只在 临近 / 进行中 / 刚重置 时出现，宽度不够先缩成只有图标；
// 4. 工具卡里的紧凑块 `ResetAnnouncementView`：平时一行（点开看详情），临近 / 进行中 / 刚重置时自动展开。

extension ResetSource {
    var tint: Color {
        switch self {
        case .codex: return Theme.codex
        case .antigravity: return Theme.gemini
        case .claude: return Theme.claude
        case .grokBot: return Theme.grokBot
        }
    }
    /// 工具卡里重置区的滚动定位 id（四家一览点一行时滚过去）。
    var scrollID: String { "reset-\(slug)" }
}

extension ResetFeed.Highlight {
    var isLanded: Bool { if case .landed = self { return true } else { return false } }
    /// 刚重置用绿色（额度回来了），其余用工具色；数据过期 / 拉取失败时一律灰。
    func tint(_ source: ResetSource, stale: Bool) -> Color {
        stale ? Theme.tTertiary : (isLanded ? .green : source.tint)
    }
}

/// 不在离屏截图里、面板开着时才按分钟刷新倒计时；其余时候只画一帧。
private struct ResetClock<Content: View>: View {
    var live: Bool
    var period: TimeInterval = 60
    @ViewBuilder var content: (Date) -> Content

    var body: some View {
        if live && !RenderMode.offscreen {
            TimelineView(.periodic(from: .now, by: period)) { context in content(context.date) }
        } else {
            content(Date())
        }
    }
}

// MARK: - 标题栏胶囊

struct ResetTitleCapsule: View {
    var sources: [ResetSource]
    @Binding var open: Bool
    var live: Bool
    @ObservedObject private var board = ResetBoard.shared

    var body: some View {
        ResetClock(live: live) { now in
            if let top = board.top(among: sources, at: now) {
                capsule(top.source, top.highlight, now: now)
            }
        }
    }

    /// 标题栏上单独立着的小控件：液态玻璃皮肤用分层后的控件底（深色不叠白玻璃，见 test_liquid_dark_surfaces），其余皮肤用控件灰底。
    @ViewBuilder
    private var capsuleSurface: some View {
        if Theme.liquid {
            LiquidControlSurface(shape: Capsule(), lift: 0.5)
        } else {
            Capsule().fill(Theme.controlFill)
                .overlay(Capsule().strokeBorder(Theme.separator, lineWidth: 0.5))
        }
    }

    /// 胶囊本体：小圆点 + 工具名 + 短文字；name / label 为 nil 时省掉那一段（最窄时只剩圆点）。
    private func capsuleBody(dot: Color, name: String?, label: String?,
                             stale: Bool, landed: Bool, failed: Bool) -> some View {
        HStack(spacing: 5) {
            Circle().fill(dot)
                .frame(width: 6, height: 6)
                .background(Circle().fill(dot.opacity(0.24)).frame(width: 10, height: 10))
            if let name {
                Text(name)
                    .font(.system(size: Theme.fontSize(10), weight: .medium))
                    .foregroundStyle(stale ? Theme.tTertiary : Theme.tSecondary)
            }
            if let label {
                Text(label)
                    .font(.num(Theme.fontSize(10), stale || landed ? .medium : .semibold))
                    .foregroundStyle(stale || landed ? Theme.tSecondary : Theme.tPrimary)
            }
            if failed {
                Circle().fill(Color.orange).frame(width: 5, height: 5)
            }
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.leading, 8).padding(.trailing, label == nil ? 8 : 9)
        .frame(height: 22)
        .background(capsuleSurface)
        .contentShape(Capsule())
    }

    private func capsule(_ source: ResetSource, _ highlight: ResetFeed.Highlight, now: Date) -> some View {
        let monitor = board.monitor(source)
        let stale = monitor.isStale(at: now)
        let landed = highlight.isLanded
        let dotColor = highlight.tint(source, stale: stale)
        let label = highlight.shortLabel(at: now)
        return Button {
            withAnimation(open ? Motion.popoverClose : Motion.popoverOpen) { open.toggle() }
        } label: {
            // 标题栏空位随页面和字号变化：放不下时先省工具名，再只留时间，绝不把整条标题栏撑宽
            //（2026-12-01 曾用 fixedSize 撑出面板，统计页 Logo 和刷新按钮被裁掉）。
            ViewThatFits(in: .horizontal) {
                capsuleBody(dot: dotColor, name: source.panelName, label: label,
                            stale: stale, landed: landed, failed: monitor.lastFetchFailed)
                capsuleBody(dot: dotColor, name: nil, label: label,
                            stale: stale, landed: landed, failed: monitor.lastFetchFailed)
                capsuleBody(dot: dotColor, name: nil, label: nil,
                            stale: stale, landed: landed, failed: monitor.lastFetchFailed)
            }
        }
        .buttonStyle(.plain)
        .iconTip(L("额外重置 · 四家一览"))
    }
}

// MARK: - 四家一览（标题栏胶囊下面弹出）

struct ResetAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// 和「快捷」弹层同一种做法：画在面板窗口里面的叠层，点弹层外任意处收起。
struct ResetOverviewLayer: ViewModifier {
    @Binding var open: Bool
    var sources: [ResetSource]
    var panelVisible: Bool
    var onSelect: (ResetSource) -> Void

    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(ResetAnchorKey.self) { anchor in
                GeometryReader { proxy in
                    if let anchor {
                        let r = proxy[anchor]
                        let width = ResetOverviewPopover.width
                        let left = min(max(10, r.midX - width / 2), proxy.size.width - width - 10)
                        ZStack(alignment: .topLeading) {
                            if open {
                                Color.clear
                                    .contentShape(Rectangle())
                                    .onTapGesture { close() }
                            }
                            ResetOverviewPopover(sources: sources, live: open && panelVisible) { source in
                                close()
                                onSelect(source)
                            }
                            .scaleEffect(open ? 1 : 0.55, anchor: UnitPoint(x: (r.midX - left) / width, y: 0))
                            .opacity(open ? 1 : 0)
                            .allowsHitTesting(open)
                            .animation(open ? Motion.popoverOpen : Motion.popoverClose, value: open)
                            .offset(x: left, y: r.maxY + 6)
                        }
                        .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                    }
                }
            }
            .onChange(of: panelVisible) { visible in if !visible { open = false } }
            .onChange(of: sources) { next in if next.isEmpty { open = false } }
            // 收起四家一览就算看过：「新预告」「刚重置」的胶囊收起，等状态往下走一步才再出现。
            // 不在打开时记，否则胶囊当场消失，弹层就没了锚点。
            // 收起动画（0.16 秒）放完再记：当场记的话胶囊立刻消失，弹层的锚点在动画中途跳到标题栏中线。
            .onChange(of: open) { isOpen in
                guard !isOpen, !RenderMode.offscreen else { return }
                let closedAt = Date(), visible = sources
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                    ResetBoard.shared.markSeen(visible, at: closedAt)
                }
            }
            .onAppear {
                // 截图用：`TOKEI_RESET_SHOT=open` 让四家一览一开始就是展开的（只在离屏截图里生效）。
                if RenderMode.offscreen && ProcessInfo.processInfo.environment["TOKEI_RESET_SHOT"] == "open" { open = true }
            }
    }

    private func close() { withAnimation(Motion.popoverClose) { open = false } }
}

struct ResetOverviewPopover: View {
    static let width: CGFloat = 288
    var sources: [ResetSource]
    var live: Bool
    var onSelect: (ResetSource) -> Void
    @ObservedObject private var board = ResetBoard.shared

    var body: some View {
        ResetClock(live: live) { now in
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(L("额外重置"))
                        .font(.system(size: Theme.fontSize(12.5), weight: .bold))
                        .foregroundStyle(Theme.tPrimary)
                    Spacer(minLength: 4)
                    if let source = sources.first {
                        Link(destination: source.pageURL) {
                            Text("AIHOT ↗").font(.system(size: Theme.fontSize(10)))
                        }
                        .foregroundStyle(Theme.accent)
                    }
                }
                .padding(.horizontal, 4).padding(.bottom, 6)
                let failed = sources.filter { board.monitor($0).lastFetchFailed }
                if !failed.isEmpty {
                    // 只重试失败的那几家；被限流（429）的不给重试，等它自己恢复。
                    let retryable = failed.filter { !board.monitor($0).isRateLimited }
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(retryable.isEmpty ? L("AIHOT 访问次数已达上限，1 小时内自动恢复") : L("刷新失败，显示上次的记录"))
                            .foregroundStyle(.orange)
                        Spacer(minLength: 4)
                        if !retryable.isEmpty {
                            Button(L("重试")) {
                                for source in retryable { board.monitor(source).refresh(force: true) }
                            }
                            .buttonStyle(.plain).foregroundStyle(Theme.accent)
                            .disabled(retryable.contains { board.monitor($0).isRefreshing })
                        }
                    }
                    .font(.system(size: Theme.fontSize(10)))
                    .padding(.horizontal, 4).padding(.bottom, 6)
                }
                ForEach(sources, id: \.self) { source in
                    Rectangle().fill(Theme.separator).frame(height: 0.5)
                    row(source, now: now)
                }
                Rectangle().fill(Theme.separator).frame(height: 0.5)
                Text(L("AIHOT 整理 · 非官方 · 点一行看详情"))
                    .font(.system(size: Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
                    .padding(.horizontal, 4).padding(.top, 7)
            }
            .padding(10)
            .frame(width: Self.width)
            .brightnessGlass(cornerRadius: 18)
        }
    }

    private func row(_ source: ResetSource, now: Date) -> some View {
        let monitor = board.monitor(source)
        let stale = monitor.isStale(at: now)
        let highlight = monitor.highlight(at: now)
        let (right, rightColor, sub) = summary(source, monitor: monitor, highlight: highlight, stale: stale, now: now)
        return Button { onSelect(source) } label: {
            HStack(alignment: .top, spacing: 9) {
                Circle().fill(source.tint).frame(width: 8, height: 8)
                    .background(Circle().fill(source.tint.opacity(0.22)).frame(width: 13, height: 13))
                    .frame(width: 13, height: 16)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(source.panelName)
                            .font(.system(size: Theme.fontSize(11.5), weight: .semibold))
                            .foregroundStyle(Theme.tPrimary)
                        Spacer(minLength: 4)
                        Text(right)
                            .font(.num(Theme.fontSize(10.5), .medium))
                            .foregroundStyle(rightColor)
                            .lineLimit(1)
                    }
                    if let sub {
                        Text(sub)
                            .font(.num(Theme.fontSize(9)))
                            .foregroundStyle(Theme.tTertiary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 4).padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(DisclosureHeaderStyle(bleed: 0, inset: 2))
    }

    private func summary(_ source: ResetSource, monitor: ResetMonitor, highlight: ResetFeed.Highlight?,
                         stale: Bool, now: Date) -> (String, Color, String?) {
        guard let feed = monitor.snapshot?.feed else {
            return (monitor.lastFetchFailed ? L("暂不可用") : L("读取中…"), Theme.tTertiary, nil)
        }
        let tint = stale ? Theme.tSecondary : source.tint
        switch highlight {
        case .announced(let event, let start?)?, .imminent(let event, let start)?:
            return (L("%@ 后", Fmt.remaining(Int(start.timeIntervalSince1970), now: now)), tint,
                    ResetText.windowAndAudience(event, stale: stale))
        case .announced(let event, nil)?:
            return (L("已宣布 · 时间待定"), tint, ResetText.audience(event))
        case .active(let event)?:
            return (ResetText.activeTitle(event, now: now), tint, ResetText.windowAndAudience(event, stale: stale))
        case .landed(let event, let at)?:
            return (L("%@ 已%@", ResetText.dayTime(at, now: now), event.type == "reset_credit" ? L("发卡") : L("重置")),
                    stale ? Theme.tSecondary : .green, ResetText.audience(event).map { $0 + L(" · 已确认") })
        case nil:
            return (stale ? L("上次检查：暂无预告") : L("暂无预告"), Theme.tTertiary,
                    feed.lastLanded.map { L("最近 %@", ResetText.lastLandedShort($0)) })
        }
    }
}

// MARK: - 工具行角标

struct ResetRowBadge: View {
    var source: ResetSource
    var live: Bool
    @ObservedObject private var board = ResetBoard.shared

    var body: some View {
        ResetClock(live: live) { now in
            let monitor = board.monitor(source)
            if let highlight = monitor.highlight(at: now), highlight.showsBadge {
                let stale = monitor.isStale(at: now)
                let color = highlight.tint(source, stale: stale)
                // 工具行本来就满：放不下时只留图标，Token 数字永远不让位（见 test_reset_layout）。
                ViewThatFits(in: .horizontal) {
                    pill(color: color, stale: stale, label: highlight.shortLabel(at: now), landed: highlight.isLanded)
                    pill(color: color, stale: stale, label: nil, landed: highlight.isLanded)
                }
                // 菜单栏面板收不到系统 toolTip（macOS 26/27），缩成图标时靠项目自己的悬停提示说明。
                .iconTip(highlight.shortLabel(at: now))
            }
        }
    }

    private func pill(color: Color, stale: Bool, label: String?, landed: Bool) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: Theme.fontSize(8.5), weight: .semibold))
            if let label {
                Text(label).font(.num(Theme.fontSize(9.5), landed ? .medium : .semibold))
            }
        }
        .lineLimit(1)
        .fixedSize()
        .foregroundStyle(color)
        .padding(.leading, 5).padding(.trailing, label == nil ? 5 : 6).padding(.vertical, 2)
        .background(Capsule().fill(stale ? Theme.controlFill : color.opacity(0.16)))
    }
}

// MARK: - 工具卡里的紧凑块

struct ResetAnnouncementView: View {
    @ObservedObject var monitor: ResetMonitor
    var live = true
    @ObservedObject private var board = ResetBoard.shared
    @State private var expanded = false

    private var tint: Color { monitor.source.tint }

    var body: some View {
        ResetClock(live: live, period: 30) { now in content(now: now) }
            .id(monitor.source.scrollID)
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        let stale = monitor.isStale(at: now)
        let highlight = monitor.highlight(at: now)
        VStack(alignment: .leading, spacing: 6) {
            failureRow
            if let feed = monitor.snapshot?.feed, let highlight, highlight.showsBadge {
                // 临近 / 进行中 / 刚重置：自动展开，倒计时（或「已重置」）做主角。
                HStack {
                    title
                    Spacer(minLength: 4)
                    Link(destination: monitor.source.pageURL) {
                        Text("AIHOT ↗").font(.system(size: Theme.fontSize(10)))
                    }
                    .foregroundStyle(tint)
                }
                if case .landed(let event, _) = highlight {
                    eventCard(event, now: now, stale: stale)
                } else {
                    eventCard(highlight.event, now: now, stale: stale)
                    reason(highlight.event, now: now)
                }
                footer(feed)
            } else {
                // 平时：只占一行，点开看详情；点开也算看过这条新预告。
                Button {
                    withAnimation(Motion.disclose(opening: !expanded)) { expanded.toggle() }
                    if expanded && !RenderMode.offscreen { board.markSeen([monitor.source], at: now) }
                } label: {
                    HStack(spacing: 6) {
                        title
                        if case .announced? = highlight, let highlight, !board.hasSeen(monitor.source, highlight) {
                            Text(L("新"))
                                .font(.system(size: Theme.fontSize(8.5), weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4).padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(tint))
                        }
                        Spacer(minLength: 4)
                        collapsedSummary(highlight, stale: stale)
                        DisclosureChevron(open: expanded, size: 8.5)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if expanded, let feed = monitor.snapshot?.feed {
                    if case .announced(let event, _)? = highlight {
                        eventCard(event, now: now, stale: stale)
                        reason(event, now: now)
                    } else {
                        if let event = feed.lastLanded { lastLandedCard(event) }
                        Text(L("下一次尚未公布，不按固定周期猜。"))
                            .font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
                    }
                    footer(feed)
                }
            }
        }
        .font(.system(size: Theme.fontSize(10)))
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func reason(_ event: ResetFeed.Event, now: Date) -> some View {
        if let reason = event.window?.reason, !reason.isEmpty, event.phase(at: now) != .confirmed {
            Text(reason).font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
                .lineLimit(2).help(reason)
        }
    }

    private var title: some View {
        Label(L("额外重置"), systemImage: "clock.arrow.circlepath")
            .font(.system(size: Theme.fontSize(11), weight: .semibold))
            .foregroundStyle(Theme.tSecondary)
    }

    @ViewBuilder
    private func collapsedSummary(_ highlight: ResetFeed.Highlight?, stale: Bool) -> some View {
        Group {
            if monitor.snapshot == nil {
                Text(monitor.lastFetchFailed ? L("暂不可用") : L("读取中…")).foregroundStyle(Theme.tTertiary)
            } else if case .announced(_, let start?)? = highlight {
                Text(L("下次 %@ 左右", ResetText.time(start))).foregroundStyle(stale ? Theme.tTertiary : Theme.tSecondary)
            } else if case .announced? = highlight {
                Text(L("已宣布 · 时间待定")).foregroundStyle(stale ? Theme.tTertiary : Theme.tSecondary)
            } else if stale {
                // 来源本身过期（采集停了 / 状态异常）：不说肯定的「暂无预告」。
                Text(L("上次检查：暂无预告")).foregroundStyle(Theme.tSecondary)
            } else if let last = monitor.snapshot?.feed.lastLanded {
                Text(L("暂无预告 · 最近 %@", ResetText.lastLandedShort(last))).foregroundStyle(Theme.tTertiary)
            } else {
                Text(L("暂无预告")).foregroundStyle(Theme.tTertiary)
            }
        }
        .font(.num(Theme.fontSize(10)))
        .lineLimit(1)
    }

    @ViewBuilder
    private var failureRow: some View {
        if monitor.lastFetchFailed {
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(monitor.snapshot == nil ? L("重置动态暂不可用") : L("刷新失败，显示上次的记录"))
                    .foregroundStyle(.orange)
                Spacer(minLength: 4)
                if !monitor.isRateLimited {
                    Button(L("重试")) { monitor.refresh(force: true) }
                        .buttonStyle(.plain).foregroundStyle(tint)
                        .disabled(monitor.isRefreshing)
                }
            }
            if let failure = monitor.lastFailure {
                Text(ResetText.failure(failure)).font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
            }
        }
    }

    private func eventCard(_ event: ResetFeed.Event, now: Date, stale: Bool) -> some View {
        let (big, small) = ResetText.countdown(event, now: now)
        let accent: Color = event.isConfirmed ? .green : tint
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(ResetText.name(event))
                    .font(.system(size: Theme.fontSize(11), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                if let audience = ResetText.audience(event) {
                    Text("· " + audience).foregroundStyle(Theme.tSecondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if let url = event.sourceURL {
                    Link(L("原帖 ↗"), destination: url)
                        .font(.system(size: Theme.fontSize(9.5))).foregroundStyle(tint)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(big)
                    .font(.num(Theme.fontSize(20), .semibold))
                    .foregroundStyle(stale ? Theme.tSecondary : accent)
                Text(stale ? small + L(" · 上次记录") : small)
                    .font(.system(size: Theme.fontSize(10.5)))
                    .foregroundStyle(Theme.tSecondary)
            }
            .padding(.top, 2)
            if event.isConfirmed, let confirmation = ResetText.confirmation(event) {
                Text(confirmation).font(.num(Theme.fontSize(10))).foregroundStyle(Theme.tSecondary)
            } else if let window = ResetText.window(event) {
                Text(window).font(.num(Theme.fontSize(10))).foregroundStyle(Theme.tSecondary)
            }
            if event.type == "reset_credit" {
                Text(L("发卡后需自行使用，余额以 %@ 为准", monitor.source.productName))
                    .font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(stale ? Theme.controlFill.opacity(0.6) : accent.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(stale ? Theme.separator : accent.opacity(0.24), lineWidth: 0.5))
    }

    private func lastLandedCard(_ event: ResetFeed.Event) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(L("最近：%@", ResetText.name(event)))
                    .font(.system(size: Theme.fontSize(11), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                Spacer(minLength: 4)
                if let url = event.sourceURL {
                    Link(L("原帖 ↗"), destination: url)
                        .font(.system(size: Theme.fontSize(9.5))).foregroundStyle(tint)
                }
            }
            if let audience = ResetText.audience(event) {
                Text(audience).foregroundStyle(Theme.tSecondary).lineLimit(2)
            }
            if let confirmation = ResetText.confirmation(event) {
                Text(confirmation).font(.num(Theme.fontSize(9.5))).foregroundStyle(Theme.tTertiary)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.controlFill.opacity(0.5)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.separator, lineWidth: 0.5))
    }

    private func footer(_ feed: ResetFeed) -> some View {
        let checked = feed.monitor?.lastVerifiedAt ?? feed.checkedAt
        let parts = [checked.map { L("检查 %@", ResetText.time($0)) }, L("AIHOT 整理 · 非官方"),
                     Fmt.localTimeZoneCaption()].compactMap { $0 }
        return Text(parts.joined(separator: " · "))
            .font(.num(Theme.fontSize(9)))
            .foregroundStyle(Theme.tTertiary)
    }
}

// MARK: - 文案（卡片、一览共用）

enum ResetText {
    static func time(_ date: Date) -> String { Fmt.localTime(Int(date.timeIntervalSince1970)) }

    static func name(_ event: ResetFeed.Event) -> String {
        if event.type == "reset_credit" { return L("重置卡发放") }
        if let label = event.displayLabel, !label.isEmpty { return label }
        return event.type == "direct_reset" ? L("额度重置") : L("重置公告")
    }

    static func audience(_ event: ResetFeed.Event) -> String? {
        let text = event.presentation?.audienceZh ?? event.presentation?.scopeLabel
        return (text?.isEmpty ?? true) ? nil : text
    }

    /// 「预计 12-02 08:00 – 10:00」，同一天的结束时间只写时刻。
    static func window(_ event: ResetFeed.Event) -> String? {
        guard let window = event.window else { return nil }
        if let from = window.from {
            guard let through = window.through, through > from else { return L("预计 %@", time(from)) }
            let sameDay = Calendar.current.isDate(from, inSameDayAs: through)
            let end = sameDay ? clock(through) : time(through)
            return L("预计 %@ – %@", time(from), end)
        }
        if let through = window.through { return L("预计不晚于 %@", time(through)) }
        return nil
    }

    static func windowAndAudience(_ event: ResetFeed.Event, stale: Bool) -> String? {
        let parts = [stale ? L("上次记录") : nil, window(event), audience(event)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func clock(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    /// 「今天 14:19」「昨天 22:05」。
    static func dayTime(_ date: Date, now: Date) -> String {
        let day = Calendar.current.isDate(date, inSameDayAs: now) ? L("今天") : L("昨天")
        return day + " " + clock(date)
    }

    static func lastLandedShort(_ event: ResetFeed.Event) -> String {
        let action = event.type == "reset_credit" ? L("发重置卡") : L("重置")
        if let at = event.confirmedAt {
            let f = DateFormatter()
            f.dateFormat = "MM-dd"
            return f.string(from: at) + " " + action
        }
        if let day = event.occurredOn, day.count >= 10 { return String(day.suffix(5)) + " " + action }
        return action
    }

    static func confirmation(_ event: ResetFeed.Event) -> String? {
        if let confirmed = event.confirmedAt { return L("确认帖 %@ · 非精确到账时间", time(confirmed)) }
        if let day = event.occurredOn { return L("核实到账日期：%@（来源时区 UTC+8）", day) }
        if event.confirmationBasis == "receipt_review" { return L("来源已核实到账，具体日期未定") }
        if (event.presentation?.status ?? event.status) == "likely_completed" { return L("按预计时间应已生效，尚未确认") }
        return nil
    }

    static func activeTitle(_ event: ResetFeed.Event, now: Date) -> String {
        event.phase(at: now) == .overdue ? L("等待确认") : L("进行中")
    }

    /// 卡片里的主角大字 + 旁边的小字。
    static func countdown(_ event: ResetFeed.Event, now: Date) -> (String, String) {
        switch event.phase(at: now) {
        case .scheduled(let start):
            return (Fmt.remaining(Int(start.timeIntervalSince1970), now: now), L("后开始"))
        case .withinWindow: return (L("进行中"), L("处于预计时段，等待确认"))
        case .inProgress: return (L("进行中"), L("等待完成确认"))
        case .overdue: return (L("等待确认"), L("已过预计时间"))
        case .awaitingTime: return (L("时间待定"), L("已宣布，等公布具体时间"))
        case .confirmed: return (event.type == "reset_credit" ? L("已发卡") : L("已重置"), L("以账户显示为准"))
        case .likely: return (L("应已生效"), L("尚未确认"))
        case .unknown: return (L("待核实"), L("请查看原帖"))
        }
    }

    static func failure(_ failure: ResetMonitor.Failure) -> String {
        switch failure {
        case .network(let code): return L("网络请求失败（%@），将自动重试", code)
        case .http(429): return L("AIHOT 访问次数已达上限，1 小时内自动恢复")
        case .http(let status): return L("来源返回 HTTP %@，将自动重试", status)
        case .invalidResponse: return L("来源响应无效，将自动重试")
        case .invalidData: return L("公告数据格式异常，将自动重试")
        }
    }
}
