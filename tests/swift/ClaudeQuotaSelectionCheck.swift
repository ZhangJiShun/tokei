import Foundation

@main struct ClaudeQuotaSelectionCheck {
    static func main() {
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
        var raw: [String: Any] = ["claude": ["q5": 30, "q7": 50, "q_updated": 100], "quota_identity": ["claude": a, "codex": a]]
        ClaudeQuotaSelection.apply(to: &raw, native: ["q5": 90, "q_updated": 200, "_identity": b])
        precondition((raw["quota_identity"] as? [String: String])?["claude"] == b)
        precondition((raw["claude"] as? [String: Any])?["q7"] == nil)
        ClaudeQuotaSelection.apply(to: &raw, native: ["q5": 80, "q_updated": 300])
        precondition((raw["quota_identity"] as? [String: String])?["claude"] == nil)
        precondition((raw["quota_identity"] as? [String: String])?["codex"] == a)
        ClaudeQuotaSelection.apply(to: &raw, native: ["q5": 1, "q_updated": 250, "_identity": a])
        precondition((raw["claude"] as? [String: Any])?["q5"] as? Int == 80)
        precondition((raw["quota_identity"] as? [String: String])?["claude"] == nil)
        print("Claude quota winner identity checks passed")
    }
}
