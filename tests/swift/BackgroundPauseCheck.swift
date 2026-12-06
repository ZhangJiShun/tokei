import Foundation

@main
struct BackgroundPauseCheck {
    static func main() {
        let now = Date(timeIntervalSince1970: 1000)
        precondition(BackgroundPausePolicy.delay(lastRun: now.addingTimeInterval(-30), interval: 100, now: now) == 70)
        precondition(BackgroundPausePolicy.delay(lastRun: now.addingTimeInterval(-100), interval: 100, now: now) == 0)
        precondition(BackgroundPausePolicy.delay(lastRun: now.addingTimeInterval(-200), interval: 100, now: now) == 0)
        precondition(BackgroundPausePolicy.delay(lastRun: nil, interval: 100, now: now) == 0)
        precondition(BackgroundPausePolicy.delay(lastRun: now.addingTimeInterval(20), interval: 100, now: now) == 100)
        print("background pause checks passed")
    }
}
