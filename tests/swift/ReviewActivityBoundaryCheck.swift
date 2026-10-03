import Foundation

@main
struct ReviewActivityBoundaryCheck {
    static func main() {
        let zero = Date(timeIntervalSince1970: 1_800_000_000)
        let all = Set(ActivityTool.allCases)
        func at(_ n: Double) -> Date { zero.addingTimeInterval(n) }
        var tracker = ToolActivityTracker()
        tracker.note(.claude, at: zero)
        precondition(tracker.ordered(now: zero, hold: 180, enabled: all).first?.tool == .claude)
        tracker.note(.codex, at: at(44))
        precondition(tracker.ordered(now: at(44.999), hold: 180, enabled: all).first?.tool == .claude)
        precondition(tracker.ordered(now: at(45), hold: 180, enabled: all).first?.tool == .codex)
        precondition(tracker.ordered(now: at(46), hold: 180, enabled: [.claude]).first?.tool == .claude)
        precondition(tracker.ordered(now: at(47), hold: 180, enabled: []).isEmpty)
        precondition(tracker.displayed == nil)
        precondition(tracker.nextChange(now: at(47), hold: 180, enabled: []) == nil)
        // A sleep longer than the hold interval expires every old signal.
        precondition(tracker.ordered(now: at(600), hold: 180, enabled: all).isEmpty)
        precondition(tracker.nextChange(now: at(600), hold: 180, enabled: all) == nil)
        tracker.note(.grok, at: at(601))
        precondition(tracker.ordered(now: at(601), hold: 60, enabled: all).first?.tool == .grok)
        precondition(tracker.ordered(now: at(661), hold: 60, enabled: all).isEmpty)
        precondition(tracker.ordered(now: at(661), hold: 600, enabled: all).first?.tool == .grok)
        var midnight = ToolActivityTracker()
        midnight.observeTotal(.codex, total: 500, at: zero)
        midnight.observeTotal(.codex, total: 0, at: at(1))
        precondition(midnight.lastActive.isEmpty)
        midnight.observeTotal(.codex, total: 10, at: at(2))
        precondition(midnight.lastActive[.codex] == at(2))
        midnight.observeTotal(.codex, total: 10, at: at(3))
        precondition(midnight.lastActive[.codex] == at(2))
        // Deterministic high-volume pure replay: no dispatch queue/AppKit/files.
        let started = Date()
        var burst = ToolActivityTracker()
        for i in 0..<100_000 {
            let tool = ActivityTool.allCases[i % 4]
            burst.note(tool, at: at(Double(i) / 1000))
            _ = burst.ordered(now: at(Double(i) / 1000), hold: 180, enabled: all)
        }
        precondition(burst.lastActive.count == 4)
        precondition(burst.displayed == .claude)
        print("activity boundary checks passed; pure replay seconds=\(Date().timeIntervalSince(started))")
    }
}
