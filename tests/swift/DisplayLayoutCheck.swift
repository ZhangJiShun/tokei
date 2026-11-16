import Foundation

// 主显示器切换的纯逻辑检查：不碰显示器。
@main
struct DisplayLayoutCheck {
    static var failures: [String] = []
    static func check(_ ok: Bool, _ msg: String) { if !ok { failures.append(msg); print("FAIL " + msg) } }

    static func main() {
        // 你的真实布局：Dell 在原点，内建屏在它右边、顶端低 98
        let dell = DisplayFrame(id: 5, x: 0, y: 0, width: 1920, height: 1080)
        let mac = DisplayFrame(id: 1, x: 1920, y: 98, width: 1512, height: 982)
        let frames = [dell, mac]

        check(DisplayLayoutLogic.mainID(in: frames) == 5, "原点那块是主屏")

        let o = DisplayLayoutLogic.origins(settingMain: 1, in: frames)
        check(o?[1]?.x == 0 && o?[1]?.y == 0, "内建屏挪到原点")
        check(o?[5]?.x == -1920 && o?[5]?.y == -98, "Dell 平移到 (-1920,-98)")
        // 相对位置不变
        if let o, let a = o[1], let b = o[5] {
            check(a.x - b.x == mac.x - dell.x && a.y - b.y == mac.y - dell.y, "相对位置不变")
        } else { check(false, "应该有结果") }

        // 设成已经是主屏的：原样不动
        let same = DisplayLayoutLogic.origins(settingMain: 5, in: frames)
        check(same?[5]?.x == 0 && same?[1]?.x == 1920 && same?[1]?.y == 98, "设成当前主屏时不变")

        check(DisplayLayoutLogic.origins(settingMain: 99, in: frames) == nil, "不存在的屏返回 nil")
        check(DisplayLayoutLogic.mainID(in: []) == nil, "没有屏幕不崩")

        if failures.isEmpty { print("display layout checks passed") } else { exit(1) }
    }
}
