import AppKit
import SwiftUI

// Tokei 自己的秒表标。照原来的气质自绘：粗圆环、顶部留缺口、缺口正中一颗起点圆点、圆头渐细的指针指向 1 点半。
// 不再借用系统的 "timer" 符号：苹果的 SF Symbols 条款不允许系统符号（及相似图形）用作应用图标和 logo。
// 应用图标、菜单栏、面板标题栏、久坐提醒、设置预览全用这一份（tests/test_brand_mark.py 守着）。

enum BrandMark {
    /// detail：显示出来 ≥64 像素时用；compact：更小的地方（线条加粗、图形放大，16/32 像素不发虚）。
    enum Style { case detail, compact }

    private struct Geometry {
        var ringRadius: CGFloat, stroke: CGFloat, dot: CGFloat
        var hub: CGFloat, tip: CGFloat, handLength: CGFloat
    }

    private static func geometry(_ style: Style) -> Geometry {
        switch style {
        case .detail:  return Geometry(ringRadius: 9.55, stroke: 2.3, dot: 1.4, hub: 2.35, tip: 1.1, handLength: 6.0)
        case .compact: return Geometry(ringRadius: 9.25, stroke: 2.9, dot: 1.75, hub: 2.7, tip: 1.3, handLength: 5.3)
        }
    }

    /// 顶部缺口的张角（度）和指针方向（从 12 点顺时针，度）。
    private static let gapDegrees: CGFloat = 50
    private static let handDegrees: CGFloat = 45

    /// 24×24 网格、y 轴向下的填充轮廓（圆环已转成轮廓），三块互不重叠。
    static func path(_ style: Style) -> CGPath {
        let g = geometry(style)
        let c = CGPoint(x: 12, y: 12)
        // 钟面角 θ（12 点为 0、顺时针为正）在 y 向下坐标里对应数学角 θ - 90°。
        func rad(_ clock: CGFloat) -> CGFloat { (clock - 90) * .pi / 180 }

        let ring = CGMutablePath()
        ring.addArc(center: c, radius: g.ringRadius,
                    startAngle: rad(gapDegrees / 2), endAngle: rad(360 - gapDegrees / 2), clockwise: false)
        let out = CGMutablePath()
        out.addPath(ring.copy(strokingWithWidth: g.stroke, lineCap: .round, lineJoin: .round, miterLimit: 10))

        out.addEllipse(in: CGRect(x: c.x - g.dot, y: c.y - g.ringRadius - g.dot, width: g.dot * 2, height: g.dot * 2))

        // 指针：中心大圆（hub）和指尖小圆（tip）的外公切线围成的轮廓。
        let a = rad(handDegrees)
        let u = CGPoint(x: cos(a), y: sin(a))
        let n = CGPoint(x: -u.y, y: u.x)
        let tipCenter = CGPoint(x: c.x + u.x * g.handLength, y: c.y + u.y * g.handLength)
        let s = (g.hub - g.tip) / g.handLength
        let k = (1 - s * s).squareRoot()
        let v1 = CGPoint(x: u.x * s + n.x * k, y: u.y * s + n.y * k)
        let v2 = CGPoint(x: u.x * s - n.x * k, y: u.y * s - n.y * k)
        let a1 = atan2(v1.y, v1.x), a2 = atan2(v2.y, v2.x)
        out.move(to: CGPoint(x: c.x + g.hub * v1.x, y: c.y + g.hub * v1.y))
        out.addLine(to: CGPoint(x: tipCenter.x + g.tip * v1.x, y: tipCenter.y + g.tip * v1.y))
        out.addArc(center: tipCenter, radius: g.tip, startAngle: a1, endAngle: a2, clockwise: true)
        out.addLine(to: CGPoint(x: c.x + g.hub * v2.x, y: c.y + g.hub * v2.y))
        out.addArc(center: c, radius: g.hub, startAngle: a2, endAngle: a1, clockwise: true)
        out.closeSubpath()
        return out
    }

    /// 缩放到 rect（取短边居中）后的轮廓，y 轴向下。
    static func path(_ style: Style, in rect: CGRect) -> CGPath {
        let side = min(rect.width, rect.height)
        var t = CGAffineTransform(translationX: rect.midX - side / 2, y: rect.midY - side / 2)
            .scaledBy(x: side / 24, y: side / 24)
        return path(style).copy(using: &t) ?? path(style)
    }

    /// 面板里小方块的圆角占边长的比例（28pt 方块圆角 8）。比应用图标的 22.5% 圆一些，小尺寸看着更柔和。
    static let tileCornerRatio: CGFloat = 8.0 / 28.0
    /// 秒表占方块边长的比例：和原来系统符号的视觉大小一致。
    static let tileGlyphRatio: CGFloat = 0.64
}

/// 秒表标的 SwiftUI 形状。
struct BrandMarkShape: Shape {
    var style: BrandMark.Style = .compact
    func path(in rect: CGRect) -> Path { Path(BrandMark.path(style, in: rect)) }
}

/// 带珊瑚底的品牌方块：面板标题栏（28）、久坐提醒（44）等。
/// 一律用细线版：28pt 套加粗版会显得秒表发胀（他看过对比定的，tests/test_brand_mark.py 守着）。
struct BrandTile: View {
    var size: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * BrandMark.tileCornerRatio, style: .continuous)
        ZStack {
            shape.fill(Theme.brand)
            shape.fill(LinearGradient(colors: [.white.opacity(0.16), .clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.45)))
            shape.strokeBorder(.white.opacity(0.22), lineWidth: 0.5)
            BrandMarkShape(style: .detail)
                .fill(.white)
                .frame(width: size * BrandMark.tileGlyphRatio, height: size * BrandMark.tileGlyphRatio)
        }
        .frame(width: size, height: size)
    }
}

extension BrandMark {
    /// 菜单栏用的单色图：18×18 格子里画 14 高的加粗版。
    /// 没有状态点时是模板图，系统按菜单栏深浅染色；带点（保持唤醒）时用 `ink`（绘制那一刻取的菜单栏墨色）画，
    /// 点四周把图形挖开一圈。
    static func menuBarImage(dot: NSColor? = nil, ink: @escaping () -> NSColor = { .labelColor }) -> NSImage {
        let side: CGFloat = 18
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.addPath(path(.compact, in: CGRect(x: 2, y: 2, width: 14, height: 14)))
            ctx.setFillColor((dot == nil ? NSColor.black : ink()).cgColor)
            ctx.fillPath()
            if let dot {
                let d = CGRect(x: rect.width - 6, y: rect.height - 5.5, width: 5, height: 5)
                ctx.setBlendMode(.clear)
                ctx.fillEllipse(in: d.insetBy(dx: -1, dy: -1))
                ctx.setBlendMode(.normal)
                ctx.setFillColor(dot.cgColor)
                ctx.fillEllipse(in: d)
            }
            return true
        }
        image.isTemplate = dot == nil
        image.accessibilityDescription = "Tokei"
        return image
    }
}
