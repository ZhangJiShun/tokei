import Foundation
import CoreGraphics

// 「擦屏幕」什么时候该恢复的判断。只有 Foundation / CoreGraphics，不碰界面，所以能单独编译、单独测试。
//
// 规则（都为了「擦屏时别被误触发，擦完又能立刻恢复」）：
//   · 黑屏后前 `graceSeconds` 秒不响应：点按钮那一下手还在抖，鼠标也还在移动；
//   · 之后鼠标移动超过 `moveThreshold` 个点、或有点击 / 滚动，就恢复；
//   · 超过 `timeout` 没人碰，兜底自动恢复。

public struct WipeScreenGuard {
    public static let graceSeconds: TimeInterval = 2
    public static let moveThreshold: CGFloat = 8
    public static let defaultMinutes = 2
    public static let minuteChoices = [2, 5, 10]
    public static let minutesKey = "wipeScreenMinutes"

    /// 设置里选的自动恢复时长（分钟），非法值回到默认。
    public static func minutes(from stored: Int) -> Int {
        minuteChoices.contains(stored) ? stored : defaultMinutes
    }

    public enum Decision: Equatable { case ignore, restore }

    public let startedAt: Date
    public let timeout: TimeInterval
    /// 比较移动距离的基准点：保护期内跟着鼠标走，保护期一过就固定下来。
    private var anchor: CGPoint?

    public init(startedAt: Date, timeout: TimeInterval, mouseAt: CGPoint? = nil) {
        self.startedAt = startedAt
        self.timeout = timeout
        self.anchor = mouseAt
    }

    private func inGrace(_ now: Date) -> Bool {
        now.timeIntervalSince(startedAt) < Self.graceSeconds
    }

    /// 鼠标 / 触控板移动到了 `point`（全局坐标）。
    public mutating func mouseMoved(to point: CGPoint, at now: Date) -> Decision {
        if inGrace(now) { anchor = point; return .ignore }
        guard let base = anchor else { anchor = point; return .ignore }
        let distance = hypot(point.x - base.x, point.y - base.y)
        return distance >= Self.moveThreshold ? .restore : .ignore
    }

    /// 点击、滚动：保护期之后一碰就恢复。
    public func mouseClicked(at now: Date) -> Decision {
        inGrace(now) ? .ignore : .restore
    }

    /// 兜底：到时间了就恢复（保护期不影响它）。
    public func expired(at now: Date) -> Bool {
        now.timeIntervalSince(startedAt) >= timeout
    }
}
