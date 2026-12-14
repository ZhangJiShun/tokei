import SwiftUI
import AppKit

// 标题栏铃铛（提醒中心，2026-12-06 效果图 v2 确认）：平时灰色，有要处理的事带数字角标；
// 点开是画在面板里面的叠层（和「快捷」「四家一览」同一种做法），两页：待处理、订阅到期日总表。
// 现在只接了订阅到期一种来源；以后别的提醒接进来，往「待处理」里加一类即可，入口不变。

struct ReminderAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// 标题栏里的铃铛按钮。
struct ReminderBellButton: View {
    var usage: Usage?
    @Binding var open: Bool
    @ObservedObject private var store = SubscriptionReminderStore.shared

    var body: some View {
        let count = store.due(usage).count
        ToolbarIconButton(icon: count > 0 ? "bell.badge" : "bell", active: open,
                          color: count > 0 ? Theme.tPrimary : nil) {
            withAnimation(open ? Motion.popoverClose : Motion.popoverOpen) { open.toggle() }
        }
        .overlay(alignment: .topTrailing) {
            if count > 0 {
                Text("\(count)")
                    .font(.system(size: Theme.fontSize(8.5), weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 3.5)
                    .frame(minWidth: 13, minHeight: 13)
                    .background(Capsule().fill(Theme.warnOrange))
                    .offset(x: 2, y: -1)
                    .allowsHitTesting(false)
            }
        }
        .anchorPreference(key: ReminderAnchorKey.self, value: .bounds) { $0 }
        .iconTip(count > 0 ? L("提醒 · %@ 项待处理", "\(count)") : L("提醒"))
    }
}

/// 叠层：定位在铃铛下面，点弹层外任意处收起。
struct ReminderLayer: ViewModifier {
    @Binding var open: Bool
    var usage: Usage?
    var panelVisible: Bool
    /// 「看账号」：切到账号页并滚到那张卡（参数是工具键）。
    var onJump: (String) -> Void
    /// Claude 的日期改在账号管理里，改完要让面板重读一次。
    var onDataChanged: () -> Void
    @State private var tab: ReminderPopover.Tab = ReminderLayer.shotTab

    /// 截图用：`TOKEI_REMINDER_SHOT=todo|all` 让弹层一开始就展开在那一页（只在离屏截图里生效）。
    private static var shotValue: String? {
        RenderMode.offscreen ? ProcessInfo.processInfo.environment["TOKEI_REMINDER_SHOT"] : nil
    }
    private static var shotTab: ReminderPopover.Tab { shotValue == "all" ? .all : .todo }

