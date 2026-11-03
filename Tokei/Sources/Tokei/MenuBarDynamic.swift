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

    /// 把单色蒙版染成 `color`。颜色可以是动态色（labelColor），在真正绘制时才按菜单栏外观取值。
    private static func tinted(_ mask: NSImage, _ color: NSColor) -> NSImage {
        NSImage(size: mask.size, flipped: false) { rect in
            mask.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }

    /// 菜单栏细环中央的单色图形：只取登记项 `mark` 那张图的透明度，按菜单栏深浅上色（和系统图标同一种墨色）。
    /// 找不到图标文件时写工具名首字母，保证菜单栏永远有东西。
    static func drawMark(_ tool: ActivityTool, in rect: NSRect, alpha: CGFloat) {
        if let mask = image(tool.mark) {
            tinted(mask, MenuBarInk.color).draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha)
            return
        }
        let letter = NSAttributedString(
            string: String(tool.displayName.prefix(1)),
            attributes: [.font: NSFont.systemFont(ofSize: rect.height, weight: .bold),
                         .foregroundColor: MenuBarInk.color.withAlphaComponent(alpha)])
        let size = letter.size()
        letter.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
    }

    /// 登记项 `icon` 那张彩色图（悬停面板在本机没装 App 时用）。Kimi 是蓝点 + 跟随深浅的 K 两张合成。
    static func colorImage(_ tool: ActivityTool) -> NSImage? {
        switch tool.icon {
        case .shape(let name), .color(let name): return image(name)
        case .mask(let name): return image(name).map { tinted($0, .labelColor) }
        case .kimi:
            guard let dot = image("kimi-dot"), let mark = image("kimi-mark") else { return nil }
            return NSImage(size: dot.size, flipped: false) { rect in
                dot.draw(in: rect)
                tinted(mark, .labelColor).draw(in: rect)
                return true
            }
        }
    }

    private static var appCache: [String: NSImage] = [:]

    /// 悬停面板标题行的图标：本机装了这个工具的 App 就用 App 的真实图标，否则用彩色图放进同样大小的圆角方块。
    static func appIcon(_ tool: ActivityTool) -> NSImage {
        if let hit = appCache[tool.id] { return hit }
        let icon = installedAppIcon(tool) ?? tile(colorImage(tool))
        appCache[tool.id] = icon
        return icon
    }

    private static func installedAppIcon(_ tool: ActivityTool) -> NSImage? {
        guard let app = tool.app else { return nil }
        for id in app.bundleIDs {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { continue }
            if let file = app.file {
                // 包里的图标是满版方块（系统显示时才套圆角），这里按系统图标的比例自己套一次。
                if let raw = NSImage(contentsOf: url.appendingPathComponent(file)) { return masked(raw) }
                continue
            }
            return largestRendition(of: NSWorkspace.shared.icon(forFile: url.path))
        }
        return nil
    }

    /// 始终从最大的那张图缩放：有的 App（如 Grok）自带的 icns 里 16、32、48 这几个小尺寸本身就是坏的，
    /// 画到 12pt 时系统会取到它们，显示成彩色噪点。
    private static func largestRendition(of icon: NSImage) -> NSImage {
        guard let big = icon.representations.max(by: { $0.pixelsWide < $1.pixelsWide }), big.pixelsWide >= 256
        else { return icon }
        return NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            big.draw(in: rect)
            return true
        }
    }

    /// macOS App 图标的形状：画布 1024 里留边 100、圆角约为边长的 22.5%。
    private static func masked(_ raw: NSImage) -> NSImage {
        NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            let inset = rect.width * 100 / 1024
            let body = rect.insetBy(dx: inset, dy: inset)
            NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225).addClip()
            raw.draw(in: body)
            return true
        }
    }

    /// 没有 App 图标时：彩色图放进白色圆角方块，大小和 App 图标一致。
    private static func tile(_ image: NSImage?) -> NSImage {
        NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            let inset = rect.width * 100 / 1024
            let body = rect.insetBy(dx: inset, dy: inset)
            let path = NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225)
            NSColor.white.setFill()
            path.fill()
            NSColor.black.withAlphaComponent(0.08).setStroke()
            path.lineWidth = 1
            path.stroke()
            image?.draw(in: body.insetBy(dx: body.width * 0.16, dy: body.width * 0.16))
            return true
        }
    }
}

