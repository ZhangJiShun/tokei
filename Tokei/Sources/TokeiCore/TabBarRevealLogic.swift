import Foundation

// 悬浮标签栏的纯规则：什么时候藏起来、什么时候出现、什么时候展开，鼠标多近算移上去，页面底部要垫多少空白。
// 不碰 AppKit / SwiftUI（那些在 FloatingTabBar.swift），所以能单独编译检查（tests/swift/TabBarRevealCheck.swift）。
//
// 2026-12-02 用户选定方案 B「整条滑出」，并定下硬规则：面板刚打开、页面在顶部时藏起；往下滚过「能滚距离的 45%，最多 140pt」才出来；
// 滚回去（比出现线再往上一截）藏起。
// 2026-12-03 用户嫌「滚过线整条自动弹开」怪，看过效果图选定方案 A「圆钮」：滚过出现线只浮出正中一颗收起的圆钮，
// 不自动展开；鼠标移到圆钮上停一下（或点一下）才展开成整条，离开收回。出现线和防抖规则不变。
// 同一天用户又要求把 B「整条滑出」留下来，在设置里二选一（`Mode`）。
// 12-03 上午用户看过效果图，把「出现线」换成跟滚动方向（`ScrollDirection`）：往下滚出现、往上滚藏起，两种样子都用；
// 同一方向连续滚够 16pt 才算，方向一变重新计。刚打开面板、换页后新页面在顶部时仍藏着。
public enum TabBarReveal {
    /// 设置里「标签栏动画」那一行（按设置里的左右顺序排：默认的整条滑出在前）。
    public enum Mode: String, CaseIterable {
        /// 方案 B（默认，12-03 用户选定）：出现的是整条底栏，从面板底边下面滑上来。
        case slide
        /// 方案 A：出现的是正中一颗收起的圆钮，鼠标移上去才展开。
        case orb
    }

    /// 标签栏此刻的样子（从小到大）。
    public enum Presence: Int, Comparable {
        /// 往上滚了 / 页面在顶部：沉在面板底边下面（鼠标停到底部正中仍能直接展开）。
        case hidden
        /// 往下滚了：正中一颗 44pt 玻璃圆，里面是当前页图标（只有圆钮那种动画有）。
        case collapsed
        /// 胶囊 + 「更多」圆钮：圆钮那种是鼠标移上去 / 点了圆钮 / 刚换页；整条滑出那种是往下滚了就是它。
        case expanded

        public static func < (a: Presence, b: Presence) -> Bool { a.rawValue < b.rawValue }
    }

    /// 胶囊离面板底边 / 左右边的距离：胶囊高 56（端圆 28）+ 边距 16 = 44，与面板四角连续圆角严丝合缝同心。
    public static let bottomMargin: Double = 16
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
    /// 同一方向连续滚够这么多才算数（用户在效果图上选的「适中 16pt」，约滚轮一两格）：触控板轻轻抖一下不会一闪一闪。
    public static let directionThreshold: Double = 16
    /// 停手这么久后，之前攒的滚动距离作废：隔一会儿再轻轻碰一下，不会和上次的凑成一次。
    public static let directionIdleReset: Double = 0.4
    /// 页面离顶部不到这么远算「在顶部」：刚打开面板、换页后新页面在顶部时藏着。
    public static let topSlack: Double = directionThreshold
    /// 内容比可见区高出这么多才算「要滚动」；一屏放得下的页不藏（没有别的办法让它出来）。
    public static let scrollableSlack: Double = 40

    /// 鼠标热区（两种动画共用）。藏起时只认贴底正中一小条（要点最底下那行内容时不会误唤出来盖住它）；
    /// 收起时是圆钮周围；展开时底部一整条。收起和藏起的热区都必须落在展开的热区里，
    /// 不然鼠标停在边上会「展开 → 出了热区收起 → 又进了热区展开」来回闪。
    public static let hiddenZoneHeight: Double = 32
    public static let hiddenZoneHalfWidth: Double = 80
    public static let collapsedZoneHalfWidth: Double = 40
    public static let expandedZoneHeight: Double = expandedHeight + bottomMargin

    public static func isScrollable(contentHeight: Double, visibleHeight: Double) -> Bool {
        contentHeight - visibleHeight > scrollableSlack
    }

    /// 不是用户在滚的时候（刚打开面板、换页、程序滚动后）该不该藏着：能滚的页在顶部就藏，一屏放得下的页不藏
    /// （没法往下滚把它叫出来）。
    public static func hiddenAtRest(offset: Double, scrollable: Bool) -> Bool {
        scrollable && offset < topSlack
    }

    /// 跟着用户滚动的方向决定出现还是藏起。只喂用户自己滚的位置（滚轮、触控板和它的惯性）；
    /// 程序滚动、换页、打开面板时用 `reset` 只记位置、不算方向。
    public struct ScrollDirection {
        public private(set) var lastOffset: Double = 0
        /// 当前方向上连续滚了多远（往下为正、往上为负）。
        public private(set) var travel: Double = 0
        private var lastTime: Double = -.infinity

        public init() {}

        /// 只记下当前位置，攒的距离清零。
        public mutating func reset(offset: Double, at time: Double) {
            lastOffset = offset
            travel = 0
            lastTime = time
        }

        /// 用户滚到了 `offset`（`maxOffset` 是能滚的最大距离，`time` 是秒）。返回 true = 该出现，false = 该藏起，nil = 不变。
        /// 位置先夹在 [0, maxOffset] 里：滚到底 / 到顶的弹性回弹不会被当成往回滚（不然一滚到底底栏就藏了）。
        public mutating func feed(offset: Double, maxOffset: Double, at time: Double) -> Bool? {
            let o = min(max(offset, 0), max(maxOffset, 0))
            let d = o - lastOffset
            lastOffset = o
            if time - lastTime > TabBarReveal.directionIdleReset { travel = 0 }
            lastTime = time
            guard d != 0 else { return nil }
            if (d > 0) != (travel > 0), travel != 0 { travel = 0 }
            travel += d
            // 往上滚回到最顶上一定藏起，不用攒够距离（顶部永远是干净的）。
            if o <= 0 && d < 0 { return false }
            if travel >= TabBarReveal.directionThreshold { return true }
            if travel <= -TabBarReveal.directionThreshold { return false }
            return nil
        }
    }

    /// 鼠标移上去 / 点了 / 刚换页（peeking）→ 展开；否则滚动认定藏起（`scrollHidden`）就藏起；
    /// 露着时：圆钮那种是收起的圆钮，整条滑出那种是整条。
    public static func presence(_ mode: Mode, scrollHidden: Bool, peeking: Bool) -> Presence {
        if peeking { return .expanded }
        if scrollHidden { return .hidden }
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
