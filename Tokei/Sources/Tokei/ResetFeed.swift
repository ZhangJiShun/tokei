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
            /// AIHOT schedule 的精度：`approximate`（约几点）/ `deadline`（只给截止时间）。
            var precision: String? = nil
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

        /// 时间类型（2026-12-02 v6）：准点型按「约几点」倒计时；截止型只知道「某时之前」，不倒计时、不算「重置中」。
        enum Timing: Equatable { case point, deadline }

        /// 准点：AIHOT 给了「约几点」，或可能时段 ≤ 2 小时；截止：AIHOT 标 deadline，或时段 > 2 小时。
        /// 没有时间就是 nil（只说「有新预告」）。
        var timing: Timing? {
            if schedule?.precision == "deadline" || estimate?.precision == "deadline" { return .deadline }
            guard let window, window.from != nil || window.through != nil else { return nil }
            if let from = window.from, let through = window.through, through.timeIntervalSince(from) > ResetFeed.pointSpan {
                return .deadline
            }
            if window.from == nil { return .deadline }   // 只有「不晚于」
            return .point
        }

        /// 预计时间：准点型是时段开头，截止型是截止时间。
        var expected: Date? {
            switch timing {
            case .point: return window?.from
            case .deadline: return window?.through
            case nil: return nil
            }
        }

        /// 本机额度提前回满算这次重置的时段：准点型为预计时间前后 6 小时，截止型为整个可能时段（截止后再宽限 1 小时）。
        var possibleRange: ClosedRange<Date>? {
            guard let window else { return nil }
            switch timing {
            case .point:
                guard let from = window.from else { return nil }
                let end = max(window.through ?? from, from)
                return from.addingTimeInterval(-ResetFeed.localSlack)...end.addingTimeInterval(ResetFeed.localSlack)
            case .deadline:
                guard let through = window.through else { return nil }
                let from = window.from ?? through.addingTimeInterval(-24 * 3600)
                return min(from, through)...through.addingTimeInterval(3600)
            case nil: return nil
            }
        }

        enum Phase: Equatable {
            case confirmed, likely, inProgress, awaitingTime, withinWindow, overdue, unknown
            case scheduled(Date)
            /// 截止型：截止前都在这里（不管时段开没开），不倒计时。
            case deadline(Date)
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
                if timing == .deadline, let end = window.through {
                    return now < end ? .deadline(end) : .overdue
                }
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

    /// 一家眼下所处的阶段（2026-12-01 状态设计 v5：平时什么都不挂，只在需要你决定点什么时出现；
    /// 2026-12-02 v6：分准点 / 截止两类，刚重置先于新预告，本机额度提前回满也算已重置）。
    enum Highlight {
        /// 有待生效的预告，但离开始还远（≥ 3 小时）、截止型离截止 ≥ 3 小时，或时间未定：只在第一次看到时上标题栏（「有新预告」）。
        case announced(Event, Date?)
        /// 准点型离预计开始不到 3 小时：标题栏和工具行都出现。
        case imminent(Event, Date)
        /// 截止型离截止不到 3 小时：「16:00前重置」，看过即收。
        case deadlineSoon(Event, Date)
        /// 准点型处于预计时段 / 正在进行 / 已过预计时间待确认（最多 6 小时）：标题栏和工具行都出现。
        case active(Event)
        /// 确认到账（或本机发现额度提前回满）后 3 小时内：工具行出现；标题栏只在没看过时出现。
        /// `local` 是本机检测到额度回满的时间（没有为 nil）。
        case landed(Event, Date, local: Date?)

        var event: Event {
            switch self {
            case .announced(let e, _), .imminent(let e, _), .deadlineSoon(let e, _), .active(let e), .landed(let e, _, _): return e
            }
        }

        /// 「看过即收」的阶段按事件记：新预告、截止临近、刚重置各记一次；临近和进行中不记（时间紧，一直显示到结束）。
        var seenKey: String? {
            switch self {
            case .announced(let e, _): return "announced|\(e.id)"
            case .deadlineSoon(let e, _): return "deadline|\(e.id)"
            case .landed(let e, _, _): return "landed|\(e.id)"
            case .imminent, .active: return nil
            }
        }

        /// 标题栏胶囊：临近、进行中一直出现；新预告、截止临近、刚重置没看过才出现。
        func showsCapsule(seen: Bool) -> Bool {
            switch self {
            case .imminent, .active: return true
            case .announced, .deadlineSoon, .landed: return !seen
            }
        }

        /// 工具行角标：只在临近、截止临近、进行中、刚重置时出现（新预告离得远，不挂）。
        var showsBadge: Bool {
            if case .announced = self { return false }
            return true
        }

        /// 多家同时有事时谁上标题栏：进行中 > 临近 / 截止临近（越近越先）> 刚重置（越新越先）> 新预告。
        var rank: (Int, TimeInterval) {
            switch self {
            case .active: return (0, 0)
            case .imminent(_, let start), .deadlineSoon(_, let start): return (1, start.timeIntervalSince1970)
            case .landed(_, let at, _): return (2, -at.timeIntervalSince1970)
            case .announced(_, let start): return (3, start?.timeIntervalSince1970 ?? .greatestFiniteMagnitude)
            }
        }

        /// 胶囊上的短文字：「有新预告」「2h后重置」「16:00前重置」「重置中」「已重置」；发卡事件写「发卡」。
        func shortLabel(at now: Date) -> String {
            let credit = event.type == "reset_credit"
            switch self {
            case .announced: return credit ? "有发卡预告" : "有新预告"
            case .imminent(_, let start): return Self.compact(start.timeIntervalSince(now)) + (credit ? "后发卡" : "后重置")
            case .deadlineSoon(_, let end): return Self.clock(end) + (credit ? "前发卡" : "前重置")
            case .active: return credit ? "发卡中" : "重置中"
            case .landed: return credit ? "已发卡" : "已重置"
            }
        }

        /// 工具行角标更挤：截止临近只写「16:00前」，其余同胶囊。
        func badgeLabel(at now: Date) -> String {
            if case .deadlineSoon(_, let end) = self { return Self.clock(end) + "前" }
            return shortLabel(at: now)
        }

        /// 只留最大的一个单位：45m / 2h / 3天。
        static func compact(_ seconds: TimeInterval) -> String {
            let s = max(seconds, 60)
            if s < 3600 { return "\(Int((s / 60).rounded(.up)))m" }
            // 小时四舍五入：还差 1h59m 写「2h」，和卡片里的「2h00m」对得上（直接舍掉会写成 1h）。
            if s < 47.5 * 3600 { return "\(Int((s / 3600).rounded()))h" }
            return "\(Int(s / 86400))天"
        }

        static func clock(_ date: Date) -> String {
            let f = DateFormatter()
            f.dateFormat = "HH:mm"
            return f.string(from: date)
        }
    }

    /// 离预计开始多久算「临近」、确认后多久内算「刚重置」（Jason 2026-12-01 定：都是 3 小时）。
    static let imminentWindow: TimeInterval = 3 * 3600
    static let landedWindow: TimeInterval = 3 * 3600
    /// 可能时段不超过 2 小时算准点型（2026-12-02 v6）。
    static let pointSpan: TimeInterval = 2 * 3600
    /// 准点型过了预计时间、还没人确认：「重置中」最多挂这么久，之后变灰「待确认」，标题栏和工具行都收起。
    static let overdueCap: TimeInterval = 6 * 3600
    /// 本机额度提前回满算这次重置：准点型预计时间前后这么久内。
    static let localSlack: TimeInterval = 6 * 3600

    /// 准点型已过预计时间超过 6 小时、或截止型过了截止：不再算「进行中」。
    func isOverdueCapped(_ event: Event, at now: Date) -> Bool {
        guard event.phase(at: now) == .overdue else { return false }
        if event.timing == .deadline { return true }
        guard let end = event.window?.through ?? event.window?.from else { return false }
        return now.timeIntervalSince(end) >= Self.overdueCap
    }

    /// 本机检测到的提前回满里，落在这条事件可能时段内的最早一次。
    static func localReset(for event: Event, in local: [Date], now: Date) -> Date? {
        let range: ClosedRange<Date>?
        if let possible = event.possibleRange {
            range = possible
        } else if let at = event.confirmedAt {
            range = at.addingTimeInterval(-localSlack)...at.addingTimeInterval(localSlack)
        } else {
            range = nil
        }
        guard let range else { return nil }
        return local.filter { range.contains($0) && $0 <= now.addingTimeInterval(60) }.min()
    }

    /// 这家眼下所有该提的事，按优先级排好（最多两条：待生效的那条 + 刚重置的那条）。
    /// `local` 是本机发现额度提前回满的时间（见 `ResetLocalEvidence`），可能为空。
    func highlights(at now: Date, local: [Date] = []) -> [Highlight] {
        var result: [Highlight] = []
        var landedIDs = Set<String>()
        // 已确认的那条先认领它时段里的本机回满，同一次回满不再拿去证明下一条预告。
        let confirmedLanding = lastLanded.flatMap { $0.isConfirmed ? $0 : nil }
        let claimed = confirmedLanding.flatMap { Self.localReset(for: $0, in: local, now: now) }
        if let event = current {
            if let at = Self.localReset(for: event, in: local.filter { $0 != claimed }, now: now) {
                // 本机额度在可能时段内回满：这条预告已经落地，不再倒计时。
                if now.timeIntervalSince(at) < Self.landedWindow {
                    result.append(.landed(event, at, local: at))
                }
                landedIDs.insert(event.id)
            } else {
                switch event.phase(at: now) {
                case .scheduled(let start):
                    result.append(start.timeIntervalSince(now) < Self.imminentWindow ? .imminent(event, start) : .announced(event, start))
                case .deadline(let end):
                    result.append(end.timeIntervalSince(now) < Self.imminentWindow ? .deadlineSoon(event, end) : .announced(event, end))
                case .awaitingTime, .unknown: result.append(.announced(event, nil))
                case .inProgress, .withinWindow: result.append(.active(event))
                case .overdue:
                    if !isOverdueCapped(event, at: now) { result.append(.active(event)) }
                case .confirmed, .likely: break
                }
            }
        }
        if let event = confirmedLanding, let confirmed = event.confirmedAt, !landedIDs.contains(event.id) {
            let at = claimed ?? confirmed
            if now.timeIntervalSince(at) < Self.landedWindow, at.timeIntervalSince(now) < 5 * 60 {
                result.append(.landed(event, at, local: claimed))
            }
        }
        return result.sorted { $0.rank < $1.rank }
    }

    func highlight(at now: Date, local: [Date] = []) -> Highlight? { highlights(at: now, local: local).first }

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