    @State private var mount = PopoverMount()

    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(ReminderAnchorKey.self) { anchor in
                GeometryReader { proxy in
                    if let anchor {
                        let r = proxy[anchor]
                        let width = ReminderPopover.width
                        let left = min(max(10, r.maxX - width + 4), proxy.size.width - width - 10)
                        ZStack(alignment: .topLeading) {
                            if open {
                                Color.clear
                                    .contentShape(Rectangle())
                                    .onTapGesture { close() }
                            }
                            if mount.mounted || open {
                            ReminderPopover(usage: usage, tab: $tab, onJump: { tool in
                                close()
                                onJump(tool)
                            }, onDataChanged: onDataChanged)
                            .scaleEffect(open ? 1 : 0.55, anchor: UnitPoint(x: (r.midX - left) / width, y: 0))
                            .opacity(open ? 1 : 0)
                            .allowsHitTesting(open)
                            .modifier(AnimationCompletionObserver(value: open ? 1 : 0, target: 0) { [token = mount.token(for: open)] in
                                if mount.shouldFinish(token, open: open) { mount.finish(token, open: open) }
                            })
                            .animation(open ? Motion.popoverOpen : Motion.popoverClose, value: open)
                            .transition(.scale(scale: 0.55, anchor: UnitPoint(x: (r.midX - left) / width, y: 0)).combined(with: .opacity))
                            .offset(x: left, y: r.maxY + 4)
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
            .onChange(of: open) { isOpen in if isOpen, Self.shotValue == nil { tab = .todo } }
            .onAppear { if Self.shotValue != nil { open = true } }
    }

    private func close() { withAnimation(Motion.popoverClose) { open = false } }
}

struct ReminderPopover: View {
    enum Tab: Hashable { case todo, all }
    static let width: CGFloat = 316
    var usage: Usage?
    @Binding var tab: Tab
    var onJump: (String) -> Void
    var onDataChanged: () -> Void
    @ObservedObject private var store = SubscriptionReminderStore.shared

    var body: some View {
        let now = Int(Date().timeIntervalSince1970)
        let entries = store.entries(usage)
        let due = SubscriptionReminderPolicy.due(entries, acknowledged: store.state.acknowledged, now: now)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(L("提醒"))
                    .font(.system(size: Theme.fontSize(12.5), weight: .bold))
                    .foregroundStyle(Theme.tPrimary)
                Spacer(minLength: 0)
                ChoiceSegmented(options: [(id: Tab.todo, label: due.isEmpty ? L("待处理") : L("待处理 %@", "\(due.count)")),
                                          (id: Tab.all, label: L("订阅到期日"))],
                                selection: $tab)
                    .frame(width: max(168, Theme.fontSize(168)))
            }
            .padding(.leading, 4)
            if tab == .todo {
                todoPage(due, entries: entries, now: now)
            } else {
                allPage(entries, now: now)
            }
        }
        .padding(8)
        .frame(width: Self.width)
        .brightnessGlass(cornerRadius: Theme.popoverCornerRadius)
    }

    // MARK: 待处理

    @ViewBuilder
    private func todoPage(_ due: [SubscriptionEntry], entries: [SubscriptionEntry], now: Int) -> some View {
        if due.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: Theme.fontSize(20)))
                    .foregroundStyle(Theme.okGreen)
                Text(L("暂无需要处理的事"))
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.tSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        } else {
            ForEach(due) { e in dueRow(e, now: now) }
        }
        let unfilled = entries.filter { $0.until == nil }.count
        if unfilled > 0 {
            HStack(spacing: 4) {
                Text(L("还有 %@ 个账号没填到期日，", "\(unfilled)"))
                    .foregroundStyle(Theme.tTertiary)
                Button(L("去填写")) { withAnimation(Motion.page) { tab = .all } }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
            }
            .font(.system(size: Theme.fontSize(10)))
            .padding(.horizontal, 4)
        }
    }

