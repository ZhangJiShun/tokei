import Foundation

private enum TestFailure: Error {
    case assertion(String)
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure.assertion(message) }
}

@main
struct FmtTimeCheck {
    static func main() throws {
        L10n.forcedLanguage = .zh
        // 2026-10-23 04:53 UTC
        let expiry = 1_792_731_180
        NSTimeZone.default = TimeZone(identifier: "America/Los_Angeles")!
        try expect(Fmt.localTime(expiry) == "10-22 21:53", "到期时间按系统时区显示，不再固定北京时间")
        NSTimeZone.default = TimeZone(identifier: "Asia/Shanghai")!
        try expect(Fmt.localTime(expiry) == "10-23 12:53", "换个时区跟着变")
        try expect(Fmt.localTimeZoneCaption().hasPrefix("本地 · "), "列表上注明是本地时区")

        let now = Date(timeIntervalSince1970: TimeInterval(expiry))
        try expect(Fmt.remaining(expiry, now: now.addingTimeInterval(-(16 * 86400 + 6 * 3600 + 120))) == "16d6h",
                   "十几天后到期按天显示")
        try expect(Fmt.remaining(expiry, now: now.addingTimeInterval(-(26 * 3600 + 5 * 60))) == "1d2h",
                   "一天以上统一按天写，和表盘、配速行同一个阈值")
        try expect(Fmt.remaining(expiry, now: now.addingTimeInterval(-(2 * 3600 + 5 * 60))) == "2h05m",
                   "一天以内：小时 + 补零的分钟")
        try expect(Fmt.remaining(expiry, now: now.addingTimeInterval(-30)) == "1m", "不足一分钟也不显示 0m")
        try expect(Fmt.remaining(expiry, now: now.addingTimeInterval(60)) == "已到期", "过了就是已到期")
        // 统一的时长写法：所有倒计时、预计用尽都走 Fmt.span。
        try expect(Fmt.span(minutes: 32) == "32m", "分钟")
        try expect(Fmt.span(minutes: 125) == "2h05m", "小时 + 补零分钟")
        try expect(Fmt.span(minutes: 8280) == "5d18h", "天 + 小时")
        try expect(Fmt.span(minutes: 10080) == "7d0h", "整周：7d0h，而不是 168h0m")
        try expect(Fmt.span(minutes: 1440 + 29) == "1d0h", "一天零几分钟按小时四舍五入")
        try expect(Fmt.span(minutes: -3) == "0m", "负数不崩")
        try expect(Fmt.countdown(nil) == "—", "没有重置时间写破折号，不写问号")
        let both = nativeMoneyParts(126.24, 0.21)
        try expect(both.primary == "$126.24" && both.secondary == "+ ¥0.21", "双币种：主=美元，次=+ 人民币")
        let cnyOnly = nativeMoneyParts(0, 2.28)
        try expect(cnyOnly.primary == "¥2.28" && cnyOnly.secondary == nil, "只有人民币：主=人民币，无次段")
        let usdOnly = nativeMoneyParts(5)
        try expect(usdOnly.primary == "$5.00" && usdOnly.secondary == nil, "只有美元：主=美元，无次段")
        try expect(nativeMoney(126.24, 0.21) == "$126.24 + ¥0.21", "nativeMoney 双币种输出不变")
        try expect(nativeMoney(0.001) == "<$0.01", "nativeMoney 不到一分的写法不变")
        print("fmt time checks passed")
    }
}
