import Foundation

private func expect(_ ok: Bool, _ why: String) {
    guard ok else {
        FileHandle.standardError.write(Data("LocalizationCheck 失败：\(why)\n".utf8))
        exit(1)
    }
}

@main
struct LocalizationCheck {
    static func main() {
        checkPassThrough()
        checkFormatting()
        checkCollectorText()
        checkNumberUnits()
        print("localization checks passed")
    }

    /// 只发中文版：原文透传，占位符安全替换。
    private static func checkPassThrough() {
        expect(Lingo.isChinese, "只有中文的版本必须一直报告 isChinese")
        expect(L("防休眠") == "防休眠", "中文原样返回")
        expect(L("已用 %@%%", "38") == "已用 38%", "占位符替换结果：\(L("已用 %@%%", "38"))")
        expect(Lingo.data("连续 12 天") == "连续 12 天", "采集器给的中文不动")
    }

    private static func checkFormatting() {
        expect(Lingo.format("%2$@ – %1$@ %%", ["a", "b"]) == "b – a %", "位置参数和字面百分号")
        expect(Lingo.format("%@ / %@", [1, 2]) == "1 / 2", "非字符串参数")
        expect(Lingo.format("仅 %@ 项", []) == "仅  项", "参数不够时要安全降级，不崩")
    }

    /// 多行的采集器输出、同步输出保持原来的中文行。
    private static func checkCollectorText() {
        let report = ["已更新 454 个在线模型，保留 144 个历史模型 → /tmp/pricing.json",
                      "已核对 12 个 OpenAI 官方模型价格"].joined(separator: "\n")
        expect(Lingo.trimmedReportLines(report + "\n\n") == report, "价格更新报告要原样保留（去掉末尾空行）")

        let syncError = "From github.com:someone/tokei-data\nTokei sync error: 同步仓库必须位于 main 分支，当前为 feature/x"
        expect(Lingo.normalizedSyncOutput(syncError) == syncError, "同步失败的细节原样保留")
    }

    /// 万 / 亿 / 万亿 三档单位，以及星期标签。
    private static func checkNumberUnits() {
        let expectations: [(Int, String)] = [
            (1_500, "1500"), (12_345, "1.2万"), (19_800_000, "1980.0万"),
            (99_999_999, "1.0亿"), (430_000_000, "4.3亿"), (1_500_000_000, "15.0亿"),
            (999_900_000_000, "9999.0亿"), (2_104_300_000_000, "2.1万亿"),
        ]
        for (value, text) in expectations {
            expect(Fmt.compactCount(value) == text, "\(value) 应写成 \(text)，实际 \(Fmt.compactCount(value))")
        }
        expect(Fmt.weekdayInitials == ["一", "二", "三", "四", "五", "六", "日"], "星期标签")
    }
}
