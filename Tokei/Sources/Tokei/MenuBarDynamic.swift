import AppKit

// 菜单栏「动态显示」（方案 B · 图标环）：用某个 AI 工具时，菜单栏换成
//   [ 工具图标 + 一圈剩余额度的环 ]  49%
// 环的长度 = 剩余额度；剩余 ≤30% 变橙、≤15% 变红。图标取自 LobeHub（见 Resources/icons/LICENSE.txt）。

// MARK: - 图标

enum ToolIcons {
    private static var cache: [String: NSImage] = [:]

    /// 运行时从 App 包里找；开发时（没打成 .app）可以用环境变量 TOKEI_ICON_DIR 指向图标目录。
    static func image(_ name: String) -> NSImage? {
        if let hit = cache[name] { return hit }
        var candidates: [URL] = []
        if let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "icons") {
            candidates.append(url)
        }
        if let dir = ProcessInfo.processInfo.environment["TOKEI_ICON_DIR"] {
            candidates.append(URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
        }
        for url in candidates {
            if let image = NSImage(contentsOf: url) {
                cache[name] = image
                return image
            }
        }
        return nil
    }

    private static var grayCache: [String: NSImage] = [:]

    /// 去色版（空闲时的静音环用）。去色只在第一次用到时算一次。
    private static func grayImage(_ name: String) -> NSImage? {
        if let hit = grayCache[name] { return hit }
        guard let source = image(name), let tiff = source.tiffRepresentation, let input = CIImage(data: tiff),
              let filter = CIFilter(name: "CIColorControls") else { return nil }
        filter.setValue(input, forKey: kCIInputImageKey)
        filter.setValue(0, forKey: kCIInputSaturationKey)
        guard let output = filter.outputImage else { return nil }
        let gray = NSImage(size: source.size)
        gray.addRepresentation(NSCIImageRep(ciImage: output))
        grayCache[name] = gray
        return gray
    }

    /// 把单色蒙版染成 `color`。颜色可以是动态色（labelColor），在真正绘制时才按菜单栏外观取值。
    private static func tinted(_ mask: NSImage, _ color: NSColor) -> NSImage {
        NSImage(size: mask.size, flipped: false) { rect in
            mask.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }

    /// 在 `rect` 里画某个工具的图标（怎么画由登记项的 `icon` 决定）。
    /// 找不到图标文件时画一个带首字母的圆，保证菜单栏永远有东西。
    static func draw(_ tool: ActivityTool, in rect: NSRect, alpha: CGFloat, grayscale: Bool = false) {
        switch tool.icon {
        case .shape(let name):
            if grayscale, let mask = image(name) {
                // 静音（空闲）时：图标是纯色形状，直接当蒙版染成跟随菜单栏深浅的颜色。
                // 去色后的浅灰在亮色菜单栏上几乎看不见。
                tinted(mask, .labelColor).draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha)
            } else {
                draw(name, in: rect, alpha: alpha, tool: tool, grayscale: grayscale)
            }
        case .color(let name):
            draw(name, in: rect, alpha: alpha, tool: tool, grayscale: grayscale)
        case .kimi:
            // 彩色版里的 K 是纯白，浅色菜单栏上看不见：蓝点保留原色，字母跟随菜单栏深浅。
            draw("kimi-dot", in: rect, alpha: alpha, tool: tool, grayscale: grayscale)
            if let mark = image("kimi-mark") {
                tinted(mark, .labelColor).draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha)
            }
        case .mask(let name):
            // 只有单色版（如 Grok）：按菜单栏深浅染色。
            if let mask = image(name) {
                tinted(mask, .labelColor).draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha)
            } else {
                fallback(tool, in: rect, alpha: alpha)
            }
        }
    }

    private static func draw(_ name: String, in rect: NSRect, alpha: CGFloat, tool: ActivityTool,
                             grayscale: Bool = false) {
        if let icon = (grayscale ? grayImage(name) : nil) ?? image(name) {
            icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha)
        } else if tool.icon != .kimi {
            fallback(tool, in: rect, alpha: alpha)
        }
    }

    private static func fallback(_ tool: ActivityTool, in rect: NSRect, alpha: CGFloat) {
        MenuBarDynamic.color(for: tool).withAlphaComponent(alpha).setFill()
        NSBezierPath(ovalIn: rect).fill()
        let letter = NSAttributedString(
            string: String(tool.displayName.prefix(1)),
            attributes: [.font: NSFont.systemFont(ofSize: rect.height * 0.62, weight: .bold),
                         .foregroundColor: NSColor.white.withAlphaComponent(alpha)])
        let size = letter.size()
        letter.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
    }
}

