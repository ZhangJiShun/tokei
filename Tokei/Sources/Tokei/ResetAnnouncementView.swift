import SwiftUI

// AIHOT「额外重置」在面板里的四处（外观 2026-12-01 效果图 v4，出现时机 v5「有事才出现」）：
// 1. 标题栏胶囊 `ResetTitleCapsule`：只在 临近 / 进行中 / 新预告（没看过）/ 截止临近（没看过）/ 刚重置（没看过）时出现，
//    四家里只说最急的一条；淡底胶囊（2026-12-02 v6）：工具图标套一圈工具色细环，已重置文字绿色，重置中细环轻轻呼吸；
//    放不下时逐级变短（图标 + 完整文字 → 图标 + 短文字 → 只剩图标），绝不撑宽标题栏；
// 2. 点胶囊弹出四家一览 `ResetOverviewPopover`（每行用工具图标），收起时把看过的记下；点一行跳到那家工具卡的重置区；
// 3. 工具行角标 `ResetRowBadge`：只在 临近 / 进行中 / 刚重置 时出现，宽度不够先缩成只有图标；
// 4. 工具卡里的重置区块 `ResetAnnouncementView`：所有工具、所有状态同一副骨架（通用卡片 2026-12-01），
//    文案统一由 `ResetDisplay` 算出；平时折叠成一行，临近 / 进行中 / 刚重置 / 拉不到数据时自动展开。

extension ResetSource {
    /// 颜色统一从工具注册表取：新增来源不用在这里逐个加 case。
    var tint: Color { Theme.toolColor(for: toolID) }
    /// 工具图标：和工具卡、轮盘用同一套（Grok Bot 不在活动工具登记表里，用它的单色图形按工具色上色）。
    var iconMark: AccountToolMark {
        if let tool = ActivityTool.all.first(where: { $0.id == toolID || $0.usageIDs.contains(toolID) }) {
            return .tool(tool)
        }
        return .mask(toolID == "grok-bot" ? "grokbot" : toolID, tint)
    }
    /// 工具卡里重置区的滚动定位 id（四家一览点一行时滚过去）。
    var scrollID: String { "reset-\(slug)" }
}

extension ResetFeed.Highlight {
    var isLanded: Bool { if case .landed = self { return true } else { return false } }
    var isActive: Bool { if case .active = self { return true } else { return false } }
    /// 胶囊最窄一级之前的短文字：「2h后」「16:00前」「重置中」「已重置」「新预告」。
    func tinyLabel(at now: Date) -> String {
        switch self {
        case .imminent(_, let start): return Self.compact(start.timeIntervalSince(now)) + "后"
        case .deadlineSoon(_, let end): return Self.clock(end) + "前"
        case .announced: return L("新预告")
        case .active, .landed: return shortLabel(at: now)
        }
    }
    /// 细环、角标都用工具色；数据过期 / 拉取失败时一律灰。
    /// 「已重置」不再整条染绿（2026-12-02 Jason 选 v11 方案 A：中性字 + 小绿勾）。
    func tint(_ source: ResetSource, stale: Bool) -> Color {
        stale ? Theme.tTertiary : source.tint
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

    /// 胶囊本体：工具图标（套工具色细环）+ 短文字；label 为 nil 时只剩图标。
    /// 淡底：半透明灰底 + 发丝边，深浅色都不叠白玻璃（2026-12-02 Jason：白底和面板不协调）。
    private func capsuleBody(_ source: ResetSource, ring: Color, label: String?,
                             stale: Bool, landed: Bool, breathing: Bool, failed: Bool) -> some View {
        HStack(spacing: 5) {
            ResetCapsuleIcon(mark: source.iconMark, ring: ring, stale: stale, breathing: breathing, done: landed)
            if let label {
                Text(label)
                    .font(.num(Theme.fontSize(11), .semibold))
                    .foregroundStyle(stale ? Theme.tSecondary : Theme.tPrimary)
            }
            if failed {
                Circle().fill(Color.orange).frame(width: 5, height: 5)
            }
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.leading, 3).padding(.trailing, label == nil && !failed ? 3 : 10)
        .frame(height: 24)
        .background(
            Capsule().fill(Theme.controlFill)
                .overlay(Capsule().strokeBorder(Theme.separator, lineWidth: 0.5))
        )
        .contentShape(Capsule())
    }

    private func capsule(_ source: ResetSource, _ highlight: ResetFeed.Highlight, now: Date) -> some View {
        let monitor = board.monitor(source)
        let stale = monitor.isStale(at: now)
        let landed = highlight.isLanded
        let ring = highlight.tint(source, stale: stale)
        let breathing = highlight.isActive && !stale && live
        let failed = monitor.lastFetchFailed
        return Button {
            withAnimation(open ? Motion.popoverClose : Motion.popoverOpen) { open.toggle() }
        } label: {
            // 标题栏空位随页面和字号变化：放不下时先换短文字，再只留图标，绝不把整条标题栏撑宽
            //（2026-12-01 曾用 fixedSize 撑出面板，统计页 Logo 和刷新按钮被裁掉）。
            ViewThatFits(in: .horizontal) {
                capsuleBody(source, ring: ring, label: highlight.shortLabel(at: now),
                            stale: stale, landed: landed, breathing: breathing, failed: failed)
                capsuleBody(source, ring: ring, label: highlight.tinyLabel(at: now),
                            stale: stale, landed: landed, breathing: breathing, failed: failed)
                capsuleBody(source, ring: ring, label: nil,
                            stale: stale, landed: landed, breathing: breathing, failed: failed)
            }
        }
        .buttonStyle(.plain)
        .iconTip(source.panelName + " · " + highlight.shortLabel(at: now))
    }
}

/// 胶囊里的工具图标：外面一圈工具色细环（已重置为绿），重置中时细环轻轻呼吸；数据过期时图标去色变淡。
private struct ResetCapsuleIcon: View {
    var mark: AccountToolMark
    var ring: Color
    var stale: Bool
    var breathing: Bool
    /// 已重置：图标右下角一个小绿勾，是整条胶囊里唯一的绿色。
    var done = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var wide = false