// MARK: - 呈现

enum MenuBarDynamic {
    struct Result {
        var presentation: MenuBarPresentation
        /// 悬停卡片（迷你面板）的内容。
        var hover: StatusHoverContent
    }

    /// 菜单栏数字：11.5pt 中等字重、等宽数字，和系统时钟、电量百分比一个分量。
    static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)

    static func color(for tool: ActivityTool) -> NSColor { tool.nsColor }

    /// - Parameter events: `ToolActivityTracker.ordered` 的结果：第一项是要显示的工具，其余是同时在用的；
    ///   为空就返回 nil（该显示空闲样式）。
    static func result(usage: Usage?, events: [ToolActivityEvent], settings: DynamicMenuBarSettings,
                       now: Date, keepAwake: Bool) -> Result? {
        guard settings.enabled, let current = events.first else { return nil }
        let tool = current.tool
        let others = events.dropFirst().map(\.tool)
        let otherNotes = othersFootnotes(others, usage: usage, settings: settings)
        let otherAlso = othersAlso(others, usage: usage, settings: settings, now: now)

        // 没有额度上限的工具（WorkBuddy）：只画图标，数字写今日积分。
        if tool.metric == .credits {
            let credits = usage.map { todayCredits(of: tool, in: $0) }
            let text = credits.map { Fmt.human(Int($0.rounded())) }
            let group = MiniPanelContent.Group(
                toolID: tool.id, name: tool.displayName, status: .inUse,
                big: creditsBig(tool: tool, usage: usage, creditsText: text))
            return Result(
                presentation: presentation(tool: tool, remaining: nil, stale: false, hasUsage: usage != nil,
                                           extraTools: others.count, keepAwake: keepAwake, valueText: text),
                hover: StatusHoverContent(
                    title: tool.displayName,
                    lines: text.map { [L("今日 %@ 积分", $0)] } ?? [],
                    footnotes: otherNotes.map(\.text),
                    panel: MiniPanelContent(groups: [group], also: otherAlso)))
        }

        // 豆包工作：额度要主动连接账号才有。读到新鲜额度就画剩余 %，否则只画图标、数字写今日新建会话数。
        if tool.metric == .optionalQuota {
            let quota = usage?.doubaoWork.quota.flatMap { $0.isFresh() ? $0 : nil }
            let live = quota?.windows.filter { !$0.hasReset(now: now) }.sorted { $0.window_type < $1.window_type } ?? []
            if let first = live.first {
                let picked = settings.window.pick(from: live.map { ($0.window_type == 1 ? "5h" : "week", $0.remaining, false) })
                let window = picked.map { live[$0] } ?? first
                let windows = live.map {
                    MiniPanelBuilder.Window(id: "doubao\($0.window_type)", title: $0.label, remaining: $0.remaining,
                                            reset: $0.reset, windowMinutes: nil)
                }
                let panel = MiniPanelContent(
                    groups: [panelGroup(tool: tool, status: .inUse, windows: windows,
                                        shownID: "doubao\(window.window_type)", updated: nil, now: now)],
                    verdict: MiniPanelBuilder.verdict(windows.map { ($0.title, $0) }, now: now),
                    also: otherAlso)
                return Result(
                    presentation: presentation(tool: tool, remaining: window.remaining, stale: false,
                                               hasUsage: true, extraTools: others.count, keepAwake: keepAwake),
                    hover: StatusHoverContent(
                        title: tool.displayName,
                        lines: live.map { "\($0.label) · \(L("剩余")) \(Int($0.remaining.rounded()))%" },
                        footnotes: otherNotes.map(\.text), panel: panel))
            }
            let sessions = usage.map { $0.doubaoWork.ranges.get(.today).sessions }
            let text = sessions.map { Fmt.human($0) }
            let group = MiniPanelContent.Group(
                toolID: tool.id, name: tool.displayName, status: .inUse,
                big: text.map { .init(value: $0, label: L("今日新建会话"), note: L("在设置里连接额度后，可显示剩余 %")) })
            return Result(
                presentation: presentation(tool: tool, remaining: nil, stale: false, hasUsage: usage != nil,
                                           extraTools: others.count, keepAwake: keepAwake, valueText: text),
                hover: StatusHoverContent(
                    title: tool.displayName,
                    lines: text.map { [L("今日新建会话 %@", $0)] } ?? [],
                    footnotes: otherNotes.map(\.text),
                    panel: MiniPanelContent(groups: [group], also: otherAlso)))
        }

        var windows: [QuotaDialWindow] = []
        var updated: Int?
        if let usage, let built = QuotaDialBuilder.windows(forToolID: tool.usageID, usage: usage) {
            windows = built.windows
            updated = built.updated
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
        var hover = hover(tool: tool, others: others, windows: windows, now: now)
        if let usage {
            hover.panel = quotaPanel(tool: tool, usage: usage, windows: windows, updated: updated,
                                     shownID: window?.id, status: .inUse, also: otherAlso, now: now)
        }
        return Result(presentation: presentation, hover: hover)
    }

    /// 今日积分（国际版等多个统计来源按和算）。新增「按积分计」的工具，在这里加它的统计来源。
    /// 今日 token 合计与分项（只有按积分计费的工具用，如 WorkBuddy）：把几个数据来源加起来。
    static func todayTokens(of tool: ActivityTool, in usage: Usage) -> (total: Int, parts: MiniPanelContent.TokenParts, requests: Int) {
        var total = 0, requests = 0
        var parts = MiniPanelContent.TokenParts(input: 0, output: 0, cacheRead: 0, cacheWrite: 0)
        for id in tool.usageIDs {
            let range: TokenUsageRange
            switch id {
            case "workbuddy": range = usage.workbuddy.ranges.get(.today)
            case "workbuddy_ai": range = usage.workbuddyAI.ranges.get(.today)
            default: continue
            }
            total += range.totalTokens
            requests += range.requests
            parts.input += range.in
            parts.output += range.out + range.reason
            parts.cacheRead += range.cr
            parts.cacheWrite += range.cw
        }
        return (total, parts, requests)
    }

    /// 积分制工具的大块：有今日 token 就以 token 为主角（带构成条），积分和请求数退到小字；没有 token 时仍是积分大数字。
    static func creditsBig(tool: ActivityTool, usage: Usage?, creditsText: String?) -> MiniPanelContent.Big? {
        guard let usage else { return nil }
        let tokens = todayTokens(of: tool, in: usage)
        guard tokens.total > 0 else {
            return creditsText.map { .init(value: $0, label: L("今日积分")) }
        }
        var notes: [String] = []
        if let creditsText { notes.append(L("%@ 积分", creditsText)) }
        if tokens.requests > 0 { notes.append(L("%@ 次请求", Fmt.human(tokens.requests))) }
        return .init(value: Fmt.human(tokens.total), label: L("今日 token"),
                     parts: tokens.parts.total > 0 ? tokens.parts : nil,
                     footnote: notes.isEmpty ? nil : notes.joined(separator: " · "))
    }

    static func todayCredits(of tool: ActivityTool, in usage: Usage) -> Double {
        tool.usageIDs.reduce(0) { sum, id in
            switch id {
            case "workbuddy": return sum + usage.workbuddy.ranges.get(.today).credits
            case "workbuddy_ai": return sum + usage.workbuddyAI.ranges.get(.today).credits
            default: return sum
            }
        }
    }

    // MARK: 迷你面板

    static func panelWindow(_ w: QuotaDialWindow) -> MiniPanelBuilder.Window {
        .init(id: w.id, title: w.title, remaining: w.remaining, reset: w.reset,
              windowMinutes: w.windowMinutes, stale: w.stale, timeBased: w.timeBased)
    }

    /// 一个工具的一组：最多 3 个窗口行；读数全过期时标题行改写「N 分钟前的读数」。
    static func panelGroup(tool: ActivityTool, status: MiniPanelContent.Status, windows: [MiniPanelBuilder.Window],
                           shownID: String?, updated: Int?, account: Int? = nil,
                           now: Date) -> MiniPanelContent.Group {
        let rows = windows.prefix(3).map { MiniPanelBuilder.row($0, shown: $0.id == shownID, now: now) }
        let shownStatus = status == .none
            ? status : MiniPanelBuilder.staleStatus(updated: updated, rows: rows, now: now) ?? status
        return .init(toolID: tool.id, name: tool.displayName, account: account, status: shownStatus, rows: rows)
    }

    /// 有额度窗口的工具的迷你面板。Claude 多账号时讲「当前登录」的账号（带角标），其余账号压成一行摘要。
    static func quotaPanel(tool: ActivityTool, usage: Usage, windows: [QuotaDialWindow], updated: Int?,
                           shownID: String?, status: MiniPanelContent.Status,
                           also: [MiniPanelContent.Also] = [], now: Date) -> MiniPanelContent {
        var group = accountGroup(tool: tool, usage: usage, shownID: shownID, status: status, now: now)
            ?? panelGroup(tool: tool, status: status, windows: windows.map(panelWindow),
                          shownID: shownID, updated: updated, now: now)
        if group.rows.isEmpty { group.status = status }
        let labeled = group.rows.compactMap { row in
            windows.first(where: { $0.id == row.id }).map { (row.title, panelWindow($0)) }
        }
        return MiniPanelContent(groups: [group], verdict: MiniPanelBuilder.verdict(labeled, now: now),
                                also: also)
    }

    static func accountGroup(tool: ActivityTool, usage: Usage, shownID: String?,
                                     status: MiniPanelContent.Status, now: Date) -> MiniPanelContent.Group? {
        guard tool == .claude, let accounts = usage.claude.accounts, accounts.count >= 2,
              let live = accounts.first(where: \.live),
              let built = QuotaDialBuilder.windows(forToolID: "claude#\(live.number)", usage: usage) else { return nil }
        var group = panelGroup(tool: tool, status: status, windows: built.windows.map(panelWindow),
                               shownID: shownID, updated: built.updated, account: live.number, now: now)
        group.otherAccounts = accounts.filter { $0.number != live.number }.sorted { $0.number < $1.number }.map { a in
            let parts = (QuotaDialBuilder.windows(forToolID: "claude#\(a.number)", usage: usage)?.windows ?? [])
                .filter { $0.id == "5h" || $0.id == "week" }
                .map { "\($0.id == "5h" ? "5h" : L("周")) \(Int($0.remaining.rounded()))%" }
            return .init(number: a.number, text: ([L("未登录")] + parts).joined(separator: " · "))
        }
        return group
    }

    /// 「同时在用」的配角行：每个工具一行。有额度的取它在菜单栏会显示的那个窗口（读数过期变淡，窗口已重置不画条）；
    /// 没有额度的（WorkBuddy 的积分、没连额度的豆包）写一小段文字。
    static func othersAlso(_ others: [ActivityTool], usage: Usage?, settings: DynamicMenuBarSettings,
                           now: Date) -> [MiniPanelContent.Also] {
        others.map { other in
            var row = MiniPanelContent.Also(toolID: other.id, name: other.shortName)
            guard let usage else { return row }
            switch other.metric {
            case .quota:
                if let windows = QuotaDialBuilder.windows(forToolID: other.usageID, usage: usage)?.windows,
                   let index = settings.window.pick(from: windows.map { ($0.id, $0.remaining, $0.stale) }) {
                    let w = windows[index]
                    if !SubscriptionQuotaPresentation.hasResetSinceReading(stale: w.stale, reset: w.reset, now: now) {
                        row.remaining = w.remaining
                        row.stale = w.stale
                    }
                }
            case .credits:
                row.text = L("今日 %@ 积分", Fmt.human(Int(todayCredits(of: other, in: usage).rounded())))
            case .optionalQuota:
                let live = usage.doubaoWork.quota.flatMap { $0.isFresh() ? $0 : nil }?
                    .windows.filter { !$0.hasReset(now: now) }.sorted { $0.window_type < $1.window_type } ?? []
                if let first = live.first {
                    let picked = settings.window.pick(from: live.map { ($0.window_type == 1 ? "5h" : "week", $0.remaining, false) })
                    row.remaining = (picked.map { live[$0] } ?? first).remaining
                } else {
                    row.text = L("今日新建会话 %@", Fmt.human(usage.doubaoWork.ranges.get(.today).sessions))
                }
            }
            return row
        }
    }

    /// 文字版「同时在用：Codex（剩余 41%）」（系统提示后备、读屏）：剩余取那个工具在菜单栏上会显示的窗口，读数过期就不写。
    static func othersFootnotes(_ others: [ActivityTool], usage: Usage?,
                                settings: DynamicMenuBarSettings) -> [MiniPanelContent.Footnote] {
        others.map { other in
            var text = L("同时在用：%@", other.displayName)
            if let usage, other.metric == .quota,
               let windows = QuotaDialBuilder.windows(forToolID: other.usageID, usage: usage)?.windows,
               let index = settings.window.pick(from: windows.map { ($0.id, $0.remaining, $0.stale) }),
               !windows[index].stale {
                text += L("（剩余 %@）", "\(Int(windows[index].remaining.rounded()))%")
            }
            return .init(text: text, toolID: other.id)
        }
    }

    // MARK: 菜单栏这一格

    /// 一份菜单栏呈现：单色细环 + 百分比。拆出来是为了离屏截图能直接喂入各种剩余量。
    /// `valueText` 非空时直接写这段文字（没有额度的工具写积分），只画图标、不画环。
    static func presentation(tool: ActivityTool, remaining: Double?, stale: Bool, hasUsage: Bool,
                             extraTools: Int, keepAwake: Bool, valueText: String? = nil) -> MenuBarPresentation {
        let image = ringImage(tool: tool, remaining: remaining, stale: stale,
                              extraTools: extraTools, keepAwake: keepAwake, bare: valueText != nil)
        let text: String
        if !hasUsage { text = "…" }
        else if let valueText { text = valueText }
        else if let remaining { text = "\(Int(remaining.rounded()))%" }
        else { text = "—" }
        // 菜单栏一律单色：额度告急也不变色（颜色只留给悬停面板里的条）。
        let title = NSAttributedString(
            string: text,
            attributes: [.font: valueFont].merging(
                MenuBarInk.attributes(alpha: stale ? 0.4 : (remaining == nil && valueText == nil ? 0.55 : 1)),
                uniquingKeysWith: { $1 }))
        let bar: MenuBarPresentation.Bar? = valueText == nil
            ? .init(fraction: remaining.map { $0 / 100 }, alpha: stale ? 0.35 : 1) : nil
        return MenuBarPresentation(
            segments: [.init(image: image, title: title, bar: bar)],
            signature: "dyn|\(tool.rawValue)|\(text)|\(stale)|\(extraTools)|\(keepAwake)",
            layout: "dyn",
            monochrome: !keepAwake)
    }

    /// 悬停卡的文字版（系统提示的后备、读屏）：工具名；每个窗口「剩余 · 重置倒计时」。
    static func hover(tool: ActivityTool, others: [ActivityTool], windows: [QuotaDialWindow],
                      now: Date) -> StatusHoverContent {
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
        let notes = others.isEmpty ? [] : [L("同时在用：%@", others.map(\.displayName).joined(separator: "、"))]
        return StatusHoverContent(title: tool.displayName, lines: lines, footnotes: notes)
    }

    // MARK: 绘制

    /// 16×16 的单色图形，和 Wi-Fi、电池同一种墨色（`MenuBarInk`）。额度不画在图形上，
    /// 画在图形和数字下方的细条里（见 `MenuBarComposite`、`MenuBarPresentation.Bar`）。
    /// 以前是「细环 + 8.5pt 的中央小图形」：Codex 的云 + >_、豆包的丝带缩到那么小只剩一团块，认不出是谁。
    ///
    /// `muted`：空闲时图形变淡，一眼能和「正在使用」分开。
    /// `bare`：保留的参数（没有额度的工具现在和别的工具一样只画图形，区别在于下面不画细条）。
    static func ringImage(tool: ActivityTool, remaining: Double?, stale: Bool,
                          extraTools: Int, keepAwake: Bool,
                          muted: Bool = false, bare: Bool = false) -> NSImage {
        let side: CGFloat = 16
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            ToolIcons.drawMark(tool, in: rect, alpha: stale ? 0.45 : (muted ? 0.75 : 1))
            // 同时还有别的工具在用：右上角一个小点（细节在悬停面板里）。
            if extraTools > 0 { badge(at: NSPoint(x: side - 2.2, y: side - 2.2), color: MenuBarInk.color) }
            // 保持唤醒开着：右下角一个小绿点。
            if keepAwake { badge(at: NSPoint(x: side - 2.2, y: 2.2), color: .systemGreen) }
            return true
        }
    }

    private static func badge(at center: NSPoint, color: NSColor) {
        let context = NSGraphicsContext.current
        let previous = context?.compositingOperation ?? .sourceOver
        context?.compositingOperation = .clear
        NSBezierPath(ovalIn: NSRect(x: center.x - 3.2, y: center.y - 3.2, width: 6.4, height: 6.4)).fill()
        context?.compositingOperation = previous
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: center.x - 2, y: center.y - 2, width: 4, height: 4)).fill()
    }
}