// MARK: - 呈现

enum MenuBarDynamic {
    struct Result {
        var presentation: MenuBarPresentation
        /// 悬停卡片的内容。
        var hover: StatusHoverContent
    }

    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)

    static func color(for tool: ActivityTool) -> NSColor { tool.nsColor }

    /// - Parameter events: `ToolActivityTracker.ordered` 的结果：第一项是要显示的工具，其余是同时在用的；
    ///   为空就返回 nil（该显示空闲样式）。
    static func result(usage: Usage?, events: [ToolActivityEvent], settings: DynamicMenuBarSettings,
                       now: Date, keepAwake: Bool) -> Result? {
        guard settings.enabled, let current = events.first else { return nil }
        let tool = current.tool
        let others = events.dropFirst().map(\.tool)

        // 没有额度上限的工具（WorkBuddy）：环不画弧，数字写今日积分。
        if tool.metric == .credits {
            let credits = usage.map { todayCredits(of: tool, in: $0) }
            let text = credits.map { Fmt.human(Int($0.rounded())) }
            return Result(
                presentation: presentation(tool: tool, remaining: nil, stale: false, hasUsage: usage != nil,
                                           extraTools: others.count, keepAwake: keepAwake, valueText: text),
                hover: StatusHoverContent(
                    title: tool.displayName,
                    lines: text.map { [L("今日 %@ 积分", $0)] } ?? [],
                    footnotes: footnotes(others: others, hold: settings.hold)))
        }

        // 豆包工作：额度要主动连接账号才有。读到新鲜额度就画剩余 %，否则只画图标、数字写今日新建会话数。
        if tool.metric == .optionalQuota {
            let quota = usage?.doubaoWork.quota.flatMap { $0.isFresh() ? $0 : nil }
            let live = quota?.windows.filter { !$0.hasReset(now: now) }.sorted { $0.window_type < $1.window_type } ?? []
            if let first = live.first {
                let picked = settings.window.pick(from: live.map { ($0.window_type == 1 ? "5h" : "week", $0.remaining, false) })
                let window = picked.map { live[$0] } ?? first
                return Result(
                    presentation: presentation(tool: tool, remaining: window.remaining, stale: false,
                                               hasUsage: true, extraTools: others.count, keepAwake: keepAwake),
                    hover: StatusHoverContent(
                        title: tool.displayName,
                        lines: live.map { "\($0.label) · \(L("剩余")) \(Int($0.remaining.rounded()))%" },
                        footnotes: footnotes(others: others, hold: settings.hold)))
            }
            let sessions = usage.map { $0.doubaoWork.ranges.get(.today).sessions }
            let text = sessions.map { Fmt.human($0) }
            return Result(
                presentation: presentation(tool: tool, remaining: nil, stale: false, hasUsage: usage != nil,
                                           extraTools: others.count, keepAwake: keepAwake, valueText: text),
                hover: StatusHoverContent(
                    title: tool.displayName,
                    lines: text.map { [L("今日新建会话 %@", $0)] } ?? [],
                    footnotes: footnotes(others: others, hold: settings.hold)))
        }

        var windows: [QuotaDialWindow] = []
        if let usage, let built = QuotaDialBuilder.windows(forToolID: tool.usageID, usage: usage) {
            windows = built.windows
        }
        let picked = settings.window.pick(from: windows.map { ($0.id, $0.remaining, $0.stale) })
        let window = picked.map { windows[$0] }
        // 过期读数和空闲路径一样：数字保留、变淡；窗口已经重置的不拿上一个窗口的数冒充，写「—」。
        let resetSince = window.map {
            SubscriptionQuotaPresentation.hasResetSinceReading(stale: $0.stale, reset: $0.reset, now: now)
        } ?? false
        let remaining: Double? = resetSince ? nil : window?.remaining

        let presentation = presentation(
            tool: tool, remaining: remaining, stale: window?.stale == true, hasUsage: usage != nil,
            extraTools: others.count, keepAwake: keepAwake)
        return Result(presentation: presentation,
                      hover: hover(tool: tool, others: others, windows: windows, hold: settings.hold, now: now))
    }

    /// 今日积分（国际版等多个统计来源按和算）。新增「按积分计」的工具，在这里加它的统计来源。
    static func todayCredits(of tool: ActivityTool, in usage: Usage) -> Double {
        tool.usageIDs.reduce(0) { sum, id in
            switch id {
            case "workbuddy": return sum + usage.workbuddy.ranges.get(.today).credits
            case "workbuddy_ai": return sum + usage.workbuddyAI.ranges.get(.today).credits
            default: return sum
            }
        }
    }

    /// 一份菜单栏呈现：图标环 + 百分比。拆出来是为了离屏截图能直接喂入各种剩余量。
    /// `valueText` 非空时直接写这段文字（没有额度的工具写积分），不画弧、颜色用主色。
    static func presentation(tool: ActivityTool, remaining: Double?, stale: Bool, hasUsage: Bool,
                             extraTools: Int, keepAwake: Bool, valueText: String? = nil) -> MenuBarPresentation {
        let image = ringImage(tool: tool, remaining: remaining, stale: stale,
                              extraTools: extraTools, keepAwake: keepAwake)
        let text: String
        if !hasUsage { text = "…" }
        else if let valueText { text = valueText }
        else if let remaining { text = "\(Int(remaining.rounded()))%" }
        else { text = "—" }
        let title = NSMutableAttributedString(string: text, attributes: [
            .font: valueFont,
            .foregroundColor: valueText != nil ? NSColor.labelColor : titleColor(remaining: remaining, stale: stale),
        ])
        return MenuBarPresentation(
            image: image, title: title,
            signature: "dyn|\(tool.rawValue)|\(text)|\(stale)|\(extraTools)|\(keepAwake)",
            layout: "dyn")
    }

    /// 过期读数的数字变淡（与空闲路径同一个 0.4）；没有读数用次要色；新鲜读数告急时橙 / 红。
    private static func titleColor(remaining: Double?, stale: Bool) -> NSColor {
        guard let remaining else { return .secondaryLabelColor }
        if stale { return NSColor.labelColor.withAlphaComponent(0.4) }
        if remaining <= 15 { return .systemRed }
        if remaining <= 30 { return .systemOrange }
        return .labelColor
    }

    /// 悬停卡片：工具名；每个窗口「剩余 · 重置倒计时」；页脚写「正在使用 · N 分钟无活动后恢复」和同时在用的别的工具。
    static func hover(tool: ActivityTool, others: [ActivityTool], windows: [QuotaDialWindow],
                      hold: TimeInterval, now: Date) -> StatusHoverContent {
        var lines: [String] = []
        for w in windows {
            // 窗口已经重置：旧百分比属于上一个窗口，不能再写成「剩余」。
            if SubscriptionQuotaPresentation.hasResetSinceReading(stale: w.stale, reset: w.reset, now: now) {
                lines.append(L("%@ 已重置，等下一次读数", w.title))
                continue
            }
            var line = L("%@ 剩余 %@%%", w.title, String(Int(w.remaining.rounded())))
            if w.stale {
                line += " · " + L("读数已过期")
            } else if let minutes = w.minutesToReset(now: now), minutes > 0 {
                line += " · " + L("%@ 后重置", QuotaPace.duration(minutes: minutes))
            }
            lines.append(line)
        }
        return StatusHoverContent(title: tool.displayName, lines: lines, footnotes: footnotes(others: others, hold: hold))
    }

    /// 悬停卡页脚：「正在使用 · N 分钟无活动后恢复」和同时在用的别的工具。
    static func footnotes(others: [ActivityTool], hold: TimeInterval) -> [String] {
        var notes = [L("正在使用 · %@无活动后恢复", L("%@ 分钟", Int(hold / 60)))]
        if !others.isEmpty {
            notes.append(L("同时在用：%@", others.map(\.displayName).joined(separator: "、")))
        }
        return notes
    }

    // MARK: 绘制

    /// 22×22 的环 + 中央图标。非模板图：绘制时才取动态色，所以随菜单栏深浅自动换色。
    ///
    /// `muted`：空闲时的静音环——环和图标都是灰的，一眼能和「正在用」的彩色环分开；
    /// 但额度告急（≤30%）时照样变橙 / 红，不能因为空闲就把警告藏起来。
    /// `tint`：环的颜色，默认取工具色（同一个工具的不同窗口可以传不同的色）。
    static func ringImage(tool: ActivityTool, remaining: Double?, stale: Bool,
                          extraTools: Int, keepAwake: Bool,
                          muted: Bool = false, tint: NSColor? = nil) -> NSImage {
        let side: CGFloat = 22
        let warned = (remaining ?? 100) <= 30
        let grayed = muted && !warned
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            let center = NSPoint(x: side / 2, y: side / 2)
            let radius: CGFloat = 9.2
            let lineWidth: CGFloat = 2.3

            // 轨道
            let track = NSBezierPath()
            track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
            track.lineWidth = lineWidth
            NSColor.labelColor.withAlphaComponent(0.2).setStroke()
            track.stroke()

            // 剩余额度：从 12 点钟方向顺时针
            // 没有读数（已重置、还没读到）时不画弧：整圈淡环像「回满」，正是不允许的谎报。
            let fraction = min(1, max(0, (remaining ?? 0) / 100))
            if fraction > 0.004 {
                let arc = NSBezierPath()
                arc.appendArc(withCenter: center, radius: radius, startAngle: 90,
                              endAngle: 90 - 360 * fraction, clockwise: true)
                arc.lineWidth = lineWidth
                arc.lineCapStyle = .round
                var arcColor = grayed ? NSColor.labelColor.withAlphaComponent(0.55) : (tint ?? color(for: tool))
                if let remaining {
                    if remaining <= 15 { arcColor = .systemRed } else if remaining <= 30 { arcColor = .systemOrange }
                }
                arcColor.withAlphaComponent(remaining == nil || stale ? 0.3 : 1).setStroke()
                arc.stroke()
            }

            // 中央图标
            let icon: CGFloat = 11
            ToolIcons.draw(tool, in: NSRect(x: center.x - icon / 2, y: center.y - icon / 2,
                                            width: icon, height: icon),
                           alpha: stale ? 0.55 : (grayed ? 0.8 : 1), grayscale: grayed)

            // 同时还有别的工具在用：右上角「+N」
            if extraTools > 0 {
                let label = NSAttributedString(
                    string: "+\(min(extraTools, 9))",
                    attributes: [.font: NSFont.systemFont(ofSize: 6.5, weight: .bold),
                                 .foregroundColor: NSColor.white])
                let size = label.size()
                let pill = NSRect(x: side - size.width - 4, y: side - 8.5, width: size.width + 3.5, height: 8.5)
                NSColor.controlAccentColor.setFill()
                NSBezierPath(roundedRect: pill, xRadius: 4.25, yRadius: 4.25).fill()
                label.draw(at: NSPoint(x: pill.minX + 1.75, y: pill.minY + (pill.height - size.height) / 2))
            }

            // 保持唤醒开着：右下角一个小绿点（和空闲样式里的「活动」点同一个意思）
            if keepAwake {
                NSColor.systemGreen.setFill()
                NSBezierPath(ovalIn: NSRect(x: side - 6, y: 0.5, width: 5, height: 5)).fill()
            }
            return true
        }
    }
}

