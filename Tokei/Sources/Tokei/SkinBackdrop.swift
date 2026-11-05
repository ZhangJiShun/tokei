import SwiftUI

// 七曜皮肤背景的静态版：给离屏截图、复制页面图、复制单个工具图用。
// 真实窗口里的背景由 SkinLayerView（SkinLayerBackdrop.swift）交给系统动画引擎播放；
// 这里把同一套场景（SkinScenes.swift）取第一帧画成一张图，所以两边永远长得一样。

struct SkinBackdrop: View {
    var skin: PanelSkin
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            if let image = SkinSnapshotCache.image(skin: skin, dark: scheme == .dark, size: geo.size) {
                Image(decorative: image, scale: 2)
                    .resizable()
                    .frame(width: geo.size.width, height: geo.size.height)
            }
        }
    }
}

/// 同一套皮肤、外观、尺寸只画一次。
enum SkinSnapshotCache {
    private static var cache: [String: CGImage] = [:]

    static func image(skin: PanelSkin, dark: Bool, size: CGSize) -> CGImage? {
        guard skin != .glass, size.width >= 1, size.height >= 1 else { return nil }
        let key = "\(skin.rawValue)|\(dark)|\(Int(size.width))x\(Int(size.height))"
        if let hit = cache[key] { return hit }
        guard let made = SkinSceneComposer.snapshot(skin: skin, dark: dark, size: size) else { return nil }
        if cache.count > 24 { cache.removeAll() }
        cache[key] = made
        return made
    }
}
