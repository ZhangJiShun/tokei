import Foundation

// 悬浮标签栏纯规则的检查：顶部藏起、滚过能滚距离的 45%（最多 140pt）出现、滚回去防抖、热区不会来回闪。
// 两种动画（设置里二选一）：12/3 方案 A 圆钮（默认）只浮出圆钮、鼠标移上去才展开、底部留白放得下圆钮；
// 12/2 方案 B 整条滑出原样保留（整条出来、留白放得下整条胶囊）。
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

        // 圆钮（默认）三种样子：滚过出现线只浮出圆钮，不自动展开（12/3 用户定）；只有鼠标移上去 / 点了 / 刚换页才展开。
        check(R.presence(.orb, nearTop: true, peeking: false) == .hidden, "顶部那段 = 藏起来")
        check(R.presence(.orb, nearTop: false, peeking: false) == .collapsed, "滚过出现线 = 收起的圆钮，不能自己展开")
        check(R.presence(.orb, nearTop: true, peeking: true) == .expanded, "藏着时鼠标停在底部正中 = 直接展开")
        check(R.presence(.orb, nearTop: false, peeking: true) == .expanded, "鼠标移到圆钮上 = 展开")
        check(R.Presence.hidden < .collapsed && R.Presence.collapsed < .expanded, "从小到大：藏起 < 圆钮 < 展开")
        // 整条滑出（12/3 用户要求保留）：和 12/2 那版一样只有藏起 / 整条两种，滚过出现线直接整条出来。
        check(R.presence(.slide, nearTop: true, peeking: false) == .hidden, "整条滑出：顶部那段藏起来")
        check(R.presence(.slide, nearTop: false, peeking: false) == .expanded, "整条滑出：滚过出现线整条出来")
        check(R.presence(.slide, nearTop: true, peeking: true) == .expanded, "整条滑出：藏着时鼠标停在底部正中唤出")
        for top in [true, false] { for peek in [true, false] {
            check(R.presence(.slide, nearTop: top, peeking: peek) != .collapsed, "整条滑出没有圆钮")
        } }
        check(R.Mode(rawValue: "orb") == .orb && R.Mode(rawValue: "slide") == .slide, "设置里存的值不能改名（改了用户的选择会丢）")

        // 圆钮和展开后的胶囊同一条中线：收起 / 展开只往两边长，不上下跳。
        check(R.orbBottom + R.orbSize / 2 == R.bottomMargin + R.expandedHeight / 2, "圆心和胶囊中线对齐")
        check(R.orbSize == 44, "圆钮 44pt（效果图 A）")
        // 圆钮：滚到底时是圆钮，留白放得下圆钮，最后一行不被挡；比整条胶囊的 68pt 小。
        check(R.contentInset(.orb) >= R.orbBottom + R.orbSize, "底部留白要放得下圆钮")
        check(R.contentInset(.orb) <= 64, "圆钮的底部留白比整条胶囊小，实际 \(R.contentInset(.orb))")
        check(R.hiddenOffset(.orb) > R.orbBottom + R.orbSize, "藏起来时圆钮要完全沉出面板底边")
        // 整条滑出：和 12/2 那版数值一样，滚到底整条胶囊不盖最后一行，藏起时整条出了面板底边。
        check(R.contentInset(.slide) == 68, "整条滑出的底部留白仍是 68pt，实际 \(R.contentInset(.slide))")
        check(R.contentInset(.slide) >= R.expandedHeight + R.bottomMargin, "整条滑出：留白放得下整条胶囊")
        check(R.hiddenOffset(.slide) == 76 && R.hiddenOffset(.slide) > R.expandedHeight + R.bottomMargin, "整条滑出：藏起来整条出了面板底边")

        // 热区：收起、藏起的热区里任何一点都在展开的热区里，鼠标停在边上不会来回闪。
        for b in stride(from: 0.0, through: 80.0, by: 2) {
            for x in stride(from: -200.0, through: 200.0, by: 4) {
                for small in [R.Presence.hidden, .collapsed] where R.pointerInZone(small, fromBottom: b, fromCenterX: x) {
                    check(R.pointerInZone(.expanded, fromBottom: b, fromCenterX: x), "热区不能出现「展开后反而出了热区」：\(small) b=\(b) x=\(x)")
                }
            }
        }
        check(R.pointerInZone(.collapsed, fromBottom: 36, fromCenterX: 0), "圆钮正中算移上去")
        check(!R.pointerInZone(.collapsed, fromBottom: 36, fromCenterX: 60), "圆钮旁边 60pt 不算（去点同一行的内容不误展开）")
        check(R.pointerInZone(.collapsed, fromBottom: 60, fromCenterX: 30), "圆钮上方一点、偏一点也算")
        check(!R.pointerInZone(.hidden, fromBottom: 40, fromCenterX: 0), "藏着时只认贴底 32pt")
        check(R.pointerInZone(.expanded, fromBottom: 10, fromCenterX: 170), "展开时底部整条都算")

        if failures.isEmpty { print("tab bar reveal checks passed") } else { exit(1) }
    }
}
