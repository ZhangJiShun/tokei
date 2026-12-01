import SwiftUI

// 表盘悬停：轨道吸附标签（2026-12-01 效果图方案 B）。
//
// 鼠标在某一圈上移动时：环上一个小圆点沿着这一圈跟住鼠标的角度，
// 「窗口名 + 剩余 %」的胶囊标签绕着表盘最外侧同步滑动，中间一根细引线连着；
// 被指的那圈略加粗、变亮，其他圈变淡；移开后淡出。
// 角度是连续值并做动画，所以标签是沿着圆弧走的，不是走直线。
// 几何全部来自 `QuotaDialGeometry`，圈数变了（1～4 圈）也自动生效。

/// 让视图（标签）的近边贴在给定半径的圆上，随角度绕圈；上下不越出表盘边框（顶部是滚动区边缘，会被裁掉）。
struct OrbitPlacement: GeometryEffect {
    /// 度，12 点钟为 0，顺时针；连续值，可以超过 360。
    var angle: Double
    /// 标签近边所在的半径（点）。
    var radius: CGFloat
    /// 表盘半边长（点）：标签的上下边不越过它。
    var bound: CGFloat

    var animatableData: AnimatablePair<Double, CGFloat> {
        get { AnimatablePair(angle, radius) }
        set { angle = newValue.first; radius = newValue.second }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let a = (angle - 90) * .pi / 180
        let c = CGFloat(cos(a)), s = CGFloat(sin(a))
        // 标签中心 = 锚点 + 半个标签（沿径向）：右半圈左边贴锚点、左半圈右边贴锚点，上下同理。
        let x = radius * c + size.width / 2 * c
        var y = radius * s + size.height / 2 * s
        let limit = max(0, bound - size.height / 2)
        y = min(max(y, -limit), limit)
        return ProjectionTransform(CGAffineTransform(translationX: x, y: y))
    }
}

/// 环上的小圆点：角度和所在圈的半径都能动画（换圈时从这一圈滑到那一圈）。
private struct OrbitDotShape: Shape {
    var angle: Double   // 度
    var radius: Double  // 260 视口
    var dot: Double     // 圆点半径，260 视口

    var animatableData: AnimatablePair<Double, AnimatablePair<Double, Double>> {
        get { AnimatablePair(angle, AnimatablePair(radius, dot)) }
        set { angle = newValue.first; radius = newValue.second.first; dot = newValue.second.second }
    }

    func path(in rect: CGRect) -> Path {
        let k = rect.width / QuotaDialGeometry.viewport
        let a = (angle - 90) * .pi / 180
        let p = CGPoint(x: rect.midX + radius * k * cos(a), y: rect.midY + radius * k * sin(a))
        let r = dot * k
        return Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
    }
}

/// 从环外沿到标签的细引线。
private struct OrbitLeaderShape: Shape {
    var angle: Double   // 度
    var from: Double    // 起点半径，260 视口
    var to: Double      // 终点半径，260 视口

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(angle, from) }
        set { angle = newValue.first; from = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let k = rect.width / QuotaDialGeometry.viewport
        let a = (angle - 90) * .pi / 180
        var p = Path()
        p.move(to: CGPoint(x: rect.midX + from * k * cos(a), y: rect.midY + from * k * sin(a)))
        p.addLine(to: CGPoint(x: rect.midX + to * k * cos(a), y: rect.midY + to * k * sin(a)))
        return p
    }
}

/// 悬停时叠在表盘上的一层：圆点 + 引线 + 胶囊标签。不接收点击，不挡转盘。
struct QuotaDialOrbitOverlay: View {
    /// 标签显示的那一圈（移开淡出时仍是最后指着的那圈，内容不跳）。
    var ring: Int
    var title: String
    var remaining: Int
    var color: Color
    var count: Int
    var angle: Double
    var visible: Bool
    var size: CGFloat

    var body: some View {
        let n = max(1, min(count, QuotaDialGeometry.maxRings))
        let i = min(max(ring, 0), n - 1)
        let r = QuotaDialGeometry.radii(count: n)[i]
        let sw = QuotaDialGeometry.strokes(count: n)[i]
        let labelR = QuotaDialGeometry.labelRadius(count: n)
        let k = size / QuotaDialGeometry.viewport
        ZStack {
            OrbitLeaderShape(angle: angle, from: r + sw / 2 + 3, to: labelR - 2)
                .stroke(Theme.tSecondary.opacity(0.7), style: StrokeStyle(lineWidth: 1, lineCap: .round))
            OrbitDotShape(angle: angle, radius: r, dot: sw * 0.75 + 1.2)
                .fill(color)
            OrbitDotShape(angle: angle, radius: r, dot: sw * 0.75)
                .fill(Color.white)
            label
                .modifier(OrbitPlacement(angle: angle, radius: labelR * k, bound: size / 2))
        }
        .frame(width: size, height: size)
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var label: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(title)
                .font(.system(size: Theme.fontSize(11)))
                .foregroundStyle(Theme.tSecondary)
            Text("\(remaining)%")
                .font(.num(Theme.fontSize(11.5), .semibold))
                .foregroundStyle(Theme.tPrimary)
                .numberTransition(remaining)
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(.regularMaterial, in: Capsule(style: .continuous))
        .overlay(Capsule(style: .continuous).strokeBorder(Theme.separator, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
    }
}
