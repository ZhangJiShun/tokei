import Foundation

private func expect(_ ok: @autoclosure () -> Bool, _ why: String, line: UInt = #line) {
    guard ok() else {
        FileHandle.standardError.write(Data("PanelTypographyCheck 第 \(line) 行失败：\(why)\n".utf8))
        exit(1)
    }
}

@main
struct PanelTypographyCheck {
    static func main() {
        Lingo.forcedLanguage = AppLanguage.zh   // 断言写的是中文，不能随测试机的系统语言变
        checkSizes()
        checkFloor()
        print("panel typography checks passed")
    }

    private static func checkSizes() {
        expect(TextScaleChoice.small.scale == 1, "小号保持现有字号")
        expect(TextScaleChoice.large.scale == 1.12, "大号用有上限的放大系数")
        expect(TextScaleChoice.large.label == "大", "大号要有面向用户的名字")
        expect(TextScaleChoice.allCases == [.small, .large], "只开放这两档")
    }

    /// 7pt、8pt 的小标签不会比下限更小；正常字号不受影响。
    private static func checkFloor() {
        let floor = TextScaleChoice.minimumPoints
        expect(floor == 8.5, "下限是 8.5pt")
        expect(TextScaleChoice.small.scale * 7 < floor, "前提：7pt 的标签确实低于下限")
        for tiny in [7.0, 8.0] {
            expect(TextScaleChoice.scaled(tiny) >= floor, "\(tiny)pt 的小标签要被抬到下限，实际 \(TextScaleChoice.scaled(tiny))")
        }
        expect(TextScaleChoice.scaled(12) >= 12, "正常文字不动")
    }
}
