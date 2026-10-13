import Foundation
import CoreGraphics

enum PanelFontSize: String, CaseIterable, Identifiable {
    case small
    case large

    static let defaultsKey = "panelFontSize"

    var id: String { rawValue }
    var label: String { self == .small ? L("小") : L("大") }
    var scale: CGFloat { self == .small ? 1 : 1.12 }

    static var current: PanelFontSize {
        let raw = UserDefaults.standard.string(forKey: defaultsKey) ?? small.rawValue
        return PanelFontSize(rawValue: raw) ?? .small
    }

    /// 面板里任何文字的下限（缩放之后）。再小的字在 Retina 屏上也难辨认。
    static let minimumPoints: CGFloat = 8.5

    static func scaled(_ points: CGFloat) -> CGFloat {
        max(points * current.scale, minimumPoints)
    }
}
