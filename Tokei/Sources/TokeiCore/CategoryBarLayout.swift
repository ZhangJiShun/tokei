import Foundation

// 日报「今天共 N 条」旁的分类比例条：每一段放在哪、多宽。纯数字规则，不碰 SwiftUI（视图在 NewsPageView.swift），
// 所以能单独编译检查（tests/swift/CategoryBarCheck.swift）。
//
// 2026-12-03 用户反馈「绿色那段偏上」，又在效果图上看到「有的上凸、有的下凸」。逐像素量过：各段上下边其实同一行，
// 是错觉——旧版段间 2pt 白缝把短段框成独立小块，亮色（青、橙、绿）边缘看着往外胀、深色（蓝、紫、红）往里收。
// 用户选定方案 C：色段无缝相接 + 整条统一描 1 物理像素淡边和顶部淡高光，高度保持 7pt。
// 这里负责其中的「排位」：段与段之间不留缝、每段起止落在整物理像素上（不出现半透明糊边和浅色竖缝）、
// 条数很少的分类也有最小宽度（不细成一根线），所有段加起来正好铺满整条。
public enum CategoryBar {
    /// 条高（pt）。
    public static let height: Double = 7
    /// 每段最小宽度（pt）：1 条的分类也不细成竖线。
    public static let minSegmentWidth: Double = 6
    /// 段与段之间的缝（pt）。方案 C 无缝，写成常量让测试锁住，以后别加回白缝。
    public static let segmentGap: Double = 0

    public struct Segment: Equatable {
        public let x: Double
        public let width: Double
        public init(x: Double, width: Double) { self.x = x; self.width = width }
    }

    /// 把一个长度对齐到整物理像素（往下取，保证不超出可用宽度）。
    public static func floorToPixel(_ value: Double, scale: Double) -> Double {
        let s = max(scale, 1)
        return (value * s).rounded(.down) / s
    }

    /// 一个坐标离最近的整物理像素差多少（视图拿它把整条挪到像素格上）。
    public static func pixelSnapOffset(_ value: Double, scale: Double) -> Double {
        let s = max(scale, 1)
        return (value * s).rounded() / s - value
    }

    /// 按条数排出每段的位置和宽度。
    /// - counts：各分类条数（顺序即显示顺序）；0 条的分类宽度为 0。
    /// - width：整条可用宽度（pt）；先对齐到整物理像素，再分。
    /// - scale：屏幕缩放比（Retina 为 2）。
    /// 结果保证：相邻段首尾相接、全部起止在整物理像素上、有条数的段不窄于最小宽度（放不下时平分）、合计正好等于整条宽度。
    public static func segments(counts: [Int], width: Double, scale: Double) -> [Segment] {
        let s = max(scale, 1)
        let totalPx = Int((max(width, 0) * s).rounded(.down))
        let weights = counts.map { max($0, 0) }
        let live = weights.indices.filter { weights[$0] > 0 }
        guard totalPx > 0, !live.isEmpty else { return counts.map { _ in Segment(x: 0, width: 0) } }

        var px = Array(repeating: 0, count: counts.count)
        let minPx = Int((minSegmentWidth * s).rounded(.up))
        if minPx * live.count >= totalPx {
            // 放不下最小宽度：平分，余数从左往右各补 1 像素。
            let base = totalPx / live.count
            var extra = totalPx - base * live.count
            for i in live { px[i] = base + (extra > 0 ? 1 : 0); if extra > 0 { extra -= 1 } }
        } else {
            let sum = Double(live.reduce(0) { $0 + weights[$1] })
            let raw = live.map { Double(weights[$0]) / sum * Double(totalPx) }
            for (k, i) in live.enumerated() { px[i] = max(minPx, Int(raw[k].rounded(.down))) }
            var diff = totalPx - live.reduce(0) { $0 + px[$1] }
            if diff > 0 {
                // 还差的像素按小数部分从大到小补（最大余数法），宽度最接近真实比例。
                let order = live.indices.sorted { lhs, rhs in
                    let a = raw[lhs] - raw[lhs].rounded(.down), b = raw[rhs] - raw[rhs].rounded(.down)
                    return a == b ? lhs < rhs : a > b
                }
                var k = 0
                while diff > 0 { px[live[order[k % order.count]]] += 1; diff -= 1; k += 1 }
            } else if diff < 0 {
                // 最小宽度占多了：从最宽的段里扣回，扣到不低于最小宽度为止。
                while diff < 0 {
                    guard let i = live.filter({ px[$0] > minPx }).max(by: { px[$0] < px[$1] }) else { break }
                    px[i] -= 1; diff += 1
                }
            }
        }

        var cursor = 0
        return px.map { w in
            defer { cursor += w }
            return Segment(x: Double(cursor) / s, width: Double(w) / s)
        }
    }
}
