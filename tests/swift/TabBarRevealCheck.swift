import Foundation

// 悬浮标签栏纯规则的检查：跟着滚动方向出现 / 藏起（12/3 用户定：往下滚出现、往上滚藏起，同一方向连续 16pt 才算）、
// 刚打开 / 换页在顶部时藏着、热区不会来回闪。两种动画（设置里二选一）：整条滑出（默认）整条出来、留白放得下整条胶囊；
// 圆钮只浮出圆钮、鼠标移上去才展开、底部留白放得下圆钮。
@main
struct TabBarRevealCheck {
    static var failures: [String] = []
    static func check(_ ok: Bool, _ msg: String) { if !ok { failures.append(msg); print("FAIL " + msg) } }

    static func main() {
        typealias R = TabBarReveal
        check(R.directionThreshold == 16, "同一方向连续滚够 16pt 才算（用户在效果图上选的「适中」）")
        // 不是用户在滚时（打开面板、换页）：能滚的页在顶部藏着，一屏放得下的不藏。
        check(R.hiddenAtRest(offset: 0, scrollable: true), "面板刚打开在顶部要藏起来")
        check(!R.hiddenAtRest(offset: 200, scrollable: true), "不在顶部（比如数据晚到前已滚下去）不藏")
        check(!R.hiddenAtRest(offset: 0, scrollable: false), "一屏放得下的页不能藏底栏（没法往下滚把它叫出来）")
        check(!R.isScrollable(contentHeight: 700, visibleHeight: 680), "只高出 20pt 不算要滚动")
        check(R.isScrollable(contentHeight: 900, visibleHeight: 680), "高出 220pt 算要滚动")

        // 方向：往下滚够 16pt 出现，往上滚够 16pt 藏起。
        var d = R.ScrollDirection()
        d.reset(offset: 0, at: 0)
        check(d.feed(offset: 10, maxOffset: 500, at: 0.05) == nil, "往下才 10pt 不算")
        check(d.feed(offset: 20, maxOffset: 500, at: 0.10) == true, "往下累计 20pt 出现")
        check(d.feed(offset: 300, maxOffset: 500, at: 0.15) == true, "继续往下还是出现")
        check(d.feed(offset: 290, maxOffset: 500, at: 0.20) == nil, "往上才 10pt 不算（方向一变重新计）")
        check(d.feed(offset: 280, maxOffset: 500, at: 0.25) == false, "往上累计 20pt 藏起")
        // 触控板抖一下：上下各几 pt 来回，不会触发。
        d.reset(offset: 200, at: 1)
        var jitter: [Bool?] = []
        for (i, o) in [206.0, 199, 207, 198, 205, 200].enumerated() { jitter.append(d.feed(offset: o, maxOffset: 500, at: 1 + Double(i) * 0.03)) }
        check(jitter.allSatisfy { $0 == nil }, "上下来回抖几 pt 不能一闪一闪")
        // 停手一会儿再轻轻碰：不和上次攒的凑成一次。
        d.reset(offset: 100, at: 2)
        check(d.feed(offset: 110, maxOffset: 500, at: 2.05) == nil, "先往下 10pt")
        check(d.feed(offset: 120, maxOffset: 500, at: 3.0) == nil, "停了将近 1 秒再往下 10pt，不算凑够 16pt")
        // 滚到底的弹性回弹：位置超出底部再弹回来，不能当成往上滚把底栏藏掉。
        d.reset(offset: 480, at: 4)
        check(d.feed(offset: 500, maxOffset: 500, at: 4.02) == true, "滚到底：往下 20pt 出现")
        check(d.feed(offset: 530, maxOffset: 500, at: 4.04) == nil, "超出底部的弹性部分不算")
        check(d.feed(offset: 500, maxOffset: 500, at: 4.10) == nil, "弹回底部不算往上滚")
        // 往上滚回最顶上：不用攒够 16pt，一定藏起；顶部的弹性回弹也不算往下滚。
        d.reset(offset: 8, at: 5)
        check(d.feed(offset: 0, maxOffset: 500, at: 5.02) == false, "回到最顶上一定藏起")
        check(d.feed(offset: -25, maxOffset: 500, at: 5.04) == nil, "顶部往下拉的弹性部分不算")
        check(d.feed(offset: 0, maxOffset: 500, at: 5.10) == nil, "弹回顶部不算往下滚")

        // 圆钮三种样子：往下滚只浮出圆钮，不自动展开；只有鼠标移上去 / 点了 / 刚换页才展开。
        check(R.presence(.orb, scrollHidden: true, peeking: false) == .hidden, "该藏 = 藏起来")
        check(R.presence(.orb, scrollHidden: false, peeking: false) == .collapsed, "往下滚了 = 收起的圆钮，不能自己展开")
        check(R.presence(.orb, scrollHidden: true, peeking: true) == .expanded, "藏着时鼠标停在底部正中 = 直接展开")
        check(R.presence(.orb, scrollHidden: false, peeking: true) == .expanded, "鼠标移到圆钮上 = 展开")
        check(R.Presence.hidden < .collapsed && R.Presence.collapsed < .expanded, "从小到大：藏起 < 圆钮 < 展开")
        // 整条滑出（默认）：只有藏起 / 整条两种，往下滚直接整条出来。
        check(R.presence(.slide, scrollHidden: true, peeking: false) == .hidden, "整条滑出：该藏就藏起来")
        check(R.presence(.slide, scrollHidden: false, peeking: false) == .expanded, "整条滑出：往下滚整条出来")
        check(R.presence(.slide, scrollHidden: true, peeking: true) == .expanded, "整条滑出：藏着时鼠标停在底部正中唤出")
        for top in [true, false] { for peek in [true, false] {
            check(R.presence(.slide, scrollHidden: top, peeking: peek) != .collapsed, "整条滑出没有圆钮")
        } }
        check(R.Mode(rawValue: "orb") == .orb && R.Mode(rawValue: "slide") == .slide, "设置里存的值不能改名（改了用户的选择会丢）")
        check(R.Mode.allCases.first == .slide, "设置里默认的整条滑出排在前面")

        // 圆钮和展开后的胶囊同一条中线：收起 / 展开只往两边长，不上下跳；胶囊端圆 28 + bottomMargin 16 = 44 与面板底角同心。
        check(R.bottomMargin == 16, "悬浮底栏边距 16pt（与 44pt 面板大圆角同心），实际 \(R.bottomMargin)")
        check(R.orbBottom + R.orbSize / 2 == R.bottomMargin + R.expandedHeight / 2, "圆心和胶囊中线对齐")
        check(R.orbSize == 44, "圆钮 44pt（效果图 A）")
        // 圆钮：滚到底时是圆钮，留白放得下圆钮，最后一行不被挡；比整条胶囊留白小。
        check(R.contentInset(.orb) >= R.orbBottom + R.orbSize, "底部留白要放得下圆钮")
        check(R.contentInset(.orb) < R.contentInset(.slide), "圆钮的底部留白比整条胶囊小，实际 \(R.contentInset(.orb))")
        check(R.hiddenOffset(.orb) > R.orbBottom + R.orbSize, "藏起来时圆钮要完全沉出面板底边")
        // 整条滑出：滚到底整条胶囊不盖最后一行，藏起时整条出了面板底边。
        check(R.contentInset(.slide) == R.expandedHeight + R.bottomMargin + R.contentGap, "整条滑出的底部留白 = 胶囊高 + 底边距 + 缝，实际 \(R.contentInset(.slide))")
        check(R.contentInset(.slide) >= R.expandedHeight + R.bottomMargin, "整条滑出：留白放得下整条胶囊")
        check(R.hiddenOffset(.slide) == R.expandedHeight + R.bottomMargin + 12 && R.hiddenOffset(.slide) > R.expandedHeight + R.bottomMargin, "整条滑出：藏起来整条出了面板底边")
        check(R.expandedZoneHeight == R.expandedHeight + R.bottomMargin, "展开热区覆盖整条胶囊及底边距，实际 \(R.expandedZoneHeight)")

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
