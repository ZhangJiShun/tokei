import Foundation

// 表盘悬停命中的纯几何检查：几圈都按同一套规则命中，跨 12 点钟不绕圈。
@main
struct QuotaDialGeometryCheck {
    static var failures: [String] = []
    static func check(_ ok: Bool, _ msg: String) { if !ok { failures.append(msg); print("FAIL " + msg) } }
    static func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.001 }

    /// 在 260 视口里，按「12 点钟为 0°、半径 r」取点，换算到边长 size 的表盘坐标。
    static func point(r: Double, deg: Double, size: Double) -> (Double, Double) {
        let k = size / 260, a = (deg - 90) * .pi / 180
        return (size / 2 + r * k * cos(a), size / 2 + r * k * sin(a))
    }

    static func main() {
        let size = 224.0
        // 1～4 圈：每圈正中都命中自己，圆心和外圈刻度都不命中。
        for count in 1...4 {
            let radii = QuotaDialGeometry.radii(count: count)
            for i in 0..<count {
                for deg in stride(from: 0.0, to: 360, by: 45) {
                    let (x, y) = point(r: radii[i], deg: deg, size: size)
                    check(QuotaDialGeometry.ring(x: x, y: y, size: size, count: count) == i, "\(count) 圈时第 \(i) 圈 \(deg)° 命中自己")
                }
            }
            check(QuotaDialGeometry.ring(x: size / 2, y: size / 2, size: size, count: count) == nil, "\(count) 圈时圆心不命中")
            let (tx, ty) = point(r: 120, deg: 30, size: size)
            check(QuotaDialGeometry.ring(x: tx, y: ty, size: size, count: count) == nil, "\(count) 圈时外圈刻度不命中")
        }
        // 两圈之间按中线分：5h(100) 和周(84) 的中线是 92。
        let (ax, ay) = point(r: 93, deg: 90, size: size)
        let (bx, by) = point(r: 91, deg: 90, size: size)
        check(QuotaDialGeometry.ring(x: ax, y: ay, size: size, count: 2) == 0, "中线外侧算外圈")
        check(QuotaDialGeometry.ring(x: bx, y: by, size: size, count: 2) == 1, "中线内侧算内圈")
        // 环很细：外沿外 6 仍算命中，外 9 不算。
        let (ox, oy) = point(r: 100 + 4.5 + 6, deg: 200, size: size)
        let (fx, fy) = point(r: 100 + 4.5 + 9, deg: 200, size: size)
        check(QuotaDialGeometry.ring(x: ox, y: oy, size: size, count: 2) == 0, "外圈外沿放宽")
        check(QuotaDialGeometry.ring(x: fx, y: fy, size: size, count: 2) == nil, "放宽有上限")
        check(QuotaDialGeometry.ring(x: 1, y: 1, size: size, count: 0) == nil, "没有窗口不崩")
        let (mx, my) = point(r: 103, deg: 0, size: size)
        check(QuotaDialGeometry.ring(x: mx, y: my, size: size, count: 7) == 0, "超过 4 个窗口按 4 圈算（最外圈半径 103）")
        let (lx, ly) = point(r: 64, deg: 0, size: size)
        check(QuotaDialGeometry.ring(x: lx, y: ly, size: size, count: 7) == 3, "超过 4 个窗口时最内圈是第 3 圈")

        // 角度：12 点钟 0°，3 点钟 90°，6 点钟 180°，9 点钟 270°。
        check(near(QuotaDialGeometry.angle(x: 112, y: 0, size: size), 0), "12 点钟 0°")
        check(near(QuotaDialGeometry.angle(x: 224, y: 112, size: size), 90), "3 点钟 90°")
        check(near(QuotaDialGeometry.angle(x: 112, y: 224, size: size), 180), "6 点钟 180°")
        check(near(QuotaDialGeometry.angle(x: 0, y: 112, size: size), 270), "9 点钟 270°")

        // 连续角度：跨 12 点钟走短的一边。
        check(near(QuotaDialGeometry.unwrap(1, from: 359), 361), "359° → 1° 只走 2°")
        check(near(QuotaDialGeometry.unwrap(359, from: 721), 719), "反向跨 12 点钟")
        check(near(QuotaDialGeometry.unwrap(90, from: 10), 90), "普通移动不变")

        // 标签贴在最外圈外沿往外 14。
        check(near(QuotaDialGeometry.labelRadius(count: 2), 118.5), "2 圈的标签半径")
        check(near(QuotaDialGeometry.labelRadius(count: 4), 120.75), "4 圈的标签半径")

        if failures.isEmpty { print("quota dial geometry checks passed") } else { exit(1) }
    }
}
