import Foundation

// 悬浮标签栏的纯规则：什么时候藏起来、什么时候浮出收起的圆钮、什么时候展开，鼠标多近算移上去，页面底部要垫多少空白。
// 不碰 AppKit / SwiftUI（那些在 FloatingTabBar.swift），所以能单独编译检查（tests/swift/TabBarRevealCheck.swift）。
//
// 2026-12-02 用户选定方案 B「整条滑出」，并定下硬规则：面板刚打开、页面在顶部时藏起；往下滚过「能滚距离的 45%，最多 140pt」才出来；
// 滚回去（比出现线再往上一截）藏起。
// 2026-12-03 用户嫌「滚过线整条自动弹开」怪，看过效果图选定方案 A「圆钮」：滚过出现线只浮出正中一颗收起的圆钮，
// 不自动展开；鼠标移到圆钮上停一下（或点一下）才展开成整条，离开收回。出现线和防抖规则不变。
// 同一天用户又要求把 B「整条滑出」留下来，在设置里二选一（`Mode`），默认圆钮。
public enum TabBarReveal {
    /// 设置里「标签栏动画」那一行。
    public enum Mode: String, CaseIterable {
        /// 方案 A（默认）：顶部藏起，滚过出现线浮出收起的圆钮，鼠标移上去才展开。
        case orb
        /// 方案 B：顶部藏起，滚过出现线整条滑上来、完整展开（12-03 之前装着的那版）。
        case slide
    }

    /// 标签栏此刻的样子（从小到大）。
    public enum Presence: Int, Comparable {
        /// 页面在顶部那段：圆钮沉在面板底边下面（鼠标停到底部正中仍能直接展开）。
        case hidden
        /// 滚过出现线：正中一颗 44pt 玻璃圆，里面是当前页图标（只有圆钮那种动画有）。
        case collapsed
        /// 胶囊 + 「更多」圆钮：圆钮那种是鼠标移上去 / 点了圆钮 / 刚换页；整条滑出那种是滚过出现线就是它。
        case expanded

        public static func < (a: Presence, b: Presence) -> Bool { a.rawValue < b.rawValue }
    }

    /// 胶囊离面板底边的距离。
    public static let bottomMargin: Double = 8
    /// 页面内容最后一行和圆钮之间留的缝。
    public static let contentGap: Double = 4
    /// 胶囊的高度。
    public static let expandedHeight: Double = 56
    /// 收起的圆钮直径。
    public static let orbSize: Double = 44
    /// 圆钮离面板底边的距离：圆心和展开后胶囊的中线对齐（离底 36pt），收起 / 展开只往两边长、不上下跳。
    public static let orbBottom: Double = bottomMargin + expandedHeight / 2 - orbSize / 2
    /// 页面内容底部垫的空白，放得下滚到底时露着的那个样子，最后一行不被挡：
    /// 圆钮那种滚到底是收起的圆钮（展开是鼠标移上去时临时盖一下）；整条滑出那种滚到底是整条胶囊。
    public static func contentInset(_ mode: Mode) -> Double {
        switch mode {
        case .orb: return orbBottom + orbSize + contentGap
        case .slide: return expandedHeight + bottomMargin + contentGap
        }
    }
    /// 藏起来时往下沉多远：圆钮（或整条胶囊）+ 离底 + 一点余量，完全出了面板底边。
    public static func hiddenOffset(_ mode: Mode) -> Double {
        switch mode {
        case .orb: return orbBottom + orbSize + 12
        case .slide: return expandedHeight + bottomMargin + 12
        }
    }
    /// 往下滚到能滚距离的这个比例，圆钮浮出来（用户在效果图上定的 45%）。
    public static let revealRatio: Double = 0.45
    /// 出现线最多这么远：统计这类很长的页，45% 要滑很久很久才出来（装机实测）。效果图那一页能滚约 280pt，
    /// 45% ≈ 128pt，所以封顶 140pt，短页仍按 45%，长页滚一小段就出来。
    public static let maxRevealOffset: Double = 140
    /// 滚回去时要比出现线再往上一截（出现线的 60%）才藏起来，停在临界点附近不会一闪一闪。
    public static let hideRatio: Double = 0.6
    /// 内容比可见区高出这么多才算「要滚动」；一屏放得下的页不藏（没有别的办法让它出来）。
    public static let scrollableSlack: Double = 40

    /// 鼠标热区（两种动画共用）。藏起时只认贴底正中一小条（要点最底下那行内容时不会误唤出来盖住它）；
    /// 收起时是圆钮周围；展开时底部一整条。收起和藏起的热区都必须落在展开的热区里，
    /// 不然鼠标停在边上会「展开 → 出了热区收起 → 又进了热区展开」来回闪。
    public static let hiddenZoneHeight: Double = 32
    public static let hiddenZoneHalfWidth: Double = 80
    public static let collapsedZoneHalfWidth: Double = 40
    public static let expandedZoneHeight: Double = 64

    public static func isScrollable(contentHeight: Double, visibleHeight: Double) -> Bool {
        contentHeight - visibleHeight > scrollableSlack
    }

    /// 页面是否还在顶部那段（标签栏该藏起来）。`maxOffset` 是能滚的最大距离；`wasNearTop` 是上一次的结论（用来防抖）。
    public static func isNearTop(offset: Double, maxOffset: Double, scrollable: Bool, wasNearTop: Bool) -> Bool {
        guard scrollable, maxOffset > 0 else { return false }
        let reveal = min(maxOffset * revealRatio, maxRevealOffset)
        return offset < (wasNearTop ? reveal : reveal * hideRatio)
    }

    /// 鼠标移上去 / 点了 / 刚换页（peeking）→ 展开；否则在顶部那段藏起，滚过出现线：圆钮那种收成圆钮，整条滑出那种整条展开。
    public static func presence(_ mode: Mode, nearTop: Bool, peeking: Bool) -> Presence {
        if peeking { return .expanded }
        if nearTop { return .hidden }
        return mode == .orb ? .collapsed : .expanded
    }

    /// 鼠标在不在热区里。`fromBottom`：离面板（滚动区）底边多远；`fromCenterX`：离中线多远（左负右正）。
    public static func pointerInZone(_ presence: Presence, fromBottom: Double, fromCenterX: Double) -> Bool {
        guard fromBottom >= 0 else { return false }
        switch presence {
        case .hidden: return fromBottom <= hiddenZoneHeight && abs(fromCenterX) <= hiddenZoneHalfWidth
        case .collapsed: return fromBottom <= expandedZoneHeight && abs(fromCenterX) <= collapsedZoneHalfWidth
        case .expanded: return fromBottom <= expandedZoneHeight
        }
    }
}
