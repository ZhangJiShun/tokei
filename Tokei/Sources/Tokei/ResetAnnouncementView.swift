import SwiftUI

// AIHOT「额外重置」在面板里的四处（外观 2026-12-01 效果图 v4，出现时机 v5「有事才出现」）：
// 1. 标题栏胶囊 `ResetTitleCapsule`：只在 临近 / 进行中 / 新预告（没看过）/ 刚重置（没看过）时出现，四家里只说最急的一条；
//    控件玻璃底，颜色只留在小圆点上；放不下时逐级变短，绝不撑宽标题栏；
// 2. 点胶囊弹出四家一览 `ResetOverviewPopover`，收起时把看过的记下；点一行跳到那家工具卡的重置区；
// 3. 工具行角标 `ResetRowBadge`：只在 临近 / 进行中 / 刚重置 时出现，宽度不够先缩成只有图标；
// 4. 工具卡里的重置区块 `ResetAnnouncementView`：所有工具、所有状态同一副骨架（通用卡片 2026-12-01），
//    文案统一由 `ResetDisplay` 算出；平时折叠成一行，临近 / 进行中 / 刚重置 / 拉不到数据时自动展开。

extension ResetSource {
    /// 颜色统一从工具注册表取：新增来源不用在这里逐个加 case。
    var tint: Color { Theme.toolColor(for: toolID) }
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

