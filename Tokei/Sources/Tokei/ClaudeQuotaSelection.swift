import Foundation

/// Quota and account identity must come from the same winning observation.
enum ClaudeQuotaSelection {
    static func apply(to raw: inout [String: Any], native: [String: Any]?) {
        guard var claude = raw["claude"] as? [String: Any], let native else { return }
        func hasQuota(_ value: [String: Any]) -> Bool {
            ["q5", "q7", "qf"].contains { key in
                guard let number = value[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
                return number.doubleValue.isFinite
            }
        }
        guard hasQuota(native), !hasQuota(claude) || (native["q_updated"] as? Int ?? 0) >= (claude["q_updated"] as? Int ?? 0) else { return }
        for key in ["q5", "q5_reset", "q7", "q7_reset", "qf", "qf_reset", "q_updated", "q5_stale", "q7_stale", "qf_stale"] {
            claude[key] = native[key]
        }
        raw["claude"] = claude
        var identities = raw["quota_identity"] as? [String: String] ?? [:]
        if let identity = native["_identity"] as? String, identity.count == 64,
           identity.allSatisfy({ $0.isHexDigit }) { identities["claude"] = identity }
        else { identities.removeValue(forKey: "claude") }
        raw["quota_identity"] = identities
    }
}
