import Foundation

/// 失败时直接写到标准错误并以非零状态退出，让调用它的 Python 测试读到失败。
private func verify(_ ok: @autoclosure () -> Bool, _ why: String, line: UInt = #line) {
    guard ok() else {
        FileHandle.standardError.write(Data("FmtTimeCheck 第 \(line) 行失败：\(why)\n".utf8))
        exit(1)
    }
}

private func shifted(_ reference: Date, by seconds: Int) -> Date {
    reference.addingTimeInterval(TimeInterval(seconds))
}

@main
struct FmtTimeCheck {
    static func main() {
        L10n.forcedLanguage = AppLanguage.zh
        checkLocalTime()
        checkRemaining()
        checkSpan()
        checkNativeMoney()
        print("fmt time checks passed")
    }

    /// 到期时间要跟着系统时区走，不再固定写北京时间。基准：2026-10-23 04:53 UTC。
    private static func checkLocalTime() {
        let deadline = 1_792_731_180
        let losAngeles = TimeZone(identifier: "America/Los_Angeles")!
        let shanghai = TimeZone(identifier: "Asia/Shanghai")!
        NSTimeZone.default = losAngeles
        verify(Fmt.localTime(deadline) == "10-22 21:53", "洛杉矶应是 10-22 21:53")
        NSTimeZone.default = shanghai
        verify(Fmt.localTime(deadline) == "10-23 12:53", "换成上海要跟着变")
        verify(Fmt.localTimeZoneCaption().hasPrefix("本地 · "), "列表上要注明用的是本地时区")
    }

    private static func checkRemaining() {
        let deadline = 1_792_731_180
        let at = Date(timeIntervalSince1970: TimeInterval(deadline))
        let cases: [(secondsBefore: Int, expected: String, why: String)] = [
            (16 * 86400 + 6 * 3600 + 120, "16d6h", "十几天后到期按天显示"),
            (26 * 3600 + 5 * 60, "1d2h", "超过一天统一按天写，和表盘、配速行同一个阈值"),
            (2 * 3600 + 5 * 60, "2h05m", "一天以内：小时加补零的分钟"),
            (30, "1m", "不足一分钟也不能写 0m"),
            (-60, "已到期", "过了时间就是已到期"),
        ]
        for c in cases {
            verify(Fmt.remaining(deadline, now: shifted(at, by: -c.secondsBefore)) == c.expected, c.why)
        }
    }

    /// 所有倒计时、预计用尽都走同一个时长写法。
    private static func checkSpan() {
        let cases: [(minutes: Double, expected: String, why: String)] = [
            (32, "32m", "只有分钟"),
            (125, "2h05m", "小时加补零分钟"),
            (8280, "5d18h", "天加小时"),
            (10080, "7d0h", "整周写 7d0h，不写 168h0m"),
            (1440 + 29.0, "1d0h", "一天零几分钟按小时四舍五入"),
            (-3, "0m", "负数不能崩"),
        ]
        for c in cases { verify(Fmt.span(minutes: c.minutes) == c.expected, c.why) }
        verify(Fmt.countdown(nil) == "—", "没有重置时间写破折号，不写问号")
    }

    private static func checkNativeMoney() {
        let mixed = nativeMoneyParts(126.24, 0.21)
        verify(mixed.primary == "$126.24" && mixed.secondary == "+ ¥0.21", "双币种：主段美元，次段加人民币")
        let yuanOnly = nativeMoneyParts(0, 2.28)
        verify(yuanOnly.primary == "¥2.28" && yuanOnly.secondary == nil, "只有人民币：主段人民币，没有次段")
        let dollarOnly = nativeMoneyParts(5)
        verify(dollarOnly.primary == "$5.00" && dollarOnly.secondary == nil, "只有美元：主段美元，没有次段")
        verify(nativeMoney(126.24, 0.21) == "$126.24 + ¥0.21", "nativeMoney 双币种输出不能变")
        verify(nativeMoney(0.001) == "<$0.01", "不到一分钱的写法不能变")
    }
}
