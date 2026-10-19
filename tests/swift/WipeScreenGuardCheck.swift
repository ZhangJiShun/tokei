import Foundation
import CoreGraphics

private enum TestFailure: Error { case assertion(String) }

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure.assertion(message) }
}

@main
struct WipeScreenGuardCheck {
    static func main() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

        // 保护期内的移动和点击一律不响应（点按钮那一下手还在抖）
        var g = WipeScreenGuard(startedAt: t0, timeout: 120, mouseAt: CGPoint(x: 100, y: 100))
        try expect(g.mouseMoved(to: CGPoint(x: 400, y: 300), at: at(0.5)) == .ignore, "movement during grace is ignored")
        try expect(g.mouseClicked(at: at(1.9)) == .ignore, "a click during grace is ignored")

        // 保护期一过：基准点是保护期里最后一次的位置；小抖动不算，超过阈值才恢复
        try expect(g.mouseMoved(to: CGPoint(x: 403, y: 302), at: at(2.5)) == .ignore, "tiny jitter after grace is ignored")
        try expect(g.mouseMoved(to: CGPoint(x: 404, y: 305), at: at(3)) == .ignore, "still under the threshold")
        try expect(g.mouseMoved(to: CGPoint(x: 420, y: 300), at: at(3.5)) == .restore, "a real movement restores")

        // 点击、滚动：保护期之后一碰就恢复
        try expect(g.mouseClicked(at: at(2)) == .restore, "a click right after grace restores")

        // 没见过鼠标位置时，第一次移动只是定基准
        var fresh = WipeScreenGuard(startedAt: t0, timeout: 120)
        try expect(fresh.mouseMoved(to: CGPoint(x: 5, y: 5), at: at(5)) == .ignore, "the first sample only sets the anchor")
        try expect(fresh.mouseMoved(to: CGPoint(x: 5, y: 40), at: at(5.2)) == .restore, "then movement from it restores")

        // 兜底超时：不受保护期影响
        try expect(!g.expired(at: at(119)), "not expired yet")
        try expect(g.expired(at: at(120)), "expires at the timeout")

        // 设置：默认 2 分钟，可选 2 / 5 / 10，非法值回默认
        try expect(WipeScreenGuard.defaultMinutes == 2 && WipeScreenGuard.minuteChoices == [2, 5, 10], "defaults")
        try expect(WipeScreenGuard.minutes(from: 5) == 5 && WipeScreenGuard.minutes(from: 20) == 2
                   && WipeScreenGuard.minutes(from: 0) == 2, "stored minutes are validated")

        print("wipe screen guard checks passed")
    }
}
