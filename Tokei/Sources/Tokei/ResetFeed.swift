import Foundation

/// AIHOT's public reset calendar (`/api/v1/<product>-resets/recent`), independent of personal quota windows.
/// The API returns a flat `events` list (updatedAt descending); `current` / `lastLanded` are derived here.
struct ResetFeed: Codable {
    let schemaVersion: Int
    let checkedAt: Date?
    let events: [Event]
    let monitor: Monitor?

    struct Monitor: Codable {
        let status: String
        let lastVerifiedAt: Date?
    }

    struct Event: Codable {
        let id: String
        let type: String
        let status: String
        let displayLabel: String?
        let confirmedAt: Date?
        let occurredOn: String?
        let confirmationBasis: String?
        let estimate: Window?
        let schedule: Window?
        let presentation: Presentation?
        let posts: [Post]?

        struct Window: Codable {
            let from: Date?
            let through: Date?
            let reason: String?
        }

        struct Presentation: Codable {
            let status: String?
            let audienceZh: String?
            let scopeLabel: String?
        }

        struct Post: Codable {
            let url: String
        }

        var window: Window? { estimate ?? schedule }
        var sourceURL: URL? {
            posts?.compactMap { post in
                guard let url = URL(string: post.url), url.scheme == "https",
                      ["x.com", "twitter.com"].contains(url.host?.lowercased() ?? "")
                else { return nil }
                return url
            }.first
        }

        var isConfirmed: Bool { status == "confirmed" || presentation?.status == "confirmed" }
        /// Confirmed, or long past its estimate. Everything else is still waiting to land.
        var hasLanded: Bool { isConfirmed || (presentation?.status ?? status) == "likely_completed" }

        enum Phase: Equatable {
            case confirmed, likely, inProgress, awaitingTime, withinWindow, overdue, unknown
            case scheduled(Date)
        }

        func phase(at now: Date) -> Phase {
            // Explicit confirmation wins over earlier estimates and progress posts.
            if isConfirmed { return .confirmed }
            switch presentation?.status ?? status {
            case "likely_completed": return .likely
            case "expired_unconfirmed": return .overdue
            case "in_progress": return .inProgress
            case "announced":
                guard let window else { return .awaitingTime }
                if let end = window.through, now >= end { return .overdue }
                if let start = window.from, now < start { return .scheduled(start) }
                if window.through == nil, window.from != nil { return .overdue }
                if window.from != nil || window.through != nil { return .withinWindow }
                return .awaitingTime
            default: return .unknown
            }
        }
    }

    /// Newest event still waiting to land; never invented from history.
    /// `expired_unconfirmed` means AIHOT gave up on it, so it no longer counts as pending.
    var current: Event? {
        events.first { !$0.hasLanded && ($0.presentation?.status ?? $0.status) != "expired_unconfirmed" }
    }
    /// Newest event that has landed (confirmed or likely completed).
    var lastLanded: Event? { events.first { $0.hasLanded } }

    /// 一家眼下所处的阶段（2026-12-01 状态设计 v5：平时什么都不挂，只在需要你决定点什么时出现）。
    enum Highlight {
        /// 有待生效的预告，但离开始还远（≥ 3 小时）或时间未定：只在第一次看到时上标题栏（「有新预告」）。
        case announced(Event, Date?)
        /// 离预计开始不到 3 小时：标题栏和工具行都出现。
        case imminent(Event, Date)
        /// 处于预计时段 / 正在进行 / 已过预计时间待确认：标题栏和工具行都出现。
        case active(Event)
        /// 确认到账后 3 小时内：工具行出现；标题栏只在没看过时出现。
        case landed(Event, Date)

        var event: Event {
            switch self {
            case .announced(let e, _), .imminent(let e, _), .active(let e), .landed(let e, _): return e
            }
        }

        /// 「看过即收」的阶段按事件记：新预告、刚重置各记一次；临近和进行中不记（时间紧，一直显示到结束）。
        var seenKey: String? {
            switch self {
            case .announced(let e, _): return "announced|\(e.id)"
            case .landed(let e, _): return "landed|\(e.id)"
            case .imminent, .active: return nil
            }
        }

