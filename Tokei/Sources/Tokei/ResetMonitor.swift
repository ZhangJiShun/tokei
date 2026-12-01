import Foundation
import Combine

/// One AIHOT reset calendar per product. All four share the same host, schema and polling rules.
enum ResetSource: String, CaseIterable, Codable {
    case codex
    case antigravity
    case claude
    case grokBot = "grok-bot"

    static let host = "aihot.news"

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
    static let rateLimitedInterval: TimeInterval = 60 * 60
    static let responseByteLimit = 1_000_000

    enum Failure: Error, Equatable {
        case network(Int), http(Int), invalidResponse, invalidData
    }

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
    /// 最近一次是 429：界面不给「重试」，等 Retry-After 过去自动恢复。
    var isRateLimited: Bool { lastFailure == .http(429) }
    private var retryAfter: TimeInterval?
    private var retryInterval: TimeInterval {
        if let retryAfter { return retryAfter }
        return min(Self.refreshInterval, 60 * pow(2, Double(min(failureCount - 1, 4))))
    }
    private var lastAttempt = Date.distantPast
    private var requestTask: ResetFeedRequest?
    private var requestID: UUID?
    private let sessionConfiguration: URLSessionConfiguration
    private let cacheURL: URL

    init(source: ResetSource, session: URLSession? = nil, cacheURL: URL? = nil) {
        // Copy only the injected configuration (e.g. offline URLProtocol fixtures).
        // The request owns its security delegate; an injected session cannot bypass it.
        let config = session?.configuration ?? URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        self.source = source
        self.sessionConfiguration = config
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
        requestTask = ResetFeedRequest(url: source.feedURL, etag: etag,
                                       configuration: sessionConfiguration) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.requestID == id else { return }
                self.requestTask = nil
                self.requestID = nil
                self.isRefreshing = false
                switch result {
                case .success(.feed(let feed, let etag)):
                    self.accept(Snapshot(feed: feed, fetchedAt: Date(), etag: etag))
                case .success(.notModified):
                    if let previous = self.snapshot {
                        self.accept(Snapshot(feed: previous.feed, fetchedAt: Date(), etag: previous.etag))
                    } else {
                        self.fail(.invalidResponse, retryAfter: nil)
                    }
                case .failure(let error):
                    let failure = error as? ResetFeedRequest.Rejection
                    self.fail(failure?.failure ?? .invalidResponse, retryAfter: failure?.retryAfter)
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

    func highlight(at now: Date) -> ResetFeed.Highlight? { snapshot?.feed.highlight(at: now) }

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
    }

    func monitor(_ source: ResetSource) -> ResetMonitor { monitors[source] ?? ResetMonitor.shared(source) }

    static func seenID(_ source: ResetSource, _ highlight: ResetFeed.Highlight) -> String? {
        highlight.seenKey.map { "\(source.slug)|\($0)" }
    }

    func hasSeen(_ source: ResetSource, _ highlight: ResetFeed.Highlight) -> Bool {
        Self.seenID(source, highlight).map(seen.contains) ?? false
    }

    /// 把这几家眼下「看过即收」的那条记成看过（四家一览收起时、点开某家卡片的重置行时调用）。
    func markSeen(_ sources: [ResetSource], at now: Date) {
        let ids = sources.flatMap { source -> [String] in
            guard let highlight = monitor(source).highlight(at: now) else { return [] }
            var ids = Self.seenID(source, highlight).map { [$0] } ?? []
            // 临近 / 进行中时看过：顺手记下这条的「新预告」，之后 AIHOT 改期退回 ≥3h 也不再当新预告冒出来。
            if highlight.seenKey == nil { ids.append("\(source.slug)|announced|\(highlight.event.id)") }
            return ids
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
            let feed = self.monitor(source)
            guard let highlight = feed.highlight(at: now),
                  highlight.showsCapsule(seen: hasSeen(source, highlight)) else { return nil }
            return (source, highlight, feed.isStale(at: now) ? 1 : 0)
        }
        .min { ($0.2, $0.1.rank.0, $0.1.rank.1) < ($1.2, $1.1.rank.0, $1.1.rank.1) }
        .map { ($0.0, $0.1) }
    }
}

/// One request, one serial delegate queue, and at most responseByteLimit retained bytes.
/// Invalidating the session also releases its strong reference to this delegate.
private final class ResetFeedRequest: NSObject, URLSessionDataDelegate {
    enum Outcome { case feed(ResetFeed, etag: String?), notModified }

