import Foundation

private enum TestFailure: Error {
    case assertion(String)
}

@main
struct PanelTypographyCheck {
    static func main() throws {
        // 断言的是中文输出，不能随跑测试那台机器的系统语言变化。
        L10n.forcedLanguage = .zh
        // 偏好设置域用临时目录里的绝对路径：写在这里而不是 ~/Library/Preferences，
        // 那边即使 removePersistentDomain 也会被系统留下一个空 .plist（每跑一次测试多一个）。
        let suiteNameDir = FileManager.default.temporaryDirectory.appendingPathComponent("tokei-defaults-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: suiteNameDir, withIntermediateDirectories: true)
        let suiteName = suiteNameDir.appendingPathComponent("defaults").path
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw TestFailure.assertion("could not create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName); try? FileManager.default.removeItem(at: suiteNameDir) }

        try expect(PanelFontSize.small.scale == 1, "small should preserve current sizes")
        try expect(PanelFontSize.large.scale == 1.12, "large should use the bounded scale")
        try expect(PanelFontSize.large.label == "大", "large should have a user-facing label")
        try expect(PanelFontSize.allCases == [.small, .large], "only two sizes should be exposed")

        // 字号下限：7pt、8pt 的标签也不会小于 8.5；正常字号不受影响，大号照常按比例放大。
        let floor = PanelFontSize.minimumPoints
        try expect(floor == 8.5, "the floor is 8.5pt")
        try expect(PanelFontSize.small.scale * 7 < floor, "sanity: a 7pt label is below the floor")
        try expect(PanelFontSize.scaled(7) >= floor && PanelFontSize.scaled(8) >= floor,
                   "tiny labels are lifted to the floor: \(PanelFontSize.scaled(7))")
        try expect(PanelFontSize.scaled(12) >= 12, "normal text is untouched")

        print("panel typography checks passed")
    }

    private static func expect(_ condition: @autoclosure () -> Bool,
                               _ message: String) throws {
        if !condition() {
            throw TestFailure.assertion(message)
        }
    }
}
