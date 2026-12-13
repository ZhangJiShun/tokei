import Foundation

/// 定时刷新的节奏决策（纯函数，方便单测）。
enum RefreshPolicy {
    /// 面板关着、但没在监听会话日志（不知道用没用）：2 分钟一刷。
    static let idleInterval: TimeInterval = 120
    /// 面板关着、最近刚用过 AI 工具（或刚有新写入事件）：30 秒一刷，让菜单栏、悬停卡片与额度提醒尽快跟上新读数。
    static let activeInterval: TimeInterval = 30
    /// 面板开着：每次刷新要拉起一次 Python（约 0.8 秒 CPU），30 秒一刷已够用；倒计时等由本地时间推算，不依赖刷新。
    static let visibleInterval: TimeInterval = 30
    /// 面板开着、会话日志没有新写入时的放慢间隔（也是额度数据最长不刷新的间隔）。
    static let visibleQuietInterval: TimeInterval = 60
    static let quietInterval: TimeInterval = 300
    static let quietAfter: TimeInterval = 15 * 60
    /// 周期重置后等几秒再补刷，避免卡在重置边界前拿回旧周期读数。
    static let resetGrace: TimeInterval = 5

    /// - Parameters:
    ///   - watching: 是否在监听会话日志（不监听就不知道有没有活动，不能据此放慢）。
    ///   - hadActivityEvent: 距上次刷新开始以来是否收到过会话日志文件事件。
    ///   - sinceLastActive: 距各工具最近一次活动多久；nil 表示没有记录。
    ///   - nextResetAfterRefresh: 上次刷新开始之后最早到来的周期重置距上次刷新开始的秒数；nil 或 <= 0 表示无需提前唤醒。
    static func interval(visible: Bool, watching: Bool, hadActivityEvent: Bool,
                         sinceLastActive: TimeInterval?,
                         nextResetAfterRefresh: TimeInterval? = nil) -> TimeInterval {
        let base: TimeInterval
        if visible {
            base = (watching && !hadActivityEvent) ? visibleQuietInterval : visibleInterval
        } else if !watching {
            base = idleInterval
        } else if hadActivityEvent {
            base = activeInterval
        } else if let s = sinceLastActive, s < quietAfter {
            base = tailInterval(sinceLastActive: s)
        } else {
            base = quietInterval
        }

        if let resetDelay = nextResetAfterRefresh, resetDelay > 0 {
            return min(base, max(activeInterval, resetDelay + resetGrace))
        }
        return base
    }

    /// 15 分钟尾巴内没有新写入时的逐步退避：前 1 分钟维持 30s，随后 60s → 120s → 240s → 300s。
    private static func tailInterval(sinceLastActive s: TimeInterval) -> TimeInterval {
        if s < 60 { return activeInterval }
        if s < 180 { return 60 }
        if s < 480 { return 120 }
        return 240
    }
}
