import SwiftUI
import AppKit

/// 单个工具的分享图（每张工具卡上的小相机）。整页的图见 `PageShareImage`。
/// 画法跟着面板走：浅 / 深色跟随当前外观，底是面板同款的皮肤与渐变，宽度和面板一致。
enum UsageShareImage {
    static let singleWidth: CGFloat = Theme.panelWidth
    /// 3 倍：贴进聊天、文档后常被放大显示，2 倍会发糊（2026-11-04 用户反馈）。
    static let renderScale: CGFloat = 3

    // MARK: - Single tool (per-card Copy)

    @MainActor
    static func render(
        line: UsageSummaryBuilder.Line,
        range: RangeKey,
        updated: String? = nil
    ) -> NSImage? {
        renderView(
            UsageShareToolView(
                range: range,
                line: line,
                updatedLine: UsageSummaryBuilder.formatUpdatedLine(updated)
            )
        )
    }

    @MainActor
    static func pngData(
        line: UsageSummaryBuilder.Line,
        range: RangeKey,
        updated: String? = nil
    ) -> Data? {
        png(from: render(line: line, range: range, updated: updated))
    }

    @MainActor
    @discardableResult
    static func copyToPasteboard(
        line: UsageSummaryBuilder.Line,
        range: RangeKey,
        updated: String? = nil
    ) -> Bool {
        writeToPasteboard(render(line: line, range: range, updated: updated))
    }

    // MARK: - Helpers

    @MainActor
    private static func renderView<V: View>(_ content: V) -> NSImage? {
        let dark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let renderer = ImageRenderer(content: content.environment(\.colorScheme, dark ? .dark : .light))
        renderer.scale = renderScale
        guard let cg = renderer.cgImage else { return nil }
        let size = NSSize(width: CGFloat(cg.width) / renderScale,
                          height: CGFloat(cg.height) / renderScale)
        return NSImage(cgImage: cg, size: size)
    }

    private static func png(from image: NSImage?) -> Data? {
        guard let image = image.flatMap(fullPixelImage),
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    @MainActor
    static func writeToPasteboard(_ image: NSImage?) -> Bool {
        guard let image = image.flatMap(fullPixelImage) else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        var ok = pb.writeObjects([image])
        if let data = png(from: image) {
            ok = pb.setData(data, forType: .png) || ok
        }
        return ok
    }

    /// 和 `writeToPasteboard` 放进剪贴板的东西一样（按像素尺寸标注的 TIFF + PNG），但编码放到后台线程：
    /// 整页图有几千像素高，TIFF + PNG 编码在主线程上要上百毫秒，点相机时界面会顿一下（2026-11-25 用户反馈）。
    /// 直接从 CGImage 编 PNG，不再先转 TIFF 再解出来编一遍。
    @MainActor
    static func writeToPasteboardAsync(_ image: NSImage?, completion: @escaping (Bool) -> Void) {
        guard let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return completion(false) }
        DispatchQueue.global(qos: .userInitiated).async {
            let rep = NSBitmapImageRep(cgImage: cg)
            rep.size = NSSize(width: cg.width, height: cg.height)
            let tiff = rep.tiffRepresentation
            let png = rep.representation(using: .png, properties: [:])
            DispatchQueue.main.async {
                let pb = NSPasteboard.general
                pb.clearContents()
                var ok = false
                if let tiff { ok = pb.setData(tiff, forType: .tiff) || ok }
                if let png { ok = pb.setData(png, forType: .png) || ok }
                completion(ok)
            }
        }
    }

