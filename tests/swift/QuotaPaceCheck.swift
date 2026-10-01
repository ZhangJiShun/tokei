import Foundation

private enum TestFailure: Error {
    case assertion(String)
}

@main
struct QuotaPaceCheck {
    static func main() throws {
        // 5 小时窗口，过去 175 分钟（剩 125），剩余 69%：匀速应剩 41.7%，有余量，撑得到重置。
        let ahead = try require(QuotaPace.evaluate(remainingPct: 69, minutesToReset: 125, windowMinutes: 300))
        try expect(ahead.deltaPoints == 27, "5h window: 69% left with 125m to go should be +27 points, got \(ahead.deltaPoints)")
        try expect(ahead.lastsUntilReset, "5h window should last until reset")
        try expect(ahead.minutesUntilDepleted == nil, "no depletion estimate when it lasts")
        try expect(ahead.tone == .ok, "comfortable pace is ok")

        // 周窗口，过去 1800 分钟（剩 8280/10080），剩余 79%：偏快 3 个点，按此速度会提前用完。
        let week = try require(QuotaPace.evaluate(remainingPct: 79, minutesToReset: 8280, windowMinutes: 10080))
        try expect(week.deltaPoints == -3, "weekly: expected -3 points, got \(week.deltaPoints)")
        try expect(!week.lastsUntilReset, "weekly: should run out before reset")
        let depl = try require(week.minutesUntilDepleted)
        try expect(QuotaPace.duration(minutes: depl) == "4d17h", "weekly: depletion in 4d17h, got \(QuotaPace.duration(minutes: depl))")
        try expect(week.tone == .warn, "running out early is a warning")

        // ≤15% 一律 crit；15–30% 一律至少 warn。
        let low = try require(QuotaPace.evaluate(remainingPct: 12, minutesToReset: 100, windowMinutes: 300))
        try expect(low.tone == .crit, "<=15% is critical")
        let mid = try require(QuotaPace.evaluate(remainingPct: 28, minutesToReset: 250, windowMinutes: 300))
        try expect(mid.tone != .ok, "<=30% is at least a warning")

        // 窗口刚开始（已过去 <3%）或几乎没用：速度不可靠，当作撑得到。
        let fresh = try require(QuotaPace.evaluate(remainingPct: 98, minutesToReset: 298, windowMinutes: 300))
        try expect(fresh.lastsUntilReset && fresh.minutesUntilDepleted == nil, "a fresh window is never flagged")

        // 无效输入：窗口长度 ≤0、已过重置时刻、非有限数 → nil。
        try expect(QuotaPace.evaluate(remainingPct: 50, minutesToReset: 10, windowMinutes: 0) == nil, "zero window")
        try expect(QuotaPace.evaluate(remainingPct: 50, minutesToReset: 0, windowMinutes: 300) == nil, "already reset")
        try expect(QuotaPace.evaluate(remainingPct: 50, minutesToReset: -5, windowMinutes: 300) == nil, "past reset")
        try expect(QuotaPace.evaluate(remainingPct: .nan, minutesToReset: 10, windowMinutes: 300) == nil, "NaN")

        // 重置时间比窗口总长还远（时钟偏差）：按整窗口算，不崩。
        let skew = try require(QuotaPace.evaluate(remainingPct: 100, minutesToReset: 400, windowMinutes: 300))
        try expect(skew.elapsed == 0 && skew.deltaPoints == 0, "clamped to a full window")

        // 时长写法。
        try expect(QuotaPace.duration(minutes: 32) == "32m", "minutes")
        try expect(QuotaPace.duration(minutes: 125) == "2h05m", "hours+minutes")
        try expect(QuotaPace.duration(minutes: 8280) == "5d18h", "days+hours")

        print("quota pace checks passed")
    }

    private static func require<T>(_ value: T?, _ message: String = "expected a value") throws -> T {
        guard let value else { throw TestFailure.assertion(message) }
        return value
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw TestFailure.assertion(message) }
    }
}
