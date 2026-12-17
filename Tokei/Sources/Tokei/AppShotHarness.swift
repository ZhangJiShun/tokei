import AppKit
import SwiftUI

// 离屏截图模式:Tokei --shot /path/out.png [--mode cards|quota|dashboard|projects|settings] [--scheme light|dark]
// 加 --usage /path/usage.json 时直接渲染这份数据，不跑采集器——用来看过期、空态这类
// 平时不好凑出来的状态。
enum Shot {
    static var isOffline: Bool { RenderMode.isOfflineShot }

    /// `--menubar-sample`：把菜单栏动态显示的各种状态画在深 / 浅两种菜单栏上，用来检查图标和颜色。
    /// 图标目录用环境变量 TOKEI_ICON_DIR 指过去（没打成 .app 时找不到包内资源）。
    static func menuBarSample(path: String) {
        _ = NSApplication.shared
        // 另外用真实用量数据把动态显示的结果构建一遍，打印出来核对（窗口选择、百分比、悬停提示）。
        if CommandLine.arguments.contains("--with-usage") {
            let usage = UsageFeedLoader.loadSync()
            for choice in DynamicWindowChoice.allCases {
                var settings = DynamicMenuBarSettings()
                settings.window = choice
                for tool in ActivityTool.allCases {
                    let now = Date()
                    let events = [ToolActivityEvent(tool: tool, at: now),
                                  ToolActivityEvent(tool: tool == .claude ? .codex : .claude, at: now.addingTimeInterval(-20))]
                    if let r = MenuBarDynamic.result(usage: usage, events: events, settings: settings, now: now,
                                                     keepAwake: false) {
                        print("[\(choice.rawValue)] \(tool.rawValue): title=\(r.presentation.text)")
                        if choice == .tightest {
                            print(([r.hover.title] + r.hover.lines + r.hover.footnotes).map { "    " + $0 }.joined(separator: "\n"))
                        }
                    }
                }
            }
        }
        struct Sample { var tool: ActivityTool; var remaining: Double?; var stale = false; var extra = 0; var keepAwake = false; var text: String? = nil
            var bar: MenuBarPresentation.Bar? = nil; var warning = false }
        let samples: [Sample] = [
            .init(tool: .claude, remaining: 49), .init(tool: .codex, remaining: 31), .init(tool: .kimicode, remaining: 12),
            .init(tool: .grok, remaining: 76), .init(tool: .claude, remaining: 28), .init(tool: .codex, remaining: 8),
            .init(tool: .claude, remaining: 100), .init(tool: .claude, remaining: 49, extra: 1),
            .init(tool: .codex, remaining: nil), .init(tool: .claude, remaining: 49, stale: true),
            .init(tool: .claude, remaining: 49, keepAwake: true),
            .init(tool: .antigravity, remaining: 62), .init(tool: .antigravity, remaining: 29),
            .init(tool: .workbuddy, remaining: nil, text: "99"), .init(tool: .workbuddy, remaining: nil, text: "1.2万"), // l10n-ignore
            // 豆包额度包：可用点数 + 剩余细条；登录过期写「—」、右下角橙点。
            .init(tool: .doubaowork, remaining: nil, text: "1.4万", bar: .init(fraction: 0.996)), // l10n-ignore
            .init(tool: .doubaowork, remaining: nil, text: "—", bar: .init(fraction: nil), warning: true),
        ]
        let scale: CGFloat = 4
        let cell = NSSize(width: 74, height: 30)
        let backgrounds: [(NSAppearance.Name, NSColor)] = [
            (.aqua, NSColor(srgbRed: 0.93, green: 0.92, blue: 0.95, alpha: 1)),
            (.darkAqua, NSColor(srgbRed: 0.16, green: 0.15, blue: 0.2, alpha: 1)),
        ]
        let width = Int(cell.width * CGFloat(samples.count) * scale)
        let height = Int(cell.height * CGFloat(backgrounds.count) * scale)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { exit(1) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: scale, y: scale)
        for (row, (name, color)) in backgrounds.enumerated() {
            let appearance = NSAppearance(named: name)!
            let y = CGFloat(backgrounds.count - 1 - row) * cell.height
            appearance.performAsCurrentDrawingAppearance {
                color.setFill()
                NSRect(x: 0, y: y, width: cell.width * CGFloat(samples.count), height: cell.height).fill()
                for (column, sample) in samples.enumerated() {
                    let p = MenuBarDynamic.presentation(
                        tool: sample.tool, remaining: sample.remaining, stale: sample.stale, hasUsage: true,
                        extraTools: sample.extra, keepAwake: sample.keepAwake, valueText: sample.text,
                        valueBar: sample.bar, warning: sample.warning)
                    // 和真实菜单栏走同一个合成函数，样本里看到的就是按钮上那张图。
                    if let image = MenuBarComposite.image(p.segments, template: false) {
                        image.draw(at: NSPoint(x: CGFloat(column) * cell.width + 10,
                                               y: y + ((cell.height - image.size.height) / 2).rounded()),
                                   from: .zero, operation: .sourceOver, fraction: 1)
                    }
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
        exit(0)
    }

    /// `--menubar-idle-sample`：把「空闲时」的各种菜单栏样子画在深 / 浅两种菜单栏上，用来检查静音环、告急色、同工具双窗口小字。
    static func menuBarIdleSample(path: String) {
        _ = NSApplication.shared
        func quota(_ source: MenuBarQuotaSource, _ remaining: Double) -> MenuBarMetric {
            MenuBarMetric(kind: .quota(source), value: String(Int(remaining)), remaining: remaining)
        }
        let normal = [quota(.claude5h, 59), quota(.codexWeek, 41)]
        let sameTool = [quota(.claude5h, 59), quota(.claudeWeek, 54)]
        let warn = [quota(.claude5h, 12), quota(.codexWeek, 28)]
        let total = [MenuBarMetric(kind: .total, value: "5.9亿")] // l10n-ignore
        let samples: [MenuBarIdlePlan] = [
            .make(metrics: normal, density: .full, keepAwake: false, hasUsage: true),
            .make(metrics: normal, density: .lowest, keepAwake: false, hasUsage: true),
            .make(metrics: normal, density: .icon, keepAwake: false, hasUsage: true),
            .make(metrics: sameTool, density: .full, keepAwake: false, hasUsage: true),
            .make(metrics: warn, density: .full, keepAwake: false, hasUsage: true),
            .make(metrics: warn, density: .icon, keepAwake: false, hasUsage: true),
            .make(metrics: normal, density: .full, keepAwake: true, hasUsage: true),
            .make(metrics: normal, density: .icon, keepAwake: true, hasUsage: true),
            .make(metrics: total, density: .full, keepAwake: false, hasUsage: true),
            .make(metrics: [], density: .full, keepAwake: false, hasUsage: true),
            .make(metrics: [], density: .full, keepAwake: false, hasUsage: false),
        ]
        let scale: CGFloat = 4
        let cell = NSSize(width: 124, height: 30)
        let backgrounds: [(NSAppearance.Name, NSColor)] = [
            (.aqua, NSColor(srgbRed: 0.93, green: 0.92, blue: 0.95, alpha: 1)),
            (.darkAqua, NSColor(srgbRed: 0.16, green: 0.15, blue: 0.2, alpha: 1)),
        ]
        let width = Int(cell.width * CGFloat(samples.count) * scale)
        let height = Int(cell.height * CGFloat(backgrounds.count) * scale)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { exit(1) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: scale, y: scale)
        for (row, (name, color)) in backgrounds.enumerated() {
            let appearance = NSAppearance(named: name)!
            let y = CGFloat(backgrounds.count - 1 - row) * cell.height
            appearance.performAsCurrentDrawingAppearance {
                color.setFill()
                NSRect(x: 0, y: y, width: cell.width * CGFloat(samples.count), height: cell.height).fill()
                for (column, plan) in samples.enumerated() {
                    let p = MenuBarIdle.presentation(plan: plan)
                    if let image = MenuBarComposite.image(p.segments, template: false) {
                        image.draw(at: NSPoint(x: CGFloat(column) * cell.width + 10,
                                               y: y + ((cell.height - image.size.height) / 2).rounded()),
                                   from: .zero, operation: .sourceOver, fraction: 1)
                    }
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
        exit(0)
    }

    /// 豆包额度包的悬停卡片（正常 / 登录过期），走真实的 `MenuBarDynamic.result`，数字照 2026-11-25 官网页面。
    static func doubaoPackageSamples() -> [MiniPanelContent] {
        let now = Date()
        let epoch = Int(now.timeIntervalSince1970)
        func usage(status: String, updated: Int) -> UsageSnapshot? {
            let zero: [String: Any] = ["sessions": 7, "session_ids": []]
            let empty: [String: Any] = [
                "hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "cached": 0, "reason": 0, "thoughts": 0,
                "tokens": 0, "cost": 0, "models": [], "sessions": 0, "tasks": 0, "completed": 0, "failed": 0]
            let ranges = Dictionary(uniqueKeysWithValues: TimeSpan.allCases.map { ($0.rawValue, empty) })
            var json: [String: Any] = [:]
            for tool in ["codex", "gemini", "grok", "hermes", "openclaw", "opencode"] { json[tool] = ["ranges": ranges] }
            json["claude"] = ["ranges": ranges, "session_name": "", "session_total": 0]
            json["doubaowork"] = [
                "ranges": ["today": zero], "source": "doubaowork-local-cache",
                "quota": ["version": 1, "status": status, "updated": updated, "windows": [], "balance": [
                    "total": 14443, "summaries": [["category": 1, "remaining": 7200], ["category": 3, "remaining": 7243]],
                    "items": [["name": "小豆体验套餐", "category": 1, "used": 0, "total": 7200, "used_percent": 0, // l10n-ignore
                               "end_time_ms": (epoch + 29 * 86400) * 1000, "time_type": 2],
                              ["name": "活动赠送额度", "category": 3, "used": 57, "total": 200, "used_percent": 28.5, // l10n-ignore
                               "end_time_ms": (epoch + 9 * 86400 + 3600) * 1000, "time_type": 2]],
                    "has_more": true]]]
            return (try? JSONSerialization.data(withJSONObject: json)).flatMap { try? UsageSnapshot.decode(from: $0) }
        }
        let events = [ToolActivityEvent(tool: .doubaowork, at: now)]
        return [usage(status: "connected", updated: epoch - 60), usage(status: "login_required", updated: epoch - 19 * 86400)]
            .compactMap { $0 }
            .compactMap { MenuBarDynamic.result(usage: $0, events: events, settings: DynamicMenuBarSettings(), now: now,
                                                keepAwake: false)?.hover.panel }
    }

    /// `--hover-sample`：把菜单栏悬停迷你面板的各种状态（在用 / 空闲两组 / 过期 / 已重置 / 无额度 / 多账号）
    /// 画在浅、深两种底上。毛玻璃模糊离屏画不出，只核对排版、配色和文案。
    static func hoverSample(path: String) {
        _ = NSApplication.shared
        func row(_ id: String, _ title: String, _ remaining: Double?, _ state: MiniPanelContent.Row.State = .fresh,
                 reset: String? = "2h14m", pace: Double? = 0.6, shown: Bool = false,
                 tone: MiniPanelContent.Tone = .ok) -> MiniPanelContent.Row {
            .init(id: id, title: title, remaining: remaining, state: state, resetIn: reset, pace: pace,
                  shown: shown, tone: tone)
        }
        let nowEpoch = Int(Date().timeIntervalSince1970)
        func agyWindow(_ id: String, _ remaining: Double, _ resetIn: Int, _ minutes: Double) -> MiniPanelBuilder.Window {
            .init(id: id, title: id, remaining: remaining, reset: nowEpoch + resetIn, windowMinutes: minutes, stale: false, timeBased: false)
        }
        let agyGroup = MenuBarDynamic.panelGroup(
            tool: .antigravity, status: .inUse,
            windows: [agyWindow("antigravity-gemini-weekly", 62, 5 * 86400, 10080), agyWindow("antigravity-gemini-5h", 71, 9000, 300),
                      agyWindow("antigravity-3p-weekly", 91, 5 * 86400, 10080), agyWindow("antigravity-3p-5h", 97, 14400, 300)],
            shownID: "antigravity-gemini-5h", updated: nil, now: Date())
        let samples: [MiniPanelContent] = [
            MiniPanelContent(groups: [agyGroup], also: []),
            MiniPanelContent(
                groups: [.init(toolID: "claude", name: "Claude Code", status: .inUse, rows: [
                    row("5h", "5 小时", 59, shown: true), row("week", "本周", 54, reset: "3d 4h", pace: 0.5), // l10n-ignore
                    row("fable", "周 · Fable", 12, reset: "3d 4h", pace: 0.5, tone: .crit)])], // l10n-ignore
                verdict: .init(text: "周 · Fable · 预计 1h20m 后用尽", tone: .crit), // l10n-ignore
                also: [.init(toolID: "codex", name: "Codex", remaining: 71), .init(toolID: "antigravity", name: "Antigravity", remaining: 64),
                       .init(toolID: "grok", name: "Grok", remaining: 86),
                       .init(toolID: "workbuddy", name: "WorkBuddy", text: "今日 1.2万 积分")], // l10n-ignore
                footnotes: [.init(text: "保持唤醒已开启")]), // l10n-ignore
            MiniPanelContent(
                groups: [
                    .init(toolID: "codex", name: "Codex", status: .idle, rows: [
                        row("5h", "5 小时", 80), row("week", "本周", 41, reset: "4d 2h", pace: 0.45, shown: true)]), // l10n-ignore
                    .init(toolID: "claude", name: "Claude Code", status: .none, rows: [
                        row("5h", "5 小时", 59, shown: true)]), // l10n-ignore
                ],
                verdict: .init(text: "Codex 本周 · 额度充足，预计可撑到重置", tone: .ok), // l10n-ignore
                footnotes: [.init(text: "多设备同步已连续失败 3 次，请打开设置查看", warning: true)]), // l10n-ignore
            MiniPanelContent(
                groups: [.init(toolID: "codex", name: "Codex", status: .staleReading(minutes: 42), rows: [
                    row("5h", "5 小时", 80, .stale, pace: nil), row("week", "本周", nil, .reset, reset: nil, pace: nil)])]), // l10n-ignore
            MiniPanelContent(
                groups: [.init(toolID: "workbuddy", name: "WorkBuddy", status: .inUse,
                               big: .init(value: "1.2万", label: "今日积分"))]), // l10n-ignore
            MiniPanelContent(
                groups: [.init(toolID: "workbuddy", name: "WorkBuddy", status: .inUse,
                               big: .init(value: "328.6万", label: "今日 token", // l10n-ignore
                                          parts: .init(input: 384_000, output: 71_000, cacheRead: 2_740_000, cacheWrite: 91_000),
                                          footnote: "64 积分 · 48 次请求"))]), // l10n-ignore
            MiniPanelContent(
                groups: [.init(toolID: "doubaowork", name: "Doubao Work", status: .inUse,
                               big: .init(value: "7", label: "今日新建会话", note: "在设置里连接额度后，可显示剩余 %"))]), // l10n-ignore
            MiniPanelContent(
                groups: [.init(toolID: "claude", name: "Claude Code", account: 1, status: .inUse,
                               rows: [row("5h", "5 小时", 59, shown: true), row("week", "本周", 54, reset: "3d 4h", pace: 0.5)], // l10n-ignore
                               otherAccounts: [.init(number: 2, text: "未登录 · 5 小时 88% · 本周 71%")])], // l10n-ignore
                verdict: .init(text: "5 小时 · 额度充足，预计可撑到重置", tone: .ok)), // l10n-ignore
        ]
        let allSamples: [MiniPanelContent] = samples + doubaoPackageSamples()
        let schemes: [ColorScheme] = [.light, .dark]
        let content = VStack(spacing: 0) {
            ForEach(Array(schemes.enumerated()), id: \.offset) { _, scheme in
                HStack(alignment: .top, spacing: 16) {
                    ForEach(Array(allSamples.enumerated()), id: \.offset) { _, sample in
                        MiniPanelSampleCell(content: sample)
                    }
                }
                .padding(16)
                .background(scheme == .dark ? Color(red: 0.16, green: 0.15, blue: 0.2) : Color(red: 0.93, green: 0.92, blue: 0.95))
                .environment(\.colorScheme, scheme)
            }
        }
        MainActor.assumeIsolated {
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            _ = ImageExport.writePNG(renderer.nsImage, to: path)
        }
        exit(0)
    }

    /// 截图用的数据：加 `--usage /path/usage.json` 就直接渲染这份数据（不跑采集器），
    /// 否则跑一遍采集器读本机真实数据。
    static func loadUsageForShot() -> UsageSnapshot? {
        if let idx = CommandLine.arguments.firstIndex(of: "--usage"),
           CommandLine.arguments.count > idx + 1 {
            let url = URL(fileURLWithPath: CommandLine.arguments[idx + 1])
            do {
                return try UsageSnapshot.decode(from: Data(contentsOf: url))
            } catch {
                fputs("Tokei --usage: \(error)\n", stderr)
                return nil
            }
        }
        return nil
    }

    /// `--panel-shape`：把真实面板按窗口的轮廓（四角同一圆角）裁出来，放在一条模拟菜单栏下面，
    /// 用来检查顶角、底角的样子。
    /// `--backdrop-layer --skin wed --scheme light --shot out.png`：把真实窗口用的背景动画层（SkinLayerView，
    /// 系统动画引擎播放的那一层）按 380 × 700 画成一张图，检查它和静态版（SkinBackdrop）画的是不是一样。
    /// 画的是各图层动画的第一帧（模型值）；动起来的样子要装包后看。
    static func backdropLayer(path: String) {
        _ = NSApplication.shared
        let dark = !(CommandLine.arguments.firstIndex(of: "--scheme").map { CommandLine.arguments[$0 + 1] == "light" } ?? false)
        let view = SkinLayerView(frame: NSRect(x: 0, y: 0, width: 380, height: 700))
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        view.skin = SkinRuntime.current
        view.layout()
        guard let layer = view.layer,
              let ctx = CGContext(data: nil, width: 760, height: 1400, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(1) }
        // 底下垫一层近似的毛玻璃色，看得出半透明的皮肤底色。
        ctx.setFillColor(dark ? CGColor(gray: 0.16, alpha: 1) : CGColor(gray: 0.94, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 760, height: 1400))
        ctx.scaleBy(x: 2, y: 2)
        // 单独渲染一个图层时，它自己的「y 向下」翻转不生效（窗口里由上层合成时才翻）；这里手动翻过来，和窗口里看到的一致。
        if layer.isGeometryFlipped {
            ctx.translateBy(x: 0, y: 700)
            ctx.scaleBy(x: 1, y: -1)
        }
        layer.render(in: ctx)
        if let image = ctx.makeImage(),
           let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
        exit(0)
    }

    static func panelShape(path: String, scheme: ColorScheme) {
        RenderMode.offscreen = true
        NewsStore.networkDisabled = true
        NSApp.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        let usage = loadUsageForShot()
        MainActor.assumeIsolated {
            let store = Store(offline: isOffline)
            store.usage = usage
            store.lastUpdated = L("预览")
            let content = PanelRoot(store: store, scrollsContent: false)
                .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            guard let rendered = renderer.cgImage else { exit(1) }
            // ImageRenderer 会在图片顶部 / 底部留透明边：先裁到有内容的范围，面板顶边才真正贴着菜单栏。
            let panel: CGImage = {
                guard let provider = rendered.dataProvider, let data = provider.data,
                      let bytes = CFDataGetBytePtr(data), rendered.bitsPerPixel == 32 else { return rendered }
                let rowBytes = rendered.bytesPerRow
                func rowIsEmpty(_ y: Int) -> Bool {
                    for x in stride(from: 0, to: rendered.width, by: 4) where bytes[y * rowBytes + x * 4 + 3] != 0 { return false }
                    return true
                }
                var top = 0, bottom = rendered.height - 1
                while top < bottom, rowIsEmpty(top) { top += 1 }
                while bottom > top, rowIsEmpty(bottom) { bottom -= 1 }
                return rendered.cropping(to: CGRect(x: 0, y: top, width: rendered.width, height: bottom - top + 1)) ?? rendered
            }()
            let w = panel.width, h = panel.height
            let bar = 48, margin = 40          // 菜单栏 24pt、四周留的桌面（2x 像素）
            let cs = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(data: nil, width: w + margin * 2, height: h + bar + margin, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { exit(1) }
            // 桌面
            let desk = scheme == .light
                ? [CGColor(red: 0.95, green: 0.89, blue: 0.84, alpha: 1), CGColor(red: 0.84, green: 0.89, blue: 0.96, alpha: 1)]
                : [CGColor(red: 0.17, green: 0.14, blue: 0.28, alpha: 1), CGColor(red: 0.08, green: 0.16, blue: 0.32, alpha: 1)]
            if let gradient = CGGradient(colorsSpace: cs, colors: desk as CFArray, locations: [0, 1]) {
                ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: CGFloat(h + bar + margin)),
                                       end: CGPoint(x: CGFloat(w + margin * 2), y: 0), options: [])
            }
            // 面板：按窗口轮廓裁切，顶边贴在菜单栏下沿
            ctx.saveGState()
            ctx.translateBy(x: CGFloat(margin), y: 0)
            ctx.addPath(PanelContainerView.maskPath(
                in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)),
                radius: PanelContainerView.cornerRadius * 2))
            ctx.clip()
            ctx.draw(panel, in: CGRect(x: 0, y: 0, width: w, height: h))
            ctx.restoreGState()
            // 菜单栏
            ctx.setFillColor(scheme == .light ? CGColor(gray: 1, alpha: 0.62) : CGColor(gray: 0.08, alpha: 0.6))
            ctx.fill(CGRect(x: 0, y: h, width: w + margin * 2, height: bar + margin))
            if let image = ctx.makeImage(),
               let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
            }
        }
        exit(0)
    }

    /// `--page-shot`：走和真实相机按钮同一条路径（把面板放进真实的 NSHostingView，等数据加载完，
    /// 再套上「分享版」截下来），用来检查复制页面图的成品。和 `--shot` 的区别是数据页、项目页的内容
    /// 是加载完的，不是骨架屏。
    static func pageShot(path: String, card: String? = nil) {
        _ = NSApplication.shared
        RenderMode.offscreen = true
        RenderMode.realWindowShot = true
        NewsStore.networkDisabled = true
        var scheme: ColorScheme = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
        if let i = CommandLine.arguments.firstIndex(of: "--scheme"), CommandLine.arguments.count > i + 1 {
            scheme = CommandLine.arguments[i + 1] == "light" ? .light : .dark
        }
        NSApp.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        let usage = loadUsageForShot()
        OffscreenRender.suppressTips = true
        MainActor.assumeIsolated {
            let store = Store(offline: isOffline)
            store.usage = usage
            store.lastUpdated = L("更新 %@", DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short))
            // 窗口高度默认 640（和真实面板一样的画布），逼出滚动；--window-height 可改。
            var windowHeight: CGFloat = 640
            if let i = CommandLine.arguments.firstIndex(of: "--window-height"), CommandLine.arguments.count > i + 1,
               let h = Double(CommandLine.arguments[i + 1]) { windowHeight = CGFloat(h) }
            let layout = PanelSizingContext(contentSize: CGSize(width: Theme.panelWidth, height: windowHeight))
            if CommandLine.arguments.contains("--lazy-test") {
                // 合成的懒加载列表：检查「先滚一遍再截」能截到没滚到过的行。
                let lazyHost = NSHostingView(rootView: ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(0..<60, id: \.self) { Text("Row \($0)").frame(maxWidth: .infinity, alignment: .leading).padding(6).background(Color.blue.opacity(0.2)) }
                    }.padding(8)
                }.frame(width: Theme.panelWidth, height: windowHeight))
                lazyHost.sizingOptions = []
                let lazyWindow = PanelWindow()
                lazyWindow.setContentSize(NSSize(width: Theme.panelWidth, height: windowHeight))
                lazyWindow.alphaValue = 0
                lazyWindow.contentView = PanelContainerView(content: lazyHost)
                lazyWindow.orderFrontRegardless()
                RunLoop.current.run(until: Date().addingTimeInterval(1))
                guard let image = PageShareImage.snapshotBody(host: lazyHost),
                      ImageExport.writePNG(image, to: path) else { exit(1) }
                exit(0)
            }
            let host = NSHostingView(rootView: PanelRoot(store: store, layout: layout))
            host.sizingOptions = []
            store.snapshotHost = host
            // 和真实面板一样的窗口（无边框 NSPanel）；放在屏幕上的真实位置，但完全透明，用户看不到。
            let window = PanelWindow()
            window.setContentSize(NSSize(width: Theme.panelWidth, height: windowHeight))
            window.setFrameOrigin(NSPoint(x: 120, y: 120))
            window.alphaValue = 0
            window.contentView = PanelContainerView(content: host)
            window.orderFrontRegardless()
            func spin(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
            spin(4)  // 数据页、项目页的内容是异步加载的
            var image: NSImage?
            var finished = false
            let modeName = CommandLine.arguments.firstIndex(of: "--mode").flatMap { CommandLine.arguments.indices.contains($0 + 1) ? CommandLine.arguments[$0 + 1] : nil } ?? "cards"
            let context = PageShareImage.Context(
                tint: Theme.accent, label: modeName == "cards" ? TimeSpan.today.label : modeName,
                footer: [L("Tokei · 知度"), UsageDigestBuilder.updatedCaption(store.lastUpdated)]
                    .compactMap { $0 }.joined(separator: " · "))
            if let card {
                image = PageShareImage.captureCard(id: card, host: host, store: store, context: context)
            } else {
                PageShareImage.capture(host: host, store: store, context: context) { image = $0; finished = true }
                while !finished { spin(0.05) }
            }
            guard let image, let png = ImageExport.pngData(from: image) else {
                fputs("Tokei --page-shot: render failed\n", stderr)
                exit(1)
            }
            do { try png.write(to: URL(fileURLWithPath: path)) } catch {
                fputs("Tokei --page-shot: \(error)\n", stderr)
                exit(1)
            }
        }
        exit(0)
    }

