import AppKit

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

    /// 立即光栅化为 64×64pt @2x（128×128 像素）实体位图，避免懒绘图闭包把 1024×1024 原图永久锁在 appCache 里。
    private static func rasterized64(_ draw: (NSRect) -> Void) -> NSImage {
        autoreleasepool {
            let ptSize = NSSize(width: 64, height: 64)
            let pxSide = 128
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pxSide,
                pixelsHigh: pxSide,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else {
                return NSImage(size: ptSize)
            }
            rep.size = ptSize
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = ctx
                ctx.imageInterpolation = .high
                draw(NSRect(origin: .zero, size: ptSize))
                ctx.flushGraphics()
            }
            NSGraphicsContext.restoreGraphicsState()
            let image = NSImage(size: ptSize)
            image.addRepresentation(rep)
            return image
        }
    }

    static func rasterizedPreviewForTest(_ raw: NSImage) -> NSImage {
        largestRendition(of: raw)
    }

    /// 始终从最大的那张图缩放：有的 App（如 Grok）自带的 icns 里 16、32、48 这几个小尺寸本身就是坏的，
    /// 画到 12pt 时系统会取到它们，显示成彩色噪点。
    private static func largestRendition(of icon: NSImage) -> NSImage {
        guard let big = icon.representations.max(by: { $0.pixelsWide < $1.pixelsWide }), big.pixelsWide >= 256
        else { return icon }
        return rasterized64 { rect in big.draw(in: rect) }
    }

    /// macOS App 图标的形状：画布 1024 里留边 100、圆角约为边长的 22.5%。
    private static func masked(_ raw: NSImage) -> NSImage {
        rasterized64 { rect in
            let inset = rect.width * 100 / 1024
            let body = rect.insetBy(dx: inset, dy: inset)
            NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225).addClip()
            raw.draw(in: body)
        }
    }

    /// 没有 App 图标时：彩色图放进白色圆角方块，大小和 App 图标一致。
    private static func tile(_ image: NSImage?) -> NSImage {
        rasterized64 { rect in
            let inset = rect.width * 100 / 1024
            let body = rect.insetBy(dx: inset, dy: inset)
            let path = NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225)
            NSColor.white.setFill()
            path.fill()
            NSColor.black.withAlphaComponent(0.08).setStroke()
            path.lineWidth = 1
            path.stroke()
            image?.draw(in: body.insetBy(dx: body.width * 0.16, dy: body.width * 0.16))
        }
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

