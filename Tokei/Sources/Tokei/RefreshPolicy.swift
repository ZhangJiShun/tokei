import Foundation

/// 定时刷新的节奏决策（纯函数，方便单测）。
enum RefreshPolicy {
    /// 面板关着、但没在监听会话日志（不知道用没用）：2 分钟一刷。
    static let idleInterval: TimeInterval = 120
    /// 面板关着、最近 15 分钟在用 AI 工具：30 秒一刷，和上游一致，让菜单栏和悬停卡片尽快跟上新读数。
    static let activeInterval: TimeInterval = 30
    /// 面板开着：每次刷新要拉起一次 Python（约 0.8 秒 CPU），30 秒一刷已够用；倒计时等由本地时间推算，不依赖刷新。
    static let visibleInterval: TimeInterval = 30
    /// 面板开着、会话日志没有新写入时的放慢间隔（也是额度数据最长不刷新的间隔）。
    static let visibleQuietInterval: TimeInterval = 60
    static let quietInterval: TimeInterval = 300
    static let quietAfter: TimeInterval = 15 * 60

    /// - Parameters:
    ///   - watching: 是否在监听会话日志（不监听就不知道有没有活动，不能据此放慢）。
    ///   - hadActivityEvent: 距上次刷新开始以来是否收到过会话日志文件事件。
    ///   - sinceLastActive: 距各工具最近一次活动多久；nil 表示没有记录。
    static func interval(visible: Bool, watching: Bool, hadActivityEvent: Bool,
                         sinceLastActive: TimeInterval?) -> TimeInterval {
        if visible {
            return (watching && !hadActivityEvent) ? visibleQuietInterval : visibleInterval
        }
        guard watching else { return idleInterval }
        if let s = sinceLastActive, s < quietAfter { return activeInterval }
        return quietInterval
    }
}
