import AppKit
import SwiftUI

// 菜单栏「空闲」时的样子：和「正在用」是同一套图标环，只是环和图标是灰的（静音），
// 额度告急（≤30%）时仍然变橙 / 红。画什么由 `MenuBarIdlePlan` 决定（纯数据，见 MenuBarQuota.swift），
// 这里只负责把它画出来。

enum MenuBarIdle {
    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
    private static let tagFont = NSFont.systemFont(ofSize: 9, weight: .medium)

    static func presentation(plan: MenuBarIdlePlan) -> MenuBarPresentation {
        switch plan.content {
        case .mark(let text):
            let image = MenuBarDynamic.brandMark(dot: dotColor(plan.dot))
            let title = NSMutableAttributedString()
            if let text {
                title.append(NSAttributedString(string: text, attributes: [
                    .font: valueFont, .foregroundColor: NSColor.labelColor.withAlphaComponent(0.7),
                ]))
            }
            return MenuBarPresentation(image: image, title: title,
                                       signature: "mark|" + String(describing: plan), layout: "mark")
        case .rings(let rings):
            let title = NSMutableAttributedString()
            for (index, ring) in rings.enumerated() {
                if index > 0 { title.append(NSAttributedString(string: "  ", attributes: [.font: valueFont])) }
                let image = MenuBarDynamic.ringImage(
                    tool: ring.source.tool, remaining: ring.remaining, stale: ring.stale, extraTools: 0,
                    keepAwake: plan.awake && index == rings.count - 1, muted: true, tint: ring.source.nsColor)
                appendArtwork(image, to: title)
                title.append(NSAttributedString(string: " ", attributes: [.font: valueFont]))
                if let tag = ring.tag {
                    title.append(NSAttributedString(string: tag + " ", attributes: [
                        .font: tagFont, .baselineOffset: 0.6, .foregroundColor: NSColor.secondaryLabelColor,
                    ]))
                }
                let text = ring.remaining == nil ? ring.value : ring.value + "%"
                title.append(NSAttributedString(string: text, attributes: [
                    .font: valueFont,
                    // 环是嵌在文字里的附件，位置按字体行高算；偏移 1 时数字比环高约 0.75pt，
                    // 偏移 0 时低约 1.25pt。0.6 是离屏样本里量出来最接近居中的值（只低 0.25pt）。
                    .baselineOffset: 0.6,
                    .foregroundColor: textColor(remaining: ring.remaining, stale: ring.stale),
                ]))
            }
            return MenuBarPresentation(image: nil, title: title,
                                       signature: "idle|" + String(describing: plan), layout: "idle\(rings.count)")
        }
    }

    /// 过期读数、已重置（没有读数）的数字变淡；新鲜读数告急时橙 / 红。
    static func textColor(remaining: Double?, stale: Bool) -> NSColor {
        guard let remaining, !stale else { return NSColor.labelColor.withAlphaComponent(0.4) }
        if remaining <= 15 { return .systemRed }
        if remaining <= 30 { return .systemOrange }
        return NSColor.labelColor.withAlphaComponent(0.7)
    }

    private static func dotColor(_ dot: MenuBarIdlePlan.Dot) -> NSColor? {
        switch dot {
        case .none: return nil
        case .awake: return .systemGreen
        case .warning: return .systemOrange
        case .critical: return .systemRed
        }
    }

    /// 把一张图嵌进文字里，垂直居中到字体上。
    private static func appendArtwork(_ image: NSImage, to title: NSMutableAttributedString) {
        let attachment = NSTextAttachment()
        attachment.image = image
        let baselineOffset = round((valueFont.ascender + valueFont.descender - image.size.height) / 2)
        attachment.bounds = NSRect(x: 0, y: baselineOffset, width: image.size.width, height: image.size.height)
        title.append(NSAttributedString(attachment: attachment))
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
                            keepAwake: false, muted: true, tint: ring.source.nsColor))
                        if let tag = ring.tag {
                            Text(tag).font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.tSecondary)
                        }
                        Text(ring.remaining == nil ? ring.value : ring.value + "%")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Theme.tSecondary)
                    }
                }
            }
        }
        .frame(height: 22)
        .accessibilityLabel(L("菜单栏预览"))
    }
}