/// 菜单栏上的墨色。整格交给系统当模板图画时用纯黑（系统只看透明度，按菜单栏深浅和壁纸自己上色，
/// 和 Wi-Fi、电池同一套渲染）；告急带颜色时不能当模板图，就在绘制时取 labelColor。
enum MenuBarInk {
    /// 合成图的绘制回调里临时打开（同一线程、同步执行，嵌套的环图片也读得到）。
    static var templating = false
    static var color: NSColor { templating ? .black : .labelColor }

    /// 文字用墨色时打的标记：模板模式下按这个透明度改成黑色。
    static let alphaKey = NSAttributedString.Key("TokeiMenuInkAlpha")

    static func attributes(alpha: CGFloat) -> [NSAttributedString.Key: Any] {
        [.foregroundColor: alpha >= 1 ? NSColor.labelColor : NSColor.labelColor.withAlphaComponent(alpha),
         alphaKey: alpha]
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
        // 带状态点（保持唤醒 / 额度告急）：模板图不能带颜色，所以改成绘制时取墨色的非模板图。
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            if let symbol {
                let mask = NSImage(size: symbol.size, flipped: false) { r in
                    symbol.draw(in: r)
                    MenuBarInk.color.set()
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


/// 把一份呈现（一到两组「图标 + 文字」）合成菜单栏上的一整张图。
/// 文字和环在同一次绘制里取色，所以数字永远和图标同色（以前文字交给按钮，颜色得提前定死，
/// 菜单栏深浅一变就会图标黑、数字白）。整格只有墨色时交给系统当模板图画（见 `MenuBarInk`）。
enum MenuBarComposite {
    /// 图标和文字之间的空隙。
    static let gap: CGFloat = 4
    /// 两组之间的空隙。
    static let spacing: CGFloat = 10
    static let minHeight: CGFloat = 22
    /// 底部细条：高 2pt，离底边 1pt；有条时图标和文字上移 1.5pt。
    static let barHeight: CGFloat = 2
    static let barInset: CGFloat = 1
    static let barLift: CGFloat = 1.5

    /// 额度细条：轨道淡、填充实，都取菜单栏墨色（模板模式下是纯黑，交给系统上色）。
    /// 窗口已重置（`fraction` 为 nil）只画轨道，免得像「回满」。
    private static func drawBar(_ bar: MenuBarPresentation.Bar, in rect: NSRect) {
        let ink = MenuBarInk.color
        let radius = rect.height / 2
        ink.withAlphaComponent(0.25).setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        guard let fraction = bar.fraction, fraction > 0.004 else { return }
        var fill = rect
        fill.size.width = max(rect.height, rect.width * min(1, fraction))
        ink.withAlphaComponent(bar.alpha).setFill()
        NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill()
    }

    static func image(_ segments: [MenuBarPresentation.Segment], template: Bool) -> NSImage? {
        let parts = segments.filter { $0.image != nil || $0.title.length > 0 }
        guard !parts.isEmpty else { return nil }
        // 只有一个图标、没有文字：原样交给按钮（Tokei 标是模板图，系统自己会按菜单栏染色）。
        if parts.count == 1, parts[0].title.length == 0, let icon = parts[0].image { return icon }
        let titles = parts.map { NSAttributedString(attributedString: $0.title) }
        let icons = parts.map(\.image)
        let widths = zip(icons, titles).map { icon, title -> CGFloat in
            let iconWidth = icon?.size.width ?? 0
            let textWidth = title.length > 0 ? ceil(title.size().width) : 0
            return iconWidth + (icon != nil && title.length > 0 ? gap : 0) + textWidth
        }
        let width = ceil(widths.reduce(0, +) + spacing * CGFloat(parts.count - 1))
        let height = max(minHeight, icons.compactMap { $0?.size.height }.max() ?? 0,
                         titles.map { ceil($0.size().height) }.max() ?? 0)
        // 有细条时，图标和文字整体上移一点，给底部的条让出位置。
        let lift: CGFloat = parts.contains { $0.bar != nil } ? barLift : 0
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            MenuBarInk.templating = template
            defer { MenuBarInk.templating = false }
            var x: CGFloat = 0
            for (index, (icon, title)) in zip(icons, titles).enumerated() {
                let segmentStart = x
                if let icon {
                    let size = icon.size
                    let iconRect = NSRect(x: x, y: ((rect.height - size.height) / 2).rounded() + lift,
                                          width: size.width, height: size.height)
                    if icon.isTemplate {
                        // 模板图画进合成图里不会被系统单独染色，按墨色自己染一次。
                        let ink = MenuBarInk.color
                        NSImage(size: size, flipped: false) { r in
                            icon.draw(in: r)
                            ink.set()
                            r.fill(using: .sourceAtop)
                            return true
                        }.draw(in: iconRect)
                    } else {
                        icon.draw(in: iconRect)
                    }
                    x += size.width + (title.length > 0 ? gap : 0)
                }
                if title.length > 0 {
                    // 按几何算：让数字（≈大写字母高）的中线正对这一格的中心，和环的中心一致。
                    // 整张图一起交给按钮，不经过系统的文字排版，离屏样本和真实菜单栏一模一样。
                    let font = largestFont(in: title)
                    let baseline = ((rect.height - font.capHeight) / 2 * 2).rounded() / 2 + lift
                    inked(title).draw(at: NSPoint(x: x, y: baseline + font.descender))
                    x += ceil(title.size().width)
                }
                if let bar = parts[index].bar {
                    drawBar(bar, in: NSRect(x: segmentStart, y: barInset, width: widths[index], height: barHeight))
                }
                if index < parts.count - 1 { x += spacing }
            }
            return true
        }
        image.isTemplate = template
        image.accessibilityDescription = titles.map(\.string).joined(separator: " ")
        return image
    }

    private static func largestFont(in title: NSAttributedString) -> NSFont {
        var best = MenuBarDynamic.valueFont
        var found = false
        title.enumerateAttribute(.font, in: NSRange(location: 0, length: title.length)) { value, _, _ in
            guard let font = value as? NSFont else { return }
            if !found || font.pointSize > best.pointSize { best = font; found = true }
        }
        return best
    }

    /// 模板模式下，用墨色的文字改成同样透明度的纯黑（系统只看透明度）。
    private static func inked(_ title: NSAttributedString) -> NSAttributedString {
        guard MenuBarInk.templating else { return title }
        let copy = NSMutableAttributedString(attributedString: title)
        copy.enumerateAttribute(MenuBarInk.alphaKey, in: NSRange(location: 0, length: copy.length)) { value, range, _ in
            guard let alpha = value as? CGFloat else { return }
            copy.addAttribute(.foregroundColor, value: NSColor.black.withAlphaComponent(alpha), range: range)
        }
        return copy
    }
}
