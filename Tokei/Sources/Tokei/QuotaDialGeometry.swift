import Foundation

/// 额度表盘的几何（纯函数，不依赖界面）：每圈的半径与线宽、鼠标落在哪一圈、鼠标所在的角度。
///
/// 所有工具的表盘都用同一套几何，圈数随窗口数自动变成 1 到 4 圈，所以悬停命中也跟着自动适配：
/// 以后新增的工具只要有表盘，就自动带上悬停标签（2026-12-01 效果图方案 B「轨道吸附标签」）。
/// 坐标单位都是 260 的视口（和 `QuotaDialView` 画图用的一致），调用方按实际尺寸换算。
enum QuotaDialGeometry {
    static let viewport = 260.0

    /// 每圈的半径，从外到内。3 圈以内用前几项。
    static func radii(count: Int) -> [Double] {
        count >= 4 ? [103, 90, 77, 64] : [100, 84, 68]
    }

    /// 每圈的线宽，从外到内。
    static func strokes(count: Int) -> [Double] {
        count >= 4 ? [7.5, 7, 6.5, 6] : [9, 8, 7]
    }

    /// 表盘最多画几圈。
    static let maxRings = 4

    /// 最外圈往外、最内圈往里多给的感应宽度：环本身只有 7～9 宽，不放宽很难指准。
    static let outerSlack = 7.0
    static let innerSlack = 6.0

    /// 鼠标落在第几圈（0 = 最外圈），落在环以外或中心区域返回 nil。
    /// `x`、`y` 是相对表盘左上角的坐标，`size` 是表盘边长（同一单位）。
    /// 相邻两圈之间以两圈中线为界，所以几圈都不需要另外写。
    static func ring(x: Double, y: Double, size: Double, count: Int) -> Int? {
        let n = min(count, maxRings)
        guard n > 0, size > 0 else { return nil }
        let k = viewport / size
        let d = hypot(x - size / 2, y - size / 2) * k
        let r = radii(count: n), w = strokes(count: n)
        for i in 0..<n {
            let outer = i == 0 ? r[0] + w[0] / 2 + outerSlack : (r[i - 1] + r[i]) / 2
            let inner = i == n - 1 ? r[i] - w[i] / 2 - innerSlack : (r[i] + r[i + 1]) / 2
            if d <= outer && d > inner { return i }
        }
        return nil
    }

    /// 鼠标相对圆心的角度：12 点钟为 0°，顺时针增大，范围 [0, 360)。
    static func angle(x: Double, y: Double, size: Double) -> Double {
        let a = atan2(y - size / 2, x - size / 2) * 180 / .pi + 90
        let wrapped = a.truncatingRemainder(dividingBy: 360)
        return wrapped < 0 ? wrapped + 360 : wrapped
    }

    /// 把新读到的角度接在上一次的连续角度后面，走最短的那一边。
    /// 动画用连续角度：鼠标跨过 12 点钟（359° → 1°）时标签只走 2°，不会倒着绕一整圈。
    static func unwrap(_ raw: Double, from last: Double) -> Double {
        var d = (raw - last).truncatingRemainder(dividingBy: 360)
        if d > 180 { d -= 360 } else if d < -180 { d += 360 }
        return last + d
    }

    /// 悬停标签贴着的半径：最外圈外沿再往外 14（标签的近边贴在这里，不压到环）。
    static func labelRadius(count: Int) -> Double {
        let n = max(1, min(count, maxRings))
        return radii(count: n)[0] + strokes(count: n)[0] / 2 + 14
    }
}
