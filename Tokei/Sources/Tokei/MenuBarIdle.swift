import AppKit
import SwiftUI

// 菜单栏「空闲」时的样子：和「正在用」是同一套图标环，只是环和图标是灰的（静音），
// 额度告急（≤30%）时仍然变橙 / 红。画什么由 `MenuBarIdlePlan` 决定（纯数据，见 MenuBarQuota.swift），
// 这里只负责把它画出来。

enum MenuBarIdle {
    private static let valueFont = MenuBarDynamic.valueFont
    private static let tagFont = NSFont.systemFont(ofSize: 9, weight: .medium)

    static func presentation(plan: MenuBarIdlePlan) -> MenuBarPresentation {
        switch plan.content {
        case .mark(let text):
            let dot = dotColor(plan.dot)
            let image = MenuBarDynamic.brandMark(dot: dot)
            let title = NSMutableAttributedString()
            if let text {
                title.append(NSAttributedString(string: text, attributes: [.font: valueFont]
                    .merging(MenuBarInk.attributes(alpha: 0.6), uniquingKeysWith: { $1 })))
            }
            return MenuBarPresentation(segments: [.init(image: image, title: title)],
                                       signature: "mark|" + String(describing: plan), layout: "mark",
                                       monochrome: dot == nil)
        case .rings(let rings):
            let segments = rings.enumerated().map { index, ring -> MenuBarPresentation.Segment in
                let image = MenuBarDynamic.ringImage(
                    tool: ring.source.tool, remaining: ring.remaining, stale: ring.stale, extraTools: 0,
                    keepAwake: plan.awake && index == rings.count - 1, muted: true)
                let title = NSMutableAttributedString()
                if let tag = ring.tag {
                    title.append(NSAttributedString(string: tag + " ", attributes: [.font: tagFont]
                        .merging(MenuBarInk.attributes(alpha: 0.5), uniquingKeysWith: { $1 })))
                }
                let text = ring.remaining == nil ? ring.value : ring.value + "%"
                // 过期读数、已重置（没有读数）的数字变淡；空闲时数字比在用时淡一档。
                title.append(NSAttributedString(string: text, attributes: [.font: valueFont]
                    .merging(MenuBarInk.attributes(alpha: ring.remaining == nil || ring.stale ? 0.55 : 0.6),
                             uniquingKeysWith: { $1 })))
                let bar = MenuBarPresentation.Bar(fraction: ring.remaining.map { $0 / 100 }, alpha: ring.stale ? 0.35 : 0.75)
                return .init(image: image, title: title, bar: bar)
            }
            return MenuBarPresentation(segments: segments,
                                       signature: "idle|" + String(describing: plan), layout: "idle\(rings.count)",
                                       monochrome: !plan.awake)
        }
    }

    /// 空闲时的迷你面板：菜单栏上显示了哪些额度来源，就按工具讲哪几个（同一工具的窗口并成一组）。
    /// 第一组标题行写「空闲」，后面的组不重复写。没有环（只有标）时返回 nil，悬停卡退回文字版。
    static func panel(plan: MenuBarIdlePlan, usage: Usage?, now: Date,
                      keepAwake: Bool) -> MiniPanelContent? {
        guard let usage, case .rings(let rings) = plan.content else { return nil }
        var tools: [ActivityTool] = []
        var shown: [String: String] = [:]
        for ring in rings {
            let tool = ring.source.tool
            if !tools.contains(tool) { tools.append(tool) }
            if shown[tool.id] == nil { shown[tool.id] = ring.source.windowID }
        }
        var groups: [MiniPanelContent.Group] = []
        var labeled: [(label: String, window: MiniPanelBuilder.Window)] = []
        for tool in tools {
            guard let built = QuotaDialBuilder.windows(forToolID: tool.usageID, usage: usage) else { continue }
            let status: MiniPanelContent.Status = groups.isEmpty ? .idle : .none
            var group = MenuBarDynamic.accountGroup(tool: tool, usage: usage, shownID: shown[tool.id],
                                                    status: status, now: now)
                ?? MenuBarDynamic.panelGroup(tool: tool, status: status,
                                             windows: built.windows.map(MenuBarDynamic.panelWindow),
                                             shownID: shown[tool.id], updated: built.updated, now: now)
            if group.rows.isEmpty { group.status = status }
            groups.append(group)
            for row in group.rows {
                guard let w = built.windows.first(where: { $0.id == row.id }) else { continue }
                labeled.append((tools.count > 1 ? "\(tool.shortName) \(row.verdictTitle)" : row.verdictTitle,
                                MenuBarDynamic.panelWindow(w)))
            }
        }
        guard !groups.isEmpty else { return nil }
        return MiniPanelContent(
            groups: groups, verdict: MiniPanelBuilder.verdict(labeled, now: now),
            footnotes: keepAwake ? [.init(text: L("保持唤醒已开启"))] : [])
    }

    private static func dotColor(_ dot: MenuBarIdlePlan.Dot) -> NSColor? {
        switch dot {
        case .none: return nil
        case .awake: return .systemGreen
        }
    }
}

/// 设置页里的预览：用示例数字（98 · 85）把「空闲时显示」画出来，和菜单栏上是同一套环。
struct MenuBarIdlePreview: View {
    var density: MenuBarDensity
    var sources: [MenuBarQuotaSource]

    private var plan: MenuBarIdlePlan {
        let samples = ["98", "85"]
        let metrics = sources.prefix(samples.count).enumerated().map { index, source in
            MenuBarMetric(kind: .quota(source), value: samples[index], remaining: Double(samples[index]))
        }
        return .make(metrics: metrics, density: density, keepAwake: false, hasUsage: true)
    }

    var body: some View {
        HStack(spacing: 6) {
            switch plan.content {
            case .mark:
                Image(systemName: "timer").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.tPrimary)
            case .rings(let rings):
                ForEach(Array(rings.enumerated()), id: \.offset) { _, ring in
                    HStack(spacing: 4) {
                        Image(nsImage: MenuBarDynamic.ringImage(
                            tool: ring.source.tool, remaining: ring.remaining, stale: ring.stale, extraTools: 0,
                            keepAwake: false, muted: true))
                        if let tag = ring.tag {
                            Text(tag).font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.tSecondary)
                        }
                        Text(ring.remaining == nil ? ring.value : ring.value + "%")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Theme.tSecondary)
                    }
                    .padding(.bottom, 4)
                    .overlay(alignment: .bottom) {
                        // 额度细条：图标 + 数字下方，长度 = 剩余（和菜单栏上一样）。
                        Capsule().fill(Theme.tSecondary.opacity(0.25)).frame(height: 2)
                            .overlay(alignment: .leading) {
                                GeometryReader { proxy in
                                    Capsule().fill(Theme.tSecondary)
                                        .frame(width: proxy.size.width * CGFloat((ring.remaining ?? 0) / 100), height: 2)
                                }
                            }
                    }
                }
            }
        }
        .frame(height: 22)
        .accessibilityLabel(L("菜单栏预览"))
    }
}
