import Foundation
import CoreGraphics

// 「擦屏幕」什么时候该恢复的判断。只有 Foundation / CoreGraphics，不碰界面，所以能单独编译、单独测试。
//
// 规则（都为了「擦屏时别被误触发，擦完又能立刻恢复」）：
//   · 黑屏后前 `graceSeconds` 秒不响应：点按钮那一下手还在抖，鼠标也还在移动；
//   · 之后鼠标移动超过 `moveThreshold` 个点、或有点击 / 滚动，就恢复；
//   · 超过 `timeout` 没人碰，兜底自动恢复。

struct WipeScreenGuard {
    static let graceSeconds: TimeInterval = 2
    static let moveThreshold: CGFloat = 8
    static let defaultMinutes = 2
    static let minuteChoices = [2, 5, 10]
    static let minutesKey = "wipeScreenMinutes"

    /// 设置里选的自动恢复时长（分钟），非法值回到默认。
    static func minutes(from stored: Int) -> Int {
        minuteChoices.contains(stored) ? stored : defaultMinutes
    }

    enum Decision: Equatable { case ignore, restore }

    let startedAt: Date
    let timeout: TimeInterval
    /// 比较移动距离的基准点：保护期内跟着鼠标走，保护期一过就固定下来。
    private var anchor: CGPoint?

    init(startedAt: Date, timeout: TimeInterval, mouseAt: CGPoint? = nil) {
        self.startedAt = startedAt
        self.timeout = timeout
        self.anchor = mouseAt
    }

    private func inGrace(_ now: Date) -> Bool {
        now.timeIntervalSince(startedAt) < Self.graceSeconds
    }

    /// 鼠标 / 触控板移动到了 `point`（全局坐标）。
    mutating func mouseMoved(to point: CGPoint, at now: Date) -> Decision {
        if inGrace(now) { anchor = point; return .ignore }
        guard let base = anchor else { anchor = point; return .ignore }
        let distance = hypot(point.x - base.x, point.y - base.y)
        return distance >= Self.moveThreshold ? .restore : .ignore
    }

    /// 点击、滚动：保护期之后一碰就恢复。
    func mouseClicked(at now: Date) -> Decision {
        inGrace(now) ? .ignore : .restore
    }

    /// 兜底：到时间了就恢复（保护期不影响它）。
    func expired(at now: Date) -> Bool {
        now.timeIntervalSince(startedAt) >= timeout
    }
}
