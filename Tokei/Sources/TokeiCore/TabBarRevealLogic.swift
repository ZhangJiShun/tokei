import Foundation

// 悬浮标签栏的纯规则：什么时候整条藏起来、什么时候滑出来、页面底部要垫多少空白。
// 不碰 AppKit / SwiftUI（那些在 FloatingTabBar.swift），所以能单独编译检查（tests/swift/TabBarRevealCheck.swift）。
//
// 2026-12-02 用户看过四个方案的效果图后选定方案 B「整条滑出」（照 Safari 滑动隐藏工具栏）：
// 面板刚打开、页面在顶部时整条藏在面板底边下面；往下滚到「能滚距离的 45%」整条滑上来、完整展开；
// 滚回去（比出现线再往上一截）滑下去。不再有折叠圆钮，也不靠闲置计时自己收。
public enum TabBarReveal {
    /// 标签栏此刻的样子。
    public enum Presence: Equatable {
        /// 页面在顶部那段：整条藏在面板底边下面（鼠标停到底部正中仍能唤出）。
        case hidden
        /// 胶囊 + 「更多」圆钮。
        case expanded
    }

    /// 胶囊离面板底边的距离。
    public static let bottomMargin: Double = 8
    /// 页面内容最后一行和胶囊之间留的缝。
    public static let contentGap: Double = 4
    /// 胶囊的高度。
    public static let expandedHeight: Double = 56
    /// 页面内容底部垫的空白：滚到底时胶囊一定是出来的，留白要放得下整条胶囊，最后一行不被盖住。
    public static let contentInset: Double = expandedHeight + bottomMargin + contentGap
    /// 藏起来时往下滑多远：胶囊 + 离底 + 一点余量，整条完全出了面板底边。
    public static let hiddenOffset: Double = expandedHeight + bottomMargin + 12
    /// 往下滚到能滚距离的这个比例，整条滑出来（用户在效果图上定的 45%）。
    public static let revealRatio: Double = 0.45
    /// 出现线最多这么远：统计这类很长的页，45% 要滑很久很久才出来（装机实测）。效果图那一页能滚约 280pt，
    /// 45% ≈ 128pt，所以封顶 140pt，短页仍按 45%，长页滚一小段就出来。
    public static let maxRevealOffset: Double = 140
    /// 滚回去时要比出现线再往上一截（出现线的 60%）才藏起来，停在临界点附近不会一闪一闪。
    public static let hideRatio: Double = 0.6
    /// 内容比可见区高出这么多才算「要滚动」；一屏放得下的页不藏（没有别的办法让它出来）。
    public static let scrollableSlack: Double = 40

    public static func isScrollable(contentHeight: Double, visibleHeight: Double) -> Bool {
        contentHeight - visibleHeight > scrollableSlack
    }

    /// 页面是否还在顶部那段（标签栏该藏起来）。`maxOffset` 是能滚的最大距离；`wasNearTop` 是上一次的结论（用来防抖）。
    public static func isNearTop(offset: Double, maxOffset: Double, scrollable: Bool, wasNearTop: Bool) -> Bool {
        guard scrollable, maxOffset > 0 else { return false }
        let reveal = min(maxOffset * revealRatio, maxRevealOffset)
        return offset < (wasNearTop ? reveal : reveal * hideRatio)
    }

    /// 在顶部那段 + 鼠标没停在底部 → 藏起来；其余都整条显示。
    public static func presence(nearTop: Bool, peeking: Bool) -> Presence {
        nearTop && !peeking ? .hidden : .expanded
    }
}