    private func dueRow(_ e: SubscriptionEntry, now: Int) -> some View {
        let expired = e.state(now: now) == .expired
        let color = expired ? Theme.warnRed : Theme.warnOrange
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: "calendar")
                .font(.system(size: Theme.fontSize(12), weight: .medium))
                .foregroundStyle(color)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(color.opacity(0.16)))
            VStack(alignment: .leading, spacing: 3) {
                Text(SubscriptionReminderText.title(e, now: now))
                    .font(.system(size: Theme.fontSize(12), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                Text(SubscriptionReminderText.detail(e))
                    .font(.system(size: Theme.fontSize(10.5)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    ReminderActionButton(title: renewTitle(e)) {
                        if store.markRenewed(e) { onDataChanged() }
                    }
                    ReminderActionButton(title: L("看账号")) { onJump(e.tool) }
                }
                .padding(.top, 3)
            }
            Spacer(minLength: 0)
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: Theme.subCardRadius, style: .continuous)
            .fill(Color(light: Color.black.opacity(0.045), dark: Color.white.opacity(0.07))))
    }

    private func renewTitle(_ e: SubscriptionEntry) -> String {
        guard e.source == .manual else { return L("已续费") }
        return e.cycle == .year ? L("已续费，顺延一年") : L("已续费，顺延一个月")
    }

    // MARK: 订阅到期日总表

    @ViewBuilder
    private func allPage(_ entries: [SubscriptionEntry], now: Int) -> some View {
        if entries.isEmpty {
            Text(L("还没识别到账号"))
                .font(.system(size: Theme.fontSize(11)))
                .foregroundStyle(Theme.tSecondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
        } else {
            let rows = VStack(spacing: 0) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, e in
                    if index > 0 { Rectangle().fill(Theme.separator).frame(height: 0.5) }
                    allRow(e, now: now)
                }
            }
            // 账号多时表在弹层里自己滚，不超出面板。
            if entries.count > 7 {
                ScrollView(.vertical, showsIndicators: false) { rows }.frame(height: 320)
            } else {
                rows
            }
        }
        Text(L("新登录的账号会自动出现在这张表里。能读到官方到期日的自动填好；读不到的在这里或卡片上手填一次。"))
            .font(.system(size: Theme.fontSize(9.5)))
            .foregroundStyle(Theme.tTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
    }

    private func allRow(_ e: SubscriptionEntry, now: Int) -> some View {
        HStack(spacing: 8) {
            Circle().fill(Self.toolColor(e.tool)).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(e.toolName)
                    .font(.system(size: Theme.fontSize(11.5), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                let who = [e.account, e.plan].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                if !who.isEmpty {
                    Text(who)
                        .font(.system(size: Theme.fontSize(9.5)))
                        .foregroundStyle(Theme.tSecondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 1) {
                if let until = e.until, let state = e.state(now: now) {
                    Text(Self.stateText(state))
                        .font(.num(Theme.fontSize(11), .semibold))
                        .foregroundStyle(Self.stateColor(state))
                    Text(SubscriptionReminderText.day(until) + " · " + (e.source == .manual ? L("手填") : L("自动读取")))
                        .font(.num(Theme.fontSize(9)))
                        .foregroundStyle(Theme.tTertiary)
                } else {
                    Text(L("未填写"))
                        .font(.system(size: Theme.fontSize(11)))
                        .foregroundStyle(Theme.tTertiary)
                }
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            let actionFont = Font.system(size: Theme.fontSize(10.5), weight: .semibold)
            if e.isManualEditable, canEdit(e) {
                Button(e.until == nil ? L("填写") : L("修改")) { edit(e) }
                    .buttonStyle(.plain)
                    .font(actionFont)
                    .foregroundStyle(Theme.accent)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                Text(L("修改"))
                    .font(actionFont)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .hidden()
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 7)
    }

    /// 桌面版单账号没拆分时没有组织号，改不了。
    private func canEdit(_ e: SubscriptionEntry) -> Bool {
        e.tool != SubscriptionCatalog.claudeTool || SubscriptionCatalog.claudeOrg(e) != nil
    }

    private func edit(_ e: SubscriptionEntry) {
        if let org = SubscriptionCatalog.claudeOrg(e),
           let account = usage?.claude.accounts?.first(where: { $0.org.lowercased() == org }) {
            ClaudeAccountProfileEditor.present(for: account) { onDataChanged() }
        } else {
            SubscriptionDateEditor.present(for: e)
        }
    }

    private static func stateText(_ state: CodexSubscriptionState) -> String {
        switch state {
        case .active(let days), .expiringSoon(let days): return L("%@ 天", "\(days)")
        case .expired: return L("已过期")
        case .tokenOutdated: return L("待更新")
        }
    }

    private static func stateColor(_ state: CodexSubscriptionState) -> Color {
        switch state {
        case .active: return Theme.tPrimary
        case .expiringSoon: return Theme.warnOrange
        case .expired: return Theme.warnRed
        case .tokenOutdated: return Theme.tSecondary
        }
    }

    static func toolColor(_ tool: String) -> Color {
        switch tool {
        case "claude": return Theme.claude
        case "codex": return Theme.codex
        case "antigravity": return Theme.gemini
        case "grok-bot": return Theme.grokBot
        case "grok": return Theme.grok
        default: return Theme.tSecondary
        }
    }
}

/// 弹层里的小按钮：淡灰底，悬停加深。
private struct ReminderActionButton: View {
    var title: String
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: Theme.fontSize(10.5), weight: .semibold))
                .foregroundStyle(Theme.tPrimary)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hover ? Theme.controlFillStrong : Theme.controlFill))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}