// MARK: - Tokei 标

extension MenuBarDynamic {
    /// Tokei 自己的标（秒表）。系统符号做成模板图，随菜单栏深浅自动换色。
    /// 用在没有任何额度可显示的时候（「仅图标」、额度来源全关、数据还没读到）。
    static func brandMark(dot: NSColor? = nil) -> NSImage {
        let side: CGFloat = 18
        let symbol = NSImage(systemSymbolName: "timer", accessibilityDescription: "Tokei")?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .semibold))
        guard dot != nil else {
            let plain = symbol ?? NSImage(size: NSSize(width: side, height: side))
            plain.isTemplate = true
            return plain
        }
        // 带状态点（保持唤醒 / 额度告急）：模板图不能带颜色，所以改成绘制时取 labelColor 的非模板图。
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            if let symbol {
                let mask = NSImage(size: symbol.size, flipped: false) { r in
                    symbol.draw(in: r)
                    NSColor.labelColor.set()
                    r.fill(using: .sourceAtop)
                    return true
                }
                let size = symbol.size
                mask.draw(in: NSRect(x: (rect.width - size.width) / 2, y: (rect.height - size.height) / 2,
                                     width: size.width, height: size.height))
            }
            dot?.setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.width - 6, y: 0.5, width: 5, height: 5)).fill()
            return true
        }
    }
}