    /// 放进剪贴板的图按「像素尺寸」标注（72 DPI）。原来标的是点尺寸（2 倍图 = 144 DPI），微信、飞书这类应用
    /// 粘贴时按点尺寸缩到一半再放大显示，看起来很糊；按像素尺寸标，它们就用满分辨率。
    static func fullPixelImage(_ image: NSImage) -> NSImage? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        let pixels = NSSize(width: cg.width, height: cg.height)
        rep.size = pixels
        let full = NSImage(size: pixels)
        full.addRepresentation(rep)
        return full
    }

    static func tint(for name: String) -> Color {
        switch name {
        case "Claude Code": return Theme.claude
        case "Codex", "Luna Reserve": return Theme.codex
        case "Gemini": return Theme.gemini
        case "Cursor": return Theme.cursor
        case "z.ai", "z.ai / GLM": return Theme.zai
        case "Zed": return Theme.zed
        case "Sub2API": return Theme.sub2api
        case "Grok": return Theme.grok
        case "Grok Bot": return Theme.grokBot
        case "Doubao Work": return Theme.doubaoWork
        case "Qoder Desktop": return Theme.qoder
        case "QoderWork": return Theme.qoderwork
        case "Qoder CLI": return Theme.qodercli
        case "Qoder CN": return Theme.qodercliCN
        case "Hermes": return Theme.hermes
        case "ZCode": return Theme.zcode
        case "MiMoCode": return Theme.mimocode
        case "OpenClaw": return Theme.openclaw
        case "Pi": return Theme.pi
        case "WorkBuddy": return Theme.workbuddy
        case "WorkBuddy Intl.": return Theme.workbuddyAI
        case "CodeBuddy": return Theme.codebuddy
        case "OpenCode": return Theme.opencode
        case "Qwen Code": return Theme.qwencode
        case "Kimi Code": return Theme.kimicode
        case "Muse Code": return Theme.musecode
        case "Command Code": return Theme.cmdcode
        case "GitHub Copilot": return Theme.copilot
        case "Prime Agent": return Theme.primeAgent
        case "DeepSeek Harness": return Theme.deepseekHarness
        case "Devin": return Theme.devin
        case "MiniMax Code": return Theme.minimax
        default: return Theme.tTertiary
        }
    }
}

// MARK: - Single tool

struct UsageShareToolView: View {
    var range: RangeKey
    var line: UsageSummaryBuilder.Line
    var updatedLine: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            shareHeader(range: range)
            nativeToolCard(line, rangeLabel: range.label, compact: false)
            footerBrand(updatedLine)
        }
        .padding(.horizontal, Theme.outerPad)
        .padding(.vertical, 14)
        .frame(width: UsageShareImage.singleWidth, alignment: .topLeading)
        .background(shareBackground(tint: UsageShareImage.tint(for: line.name)))
        .shareImageShape()
    }
}

// MARK: - Shared pieces (native panel look)

/// 和面板同款：不透明近似底 + 工具色从顶部向下淡出的渐变。
private func shareBackground(tint: Color) -> some View {
    ZStack {
        ShareGlassBase()
        // 和面板、复制整页图一样跟随当前皮肤（七曜皮肤铺同款底色和背景的静态一帧；玻璃不加）。
        if SkinRuntime.current != .glass { SkinBackdrop(skin: SkinRuntime.current) }
        LinearGradient(
            stops: [
                .init(color: tint.opacity(0.26), location: 0),
                .init(color: tint.opacity(0.08), location: 0.3),
                .init(color: tint.opacity(0), location: 0.7),
            ],
            startPoint: .top, endPoint: .bottom)
    }
}

/// 品牌头：和面板同一个品牌视图 + 时间范围小标签。
private func shareHeader(range: RangeKey) -> some View {
    HStack(spacing: 9) {
        PanelBrandLabel()
        Spacer(minLength: 0)
        SharePill(text: range.label)
    }
}