    static func run(path: String) {
        if CommandLine.arguments.contains("--menubar-sample") { menuBarSample(path: path) }
        if CommandLine.arguments.contains("--menubar-idle-sample") { menuBarIdleSample(path: path) }
        if CommandLine.arguments.contains("--hover-sample") { hoverSample(path: path) }
        if CommandLine.arguments.contains("--backdrop-layer") { backdropLayer(path: path) }
        if CommandLine.arguments.contains("--panel-shape") {
            _ = NSApplication.shared
            var scheme: ColorScheme = .dark
            if let i = CommandLine.arguments.firstIndex(of: "--scheme"), CommandLine.arguments.count > i + 1 {
                scheme = CommandLine.arguments[i + 1] == "light" ? .light : .dark
            }
            panelShape(path: path, scheme: scheme)
        }
        _ = NSApplication.shared
        RenderMode.offscreen = true
        NewsStore.networkDisabled = true
        // --scheme light|dark：指定外观；不写就跟随当前系统外观。
        var scheme: ColorScheme = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
        if let i = CommandLine.arguments.firstIndex(of: "--scheme"), CommandLine.arguments.count > i + 1 {
            scheme = CommandLine.arguments[i + 1] == "light" ? .light : .dark
        }
        NSApp.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        let usage = loadUsageForShot()
        // --reset-feed [codex|antigravity|claude|grok-bot=]<json>（可写多次，不写前缀算 codex）：
        // 用固定的 AIHOT 公告数据渲染「额外重置」胶囊、角标和卡片，不联网。
        for (idx, arg) in CommandLine.arguments.enumerated() where arg == "--reset-feed" && CommandLine.arguments.count > idx + 1 {
            let value = CommandLine.arguments[idx + 1]
            var source = ResetSource.codex
            var path = value
            if let eq = value.firstIndex(of: "="), let named = ResetSource(rawValue: String(value[..<eq])) {
                source = named
                path = String(value[value.index(after: eq)...])
            }
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                ResetMonitor.shared(source).usePreview(try ResetFeed.decode(data))
                PanelRoot.resetPreviewSources.insert(source)
            } catch {
                fputs("Tokei --reset-feed \(source.slug): \(error)\n", stderr)
            }
        }
        // --news-fixture <目录> [--news-section daily] [--news-new 6,8] [--news-offline]：
        // 用目录里的 hot.json、dailies.json、daily-<日期>.json、story-<id>.json（AIHOT /api/v1 原样）渲染资讯页，不联网。
        if let idx = CommandLine.arguments.firstIndex(of: "--news-fixture"), CommandLine.arguments.count > idx + 1 {
            let dir = URL(fileURLWithPath: CommandLine.arguments[idx + 1], isDirectory: true)
            do {
                let hot = try NewsDecoding.hot(Data(contentsOf: dir.appendingPathComponent("hot.json")))
                let dates = try NewsDecoding.archive(Data(contentsOf: dir.appendingPathComponent("dailies.json")))
                var dailies: [String: DailyReport] = [:]
                for date in dates {
                    if let data = try? Data(contentsOf: dir.appendingPathComponent("daily-\(date).json")) {
                        dailies[date] = try NewsDecoding.daily(data)
                    }
                }
                var digests: [String: [String]] = [:]
                for id in hot.compactMap(\.storyPublicId) {
                    if let data = try? Data(contentsOf: dir.appendingPathComponent("story-\(id).json")) {
                        digests[id] = try NewsDecoding.story(data).paragraphs
                    }
                }
                var newIDs: Set<String> = []
                if let n = CommandLine.arguments.firstIndex(of: "--news-new"), CommandLine.arguments.count > n + 1 {
                    let ranks = Set(CommandLine.arguments[n + 1].split(separator: ",").compactMap { Int($0) })
                    newIDs = Set(hot.filter { ranks.contains($0.rank) }.map(\.id))
                }
                let fetchedAt = hot.compactMap(\.latestAt).max() ?? Date()
                NewsStore.shared.usePreview(hot: hot, digests: digests, dates: dates, dailies: dailies, newIDs: newIDs,
                                            fetchedAt: fetchedAt, offline: CommandLine.arguments.contains("--news-offline"))
            } catch {
                fputs("Tokei --news-fixture: \(error)\n", stderr)
            }
            if let s = CommandLine.arguments.firstIndex(of: "--news-section"), CommandLine.arguments.count > s + 1,
               let section = NewsSection(rawValue: CommandLine.arguments[s + 1]) {
                PanelRoot.initialNewsSection = section
            }
        }
        // --update-tag <版本号> [--update-skipped]：渲染「有新版本」/「已跳过」，不联网。
        if let idx = CommandLine.arguments.firstIndex(of: "--update-tag"),
           CommandLine.arguments.count > idx + 1 {
            Updater.shared.usePreview(tag: CommandLine.arguments[idx + 1],
                                      skipped: CommandLine.arguments.contains("--update-skipped"))
        }
        OffscreenRender.suppressTips = true
        defer { OffscreenRender.suppressTips = false }
        MainActor.assumeIsolated {
            let store = Store(offline: isOffline)
            store.usage = usage
            store.lastUpdated = L("预览")
            let content: AnyView
            if CommandLine.arguments.contains("--wrapped-sample") {
                // 数据页的内容是异步加载的，离屏截图里是空的；这个样本只用来检查「回顾」页的排版。
                var d = RecapData()
                d.total_tokens = 17_430_000_000; d.total_cost = 8537.21; d.cost_cny = 1.05
                d.active_days = 134; d.streak_cur = 33; d.streak_max = 41
                d.busiest = WrappedBusiest(date: "2026-09-26", tokens: 1_090_000_000)
                d.top_model = WrappedModel(name: "GPT-5.6 Luna (Codex)", tokens: 9_000_000_000)
                d.first_day = "2026-03-23"
                d.hours = (0..<24).map { ($0 * 37) % 90 + 5 }
                // 离屏渲染画不出 ScrollView 的内容，所以这里不套滚动视图。
                content = AnyView(
                    RecapView(data: d, period: .constant(.all))
                        .padding(Theme.outerPad)
                        .frame(width: Theme.panelWidth, alignment: .top)
                        .background { OffscreenGlass() }
                        .environment(\.colorScheme, scheme))
            } else {
                content = AnyView(PanelRoot(store: store, scrollsContent: false)
                    .environment(\.colorScheme, scheme))
            }
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            if let cg = renderer.cgImage, let png = ImageExport.pngData(from: cg) {
                try? png.write(to: URL(fileURLWithPath: path))
            }
        }
        exit(0)
    }
}

