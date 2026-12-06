import Foundation
import ApplicationServices

@main
struct MonitorKeyControlCheck {
    static func main() {
        precondition(BrightnessLogic.monitorKey(keyboardKeyCode: 0) == nil)
        precondition(BrightnessLogic.monitorKey(keyboardKeyCode: 145) != nil)
        var backoff = SystemEventTap.TimeoutBackoff()
        precondition(backoff.delay(at: 0) == 0)
        precondition(backoff.delay(at: 0.1) == 0)
        precondition(backoff.delay(at: 0.2) == 0)
        precondition(backoff.delay(at: 0.3) > 0)
        precondition(backoff.delay(at: 2) == 0)
        print("monitor key checks passed")
    }
}