    /// 右侧文字和小字都来自 `ResetDisplay`，与工具卡里的状态胶囊同一份文案。
    private func summary(_ source: ResetSource, monitor: ResetMonitor, highlight: ResetFeed.Highlight?,
                         stale: Bool, now: Date) -> (String, Color, String?) {
        let d = ResetDisplay.make(monitor, board: board, now: now)
        let color: Color
        switch d.tone {
        case .muted: color = stale && d.kind != .idle ? Theme.tSecondary : Theme.tTertiary
        case .warn: color = Theme.tTertiary
        case .green: color = .green
        case .tool: color = source.tint
        }
        return (d.chip, color, d.subline)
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

// MARK: - 工具卡里的重置区块（所有工具共用，所有状态同一副骨架）

/// 骨架固定为：标题行（图标 + 「额外重置」+ 可选「新」+ 状态胶囊 + 折叠箭头）→ 出错横幅 → 同一张卡
/// （名称 · 受众 · 原帖 / 主角大字 / 宣布→开始→确认轨道 / 时间说明）→ 推算依据 → 来源页脚。
/// 状态只改文字、轨道进度和颜色，不换布局；工具只决定颜色。文案全部来自 `ResetDisplay`。
struct ResetAnnouncementView: View {
    @ObservedObject var monitor: ResetMonitor
    var live = true
    @ObservedObject private var board = ResetBoard.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 用户手动展开 / 收起，只对当时那个状态有效；状态往下走一步就回到默认（临近、进行中、刚重置自动展开）。
    @State private var manual: (kind: ResetDisplay.Kind, open: Bool)?

    private var tint: Color { monitor.source.tint }
    private var animates: Bool { live && !RenderMode.offscreen && !reduceMotion }

    var body: some View {
        ResetClock(live: live, period: 30) { now in
            content(ResetDisplay.make(monitor, board: board, now: now), now: now)
        }
        .id(monitor.source.scrollID)
    }

    private func isOpen(_ d: ResetDisplay) -> Bool {
        if let manual, manual.kind == d.kind { return manual.open }
        return d.autoExpand
    }

    private func color(_ tone: ResetDisplay.Tone) -> Color {
        switch tone {
        case .tool: return tint
        case .green: return .green
        case .warn: return .orange
        case .muted: return Theme.tTertiary
        }
    }

    @ViewBuilder
    private func content(_ d: ResetDisplay, now: Date) -> some View {
        let open = isOpen(d)
        let c = color(d.tone)
        VStack(alignment: .leading, spacing: 6) {
            header(d, open: open, color: c, now: now)
            if let banner = d.banner { bannerView(banner) }
            if open {
                card(d, color: c)
                if let reason = d.reason {
                    Text(reason).font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
                        .lineLimit(2).help(reason)
                }
                Text(d.footer)
                    .font(.num(Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
            }
        }
        .font(.system(size: Theme.fontSize(10)))
        .fixedSize(horizontal: false, vertical: true)
    }

    // 标题行：点一下展开 / 收起；展开也算看过这条新预告。
    private func header(_ d: ResetDisplay, open: Bool, color: Color, now: Date) -> some View {
        Button {
            withAnimation(Motion.disclose(opening: !open)) { manual = (d.kind, !open) }
            if !open && !RenderMode.offscreen { board.markSeen([monitor.source], at: now) }
        } label: {
            HStack(spacing: 6) {
                Label(L("额外重置"), systemImage: "clock.arrow.circlepath")
                    .font(.system(size: Theme.fontSize(11), weight: .semibold))
                    .foregroundStyle(Theme.tSecondary)
                if d.isNew {
                    Text(L("新"))
                        .font(.system(size: Theme.fontSize(8.5), weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(tint))
                }
                Spacer(minLength: 4)
                ResetStatusChip(text: d.chip, color: color, calm: d.calmChip, pulses: d.pulses && animates)
                DisclosureChevron(open: open, size: 8.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func bannerView(_ banner: ResetDisplay.Banner) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(banner.text).foregroundStyle(.orange)
                Spacer(minLength: 4)
                if banner.retryable {
                    Button(L("重试")) { monitor.refresh(force: true) }
                        .buttonStyle(.plain).foregroundStyle(tint)
                        .disabled(monitor.isRefreshing)
                }
            }
            if let detail = banner.detail {
                Text(detail).font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
            }
        }
    }

    @ViewBuilder
    private func card(_ d: ResetDisplay, color: Color) -> some View {
        // 灰 / 橙（无事、出错、过期）用中性底，有事用色调底。
        let neutral = d.tone == .muted || d.tone == .warn
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 2) {
            if d.kind == .loading {
                skeleton
            } else {
                if d.title != nil || d.sourceURL != nil {
                    HStack(spacing: 4) {
                        if let title = d.title {
                            Text(title)
                                .font(.system(size: Theme.fontSize(11), weight: .semibold))
                                .foregroundStyle(Theme.tPrimary)
                        }
                        if let audience = d.audience {
                            Text("· " + audience).foregroundStyle(Theme.tSecondary).lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if let url = d.sourceURL {
                            Link(L("原帖 ↗"), destination: url)
                                .font(.system(size: Theme.fontSize(9.5))).foregroundStyle(tint)
                        }
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(d.big)
                        .font(.num(Theme.fontSize(20), .semibold))
                        .foregroundStyle(ink(d, color: color))
                        .lineLimit(1)
                    Text(d.small)
                        .font(.system(size: Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.tSecondary)
                        .lineLimit(1)
                }
                .padding(.top, 2)
                if let track = d.track {
                    ResetTrackView(track: track, color: color, animates: animates)
                        .padding(.top, 5)
                }
                if let meta = d.meta {
                    Text(meta).font(.num(Theme.fontSize(10))).foregroundStyle(Theme.tSecondary)
                        .padding(.top, 3)
                }
                if let note = d.note {
                    Text(note).font(.system(size: Theme.fontSize(9))).foregroundStyle(Theme.tTertiary)
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(neutral ? Theme.controlFill.opacity(0.6) : color.opacity(0.10)))
        .overlay(shape.strokeBorder(neutral ? Theme.separator : color.opacity(0.24), lineWidth: 0.5))
    }

    private func ink(_ d: ResetDisplay, color: Color) -> Color {
        switch d.ink {
        case .accent: return color
        case .primary: return Theme.tPrimary
        case .secondary: return Theme.tSecondary
        case .softGreen: return Color.green.opacity(0.75)
        }
    }

    /// 首次读取：卡片形状先占好，不让面板在数据到来时跳一下。
    private var skeleton: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach([0.46, 0.70, 0.90], id: \.self) { w in
                GeometryReader { g in
                    Capsule().fill(Theme.controlFill)
                        .frame(width: g.size.width * w, height: w == 0.70 ? 14 : 8)
                }
                .frame(height: w == 0.70 ? 14 : 8)
            }
        }
        .padding(.vertical, 2)
    }
}

/// 状态胶囊：小圆点 + 短文字。有事用色调底，平时用控件灰底。
struct ResetStatusChip: View {
    var text: String
    var color: Color
    var calm: Bool
    var pulses: Bool
    @State private var dim = false

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color)
                .frame(width: 6, height: 6)
                .background(Circle().fill(color.opacity(0.24)).frame(width: 10, height: 10))
                .opacity(pulses && dim ? 0.45 : 1)
            Text(text)
                .font(.num(Theme.fontSize(10), calm ? .medium : .semibold))
                .foregroundStyle(calm ? Theme.tSecondary : color)
        }
        .lineLimit(1)
        .padding(.leading, 6).padding(.trailing, 7).padding(.vertical, 2)
        .background(Capsule().fill(calm ? Theme.controlFill : color.opacity(0.16)))
        .onAppear { startPulse() }
        .onChange(of: pulses) { _ in startPulse() }
    }

    private func startPulse() {
        guard pulses else { dim = false; return }
        withAnimation(Motion.resetPulse) { dim = true }
    }
}

/// 「宣布 → 开始 → 确认」轨道：三节点两段，第二段（预计时段）比第一段略长。
struct ResetTrackView: View {
    var track: ResetDisplay.Track
    var color: Color
    var animates: Bool
    @State private var phase = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { g in
                let nodes: CGFloat = 8 * 3 + 6 * 2
                let room = max(0, g.size.width - nodes)
                HStack(spacing: 3) {
                    node(track.nodes[0])
                    segment(0, width: room / 2.3)
                    node(track.nodes[1])
                    segment(1, width: room * 1.3 / 2.3)
                    node(track.nodes[2])
                }
                .frame(height: 10)
            }
            .frame(height: 10)
            HStack(spacing: 4) {
                label(track.labels[0]).frame(maxWidth: .infinity, alignment: .leading)
                label(track.labels[1]).frame(maxWidth: .infinity, alignment: .center)
                label(track.labels[2]).frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .onAppear { start() }
        .onChange(of: animates) { _ in start() }
    }

    private func start() {
        guard animates, track.flowing != nil || track.nodes.contains(.waiting) else { phase = false; return }
        withAnimation(Motion.resetFlow) { phase = true }
    }

    private func label(_ l: ResetDisplay.Track.Label) -> some View {
        Text(l.text)
            .font(.num(Theme.fontSize(9)))
            .foregroundStyle(l.happened ? Theme.tSecondary : Theme.tTertiary)
            .lineLimit(1)
    }

    @ViewBuilder
    private func node(_ n: ResetDisplay.Track.Node) -> some View {
        switch n {
        case .on:
            Circle().fill(color).frame(width: 8, height: 8)
                .background(Circle().fill(color.opacity(0.22)).frame(width: 13, height: 13))
        case .off:
            Circle().strokeBorder(Theme.tTertiary, lineWidth: 1.5).frame(width: 8, height: 8)
        case .dashed:
            Circle().strokeBorder(color, style: StrokeStyle(lineWidth: 1.5, dash: [2, 2])).frame(width: 8, height: 8)
        case .waiting:
            // 已过预计时间、还没人确认：终点空心闪烁。
            Circle().strokeBorder(color, lineWidth: 1.5).frame(width: 8, height: 8)
                .opacity(animates && phase ? 0.35 : 1)
        }
    }

    @ViewBuilder
    private func segment(_ index: Int, width: CGFloat) -> some View {
        switch track.segments[index] {
        case .dashed:
            Path { p in p.move(to: CGPoint(x: 0, y: 1.5)); p.addLine(to: CGPoint(x: width, y: 1.5)) }
                .stroke(Theme.tTertiary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [2, 3]))
                .frame(width: width, height: 3)
        case .fill(let p):
            let filled = width * CGFloat(p)
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.trackFill)
                Capsule().fill(color).frame(width: filled)
                if track.flowing == index && animates && filled > 4 {
                    // 流光：一小段亮色沿已走过的部分循环移动。
                    LinearGradient(colors: [.clear, .white.opacity(0.55), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: max(12, filled * 0.35))
                        .offset(x: phase ? filled : -max(12, filled * 0.35))
                        .frame(width: filled, alignment: .leading)
                        .clipped()
                }
                if index == 1, let mark = track.nowMark {
                    RoundedRectangle(cornerRadius: 1).fill(Theme.tPrimary)
                        .frame(width: 2, height: 9)
                        .offset(x: max(0, width * CGFloat(mark) - 1))
                }
            }
            .frame(width: width, height: 3)
        }
    }
}
