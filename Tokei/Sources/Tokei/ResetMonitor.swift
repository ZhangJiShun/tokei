import Foundation
import Combine

/// One AIHOT reset calendar per product. All four share the same host, schema and polling rules.
enum ResetSource: String, CaseIterable, Codable {
    case codex
    case antigravity
    case claude
    case grokBot = "grok-bot"

    static let host = AIHot.host

    var slug: String { rawValue }
    /// Documented polling endpoint (a few KB; supports If-None-Match → 304).
    var feedURL: URL { URL(string: "https://\(Self.host)/api/v1/\(slug)-resets/recent")! }
    var pageURL: URL { URL(string: "https://\(Self.host)/\(slug)-reset")! }
    var cacheURL: URL { TokeiPaths.resetAnnouncementsFile(slug) }

    var enabledPref: PrefKey<Bool> {
        switch self {
        case .codex: return AppPreferences.codexResetAnnouncementsEnabled
        case .antigravity: return AppPreferences.antigravityResetAnnouncementsEnabled
        case .claude: return AppPreferences.claudeResetAnnouncementsEnabled
        case .grokBot: return AppPreferences.grokBotResetAnnouncementsEnabled
        }
    }
    var enabledKey: String { enabledPref.name }

    /// The tool card that hosts this feed; hiding the card stops its polling.
    var showKey: String {
        switch self {
        case .codex: return "showCodex"
        case .antigravity: return "showGemini"
        case .claude: return "showClaude"
        case .grokBot: return "showGrokBot"
        }
    }

    /// 面板里对应的工具卡 id 和名字（Antigravity 在面板里叫 Gemini）。
    var toolID: String {
        switch self {
        case .codex: return "codex"
        case .antigravity: return "gemini"
        case .claude: return "claude"
        case .grokBot: return "grok-bot"
        }
    }
    var panelName: String {
        switch self {
        case .codex: return "Codex"
        case .antigravity: return "Gemini"
        case .claude: return "Claude"
        case .grokBot: return "Grok Bot"
        }
    }
    static func forTool(_ id: String) -> ResetSource? { allCases.first { $0.toolID == id } }

    /// Product whose own UI is authoritative for personal quota and reset cards.
    var productName: String {
        switch self {
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .claude: return "Claude"
        case .grokBot: return "Grok Bot"
        }
    }

    func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.value(for: enabledPref)
    }

    /// Feature switch on and its card shown.
    func shouldPoll(in defaults: UserDefaults = .standard) -> Bool {
        isEnabled(in: defaults) && defaults.object(forKey: showKey) as? Bool != false
    }
}

final class ResetMonitor: ObservableObject {
    static let codex = ResetMonitor(source: .codex)
    static let antigravity = ResetMonitor(source: .antigravity)
    static let claude = ResetMonitor(source: .claude)
    static let grokBot = ResetMonitor(source: .grokBot)
    static let all: [ResetMonitor] = [codex, antigravity, claude, grokBot]

    static func shared(_ source: ResetSource) -> ResetMonitor {
        switch source {
        case .codex: return codex
        case .antigravity: return antigravity
        case .claude: return claude
        case .grokBot: return grokBot
        }
    }

    /// Each AppStore refresh tick; every monitor throttles itself to its own 10-minute cadence.
    static func refreshAll(defaults: UserDefaults = .standard) {
        for monitor in all { monitor.refresh(enabled: monitor.source.shouldPoll(in: defaults)) }
    }

    static let refreshInterval: TimeInterval = 10 * 60
    /// AIHOT pauses an IP for an hour once it exceeds its hourly budget.
    static let rateLimitedInterval = AIHot.rateLimitedInterval
    static let responseByteLimit = 1_000_000

    typealias Failure = AIHot.Failure

    struct Snapshot: Codable {
        let feed: ResetFeed
        let fetchedAt: Date
        var etag: String?
    }

    let source: ResetSource
    @Published private(set) var snapshot: Snapshot?
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastFetchFailed = false
    @Published private(set) var lastFailure: Failure?
    private var failureCount = 0
    /// 最近一次被限流（429 / 566 / 567 或带 Retry-After 的 503）：界面不给「重试」，等退避过去自动恢复。
    var isRateLimited: Bool {
        guard let lastFailure else { return false }
        return AIHot.isRateLimitFailure(lastFailure) || (lastFailure == .http(503) && retryAfter != nil)
    }
    private var retryAfter: TimeInterval?
    private var retryInterval: TimeInterval {
        if let retryAfter { return retryAfter }
        return min(Self.refreshInterval, 60 * pow(2, Double(min(failureCount - 1, 4))))
    }
    private var lastAttempt = Date.distantPast
    private var requestTask: AIHotRequest?
    private var requestID: UUID?
    private let sessionConfiguration: URLSessionConfiguration
    private let cacheURL: URL

