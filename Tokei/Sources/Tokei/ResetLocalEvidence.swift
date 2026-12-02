import Foundation

/// 本机额度佐证（2026-12-02 v6 方案 C）：周额度在原定重置时间之前就回满了，说明发生了一次额外重置。
///
/// 只看采集器已经给出的「周额度用量 + 周重置时间」两项读数，不另外请求任何接口。判断条件：
/// 上一次读数有真实消耗（≥ 1%），这次读数的重置时间往后跳了 6 小时以上、用量变少，
/// 而且这次读到时上一个窗口还没到原定重置时间（自然到期不算提前重置）。
/// 检测到的时间存在偏好 `resetLocalEvidence`，`ResetFeed.highlights(at:local:)` 再按事件的可能时段去认领。
/// 目前接了 Codex 和 Claude（周额度有确定的重置时间）；Gemini、Grok Bot 只用 AIHOT 的消息。
final class ResetLocalEvidence: ObservableObject {
    static let shared = ResetLocalEvidence()
    static let defaultsKey = "resetLocalEvidence"
    /// 每家只留最近几次检测（事件 7 天后就出了 AIHOT 的窗口）。
    static let detectionLimit = 6
    static let detectionMaxAge: TimeInterval = 8 * 86400
    static let minUsedPct = 1.0
    static let minJump: TimeInterval = 6 * 3600

    struct Reading: Codable, Equatable {
        /// 读数的身份（如 Claude 的账号），换了身份不比较，避免换号被当成重置。
        var key: String
        var used: Double
        var reset: Int
        var at: Int
    }

    private struct Entry: Codable {
        var last: Reading?
        var detected: [Int] = []
    }

    private let defaults: UserDefaults
    @Published private(set) var revision = 0
    private var entries: [String: Entry]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        entries = (defaults.data(forKey: Self.defaultsKey))
            .flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    /// 同一身份前后两次读数之间是否发生了提前重置。
    static func isEarlyReset(from previous: Reading, to current: Reading) -> Bool {
        previous.key == current.key &&
            previous.used >= minUsedPct &&
            current.at > previous.at &&
            current.at < previous.reset &&
            TimeInterval(current.reset - previous.reset) >= minJump &&
            current.used < previous.used
    }

    /// 记一次读数（采集器每轮刷新调一次）。返回这次是否检测到提前重置。
    @discardableResult
    func observe(_ slug: String, _ reading: Reading) -> Bool {
        var entry = entries[slug] ?? Entry()
        if let last = entry.last, reading.at <= last.at, reading.key == last.key { return false }
        var found = false
        if let last = entry.last, Self.isEarlyReset(from: last, to: reading) {
            entry.detected.append(reading.at)
            found = true
        }
        let horizon = reading.at - Int(Self.detectionMaxAge)
        entry.detected = Array(entry.detected.filter { $0 >= horizon }.suffix(Self.detectionLimit))
        entry.last = reading
        entries[slug] = entry
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: Self.defaultsKey) }
        if found { revision &+= 1 }
        return found
    }

    /// 按来源 slug（如 `codex`）取检测到的提前回满时间。
    func detections(_ slug: String) -> [Date] {
        (entries[slug]?.detected ?? []).map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }
}
