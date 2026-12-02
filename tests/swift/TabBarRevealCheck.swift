import Foundation

// 悬浮标签栏纯规则的检查：顶部藏起来、滚过一段才弹出、滚回去防抖、底部留白只够放圆钮。
@main
struct TabBarRevealCheck {
    static var failures: [String] = []
    static func check(_ ok: Bool, _ msg: String) { if !ok { failures.append(msg); print("FAIL " + msg) } }

    static func main() {
        typealias R = TabBarReveal
        // 长页面（能滚 600pt）：顶部藏起来，滚过 100pt 才出现。
        check(R.isNearTop(offset: 0, maxOffset: 600, scrollable: true, wasNearTop: false), "长页面在顶部要藏起来")
        check(R.isNearTop(offset: 99, maxOffset: 600, scrollable: true, wasNearTop: true), "还没滚过 100pt 不出现")
        check(!R.isNearTop(offset: 101, maxOffset: 600, scrollable: true, wasNearTop: true), "滚过 100pt 要弹出圆钮")
        // 防抖：已经出现后，滚回到 80pt 不藏，回到 60pt 以内才藏。
        check(!R.isNearTop(offset: 80, maxOffset: 600, scrollable: true, wasNearTop: false), "刚出现后在临界点附近不能一闪就藏")
        check(R.isNearTop(offset: 50, maxOffset: 600, scrollable: true, wasNearTop: false), "滚回顶部附近要藏起来")
        // 只能滚一点的页面：按能滚距离的一半算，滚到底一定出现。
        check(!R.isNearTop(offset: 60, maxOffset: 60, scrollable: true, wasNearTop: true), "能滚 60pt 的页面滚到底必须出现")
        check(R.isNearTop(offset: 10, maxOffset: 60, scrollable: true, wasNearTop: true), "能滚 60pt 的页面在顶部仍藏起来")
        // 一屏放得下的页：永远不藏（没有别的办法看到底栏）。
        check(!R.isNearTop(offset: 0, maxOffset: 20, scrollable: false, wasNearTop: true), "不能滚的页面不能藏底栏")
        check(!R.isScrollable(contentHeight: 700, visibleHeight: 680), "只高出 20pt 不算要滚动")
        check(R.isScrollable(contentHeight: 900, visibleHeight: 680), "高出 220pt 算要滚动")

        // 样子：展开时不管在不在顶部都整条显示；折叠 + 顶部 = 藏起来。
        check(R.presence(folded: false, nearTop: true) == .expanded, "展开优先（鼠标停在底部唤出时）")
        check(R.presence(folded: true, nearTop: true) == .hidden, "折叠 + 顶部 = 藏起来")
        check(R.presence(folded: true, nearTop: false) == .folded, "折叠 + 滚过顶部 = 圆钮")

        // 2026-12-02 用户反馈「悬浮却占了底部一大条」：底部留白只够放圆钮，不再按展开胶囊（56pt + 边距）留。
        check(R.contentInset == R.foldedSize + R.bottomMargin + R.contentGap, "底部留白 = 圆钮 + 离底 + 一道缝")
        check(R.contentInset <= 52, "底部留白不能超过 52pt（原来 76pt 被指出太占地方），实际 \(R.contentInset)")
        check(R.foldedSize <= 40 && R.bottomMargin <= 8, "圆钮不超过 40pt、离底不超过 8pt")
        // 关掉自动折叠时胶囊一直展开：留白必须盖得住整条胶囊（审查指出 52pt 会让胶囊压住最后一行）。
        check(R.expandedContentInset >= R.expandedHeight + R.bottomMargin, "常驻展开时留白要放得下整条胶囊")
        // 内容只比一屏多一点（不算能滚）时，展开的胶囊会压住最后一行：要允许收成圆钮（审查第 2 轮指出）。
        check(R.canFold(contentHeight: 700, visibleHeight: 680), "高出 20pt 的页要能收成圆钮，不然胶囊一直压着最后一行")
        check(R.canFold(contentHeight: 675, visibleHeight: 680), "矮 5pt 也会被胶囊压到，要能收")
        check(!R.canFold(contentHeight: 600, visibleHeight: 680), "一屏放得下还有富余的页保持展开")

        if failures.isEmpty { print("tab bar reveal checks passed") } else { exit(1) }
    }
}