    struct Rejection: Error {
        let failure: ResetMonitor.Failure
        var retryAfter: TimeInterval?
    }

    private let url: URL
    private let etag: String?
    private let configuration: URLSessionConfiguration
    private let completion: (Result<Outcome, Error>) -> Void
    private lazy var session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    private var body = Data()
    private var acceptedResponse = false
    private var notModified = false
    private var responseETag: String?
    private var finished = false
    private var redirectCount = 0

    init(url: URL, etag: String?, configuration: URLSessionConfiguration,
         completion: @escaping (Result<Outcome, Error>) -> Void) {
        self.url = url
        self.etag = etag
        self.configuration = configuration
        self.completion = completion
    }

    func start() { session.dataTask(with: request(for: url)).resume() }

    // URLSession cancellation is thread-safe. All response state stays on its serial delegate queue.
    func cancel() { session.invalidateAndCancel() }

    private func request(for url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Keep redirects anonymous as well; do not reuse headers/body supplied by a redirect.
        request.setValue("Mozilla/5.0 (Macintosh) Tokei", forHTTPHeaderField: "User-Agent")
        if let etag, !etag.isEmpty { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        return request
    }

    private func allowed(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https",
              url.host?.lowercased() == ResetSource.host,
              (url.port ?? 443) == 443,
              url.user == nil, url.password == nil else { return false }
        return true
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard !finished, allowed(newRequest.url), redirectCount < 5 else {
            completionHandler(nil)
            finish(.failure(Rejection(failure: .invalidResponse)))
            return
        }
        redirectCount += 1
        completionHandler(request(for: newRequest.url!))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard !finished else { completionHandler(.cancel); return }
        var rejection: Rejection?
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 304, etag != nil, allowed(http.url) {
                notModified = true
            } else if http.statusCode == 429 {
                // 只认有限的秒数（"nan" / "inf" 会让节流比较永远为假，这一家就再也不拉了）。
                let seconds = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init).flatMap { $0.isFinite ? $0 : nil }
                rejection = Rejection(failure: .http(429),
                                      retryAfter: min(max(seconds ?? ResetMonitor.rateLimitedInterval, 60),
                                                      ResetMonitor.rateLimitedInterval))
            } else if http.statusCode != 200 {
                rejection = Rejection(failure: .http(http.statusCode))
            } else if !allowed(http.url) || http.mimeType != "application/json" ||
                        http.expectedContentLength > Int64(ResetMonitor.responseByteLimit) {
                rejection = Rejection(failure: .invalidResponse)
            }
            responseETag = http.value(forHTTPHeaderField: "ETag")
        } else {
            rejection = Rejection(failure: .invalidResponse)
        }
        if let rejection {
            completionHandler(.cancel)
            finish(.failure(rejection))
        } else {
            acceptedResponse = true
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !finished else { return }
        // Check BEFORE append, including unknown/incorrect Content-Length and decoded body bytes.
        guard acceptedResponse, data.count <= ResetMonitor.responseByteLimit - body.count else {
            finish(.failure(Rejection(failure: .invalidResponse)))
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finished else { return }
        if let error {
            finish(.failure(Rejection(failure: .network((error as NSError).code))))
        } else if !acceptedResponse {
            finish(.failure(Rejection(failure: .invalidResponse)))
        } else if notModified {
            finish(.success(.notModified))
        } else {
            do { finish(.success(.feed(try ResetFeed.decode(body), etag: responseETag))) }
            catch { finish(.failure(Rejection(failure: .invalidData))) }
        }
    }

    private func finish(_ result: Result<Outcome, Error>) {
        guard !finished else { return }
        finished = true
        body.removeAll(keepingCapacity: false)
        session.invalidateAndCancel()
        completion(result)
    }
}
