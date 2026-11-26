import Foundation

struct QuotaAlertSample: Equatable {
    var tool: String
    var window: String
    var identity: String?
    var used: Double?
    var updated: Int?
    var reset: Int?
    var stale: Bool

    var id: String { tool + ":" + window }
    func valid(at now: Int) -> Bool {
        guard let identity, !identity.isEmpty, let used, used.isFinite,
              (0...100).contains(used), let updated, let reset else { return false }
        return !stale && updated > 0 && (-300...1800).contains(now - updated) && reset > now
    }
}

struct QuotaAlertSettings {
    var enabled = false
    var windows: Set<String> = ["claude:5h", "codex:week"]
    var threshold = 15.0
    var predict = true
    var quiet = true
    var quietStart = 22 * 60
    var quietEnd = 8 * 60

    func isQuiet(minute: Int) -> Bool {
        guard quiet else { return false }
        if quietStart == quietEnd { return true }
        if quietStart < quietEnd { return minute >= quietStart && minute < quietEnd }
        return minute >= quietStart || minute < quietEnd
    }
}

struct QuotaAlertEvent {
    enum Kind: String { case low, pace }
    var sample: QuotaAlertSample
    var kind: Kind
    var key: String
    var minutesUntilDepleted: Int?
    var depletionAt: Double? = nil
}

/// No credentials, clock reads, disk or notification APIs. Scheduling success is
/// acknowledged separately so a failed submission cannot consume a threshold.
struct QuotaAlertPolicy {
    private struct Baseline {
        var sample: QuotaAlertSample
        var lowArmed: Bool
        var pendingLow = false
        var pendingPace: Double?
    }
    private var previous: [String: Baseline] = [:]
    var sent: Set<String> = []

    mutating func resetBaselines() { previous = [:] }
    mutating func acknowledge(_ event: QuotaAlertEvent) {
        sent.insert(event.key)
        guard previous[event.sample.id]?.sample.identity == event.sample.identity,
              previous[event.sample.id]?.sample.reset == event.sample.reset else { return }
        if event.kind == .low { previous[event.sample.id]?.pendingLow = false }
        else { previous[event.sample.id]?.pendingPace = nil }
    }

    mutating func evaluate(_ samples: [QuotaAlertSample], settings: QuotaAlertSettings,
                           activeTools: Set<String>, now: Int, minute: Int) -> [QuotaAlertEvent] {
        guard settings.enabled else { resetBaselines(); return [] }
        var events: [QuotaAlertEvent] = []
        for sample in samples {
            // 窗口没勾选：照旧清掉基线。
            guard settings.windows.contains(sample.id) else {
                previous.removeValue(forKey: sample.id); continue
            }
            // 勾选了但此刻读数无效（过期等）：保留基线,恢复后若 identity 和 reset 没变,
            // 过期期间跌破阈值的也能被"前高后低"的判断抓到,不会漏弹。
            guard sample.valid(at: now) else { continue }
            let remaining = 100 - sample.used!
            guard var prior = previous[sample.id], prior.sample.identity == sample.identity,
                  prior.sample.reset == sample.reset else {
                previous[sample.id] = .init(sample: sample, lowArmed: remaining > settings.threshold)
                continue
            }
            if sample.updated! < prior.sample.updated! { continue }
            if sample.updated! > prior.sample.updated! {
                let oldRemaining = 100 - prior.sample.used!
                if remaining >= settings.threshold + 3 { prior.lowArmed = true; prior.pendingLow = false }
                if prior.lowArmed && oldRemaining > settings.threshold && remaining <= settings.threshold {
                    prior.pendingLow = true; prior.lowArmed = false
                }
                let seconds = sample.updated! - prior.sample.updated!
                let delta = sample.used! - prior.sample.used!
                if delta < 0 { prior.pendingPace = nil }
                // Ignore very short, noisy intervals and repeated cached samples.
                if settings.predict, seconds >= 60, seconds <= 1800, delta >= 0.5 {
                    let untilEmpty = remaining / delta * Double(seconds)
                    let depletion = Double(sample.updated!) + untilEmpty
                    if depletion > Double(now), depletion + 300 < Double(sample.reset!) {
                        prior.pendingPace = depletion
                    } else { prior.pendingPace = nil }
                }
                prior.sample = sample
            }
            previous[sample.id] = prior
            guard activeTools.contains(sample.tool), !settings.isQuiet(minute: minute) else { continue }
            let cycle = sample.id + ":" + sample.identity! + ":" + String(sample.reset!)
            let minutes = prior.pendingPace.flatMap { $0 > Double(now) ? Int(ceil(($0 - Double(now)) / 60)) : nil }
            let kind: QuotaAlertEvent.Kind? = prior.pendingLow && remaining <= settings.threshold ? .low : (settings.predict && minutes != nil ? .pace : nil)
            guard let kind else { continue }
            let key = cycle + ":" + kind.rawValue + (kind == .low ? ":" + String(settings.threshold) : "")
            guard !sent.contains(key) else { continue }
            events.append(.init(sample: sample, kind: kind, key: key,
                                minutesUntilDepleted: kind == .pace ? minutes : nil,
                                depletionAt: kind == .pace ? prior.pendingPace : nil))
        }
        return events
    }
}

enum PresentationFreshness: Equatable {
    case unknown, stale(Int?), current(Int)
    /// 普通读数 30 分钟算过期；`maxAge` 给额度用尽这类放慢查询的情况放宽（见 `DataLoader.normalizeClaudeQuota`）。
    static func resolve(updated: Int?, stale: Bool, hasValue: Bool, reset: Int?, now: Int,
                        maxAge: Int = 1800) -> Self {
        guard hasValue, let updated, updated > 0 else { return .unknown }
        if stale || !(-300...maxAge).contains(now - updated) || (reset.map { $0 <= now } ?? false) { return .stale(updated) }
        return .current(updated)
    }
}

extension QuotaAlertPolicy {
    /// 「正在用」的工具 → 能对上提醒样本的名字。样本按额度来源命名（Antigravity 记作 "antigravity"），
    /// 活动跟踪按用量 ID 命名（Antigravity 是 "gemini"），两套都放进去才对得上。
    static func alertToolKeys(_ active: [(id: String, usageIDs: [String])]) -> Set<String> {
        Set(active.flatMap { [$0.id] + $0.usageIDs })
    }

    /// 提醒样本的工具 → 通知标题里的名字。
    static let alertToolNames = ["claude": "Claude", "codex": "Codex", "kimicode": "Kimi",
                                 "grok": "Grok", "antigravity": "Antigravity"]

    /// 点通知后要展开的总览工具卡 ID（Antigravity 的卡叫 "gemini"）；不认识的工具返回 nil。
    static func overviewCardID(forAlertTool tool: String) -> String? {
        ["claude": "claude", "codex": "codex", "kimicode": "kimicode",
         "grok": "grok", "antigravity": "gemini"][tool]
    }
}