        /// 标题栏胶囊：临近、进行中一直出现；新预告、刚重置没看过才出现。
        func showsCapsule(seen: Bool) -> Bool {
            switch self {
            case .imminent, .active: return true
            case .announced, .landed: return !seen
            }
        }

        /// 工具行角标：只在临近、进行中、刚重置时出现（新预告离得远，不挂）。
        var showsBadge: Bool {
            if case .announced = self { return false }
            return true
        }

        /// 多家同时有事时谁上标题栏：进行中 > 临近（越近越先）> 刚重置（越新越先）> 新预告。
        var rank: (Int, TimeInterval) {
            switch self {
            case .active: return (0, 0)
            case .imminent(_, let start): return (1, start.timeIntervalSince1970)
            case .landed(_, let at): return (2, -at.timeIntervalSince1970)
            case .announced(_, let start): return (3, start?.timeIntervalSince1970 ?? .greatestFiniteMagnitude)
            }
        }

        /// 胶囊和角标上的短文字：「有新预告」「2h后重置」「重置中」「已重置」；发卡事件写「发卡」。
        func shortLabel(at now: Date) -> String {
            let credit = event.type == "reset_credit"
            switch self {
            case .announced: return credit ? "有发卡预告" : "有新预告"
            case .imminent(_, let start): return Self.compact(start.timeIntervalSince(now)) + (credit ? "后发卡" : "后重置")
            case .active: return credit ? "发卡中" : "重置中"
            case .landed: return credit ? "已发卡" : "已重置"
            }
        }

        /// 只留最大的一个单位：45m / 2h / 3天。
        static func compact(_ seconds: TimeInterval) -> String {
            let s = max(seconds, 60)
            if s < 3600 { return "\(Int((s / 60).rounded(.up)))m" }
            if s < 48 * 3600 { return "\(Int(s / 3600))h" }
            return "\(Int(s / 86400))天"
        }
    }

    /// 离预计开始多久算「临近」、确认后多久内算「刚重置」（Jason 2026-12-01 定：都是 3 小时）。
    static let imminentWindow: TimeInterval = 3 * 3600
    static let landedWindow: TimeInterval = 3 * 3600

    func highlight(at now: Date) -> Highlight? {
        if let event = current {
            switch event.phase(at: now) {
            case .scheduled(let start):
                return start.timeIntervalSince(now) < Self.imminentWindow ? .imminent(event, start) : .announced(event, start)
            case .awaitingTime, .unknown: return .announced(event, nil)
            case .inProgress, .withinWindow, .overdue: return .active(event)
            case .confirmed, .likely: break
            }
        }
        if let event = lastLanded, event.isConfirmed, let at = event.confirmedAt,
           now.timeIntervalSince(at) < Self.landedWindow, at.timeIntervalSince(now) < 5 * 60 {
            return .landed(event, at)
        }
        return nil
    }

    enum FeedError: Error { case unsupportedSchema, invalidWindow }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: value) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = formatter.date(from: value) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                       debugDescription: "Invalid ISO8601 timestamp"))
            }
            return date
        }
        return decoder
    }

    static func decode(_ data: Data) throws -> Self {
        let feed = try decoder().decode(Self.self, from: data)
        try feed.validate()
        return feed
    }

    func validate() throws {
        guard schemaVersion == 1 else { throw FeedError.unsupportedSchema }
        for event in [current, lastLanded].compactMap({ $0 }) {
            for window in [event.estimate, event.schedule].compactMap({ $0 }) {
                if let start = window.from, let end = window.through, end < start {
                    throw FeedError.invalidWindow
                }
            }
        }
    }

    /// AIHOT collects every 10 minutes and its CDN caches /recent for up to 10 more,
    /// so a healthy source can legitimately be ~30 minutes old when we read it.
    static let sourceStaleAfter: TimeInterval = 40 * 60
    static let cacheStaleAfter: TimeInterval = 30 * 60

    func isStale(at now: Date, fetchedAt: Date) -> Bool {
        guard let verified = monitor?.lastVerifiedAt ?? checkedAt else { return true }
        return now.timeIntervalSince(verified) > Self.sourceStaleAfter ||
            now.timeIntervalSince(fetchedAt) > Self.cacheStaleAfter ||
            verified.timeIntervalSince(now) > 5 * 60 ||
            (monitor?.status != nil && monitor?.status != "healthy")
    }
}
