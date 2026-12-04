import SwiftUI
import AppKit

/// 复制页面图：把面板此刻显示的这一页复制成一张完整的图。
///
/// 页面内容直接取自面板——取滚动区的整个内容区（`documentView` 的全部范围，没滚出来的部分也在），
/// 所以页面以后怎么改、数据页 / 项目页异步加载好的内容，图里都跟着。头部（品牌 + 页面名小标签）、
/// 落款、背景渐变另外画：这几样面板里本来就不在滚动区里，而且真实毛玻璃截不下来，要换成不透明的近似底。
/// 高度由 AppKit 直接给出（内容区的高度），不依赖 SwiftUI 自己报尺寸。
enum PageShareImage {
    /// 单张图最高多少点（再长的页面，比如项目很多的项目页，只截到这里）。
    static let maxHeight: CGFloat = 6000

    struct Context {
        var tint: Color     // 背景渐变的工具色（和面板当前的背景一致）
        var label: String   // 右上角小标签：总览写时间范围，其他页写页面名
        var footer: String  // 落款
    }

    @MainActor
    static func copy(host: NSView, store: Store, context: Context, completion: @escaping (Bool) -> Void) {
        capture(host: host, store: store, context: context) { image in
            ImageExport.writeToPasteboardAsync(image, completion: completion)
        }
    }

    /// 截图期间页面里的邮箱打码、操作控件隐藏：换装、截图、换回都在同一个主线程调用里同步做完，
    /// 中间不让系统提交画面，所以屏幕上看不到这一闪。
    @MainActor
    static func capture(host: NSView, store: Store, context: Context, completion: @escaping (NSImage?) -> Void) {
        setCapture(true, store: store)
        host.layoutSubtreeIfNeeded()
        let body = snapshotBody(host: host)
        setCapture(false, store: store)
        host.layoutSubtreeIfNeeded()
        guard let body else { return completion(nil) }
        let dark = host.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        completion(compose(body: body, context: context, dark: dark))
    }

