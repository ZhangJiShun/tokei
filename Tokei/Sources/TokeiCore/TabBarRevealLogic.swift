import Foundation

// 悬浮标签栏的纯规则：什么时候整颗藏起来、什么时候以圆钮出现、页面底部要垫多少空白。
// 不碰 AppKit / SwiftUI（那些在 FloatingTabBar.swift），所以能单独编译检查（tests/swift/TabBarRevealCheck.swift）。
//
// 2026-12-02 装机后用户反馈：① 圆钮「悬浮」却在页面底部单独占了一大条空白；
// ② 面板一打开在顶部时圆钮就压在内容上，应该先不出现，往下滚到一定位置再弹出来。

public enum TabBarReveal {
    /// 标签栏此刻的样子。
    public enum Presence: Equatable {
        /// 页面在顶部：整颗藏起来（鼠标停到底部正中仍能唤出整条）。
        case hidden
        /// 底部正中一颗圆钮。
        case folded
        /// 胶囊 + 「更多」圆钮。
        case expanded
    }

    /// 折叠圆钮的直径。
    public static let foldedSize: Double = 40
    /// 圆钮 / 胶囊离面板底边的距离。
    public static let bottomMargin: Double = 8
    /// 页面内容最后一行和圆钮之间留的缝。
    public static let contentGap: Double = 4
    /// 页面内容底部垫的空白：只放得下圆钮本身（展开的胶囊是临时的，盖住一点内容没关系）。
    public static let contentInset: Double = foldedSize + bottomMargin + contentGap
    /// 展开胶囊的高度。
    public static let expandedHeight: Double = 56
    /// 关掉自动折叠时胶囊一直展开：页面底部按胶囊留空，滚到底最后一行不被盖住。
    public static let expandedContentInset: Double = expandedHeight + bottomMargin + contentGap

    /// 往下滚过这么多才弹出圆钮；页面能滚的距离不够时按能滚距离的一半算，保证滚到底一定出现。
    public static let revealOffset: Double = 100
    /// 滚回去时要比弹出的位置再往上一截才藏起来，停在临界点附近不会一闪一闪。
    public static let hideRatio: Double = 0.6
    /// 内容比可见区高出这么多才算「要滚动」；一屏放得下的页不折叠、不藏（折了也露不出新内容）。
    public static let scrollableSlack: Double = 40

    public static func isScrollable(contentHeight: Double, visibleHeight: Double) -> Bool {
        contentHeight - visibleHeight > scrollableSlack
    }

    /// 自动折叠能不能收成圆钮：能滚的页，或者展开的胶囊会盖到最后一行的页（底部只按圆钮留了空，
    /// 胶囊比圆钮高出的那截会压住内容，不收就一直压着）。一屏放得下还有富余的页保持展开。
    public static func canFold(contentHeight: Double, visibleHeight: Double) -> Bool {
        contentHeight - visibleHeight > contentInset - expandedContentInset
    }

    /// 页面是否还在顶部附近（圆钮该藏起来）。`maxOffset` 是能滚的最大距离；`wasNearTop` 是上一次的结论（用来防抖）。
    public static func isNearTop(offset: Double, maxOffset: Double, scrollable: Bool, wasNearTop: Bool) -> Bool {
        guard scrollable, maxOffset > 0 else { return false }
        let reveal = min(revealOffset, maxOffset / 2)
        return offset < (wasNearTop ? reveal : reveal * hideRatio)
    }

    /// 折叠状态 + 是否在顶部 → 标签栏的样子。展开时不管在不在顶部都整条显示（鼠标正停在上面或刚切过页）。
    public static func presence(folded: Bool, nearTop: Bool) -> Presence {
        guard folded else { return .expanded }
        return nearTop ? .hidden : .folded
    }
}
