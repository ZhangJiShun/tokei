import AppKit
import Foundation

/// Single Source of Truth for CGImage/NSImage -> PNG encoding and full-pixel pasteboard export.
/// Encodes directly from CGImage without an intermediate NSImage -> TIFF -> NSBitmapImageRep round-trip.
enum ImageExport {
    static func pngData(from cgImage: CGImage) -> Data? {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = NSSize(width: cgImage.width, height: cgImage.height)
        return rep.representation(using: .png, properties: [:])
    }

    static func pngData(from image: NSImage?) -> Data? {
        guard let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return pngData(from: cg)
    }

    /// 放进剪贴板的图按「像素尺寸」标注（72 DPI），避免微信、飞书等按 144 DPI 缩半后再放大发糊。
    static func fullPixelImage(_ image: NSImage) -> NSImage? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        let pixels = NSSize(width: cg.width, height: cg.height)
        rep.size = pixels
        let full = NSImage(size: pixels)
        full.addRepresentation(rep)
        return full
    }

    @discardableResult
    static func writePNG(_ image: NSImage?, to path: String) -> Bool {
        guard let data = pngData(from: image) else { return false }
        return (try? data.write(to: URL(fileURLWithPath: path))) != nil
    }

    @MainActor
    static func writeToPasteboard(_ image: NSImage?) -> Bool {
        guard let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return false }
        let rep = NSBitmapImageRep(cgImage: cg)
        let pixels = NSSize(width: cg.width, height: cg.height)
        rep.size = pixels
        let full = NSImage(size: pixels)
        full.addRepresentation(rep)

        let pb = NSPasteboard.general
        pb.clearContents()
        var ok = pb.writeObjects([full])
        if let data = rep.representation(using: .png, properties: [:]) {
            ok = pb.setData(data, forType: .png) || ok
        }
        return ok
    }

    /// 后台线程直接从 CGImage 编 TIFF + PNG，再回主线程写剪贴板，避免几千像素高的整页图卡住主线程。
    @MainActor
    static func writeToPasteboardAsync(_ image: NSImage?, completion: @escaping (Bool) -> Void) {
        guard let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return completion(false)
        }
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
}
