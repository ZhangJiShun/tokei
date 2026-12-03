import Foundation

// 日报分类比例条排位规则的检查（方案 C）：无缝相接、整物理像素、最小宽度、合计铺满。
@main
struct CategoryBarCheck {
    static var failures: [String] = []
    static func check(_ ok: Bool, _ msg: String) { if !ok { failures.append(msg); print("FAIL " + msg) } }

    static func verify(_ counts: [Int], width: Double, scale: Double, _ label: String) {
        let segs = CategoryBar.segments(counts: counts, width: width, scale: scale)
        check(segs.count == counts.count, "\(label)：每个分类一段")
        let full = CategoryBar.floorToPixel(width, scale: scale)
        var cursor = 0.0
        for (i, seg) in segs.enumerated() {
            check(abs(seg.x - cursor) < 1e-9, "\(label)：第 \(i) 段要紧接上一段，不能有缝或重叠")
            for v in [seg.x, seg.width] {
                let p = v * scale
                check(abs(p - p.rounded()) < 1e-9, "\(label)：第 \(i) 段起止要落在整物理像素上，实际 \(v)")
            }
            if counts[i] > 0, CategoryBar.minSegmentWidth * scale * Double(counts.filter { $0 > 0 }.count) < full * scale {
                check(seg.width + 1e-9 >= CategoryBar.minSegmentWidth, "\(label)：第 \(i) 段不能窄于最小宽度，实际 \(seg.width)")
            }
            if counts[i] == 0 { check(seg.width == 0, "\(label)：0 条的分类不占宽度") }
            cursor += seg.width
        }
        check(abs(cursor - full) < 1e-9, "\(label)：所有段合计要正好铺满整条，实际 \(cursor) / \(full)")
    }

    static func main() {
        check(CategoryBar.segmentGap == 0, "方案 C 段间无缝，不能加回白缝")
        check(CategoryBar.height == 7, "条高保持 7pt（用户选的）")
        check(CategoryBar.minSegmentWidth >= 4, "最小宽度不能小到细成一根线")

        // 2026-12-03 用户截图那天：模型 1、产品 4、行业 2、论文 4、技巧 1、快讯 7，条宽约 259.3pt。
        verify([1, 4, 2, 4, 1, 7], width: 259.3, scale: 2, "今天 19 条")
        verify([9, 14, 8, 12, 1, 16], width: 259.3, scale: 2, "有一类只 1 条")
        verify([1, 3, 1, 2, 1, 1, 1], width: 240.7, scale: 2, "7 类都有、多个 1 条")
        verify([5, 3], width: 259.3, scale: 2, "只有 2 类")
        verify([1, 4, 2, 4, 1, 7], width: 259.3, scale: 1, "非 Retina 屏")
        verify([1, 1, 1, 1, 1, 1, 1], width: 30, scale: 2, "放不下最小宽度时平分")
        verify([3, 0, 2], width: 100, scale: 2, "中间有 0 条的分类")

        // 比例基本准：19 条里快讯 7 条，宽度约占 7/19。
        let today = CategoryBar.segments(counts: [1, 4, 2, 4, 1, 7], width: 259.5, scale: 2)
        check(abs(today[5].width - 259.5 * 7 / 19) <= 3, "快讯宽度应接近真实比例，实际 \(today[5].width)")
        check(today[0].width >= 6 && today[4].width >= 6, "1 条的分类至少 6pt")

        check(CategoryBar.segments(counts: [], width: 200, scale: 2).isEmpty, "没有分类不出段")
        check(CategoryBar.segments(counts: [2], width: 0, scale: 2) == [CategoryBar.Segment(x: 0, width: 0)], "宽度为 0 不崩")
        check(abs(CategoryBar.pixelSnapOffset(10.3, scale: 2) - 0.2) < 1e-9, "10.3 挪到 10.5")
        check(abs(CategoryBar.pixelSnapOffset(10.2, scale: 2) + 0.2) < 1e-9, "10.2 挪到 10.0")

        if failures.isEmpty { print("category bar checks passed") } else { exit(1) }
    }
}