    var body: some View {
        // 图标放大到 14pt、底下垫一层不透明圆片：11pt 叠在半透明底上会发虚（2026-12-02）。
        AccountToolIcon(mark: mark, size: 14)
            .saturation(stale ? 0 : 1)
            .opacity(stale ? 0.55 : 1)
            .frame(width: 18, height: 18)
            .background(Circle().fill(Theme.bubbleFill))
            .overlay(Circle().strokeBorder(ring, lineWidth: 1.5))
            .background(
                Circle().stroke(ring.opacity(0.3), lineWidth: 3)
                    .frame(width: 18, height: 18)
                    .opacity(animating && wide ? 1 : 0)
            )
            .overlay(alignment: .bottomTrailing) {
                if done && !stale { ResetDoneCheck(size: 9).offset(x: 3, y: 3) }
            }
            .onAppear { start(animating: animating) }
            .onChange(of: animating) { start(animating: $0) }
    }

    private var animating: Bool { breathing && !reduceMotion && !RenderMode.offscreen }

    private func start(animating: Bool) {
        guard animating else { wide = false; return }
        withAnimation(Motion.resetPulse) { wide = true }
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

    @State private var mount = PopoverMount()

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
                            if mount.mounted || open {
                            ResetOverviewPopover(sources: sources, live: open && panelVisible) { source in
                                close()
                                onSelect(source)
                            }
                            .scaleEffect(open ? 1 : 0.55, anchor: UnitPoint(x: (r.midX - left) / width, y: 0))
                            .opacity(open ? 1 : 0)
                            .allowsHitTesting(open)
                            .modifier(AnimationCompletionObserver(value: open ? 1 : 0, target: 0) { [token = mount.token(for: open)] in
                                if mount.shouldFinish(token, open: open) { mount.finish(token, open: open) }
                            })
                            .animation(open ? Motion.popoverOpen : Motion.popoverClose, value: open)
                            .transition(.scale(scale: 0.55, anchor: UnitPoint(x: (r.midX - left) / width, y: 0)).combined(with: .opacity))
                            .offset(x: left, y: r.maxY + 6)
                            }
                        }
                        .animation(open ? Motion.popoverOpen : Motion.popoverClose, value: open)
                        .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                    }
                }
            }
            .onChange(of: open) { value in mount.change(value) }
            .onAppear { if open { mount.change(true) } }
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
            }
            .padding(10)
            .frame(width: Self.width)
            .brightnessGlass(cornerRadius: Theme.popoverCornerRadius)
        }
    }

    private func row(_ source: ResetSource, now: Date) -> some View {
        let monitor = board.monitor(source)
        let stale = monitor.isStale(at: now)
        let highlight = monitor.highlight(at: now)
        let d = ResetDisplay.make(monitor, board: board, now: now)
        let (right, rightColor, sub) = summary(source, d: d, highlight: highlight, stale: stale)
        return Button { onSelect(source) } label: {
            HStack(alignment: .top, spacing: 9) {
                // 和标题栏胶囊、工具卡同一套工具图标（2026-12-02：不再用颜色点）。
                AccountToolIcon(mark: source.iconMark, size: 14)
                    .saturation(stale ? 0 : 1)
                    .opacity(stale ? 0.6 : 1)
                    .frame(width: 14, height: 16)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(source.panelName)
                            .font(.system(size: Theme.fontSize(11.5), weight: .semibold))
                            .foregroundStyle(Theme.tPrimary)
                        Spacer(minLength: 4)
                        HStack(spacing: 3) {
                            if d.kind == .landed && !stale { ResetDoneCheck(size: 10) }
                            Text(right)
                                .font(.num(Theme.fontSize(10.5), .medium))
                                .foregroundStyle(rightColor)
                                .lineLimit(1)
                        }
                    }
                    if let sub {
                        Text(sub)
                            .font(.num(Theme.fontSize(9)))
                            .foregroundStyle(Theme.tTertiary)
                            .lineLimit(1)
                    }
                    if let next = d.next {
                        // 刚重置时同一家的下一条预告：先说已重置，再说下一次（方案 A）。
                        HStack(spacing: 4) {
                            Text(L("下一次：%@", next.line))
                                .font(.num(Theme.fontSize(9)))
                                .foregroundStyle(Theme.tTertiary)
                                .lineLimit(1)
                            if next.isNew { ResetNewTag(tint: source.tint) }
                        }
                    }
                }
            }
            .padding(.horizontal, 4).padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(DisclosureHeaderStyle(bleed: 0, inset: 2))
    }

    /// 右侧文字和小字都来自 `ResetDisplay`，与工具卡里的状态胶囊同一份文案。
    private func summary(_ source: ResetSource, d: ResetDisplay, highlight: ResetFeed.Highlight?,
                         stale: Bool) -> (String, Color, String?) {
        let color: Color
        switch d.tone {
        case .muted: color = stale && d.kind != .idle ? Theme.tSecondary : Theme.tTertiary
        case .warn: color = Theme.tTertiary
        case .green: color = d.kind == .landed ? Theme.tPrimary : Theme.tSecondary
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
            if let highlight = board.badgeHighlight(source, at: now) {
                let stale = monitor.isStale(at: now)
                let color = highlight.tint(source, stale: stale)
                // 工具行本来就满：放不下时只留图标，Token 数字永远不让位（见 test_reset_layout）。
                ViewThatFits(in: .horizontal) {
                    pill(color: color, stale: stale, label: highlight.badgeLabel(at: now), landed: highlight.isLanded)
                    pill(color: color, stale: stale, label: nil, landed: highlight.isLanded)
                }
                // 菜单栏面板收不到系统 toolTip（macOS 26/27），缩成图标时靠项目自己的悬停提示说明。
                .iconTip(highlight.shortLabel(at: now))
            }
        }
    }

    private func pill(color: Color, stale: Bool, label: String?, landed: Bool) -> some View {
        // 已重置：灰底 + 普通字，只把图标换成小绿勾（方案 A）。
        let done = landed && !stale
        return HStack(spacing: 3) {
            if done {
                ResetDoneCheck(size: 10)
            } else {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: Theme.fontSize(8.5), weight: .semibold))
            }
            if let label {
                Text(label).font(.num(Theme.fontSize(9.5), landed ? .medium : .semibold))
            }
        }
        .lineLimit(1)
        .fixedSize()
        .foregroundStyle(done ? Theme.tPrimary : color)
        .padding(.leading, 5).padding(.trailing, label == nil ? 5 : 6).padding(.vertical, 2)
        .background(Capsule().fill(stale || done ? Theme.controlFill : color.opacity(0.16)))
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
                if let next = d.next { nextCard(next) }
                if let reason = d.reason { reasonView(reason) }
                // 页脚一行写完，放不下截尾，不换行（2026-12-02 Jason）。
                Text(d.footer)
                    .font(.num(Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
                    .lineLimit(1).truncationMode(.tail)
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
                if d.isNew { ResetNewTag(tint: tint) }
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
        // 灰 / 橙（无事、出错、过期）和已重置用中性底，有事用色调底。
        let neutral = d.tone == .muted || d.tone == .warn || d.kind == .landed
        let shape = RoundedRectangle(cornerRadius: Theme.subCardRadius, style: .continuous)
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
                    if d.kind == .landed && !d.stale { ResetDoneCheck(size: 15).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2 } }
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

    /// 卡片下面的说明：ⓘ + 两行（第一行原帖 / 依据，第二行结论），各一行写完，放不下截尾。
    private func reasonView(_ reason: ResetDisplay.Reason) -> some View {
        HStack(alignment: .top, spacing: 5) {
            Image(systemName: "info.circle")
                .font(.system(size: Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tTertiary)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(reason.quote)
                    .font(.system(size: Theme.fontSize(9.5)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(1).truncationMode(.tail)
                if let conclusion = reason.conclusion {
                    Text(conclusion)
                        .font(.system(size: Theme.fontSize(9)))
                        .foregroundStyle(Theme.tTertiary)
                        .lineLimit(1).truncationMode(.tail)
                }
            }
        }
        .help(reason.quote)
    }

    /// 刚重置时同一家的下一条预告：中性底的第二张小卡。
    private func nextCard(_ next: ResetDisplay.Next) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.subCardRadius, style: .continuous)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(next.title)
                    .font(.system(size: Theme.fontSize(11), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                    .lineLimit(1)
                if next.isNew { ResetNewTag(tint: tint) }
                Spacer(minLength: 4)
                if let url = next.sourceURL {
                    Link(L("原帖 ↗"), destination: url)
                        .font(.system(size: Theme.fontSize(9.5))).foregroundStyle(tint)
                }
            }
            Text(next.line).font(.num(Theme.fontSize(10))).foregroundStyle(Theme.tSecondary).lineLimit(1)
            if let detail = next.detail {
                Text(detail).font(.num(Theme.fontSize(9))).foregroundStyle(Theme.tTertiary).lineLimit(1)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(Theme.controlFill.opacity(0.6)))
        .overlay(shape.strokeBorder(Theme.separator, lineWidth: 0.5))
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

/// 已重置的小绿勾：白勾绿圆，「已重置」在面板里唯一的绿色（2026-12-02 方案 A）。
struct ResetDoneCheck: View {
    var size: CGFloat

    var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .resizable()
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, Color.green)
            .frame(width: size, height: size)
            .background(Circle().fill(Theme.bubbleFill).padding(-1))
    }
}

/// 「新」小角标：没看过的预告。
struct ResetNewTag: View {
    var tint: Color

    var body: some View {
        Text(L("新"))
            .font(.system(size: Theme.fontSize(8.5), weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(tint))
    }
}

/// 状态胶囊：小圆点 + 短文字。有事用色调底，平时用控件灰底。
struct ResetStatusChip: View {
    var text: String
    var color: Color
    var calm: Bool
    var pulses: Bool
    @Environment(\.tokeiPanelVisible) private var panelVisible
    @State private var dim = false

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color)
                .frame(width: 6, height: 6)
                .background(Circle().fill(color.opacity(0.24)).frame(width: 10, height: 10))
                .opacity(activePulse && dim ? 0.45 : 1)
            Text(text)
                .font(.num(Theme.fontSize(10), calm ? .medium : .semibold))
                .foregroundStyle(calm ? Theme.tSecondary : color)
        }
        .lineLimit(1)
        .padding(.leading, 6).padding(.trailing, 7).padding(.vertical, 2)
        .background(Capsule().fill(calm ? Theme.controlFill : color.opacity(0.16)))
        .onAppear { startPulse(active: activePulse) }
        .onChange(of: activePulse) { startPulse(active: $0) }
    }

    private var activePulse: Bool { panelVisible && pulses }

    private func startPulse(active: Bool) {
        guard active else { dim = false; return }
        withAnimation(Motion.resetPulse) { dim = true }
    }
}

/// 「宣布 → 开始 → 确认」轨道：三节点两段，第二段（预计时段）比第一段略长。
struct ResetTrackView: View {
    var track: ResetDisplay.Track
    var color: Color
    var animates: Bool
    @Environment(\.tokeiPanelVisible) private var panelVisible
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
        .onAppear { start(active: activeFlow) }
        .onChange(of: activeFlow) { start(active: $0) }
    }

    private var activeFlow: Bool {
        panelVisible && animates && (track.flowing != nil || track.nodes.contains(.waiting))
    }

    private func start(active: Bool) {
        guard active else { phase = false; return }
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
                .opacity(panelVisible && animates && phase ? 0.35 : 1)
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