private func nativeToolCard(
    _ line: UsageSummaryBuilder.Line,
    rangeLabel: String,
    compact: Bool
) -> some View {
    let tint = UsageShareImage.tint(for: line.name)
    return VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 7) {
            Circle().fill(tint.gradient).frame(width: 8, height: 8)
                .shadow(color: tint.opacity(0.55), radius: 3)
            Text(line.name)
                .font(.system(size: Theme.fontSize(compact ? 13 : 14), weight: .bold))
                .foregroundStyle(Theme.tPrimary)
            if let sessions = line.sessions, sessions > 0 {
                Text("\(sessions)")
                    .font(.system(size: Theme.fontSize(10), weight: .bold, design: .rounded))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                    .background(Capsule().fill(tint.opacity(0.14)))
            }
            Spacer(minLength: 0)
        }

        if let label = line.activityLabel {
            CostHeadline(value: Fmt.human(line.sessions ?? 0), caption: label, tint: tint)
        } else if let tokens = line.tokens, tokens > 0 {
            CostHeadline(value: Fmt.human(tokens), caption: line.id == "copilot" ? L("仅输出") : L("%@ 总量", rangeLabel), tint: tint)
        } else if let calls = line.calls, calls > 0 {
            CostHeadline(value: Fmt.human(calls), caption: L("%@ 响应", rangeLabel), tint: tint)
        }

        LazyVGrid(
            columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
            alignment: .leading,
            spacing: 8
        ) {
            if let cost = line.cost, cost > 0 || (line.cost_cny ?? 0) > 0 {
                MetricCell(icon: "dollarsign.circle", label: L("≈成本"),
                           value: nativeMoney(cost, line.cost_cny), tint: tint)
            }
            if let extra = line.extra, !extra.isEmpty, line.id != "copilot" || extra.contains(" Premium Requests") {
                MetricCell(icon: "circle.hexagongrid.fill", label: line.id == "copilot" ? "Premium Requests" : "Credits",
                           value: line.id == "copilot" ? extra.replacingOccurrences(of: L("仅输出") + " · ", with: "").replacingOccurrences(of: " Premium Requests", with: "") : extra.replacingOccurrences(of: " Credits", with: ""), tint: tint)
            }
            if let hit = line.hit, hit > 0 {
                RingMetricCell(value: hit, label: L("缓存命中"), tint: tint)
            }
            if let input = line.input, input > 0 {
                MetricCell(icon: "arrow.down", label: L("输入"), value: Fmt.human(input), tint: tint)
            }
            if let output = line.output, output > 0 {
                MetricCell(icon: "arrow.up", label: L("输出"), value: Fmt.human(output), tint: tint)
            }
            if let cr = line.cacheRead, cr > 0 {
                MetricCell(icon: "bolt.fill", label: L("缓存读"), value: Fmt.human(cr), tint: tint)
            }
            if let cw = line.cacheWrite, cw > 0 {
                MetricCell(icon: "square.stack.3d.up.fill", label: L("缓存写"),
                           value: Fmt.human(cw), tint: tint)
            }
            if let reason = line.reason, reason > 0 {
                MetricCell(icon: "brain", label: L("推理"), value: Fmt.human(reason), tint: tint)
            }
            if let calls = line.calls, calls > 0 {
                MetricCell(icon: "waveform", label: L("调用"), value: "\(calls)", tint: tint)
            }
            if let extra = line.extra, !extra.isEmpty {
                if extra.contains("Credits") {
                    MetricCell(icon: "sparkles", label: L("额度"), value: extra, tint: tint)
                } else if extra.contains("消息") { // l10n-ignore
                    MetricCell(icon: "bubble.left", label: L("消息数"), value: extra, tint: tint)
                } else {
                    MetricCell(icon: "info.circle", label: L("信息"), value: extra, tint: tint)
                }
            }
        }
        if let caption = line.sourceCaption {
            Text(caption)
                .font(.system(size: Theme.fontSize(8.5)))
                .foregroundStyle(Theme.tTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
    .padding(12)
    .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(Theme.cardFill))
    .overlay(
        RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
            .strokeBorder(
                LinearGradient(colors: [Theme.cardHighlight, Theme.cardEdge], startPoint: .top, endPoint: .bottom),
                lineWidth: 0.5))
}

private func footerBrand(_ updatedLine: String?) -> some View {
    Text([L("Tokei · 知度"), updatedLine].compactMap { $0 }.joined(separator: " · "))
        .font(.num(Theme.fontSize(10)))
        .foregroundStyle(Theme.tTertiary)
        .frame(maxWidth: .infinity)
}