// 单张工具卡的分享图（卡片里的小相机）：和真实按钮同一条路径——总览里展开这张卡，从真实窗口截下来。
// Tokei --share-shot out.png --tool gemini [--usage fixture.json] [--scheme light|dark]
enum ShareShot {
    static func run(path: String) {
        guard let toolIdx = CommandLine.arguments.firstIndex(of: "--tool"),
              CommandLine.arguments.count > toolIdx + 1 else {
            fputs("Tokei --share-shot: missing --tool <id>\n", stderr)
            exit(1)
        }
        let toolID = CommandLine.arguments[toolIdx + 1]
        PanelRoot.initialExpandedTools.insert(toolID)
        Shot.pageShot(path: path, card: toolID)
    }
}

// 应用图标（.icns 的每一张都从这里画）：珊瑚渐变圆角方块 + 自绘秒表（BrandMark）。
// 1024 画布里方块 824、四周留阴影；比 64 像素小的几张用加粗版，见 AppIconRenderer。
struct LogoView: View {
    var style: BrandMark.Style = .detail

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 185, style: .continuous)
        let compact = style == .compact
        ZStack {
            ZStack {
                shape.fill(Theme.brand)
                shape.fill(LinearGradient(colors: [.white.opacity(0.16), .clear],
                                          startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.45)))
                shape.strokeBorder(.white.opacity(0.22), lineWidth: 3)
                BrandMarkShape(style: style)
                    .fill(.white)
                    .frame(width: compact ? 572 : 500, height: compact ? 572 : 500)
                    .shadow(color: Color(red: 0.54, green: 0.18, blue: 0.12).opacity(compact ? 0 : 0.16), radius: 5, y: 6)
            }
            .frame(width: 824, height: 824)
            .shadow(color: .black.opacity(0.28), radius: 34, y: 20)
        }
        .frame(width: 1024, height: 1024)
    }
}

/// `Tokei --make-icon out.png`：画一张 1024 的图标。
/// `Tokei --make-iconset AppIcon.iconset`：画齐 .icns 要的 10 张（再用 `iconutil -c icns` 打包）。
enum AppIconRenderer {
    static func run(path: String) {
        _ = NSApplication.shared
        MainActor.assumeIsolated { write(LogoView(), pixels: 1024, to: path) }
        exit(0)
    }

    static func runIconset(dir: String) {
        _ = NSApplication.shared
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        MainActor.assumeIsolated {
            for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
                let pixels = points * scale
                let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
                write(LogoView(style: pixels < 64 ? .compact : .detail), pixels: pixels, to: dir + "/" + name)
            }
        }
        exit(0)
    }

    @MainActor private static func write(_ view: LogoView, pixels: Int, to path: String) {
        let r = ImageRenderer(content: view)
        r.scale = CGFloat(pixels) / 1024
        guard let cg = r.cgImage,
              let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
            fputs("Tokei: 图标渲染失败 \(path)\n", stderr)
            return
        }
        try? png.write(to: URL(fileURLWithPath: path))
    }
}