    init(source: ResetSource, session: URLSession? = nil, cacheURL: URL? = nil) {
        // Copy only the injected configuration (e.g. offline URLProtocol fixtures).
        // The request owns its security delegate; an injected session cannot bypass it.
        self.source = source
        self.sessionConfiguration = AIHot.sessionConfiguration(from: session)
        let cacheURL = cacheURL ?? source.cacheURL
        self.cacheURL = cacheURL
        if let data = try? Data(contentsOf: cacheURL), data.count <= Self.responseByteLimit,
           let cached = try? JSONDecoder().decode(Snapshot.self, from: data),
           (try? cached.feed.validate()) != nil {
            snapshot = cached
        }
    }

    func refresh(enabled: Bool? = nil, force: Bool = false, now: Date = Date()) {
        guard enabled ?? source.shouldPoll() else {
            if requestTask != nil { lastAttempt = .distantPast }
            requestID = nil
            requestTask?.cancel()
            requestTask = nil
            isRefreshing = false
            return
        }
        let interval: TimeInterval = lastFetchFailed ? retryInterval : Self.refreshInterval
        // 被 AIHOT 限流（429）期间手动「重试」也不发：按 IP 封一小时，提前请求只会续上封禁。
        let rateLimited = isRateLimited && now.timeIntervalSince(lastAttempt) < retryInterval
        guard !isRefreshing, !rateLimited, force || now.timeIntervalSince(lastAttempt) >= interval else { return }
        lastAttempt = now
        isRefreshing = true
        let id = UUID()
        requestID = id
        let etag = snapshot?.etag
        requestTask = AIHotRequest(url: source.feedURL, etag: etag, byteLimit: Self.responseByteLimit,
                                   configuration: sessionConfiguration, decode: ResetFeed.decode) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.requestID == id else { return }
                self.requestTask = nil
                self.requestID = nil
                self.isRefreshing = false
                switch result {
                case .success(.value(let feed, let etag)):
                    self.accept(Snapshot(feed: feed, fetchedAt: Date(), etag: etag))
                case .success(.notModified):
                    if let previous = self.snapshot {
                        self.accept(Snapshot(feed: previous.feed, fetchedAt: Date(), etag: previous.etag))
                    } else {
                        self.fail(.invalidResponse, retryAfter: nil)
                    }
                case .failure(let rejection):
                    self.fail(rejection.failure, retryAfter: rejection.retryAfter)
                }
            }
        }
        requestTask?.start()
    }

    private func accept(_ snapshot: Snapshot) {
        self.snapshot = snapshot
        lastFetchFailed = false
        lastFailure = nil
        failureCount = 0
        retryAfter = nil
        if let data = try? JSONEncoder().encode(snapshot) {
            try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(),
                                                   withIntermediateDirectories: true)
            try? data.write(to: cacheURL, options: .atomic)
        }
    }

    private func fail(_ failure: Failure, retryAfter: TimeInterval?) {
        lastFetchFailed = true
        lastFailure = failure
        failureCount += 1
        self.retryAfter = retryAfter
    }

    /// 拉取失败或来源本身过期：界面把这家的提示变灰。
    func isStale(at now: Date) -> Bool {
        guard let snapshot else { return lastFetchFailed }
        return lastFetchFailed || snapshot.feed.isStale(at: now, fetchedAt: snapshot.fetchedAt)
    }

    /// 本机额度佐证；测试里换成临时偏好域。
    var localEvidence: ResetLocalEvidence = .shared

    /// 这家眼下该提的事（含本机额度提前回满），按优先级排好。
    func highlights(at now: Date) -> [ResetFeed.Highlight] {
        snapshot?.feed.highlights(at: now, local: localEvidence.detections(source.slug)) ?? []
    }

    func highlight(at now: Date) -> ResetFeed.Highlight? { highlights(at: now).first }

    deinit { requestTask?.cancel() }

    /// Deterministic offscreen previews; does not write cache or start networking.
    func usePreview(_ feed: ResetFeed, at now: Date = Date()) {
        snapshot = Snapshot(feed: feed, fetchedAt: now, etag: nil)
        lastFetchFailed = false
        lastFailure = nil
    }
}

