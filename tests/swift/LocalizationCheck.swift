import Foundation

@main
struct LocalizationCheck {
    static func expect(_ condition: Bool, _ message: String) {
        if !condition {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    static func main() {
        // 纯中文透传 + 安全占位符格式化
        expect(L10n.isChinese, "Chinese-only build must always report isChinese == true")
        expect(L("防休眠") == "防休眠", "Chinese returns the key itself")
        expect(L("已用 %@%%", "38") == "已用 38%", "Chinese formats arguments: \(L("已用 %@%%", "38"))")
        expect(L10n.data("连续 12 天") == "连续 12 天", "Chinese leaves collector text alone")

        // 位置参数与字面百分号
        expect(L10n.format("%2$@ – %1$@ %%", ["a", "b"]) == "b – a %", "positional placeholders")
        expect(L10n.format("%@ / %@", [1, 2]) == "1 / 2", "non-string arguments")
        expect(L10n.format("仅 %@ 项", []) == "仅  项", "missing arguments degrade safely without crash")

        // 多行采集器/同步输出保持中文行格式
        let priceReport = "已更新 454 个在线模型，保留 144 个历史模型 → /tmp/pricing.json\n"
            + "已核对 12 个 OpenAI 官方模型价格\n"
        expect(L10n.dataLines(priceReport + "\n")
                == priceReport.trimmingCharacters(in: .newlines),
               "Chinese keeps the price update report as is")

        let syncFailure = "From github.com:someone/tokei-data\n"
            + "Tokei sync error: 同步仓库必须位于 main 分支，当前为 feature/x"
        expect(L10n.syncOutput(syncFailure) == syncFailure, "Chinese keeps the sync detail as is")

        // 中文数字单位（万 / 亿 / 万亿）与星期标签
        expect(Fmt.human(1_500) == "1500" && Fmt.human(12_345) == "1.2万", "Chinese small counts: \(Fmt.human(12_345))")
        expect(Fmt.human(19_800_000) == "1980.0万", "Chinese 19.8M is 1980.0万: \(Fmt.human(19_800_000))")
        expect(Fmt.human(99_999_999) == "1.0亿", "Chinese rounds up into 亿: \(Fmt.human(99_999_999))")
        expect(Fmt.human(430_000_000) == "4.3亿", "Chinese 亿: \(Fmt.human(430_000_000))")
        expect(Fmt.human(1_500_000_000) == "15.0亿", "Chinese uses 亿: \(Fmt.human(1_500_000_000))")
        expect(Fmt.human(999_900_000_000) == "9999.0亿", "just below 万亿 stays 亿: \(Fmt.human(999_900_000_000))")
        expect(Fmt.human(2_104_300_000_000) == "2.1万亿", "Chinese 万亿 for 1000亿+: \(Fmt.human(2_104_300_000_000))")
        expect(Fmt.weekdayLabels == ["一", "二", "三", "四", "五", "六", "日"], "Chinese weekdays")

        print("localization checks passed")
    }
}
