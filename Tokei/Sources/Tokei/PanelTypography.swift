import CoreGraphics
import Foundation

/// 面板字号：「小」是原始大小，「大」整体放大 12%。选择存在偏好 `panelFontSize` 里，读不懂按「小」。
enum PanelFontSize: String, CaseIterable, Identifiable {
    case small, large

    static let defaultsKey = "panelFontSize"
    /// 缩放之后任何文字都不小于它：再小在 Retina 屏上也难认。
    static let minimumPoints: CGFloat = 8.5

    var id: Self { self }
    var label: String { self == .large ? L("大") : L("小") }
    var scale: CGFloat {
        switch self {
        case .small: return 1
        case .large: return 1.12
        }
    }

    static var current: PanelFontSize {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(PanelFontSize.init(rawValue:)) ?? .small
    }

    /// 设计稿上的字号按当前档位缩放，并托住下限。
    static func scaled(_ points: CGFloat) -> CGFloat {
        Swift.max(minimumPoints, points * current.scale)
    }
}