extension ActivityTool {
    /// 环的颜色（取自登记项里的 RGB）。
    var nsColor: NSColor { NSColor(red: tint.r, green: tint.g, blue: tint.b, alpha: 1) }
}


/// 把一份呈现（图标 + 文字）合成菜单栏上的一整张图。
/// 文字和环在同一次绘制里取色：`labelColor` 这类动态色按「这一刻菜单栏实际的深浅」取值，
/// 所以数字永远和图标同色（以前文字交给按钮，颜色得提前定死，菜单栏深浅一变就会图标黑、数字白）。
enum MenuBarComposite {
    /// 图标和文字之间的空隙（离屏样本里一直是 4）。
    static let gap: CGFloat = 4
    static let minHeight: CGFloat = 22

    static func image(_ icon: NSImage?, title: NSAttributedString) -> NSImage? {
        // 只有图标：原样交给按钮（Tokei 标是模板图，系统自己会按菜单栏染色）。
        guard title.length > 0 else { return icon }
        let title = NSAttributedString(attributedString: title)
        let textSize = title.size()
        let iconSize = icon?.size ?? .zero
        let width = ceil(iconSize.width + (icon == nil ? 0 : gap) + textSize.width)
        let height = max(minHeight, ceil(iconSize.height), ceil(textSize.height))
        let font = title.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            var x: CGFloat = 0
            if let icon {
                let iconRect = NSRect(x: 0, y: ((rect.height - iconSize.height) / 2).rounded(),
                                      width: iconSize.width, height: iconSize.height)
                if icon.isTemplate {
                    // 模板图画进普通图里不会被系统染色，自己按菜单栏深浅染一次。
                    NSImage(size: iconSize, flipped: false) { r in
                        icon.draw(in: r)
                        NSColor.labelColor.set()
                        r.fill(using: .sourceAtop)
                        return true
                    }.draw(in: iconRect)
                } else {
                    icon.draw(in: iconRect)
                }
                x = iconSize.width + gap
            }
            if icon != nil, let font {
                // 旁边有图标：按几何算，让数字（≈大写字母高）的中线正对图标中心。
                // 整张图一起交给按钮，不再经过系统的文字排版，离屏样本和真实菜单栏一模一样。
                let baseline = ((rect.height - font.capHeight) / 2 * 2).rounded() / 2
                title.draw(at: NSPoint(x: x, y: baseline + font.descender))
            } else {
                // 空闲的环是嵌在文字里的附件，对齐已经在文字里调好（见 MenuBarIdle），整体居中即可。
                title.draw(at: NSPoint(x: x, y: (rect.height - textSize.height) / 2))
            }
            return true
        }
        image.accessibilityDescription = title.string
        return image
    }
}
