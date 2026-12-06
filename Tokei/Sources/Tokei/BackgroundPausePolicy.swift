import Foundation

enum BackgroundPausePolicy {
    static func delay(lastRun: Date?, interval: TimeInterval, now: Date) -> TimeInterval {
        guard let lastRun else { return 0 }
        return max(0, min(interval, interval - now.timeIntervalSince(lastRun)))
    }
}