    /// 页面滚动区的完整内容。一屏一屏往下滚、每滚一屏截一段、最后拼起来：懒加载的区块
    /// （LazyVGrid / LazyVStack）只有在屏幕上时才会生成，滚过去就释放，所以不能一次截整个内容区。
    /// 滚动、截图、滚回原位都在同一个主线程调用里同步完成，屏幕上看不到滚动。
    @MainActor
    static func snapshotBody(host: NSView) -> NSImage? {
        guard let scroll = shownPageScroll(in: host) ?? pageScrollView(in: host), let doc = scroll.documentView else { return nil }
        let clip = scroll.contentView
        let saved = clip.bounds.origin
        let viewport = max(clip.bounds.height, 1)
        let width = doc.bounds.width
        func scrollTo(_ y: CGFloat) {
            clip.scroll(to: NSPoint(x: saved.x, y: y))
            scroll.reflectScrolledClipView(clip)
            host.layoutSubtreeIfNeeded()
        }
        func rect(y: CGFloat, height: CGFloat) -> NSRect {
            NSRect(x: 0, y: doc.isFlipped ? y : doc.bounds.height - y - height, width: width, height: height)
        }
        var slices: [(y: CGFloat, height: CGFloat, image: CGImage)] = []
        var scale: CGFloat = 2
        var position: CGFloat = 0
        var index: CGFloat = 0
        while true {
            // 页面高度会随懒加载内容生成而变，每一步都重新量。
            let total = min(doc.bounds.height, maxHeight)
            // 最后一段贴着底部（滚动条滚不过头），和上一段有重叠，画上去的内容是一样的。
            position = min(index * viewport, max(0, total - viewport))
            scrollTo(position)
            let height = min(viewport, total - position)
            let r = rect(y: position, height: height)
            if height > 0, let rep = captureRep(for: r) {
                doc.cacheDisplay(in: r, to: rep)
                if let cg = rep.cgImage {
                    slices.append((position, height, cg))
                    scale = CGFloat(cg.width) / width
                }
            }
            if position + viewport >= total { break }
            index += 1
        }
        scrollTo(saved.y)
        let total = min(doc.bounds.height, maxHeight)
        guard width > 0, total > 0, !slices.isEmpty,
              let context = CGContext(
                data: nil, width: Int((width * scale).rounded()), height: Int((total * scale).rounded()),
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let canvasHeight = CGFloat(context.height)
        var drawnUntil: CGFloat = 0
        for slice in slices {
            // 最后一段和上一段有重叠：只画没画过的部分，否则半透明的底色会叠两遍。
            let skip = max(0, drawnUntil - slice.y)
            guard skip < slice.height,
                  let part = slice.image.cropping(to: CGRect(
                    x: 0, y: (skip * scale).rounded(),
                    width: CGFloat(slice.image.width),
                    height: CGFloat(slice.image.height) - (skip * scale).rounded())) else { continue }
            // CGContext 原点在左下角。
            let y = canvasHeight - (slice.y + slice.height) * scale
            context.draw(part, in: CGRect(x: 0, y: y, width: CGFloat(part.width), height: CGFloat(part.height)))
            drawnUntil = slice.y + slice.height
        }
        guard let image = context.makeImage() else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: width, height: total))
    }

    /// 截取用的位图：按分享图的倍数（3 倍）直接画，而不是用窗口自己的 2 倍——那样贴进合成图时要再放大，
    /// 文字发虚（2026-11-04 用户反馈）。
    private static func captureRep(for rect: NSRect) -> NSBitmapImageRep? {
        let scale = UsageShareImage.renderScale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                   pixelsWide: Int((rect.width * scale).rounded()),
                                   pixelsHigh: Int((rect.height * scale).rounded()),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        rep?.size = rect.size
        return rep
    }

    @MainActor
    private static func setCapture(_ on: Bool, store: Store) {
        // 进出分享版都不做动画，否则会拍到过渡中的一帧。
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { store.captureMode = on }
    }

    /// 正在显示的那一页报上来的滚动区（见 `PageScrollMarker`）。2026-12-04 起常驻页藏在后面时也还在窗口里（透明、
    /// 不能点），按视图树找第一个会截到藏着的页，所以先认它；它不在这个窗口里（比如截图检查另建的窗口）再退回按树找。
    @MainActor
    private static func shownPageScroll(in host: NSView) -> NSScrollView? {
        guard let scroll = shownScroll, scroll.documentView != nil, scroll.isDescendant(of: host) else { return nil }
        return scroll
    }

    /// 正在显示的那一页的滚动区，由 `PageScrollMarker` 更新。
    static weak var shownScroll: NSScrollView?

    /// 页面的滚动视图（SwiftUI 的 ScrollView 在 macOS 上是 NSScrollView）。只在没有 `shownScroll` 时兜底用。
    @MainActor
    private static func pageScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.documentView != nil, scroll.frame.width > 200 { return scroll }
        for sub in view.subviews { if let found = pageScrollView(in: sub) { return found } }
        return nil
    }

    /// 头部 + 页面内容 + 落款，放在面板同款的背景上，四角裁成面板的圆角（圆角外是透明的，
    /// 白底的聊天 / 文档里会显示成白色，深色的底板上则是干净的）。
    @MainActor
    private static func compose(body: NSImage, context: Context, dark: Bool) -> NSImage? {
        let renderer = ImageRenderer(
            content: PageShareCanvas(content: body, context: context)
                .environment(\.colorScheme, dark ? .dark : .light))
        // 和单个工具的分享图同一个倍数；页面内容本身是从窗口截下来的（屏幕的 2 倍），头部、落款、背景按 3 倍画。
        let scale = UsageShareImage.renderScale
        renderer.scale = scale
        guard let cg = renderer.cgImage else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / scale, height: CGFloat(cg.height) / scale))
    }
}

private struct PageShareCanvas: View {
    var content: NSImage
    var context: PageShareImage.Context

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                PanelBrandLabel()
                Spacer(minLength: 0)
                SharePill(text: context.label)
            }
            .padding(.horizontal, Theme.outerPad)
            .padding(.top, 10)
            .padding(.bottom, 6)
            Image(nsImage: content)
                .resizable()
                .frame(width: content.size.width, height: content.size.height)
            Text(context.footer)
                .font(.num(Theme.fontSize(10)))
                .foregroundStyle(Theme.tTertiary)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
        }
        .frame(width: content.size.width)
        .background { PanelBackdrop(tint: context.tint, opaqueBase: true, skin: SkinRuntime.current) }
        .shareImageShape()
    }
}

/// 放进每一页滚动内容的背景里：所在的页正在显示时，把外面的滚动视图报给「复制页面图」（`PageShareImage.shownScroll`）。
/// 和 `TabBarScrollProbe`、`SkinSceneAnchor` 一样认 `tokeiPageActive`，在进窗口、每次布局时都上报。
struct PageScrollMarker: NSViewRepresentable {
    func makeNSView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.active = context.environment.tokeiPageActive
        return view
    }

    func updateNSView(_ view: MarkerView, context: Context) {
        view.active = context.environment.tokeiPageActive
        view.report()
    }

    final class MarkerView: NSView {
        /// 所在的页是不是正在显示：藏在后面的常驻页、后面正在搭的下一页都不报。
        var active = true

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            report()
        }

        override func layout() {
            super.layout()
            report()
        }

        func report() {
            guard active, window != nil, let scroll = enclosingScrollView, PageShareImage.shownScroll !== scroll else { return }
            PageShareImage.shownScroll = scroll
        }
    }
}
