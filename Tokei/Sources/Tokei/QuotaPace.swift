import Foundation

/// 配速：由「剩余 %」和「距重置还有多久」推算现在用得快还是慢，按此速度能不能撑到重置。
///
/// 纯函数，不读时钟、不读界面状态：调用方把"现在到重置还剩几分钟"传进来。
/// 只在窗口总长已知（5 小时、周）时才有意义；周期长度未知的窗口（如 Kimi 订阅）不要调用。
struct QuotaPace: Equatable {
    enum Tone: Equatable { case ok, warn, crit }

    /// 窗口已经过去的比例 0…1。
    var elapsed: Double
    /// 匀速消耗时，此刻本该还剩的比例 0…1（= 1 − elapsed）。
    var expectedRemaining: Double
    /// 实际剩余比本该剩余的多（正）或少（负），单位：百分点。
    var deltaPoints: Int
    /// 按目前速度是否能撑到重置。
    var lastsUntilReset: Bool
    /// 按目前速度还能撑多久（分钟，从现在算起）；能撑到重置时为 nil。
    var minutesUntilDepleted: Double?
    var tone: Tone

    /// - Parameters:
    ///   - remainingPct: 剩余额度 0…100。
    ///   - minutesToReset: 现在距重置还有多少分钟。
    ///   - windowMinutes: 窗口总长（分钟）。
    /// - Returns: 窗口总长无效、或已过重置时刻时返回 nil（读数已过期，没有配速可言）。
    static func evaluate(remainingPct: Double, minutesToReset: Double, windowMinutes: Double) -> QuotaPace? {
        guard windowMinutes > 0, minutesToReset > 0, remainingPct.isFinite, minutesToReset.isFinite else { return nil }
        let total = windowMinutes
        let rem = min(minutesToReset, total)
        let pct = max(0, min(100, remainingPct))
        let elapsed = 1 - rem / total
        let remainingFraction = pct / 100
        let expected = 1 - elapsed
        let used = 1 - remainingFraction
        let delta = Int(((remainingFraction - expected) * 100).rounded())

        // 已用很少、或窗口刚开始时，速度估计不可靠：当作撑得到。
        var depletes: Double?
        if used > 0.02 && elapsed > 0.03 {
            depletes = total * (elapsed / used) - total * elapsed
        }
        let lasts = depletes.map { $0 >= rem } ?? true
        let tone: Tone = pct <= 15 ? .crit : (pct <= 30 || !lasts) ? .warn : .ok
        return QuotaPace(elapsed: elapsed, expectedRemaining: expected, deltaPoints: delta,
                         lastsUntilReset: lasts, minutesUntilDepleted: lasts ? nil : depletes, tone: tone)
    }

    /// 时长的紧凑写法：`5d18h` / `2h05m` / `32m`，与菜单栏、额度行的倒计时同一风格。
    static func duration(minutes: Double) -> String {
        let m = max(0, Int(minutes.rounded()))
        // 天级别按小时四舍五入（5d17h 而不是 5d16h59m），用整小时数换算才不会出现 "1d24h"。
        if m >= 1440 {
            let hours = Int((Double(m) / 60).rounded())
            return "\(hours / 24)d\(hours % 24)h"
        }
        if m >= 60 { return "\(m / 60)h" + String(format: "%02d", m % 60) + "m" }
        return "\(m)m"
    }
}