/// 四家监控合成一个可观察对象：标题栏胶囊、四家一览、工具行角标都跟着它刷新。
/// 还记着哪些「新预告 / 刚重置」已经看过（点开过四家一览或那家卡片的重置行），看过的不再上标题栏。
final class ResetBoard: ObservableObject {
    static let shared = ResetBoard()
    static let seenDefaultsKey = "resetSeenAlerts"
    /// 只留最近这么多条「看过」记录（事件 7 天后就出了 AIHOT 的窗口，用不着一直存）。
    static let seenLimit = 120

    private let monitors: [ResetSource: ResetMonitor]
    private let defaults: UserDefaults
    @Published private(set) var seen: [String]
    private var subscriptions: [AnyCancellable] = []

    init(monitors: [ResetMonitor] = ResetMonitor.all, defaults: UserDefaults = .standard) {
        self.monitors = Dictionary(monitors.map { ($0.source, $0) }, uniquingKeysWith: { a, _ in a })
        self.defaults = defaults
        seen = defaults.stringArray(forKey: Self.seenDefaultsKey) ?? []
        subscriptions = monitors.map { monitor in
            monitor.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        }
        // 本机检测到提前回满时也要刷新胶囊（同一份佐证只订一次）。
        var watched = Set<ObjectIdentifier>()
        for local in monitors.map(\.localEvidence) where watched.insert(ObjectIdentifier(local)).inserted {
            subscriptions.append(local.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() })
        }
    }

    func monitor(_ source: ResetSource) -> ResetMonitor { monitors[source] ?? ResetMonitor.shared(source) }

    static func seenID(_ source: ResetSource, _ highlight: ResetFeed.Highlight) -> String? {
        highlight.seenKey.map { "\(source.slug)|\($0)" }
    }

    func hasSeen(_ source: ResetSource, _ highlight: ResetFeed.Highlight) -> Bool {
        Self.seenID(source, highlight).map(seen.contains) ?? false
    }

    /// 这家该上标题栏的那条：按优先级第一条还没看过（或不能收）的；都看过了就是 nil。
    /// 刚重置和新预告同时在时，先报已重置，看过后才轮到新预告（2026-12-02 v6 方案 A）。
    func capsuleHighlight(_ source: ResetSource, at now: Date) -> ResetFeed.Highlight? {
        monitor(source).highlights(at: now).first { $0.showsCapsule(seen: hasSeen(source, $0)) }
    }

    /// 工具行角标：按优先级第一条该挂角标的。
    func badgeHighlight(_ source: ResetSource, at now: Date) -> ResetFeed.Highlight? {
        monitor(source).highlights(at: now).first { $0.showsBadge }
    }

    /// 把这几家眼下「看过即收」的那条记成看过（四家一览收起时、点开某家卡片的重置行时调用）。
    func markSeen(_ sources: [ResetSource], at now: Date) {
        // 四家一览里同一家的「已重置」和「下一次」一起看到了，两条都记成看过。
        let ids = sources.flatMap { source -> [String] in
            monitor(source).highlights(at: now).flatMap { highlight -> [String] in
                var ids = Self.seenID(source, highlight).map { [$0] } ?? []
                // 临近 / 进行中 / 截止临近时看过：顺手记下这条的「新预告」，之后 AIHOT 改期退回 ≥3h 也不再当新预告冒出来。
                switch highlight {
                case .imminent, .active, .deadlineSoon: ids.append("\(source.slug)|announced|\(highlight.event.id)")
                case .announced, .landed: break
                }
                return ids
            }
        }
        .filter { !seen.contains($0) }
        guard !ids.isEmpty else { return }
        seen = Array((seen + ids).suffix(Self.seenLimit))
        defaults.set(seen, forKey: Self.seenDefaultsKey)
    }

    /// 标题栏只说一件事：该出现的来源里排第一的那条；都不该出现就是 nil（标题栏和平时一样）。
    func top(among sources: [ResetSource], at now: Date) -> (source: ResetSource, highlight: ResetFeed.Highlight)? {
        // 过期 / 拉取失败的来源排到新鲜来源后面：一家接口长期出错时，它缓存里的旧「进行中」不会一直压住别家。
        sources.compactMap { source -> (ResetSource, ResetFeed.Highlight, Int)? in
            guard let highlight = capsuleHighlight(source, at: now) else { return nil }
            return (source, highlight, self.monitor(source).isStale(at: now) ? 1 : 0)
        }
        .min { ($0.2, $0.1.rank.0, $0.1.rank.1) < ($1.2, $1.1.rank.0, $1.1.rank.1) }
        .map { ($0.0, $0.1) }
    }
}
