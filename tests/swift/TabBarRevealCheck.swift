import Foundation

// 悬浮标签栏纯规则的检查（方案 B 整条滑出）：顶部藏起、滚到能滚距离的 45% 出现、滚回去防抖、底部留白放得下胶囊。
@main
struct TabBarRevealCheck {
    static var failures: [String] = []
    static func check(_ ok: Bool, _ msg: String) { if !ok { failures.append(msg); print("FAIL " + msg) } }

    static func main() {
        typealias R = TabBarReveal
        check(R.revealRatio == 0.45, "出现线是能滚距离的 45%（用户在效果图上定的）")
        // 中等页面（能滚 280pt）：出现线 = 45% = 126pt。
        check(R.isNearTop(offset: 0, maxOffset: 280, scrollable: true, wasNearTop: false), "面板刚打开在顶部要藏起来")
        check(R.isNearTop(offset: 125, maxOffset: 280, scrollable: true, wasNearTop: true), "还没滚到 45% 不出现")
        check(!R.isNearTop(offset: 127, maxOffset: 280, scrollable: true, wasNearTop: true), "滚过 45% 要出现")
        // 很长的页（统计页，能滚 3000pt）：出现线封顶 140pt，不用滑很久很久。
        check(!R.isNearTop(offset: 141, maxOffset: 3000, scrollable: true, wasNearTop: true), "长页滚过 140pt 就要出现")
        check(R.isNearTop(offset: 139, maxOffset: 3000, scrollable: true, wasNearTop: true), "长页没滚到 140pt 不出现")
        // 防抖：出现后滚回到 100pt 不藏，回到 84pt（出现线的 60%）以内才藏。
        check(!R.isNearTop(offset: 100, maxOffset: 3000, scrollable: true, wasNearTop: false), "刚出现后在临界点附近不能一闪就藏")
        check(R.isNearTop(offset: 80, maxOffset: 3000, scrollable: true, wasNearTop: false), "滚回顶部那段要藏起来")
        // 只能滚一点的页面：按比例算，滚到底一定出现。
        check(!R.isNearTop(offset: 60, maxOffset: 60, scrollable: true, wasNearTop: true), "能滚 60pt 的页面滚到底必须出现")
        check(R.isNearTop(offset: 10, maxOffset: 60, scrollable: true, wasNearTop: true), "能滚 60pt 的页面在顶部仍藏起来")
        // 一屏放得下的页：永远不藏。
        check(!R.isNearTop(offset: 0, maxOffset: 20, scrollable: false, wasNearTop: true), "不能滚的页面不能藏底栏")
        check(!R.isScrollable(contentHeight: 700, visibleHeight: 680), "只高出 20pt 不算要滚动")
        check(R.isScrollable(contentHeight: 900, visibleHeight: 680), "高出 220pt 算要滚动")

        check(R.presence(nearTop: true, peeking: false) == .hidden, "顶部那段 = 藏起来")
        check(R.presence(nearTop: true, peeking: true) == .expanded, "鼠标停在底部唤出时整条显示")
        check(R.presence(nearTop: false, peeking: false) == .expanded, "滚过出现线 = 整条显示")

        // 滚到底时胶囊一定出来：留白要放得下整条胶囊，最后一行不被盖住。
        check(R.contentInset >= R.expandedHeight + R.bottomMargin, "底部留白要放得下整条胶囊")
        check(R.contentInset <= 72, "底部留白不能比原来的 76pt 还大，实际 \(R.contentInset)")
        check(R.hiddenOffset > R.expandedHeight + R.bottomMargin, "藏起来时要整条滑出面板底边")

        if failures.isEmpty { print("tab bar reveal checks passed") } else { exit(1) }
    }
}
