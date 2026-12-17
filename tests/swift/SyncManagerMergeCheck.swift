import Foundation

private func usage() throws -> UsageSnapshot {
    let empty: [String: Any] = ["hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0,
        "cached": 0, "thoughts": 0, "reason": 0, "cost": 0, "sessions": 0,
        "models": [], "tasks": 0, "completed": 0, "failed": 0]
    let ranges = Dictionary(uniqueKeysWithValues: TimeSpan.allCases.map { ($0.rawValue, empty) })
    var payload: [String: Any] = [:]
    for tool in ["claude", "codex", "gemini", "grok", "hermes", "openclaw", "opencode"] {
        payload[tool] = ["ranges": ranges, "session_name": "fixture", "session_total": 0]
    }
    return try JSONDecoder().decode(UsageSnapshot.self, from: JSONSerialization.data(withJSONObject: payload))
}

private func expect(_ condition: @autoclosure () -> Bool, _ reason: String) {
    precondition(condition(), reason)
}

@main
struct SyncManagerMergeCheck {
    static func main() throws {
        Lingo.forcedLanguage = .zh
        let local = try usage()
        let boundaries = SyncManager.currentRangeBounds()
        let empty = CodexSpan()
        var peers: [PeerDevice] = []
        for (index, target) in [TimeSpan.yesterday, .priorWeek, .month].enumerated() {
            var remote = try usage()
            remote.codexStat.reservePeriods = CodexSpans(
                today: CodexSpan(inputTokens: 50, cachedTokens: 50), yesterday: empty, week: empty,
                previousWeek: empty, month: empty, year: empty, all: empty)
            // A stale snapshot's "today" belongs to a different local interval.
            let mapping = ["today": boundaries[target]!]
            let peer = PeerDevice(deviceId: "fixture-\(index)", lastSync: Date(),
                usage: remote, dashboard: nil, rangeBounds: mapping)
            let merged = SyncManager.merge(local: local, peers: [peer])
            expect(merged.codexStat.reservePeriods?.today.tokensReported == 0, "stale Reserve leaked into today")
            expect(merged.codexStat.reservePeriods?.get(target).tokensReported == 100, "Reserve not remapped")
            expect(merged.codexStat.reservePeriods?.get(target).cacheHitRate == 50, "cache denominator changed")
            peers.append(peer)
        }
        let forward = SyncManager.merge(local: local, peers: peers)
        let reverse = SyncManager.merge(local: local, peers: peers.reversed())
        for key in TimeSpan.allCases {
            expect(forward.codexStat.reservePeriods?.get(key).tokensReported == reverse.codexStat.reservePeriods?.get(key).tokensReported,
                   "peer order changed Reserve totals")
        }
        expect(local.codexStat.reservePeriods == nil, "merge mutated local fixture")
        print("Sync merge checks passed")
    }
}
