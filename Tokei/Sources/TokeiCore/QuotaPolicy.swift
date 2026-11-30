import Foundation

/// Single Source of Truth for quota warning thresholds, multi-window color opacities,
/// staleness TTLs, and Antigravity window ordering.
public enum QuotaPolicy {
    /// ≤15% critical (red), ≤30% warning (orange).
    public static let criticalRemainingPct: Double = 15
    public static let warningRemainingPct: Double = 30
    /// Stale reading opacity multiplier.
    public static let staleOpacity: Double = 0.45
    /// Multi-window opacity tiers from shortest to longest window (5h -> week -> month).
    public static let windowTierOpacities: [Double] = [1.0, 0.68, 0.46]

    /// Standard freshness windows (seconds) and future clock-skew tolerance.
    public static let standardStaleTTL: Int = 1800
    /// Background CLI quota readings refresh every 30 min; give 35 min validity to prevent 30-min boundary flicker.
    public static let backgroundCLIFreshTTL: Int = 35 * 60
    public static let exhaustedStaleTTL: Int = 3600
    public static let claudeExhaustedStaleTTL: Int = 2 * 60 * 60
    public static let antigravityStaleTTL: Int = 2400
    public static let futureSkewTolerance: Int = 300

    public enum AlertLevel: Equatable {
        case ok
        case warning
        case critical
    }

    public static func alertLevel(remainingPct: Double) -> AlertLevel {
        if remainingPct <= criticalRemainingPct { return .critical }
        if remainingPct <= warningRemainingPct { return .warning }
        return .ok
    }

    public static func tierOpacity(forIndex index: Int) -> Double {
        let clamped = min(max(index, 0), windowTierOpacities.count - 1)
        return windowTierOpacities[clamped]
    }

    /// Unified Claude staleness TTL: 2h when 5h or week window is exhausted and not yet reset, else 30m.
    public static func claudeMaxAge(
        q5: Double?, q5Reset: Int?,
        q7: Double?, q7Reset: Int?,
        now: Int
    ) -> Int {
        let exhausted = [(q5, q5Reset), (q7, q7Reset)].contains { used, reset in
            (used ?? 0) >= 100 && (reset ?? 0) > now
        }
        return exhausted ? claudeExhaustedStaleTTL : standardStaleTTL
    }

    /// Background Claude CLI staleness TTL: 2h when exhausted and not yet reset, else 35m (5m margin over 30m refresh).
    public static func claudeBackgroundMaxAge(
        q5: Double?, q5Reset: Int?,
        q7: Double?, q7Reset: Int?,
        now: Int
    ) -> Int {
        let exhausted = [(q5, q5Reset), (q7, q7Reset)].contains { used, reset in
            (used ?? 0) >= 100 && (reset ?? 0) > now
        }
        return exhausted ? claudeExhaustedStaleTTL : backgroundCLIFreshTTL
    }

    public static func isTimestampFresh(_ updated: Int?, now: Int, maxAge: Int = standardStaleTTL) -> Bool {
        guard let updated, updated > 0 else { return false }
        let age = now - updated
        return age <= maxAge && age >= -futureSkewTolerance
    }

    public static func isWindowStale(
        updated: Int?,
        reset: Int?,
        explicitStale: Bool = false,
        now: Int,
        maxAge: Int = standardStaleTTL
    ) -> Bool {
        if explicitStale { return true }
        if let reset, reset <= now { return true }
        return !isTimestampFresh(updated, now: now, maxAge: maxAge)
    }

    /// Canonical sort key for Antigravity windows:
    /// Gemini (5h -> week) -> Claude/GPT (5h -> week) -> Argon (week) -> others.
    public static func antigravityWindowOrderKey(_ windowID: String) -> (Int, Int) {
        if windowID == "antigravity-gemini-argon-weekly" { return (2, 1) }
        let group = windowID.hasPrefix("antigravity-gemini-") ? 0 : (windowID.hasPrefix("antigravity-3p-") ? 1 : 2)
        let isShort = windowID.hasSuffix("-5h") || windowID.hasSuffix("5h")
        return (group, isShort ? 0 : 1)
    }
}
