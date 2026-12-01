import Foundation

/// 资讯页的数据仓库：AIHOT 热点榜、事件摘要、日报。
///
/// 联网规则（docs/runtime-side-effects.md 有登记）：
/// - 只在资讯页开着、面板可见时才拉（`refreshVisible`，页面每分钟叫一次，这里自己节流）；关着面板、关掉开关都不联网。
/// - 热点榜每 10 分钟一次，带 If-None-Match（没变 304）；日报目录 30 分钟一次且只在还没拿到北京时间今天那期时才拉；
///   某一期日报只在要显示时拉一次；热点榜前 10 名的摘要在资讯页开着时依次预取（一次一条），之后用本地缓存。
/// - 任一请求 429：整个资讯页按 Retry-After 停（最长 1 小时）。AIHOT 按 IP 每小时约 150 次，额外重置提醒也算在里面；
///   两边各自退避（重置提醒四家合计每小时最多 24 次），没有共享限流状态。
/// - 失败时界面继续显示上次缓存（`~/.tokei/aihot_news_cache.json`），并标「离线」。
final class NewsStore: ObservableObject {
    static let shared = NewsStore()

    static let hotInterval: TimeInterval = 10 * 60
    static let archiveInterval: TimeInterval = 30 * 60
    static let responseByteLimit = 2_000_000
    static let cacheByteLimit = 4_000_000
    static let digestKeep = 60
    /// 预取摘要的范围：热点榜前 10 名（页面上就显示这么多）。
    static let prefetchCount = 10
    /// 缓存写盘的后台串行队列（所有实例共用，新实例读缓存前先等它排空）。
    static let ioQueue = DispatchQueue(label: "tokei.news.cache", qos: .utility)
    static let dailyKeep = 14
    static let seenDefaultsKey = "aihotNewsSeenHotIDs"
    static let seenLimit = 60

    static let hotPath = "/api/v1/hot-topics"
    static let archivePath = "/api/v1/dailies?limit=30"
    static func dailyPath(_ date: String) -> String { "/api/v1/dailies/\(date)" }
    static func storyPath(_ id: String) -> String { "/api/v1/stories/\(id)" }

    /// 拼进路径的 id 只许字母、数字、连字符（storyPublicId 是 UUID），防止 "../" 之类改写请求路径。
    static func isSafePathSegment(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 64 && s.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-"
        }
    }

    static func isSafeDate(_ s: String) -> Bool {
        // 只认 ASCII 数字：\d 会放行阿拉伯-印度数字，macOS 13 的 URL(string:) 遇到非 ASCII 返回 nil。
        s.utf8.count == 10 && s.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil
    }

    struct Cache: Codable {
        var hot: [HotTopic] = []
        var hotFetchedAt: Date?
        var hotETag: String?
        var digests: [String: [String]] = [:]
        var dates: [String] = []
        var datesFetchedAt: Date?
        var dailies: [String: DailyReport] = [:]
    }

    @Published private(set) var hot: [HotTopic] = []
    @Published private(set) var hotFetchedAt: Date?
    @Published private(set) var hotFailed = false
    /// 事件 id → 摘要段落；空数组 = AIHOT 还没写摘要（404 或内容为空也记成这样）。
    @Published private(set) var digests: [String: [String]] = [:]
    /// 断网、超时、5xx、限流没拿到的摘要：界面写「暂时拿不到」，冷却后 `refreshVisible` 自动补拉。
    @Published private(set) var failedDigests: Set<String> = []
    /// 日报日期，新的在前（来自 AIHOT 的归档目录，不自己猜日期）。
    @Published private(set) var dates: [String] = []
    @Published private(set) var dailies: [String: DailyReport] = [:]
    @Published private(set) var failedDailies: Set<String> = []
    @Published private(set) var dailyFailed = false
    /// 上次看资讯页之后新进榜的热点（第一次打开时为空，不把整榜都标成「新」）。
    @Published private(set) var newIDs: Set<String> = []
    @Published private(set) var rateLimitedUntil: Date?

    private var hotETag: String?
    private var datesFetchedAt: Date?
    private var hotFailures = 0
    private var lastHotAttempt = Date.distantPast
    private var lastArchiveAttempt = Date.distantPast
    private var requests: [String: (token: UUID, request: AIHotRequest)] = [:]
    private var seenBaseline: Set<String>?
    /// 界面要过的摘要（第 1 名、展开过的行和小卡）：拉失败或被限流时，之后的 `refreshVisible` 替它们补拉。
    private var wantedDigests: Set<String> = []
    private var digestRetryAt: [String: Date] = [:]
    static let digestRetryInterval: TimeInterval = 2 * 60
    /// 离屏截图：一律不联网、不写缓存（`AppShotHarness` 在截图前打开）。
    static var networkDisabled = false
    private let configuration: URLSessionConfiguration
    private let cacheURL: URL
    private let defaults: UserDefaults

    init(session: URLSession? = nil, cacheURL: URL? = nil, defaults: UserDefaults = .standard) {
        configuration = AIHot.sessionConfiguration(from: session)
        self.cacheURL = cacheURL ?? TokeiPaths.newsCacheFile
        self.defaults = defaults
        // 上一个实例还在后台写缓存的话，等它写完再读，读到的一定是最新一份。
        Self.ioQueue.sync {}
        if let data = try? Data(contentsOf: self.cacheURL), data.count <= Self.cacheByteLimit,
           let cache = try? NewsDecoding.decoder().decode(Cache.self, from: data) {
            hot = cache.hot.sorted { $0.rank < $1.rank }
            hotFetchedAt = cache.hotFetchedAt
            hotETag = cache.hot.isEmpty ? nil : cache.hotETag
            digests = cache.digests
            dates = cache.dates.filter(Self.isSafeDate)
            datesFetchedAt = cache.datesFetchedAt
            dailies = cache.dailies
        }
    }

    var isEnabled: Bool { defaults.value(for: AppPreferences.aihotNewsEnabled) }
    var isRateLimited: Bool { rateLimitedUntil.map { $0 > Date() } ?? false }
    var isLoading: Bool { !requests.isEmpty }
    func isLoading(daily date: String) -> Bool { requests["daily-\(date)"] != nil }
    func isLoading(story id: String) -> Bool { requests["story-\(id)"] != nil }

    // MARK: 刷新

    /// 资讯页可见时周期调用：热点、日报目录、最新一期、第 1 名的摘要，各按自己的节奏拉。
    func refreshVisible(now: Date = Date()) {
        guard isEnabled else { return stopAll() }
        refreshHot(now: now)
        refreshArchive(now: now)
        if let latest = dates.first { loadDaily(latest) }
        loadDigest(hot.first?.storyPublicId, now: now)
        for id in wantedDigests where digests[id] == nil { loadDigest(id, now: now) }
        prefetchDigests(now: now)
    }

    /// 预取榜上其余几条的摘要：一次只拉一条，拉完一条再拉下一条（不一口气打满 AIHOT）。
    /// 这样点开某一行时摘要通常已经在本地，文字和展开动画一起出来，不会先出骨架、过一会儿才「跳」出字。
    func prefetchDigests(now: Date = Date()) {
        guard isEnabled, !blocked(now), !requests.keys.contains(where: { $0.hasPrefix("story-") }) else { return }
        let next = hot.prefix(Self.prefetchCount).compactMap(\.storyPublicId).first { id in
            digests[id] == nil && Self.isSafePathSegment(id) && (digestRetryAt[id] ?? .distantPast) <= now
        }
        if let next { loadDigest(next, now: now) }
    }

    /// 热点卡片的「重试」：立刻再拉热点（被 429 限流时仍不发，提前请求只会续上封禁）。
    func retryHot(now: Date = Date()) {
        guard isEnabled else { return }
        digestRetryAt.removeAll()
        refreshHot(force: true, now: now)
    }

    /// 日报卡片的「重试」：重拉眼下这一期；目录都没拿到时重拉目录。
    func retryDaily(_ date: String?, now: Date = Date()) {
        guard isEnabled else { return }
        guard let date else { return refreshArchive(force: true, now: now) }
        failedDailies.remove(date)
        loadDaily(date, now: now)
    }

    func refreshHot(force: Bool = false, now: Date = Date()) {
        let backoff = min(Self.hotInterval, 60 * pow(2, Double(max(hotFailures - 1, 0))))
        let interval = hotFailed ? backoff : Self.hotInterval
        guard !blocked(now), requests["hot"] == nil,
              force || now.timeIntervalSince(lastHotAttempt) >= interval else { return }
        lastHotAttempt = now
        start("hot", path: Self.hotPath, etag: hot.isEmpty ? nil : hotETag, decode: NewsDecoding.hot) { [weak self] outcome in
            guard let self else { return }
            if case .value(let items, let etag) = outcome {
                self.hot = items
                self.hotETag = etag
                self.recomputeNew()
            }
            self.hotFetchedAt = Date()
            self.hotFailed = false
            self.hotFailures = 0
            // 网络回来了：之前没拉到的日报可以再试。
            self.failedDailies.removeAll()
            self.save()
            self.loadDigest(self.hot.first?.storyPublicId)
            self.prefetchDigests()
        } failure: { [weak self] _ in
            guard let self else { return }
            self.hotFailed = true
            self.hotFailures += 1
        }
    }

    /// 日报目录：还没拿到北京时间今天那期才需要拉（08:00 前今天那期本来就没有）。
    func refreshArchive(force: Bool = false, now: Date = Date()) {
        let today = NewsText.shanghaiDate(now)
        let missingToday = dates.first != today && !NewsText.beforeDailyPublish(now)
        let interval = dailyFailed ? 120 : Self.archiveInterval
        guard !blocked(now), requests["archive"] == nil,
              dates.isEmpty || missingToday || force,
              force || now.timeIntervalSince(lastArchiveAttempt) >= interval else { return }
        lastArchiveAttempt = now
        start("archive", path: Self.archivePath, decode: NewsDecoding.archive) { [weak self] outcome in
            guard let self else { return }
            if case .value(let list, _) = outcome {
                let safe = list.filter(Self.isSafeDate)
                if !safe.isEmpty { self.dates = safe }
            }
            self.datesFetchedAt = Date()
            self.dailyFailed = false
            self.save()
            if let latest = self.dates.first { self.loadDaily(latest) }
        } failure: { [weak self] _ in
            self?.dailyFailed = true
        }
    }

    /// 某一期日报：只在要显示时拉一次。
    func loadDaily(_ date: String, now: Date = Date()) {
        guard isEnabled, Self.isSafeDate(date), dailies[date] == nil, !failedDailies.contains(date),
              requests["daily-\(date)"] == nil, !blocked(now) else { return }
        start("daily-\(date)", path: Self.dailyPath(date), decode: NewsDecoding.daily) { [weak self] outcome in
            guard let self, case .value(let report, _) = outcome else { return }
            self.dailies[date] = report
            self.dailyFailed = false
            self.trimDailies(keeping: date)
            self.save()
        } failure: { [weak self] _ in
            self?.failedDailies.insert(date)
        }
    }

    /// 某件事的 AI 摘要：展开时才拉；拉不到就只显示来源和链接。
    func loadDigest(_ storyID: String?, now: Date = Date()) {
        guard isEnabled, let id = storyID, Self.isSafePathSegment(id), digests[id] == nil else { return }
        wantedDigests.insert(id)
        guard requests["story-\(id)"] == nil, !blocked(now),
              (digestRetryAt[id] ?? .distantPast) <= now else { return }
        start("story-\(id)", path: Self.storyPath(id), decode: NewsDecoding.story) { [weak self] outcome in
            guard let self, case .value(let story, _) = outcome else { return }
            self.digests[id] = story.paragraphs
            self.failedDigests.remove(id)
            self.wantedDigests.remove(id)
            self.digestRetryAt[id] = nil
            self.trimDigests()
            self.save()
            self.prefetchDigests()
        } failure: { [weak self] failure in
            guard let self else { return }
            defer { self.prefetchDigests() }
            if failure == .http(404) || failure == .invalidData {
                // AIHOT 确实没有这件事的摘要：记成空，不再拉。
                self.digests[id] = []
                self.failedDigests.remove(id)
                self.wantedDigests.remove(id)
            } else {
                self.failedDigests.insert(id)
                self.digestRetryAt[id] = Date().addingTimeInterval(Self.digestRetryInterval)
            }
        }
    }

    /// 关掉资讯页开关：取消所有进行中的请求。
    func stopAll() {
        if requests["hot"] != nil { lastHotAttempt = .distantPast }
        if requests["archive"] != nil { lastArchiveAttempt = .distantPast }
        for entry in requests.values { entry.request.cancel() }
        requests.removeAll()
    }

    // MARK: 「新」

    /// 打开资讯页：记下上次看过的热点作为基线，之后新进榜的标「新」。
    func beginViewing() {
        let seen = defaults.stringArray(forKey: Self.seenDefaultsKey) ?? []
        seenBaseline = Set(seen)
        recomputeNew()
    }

    /// 离开资讯页：把现在榜上的记成看过。
    func endViewing() {
        stopAll()
        guard seenBaseline != nil else { return }
        seenBaseline = nil
        let previous = defaults.stringArray(forKey: Self.seenDefaultsKey) ?? []
        let current = hot.map(\.id)
        let merged = current + previous.filter { !current.contains($0) }
        defaults.set(Array(merged.prefix(Self.seenLimit)), forKey: Self.seenDefaultsKey)
    }

    private func recomputeNew() {
        guard let baseline = seenBaseline, !baseline.isEmpty else { newIDs = []; return }
        newIDs = Set(hot.map(\.id)).subtracting(baseline)
    }

    // MARK: 离屏截图

    /// 固定数据渲染资讯页，不联网、不写缓存。
    func usePreview(hot: [HotTopic], digests: [String: [String]], dates: [String], dailies: [String: DailyReport],
                    newIDs: Set<String> = [], fetchedAt: Date = Date(), offline: Bool = false) {
        self.hot = hot
        self.digests = digests
        self.dates = dates
        self.dailies = dailies
        self.newIDs = newIDs
        hotFetchedAt = fetchedAt
        hotFailed = offline
        lastHotAttempt = .distantFuture
        lastArchiveAttempt = .distantFuture
        for id in hot.compactMap(\.storyPublicId) where self.digests[id] == nil { self.digests[id] = [] }
        failedDailies = Set(dates).subtracting(dailies.keys)
    }

    // MARK: 内部

    private func blocked(_ now: Date) -> Bool {
        guard let until = rateLimitedUntil else { return false }
        if until > now { return true }
        rateLimitedUntil = nil
        return false
    }

    private func start<Value>(_ key: String, path: String, etag: String? = nil,
                              decode: @escaping (Data) throws -> Value,
                              success: @escaping (AIHotRequest.Outcome<Value>) -> Void,
                              failure: @escaping (AIHot.Failure) -> Void) {
        guard !Self.networkDisabled else { return }
        guard let url = AIHot.url(path) else { return failure(.invalidResponse) }
        let token = UUID()
        let request = AIHotRequest(url: url, etag: etag, byteLimit: Self.responseByteLimit,
                                   configuration: configuration, decode: decode) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.requests[key]?.token == token else { return }
                self.requests[key] = nil
                switch result {
                case .success(let outcome):
                    success(outcome)
                case .failure(let rejection):
                    if rejection.failure == .http(429) {
                        self.rateLimitedUntil = Date().addingTimeInterval(rejection.retryAfter ?? AIHot.rateLimitedInterval)
                    }
                    failure(rejection.failure)
                }
                self.objectWillChange.send()
            }
        }
        requests[key] = (token, request)
        objectWillChange.send()
        request.start()
    }

    private func trimDigests() {
        guard digests.count > Self.digestKeep else { return }
        let keep = Set(hot.compactMap(\.storyPublicId))
        for key in digests.keys where !keep.contains(key) && digests.count > Self.digestKeep {
            digests[key] = nil
        }
    }

    /// 只留最近 14 期，但刚拉到的那期（往回翻到很早的日期时）一定留着，否则它刚存进来就被删、页面一直是骨架。
    private func trimDailies(keeping date: String) {
        guard dailies.count > Self.dailyKeep else { return }
        let removable = dailies.keys.filter { $0 != date && $0 != dates.first }.sorted()
        for key in removable.prefix(dailies.count - Self.dailyKeep) { dailies[key] = nil }
    }

    /// 写缓存放到后台串行队列：编码十几期日报 + 几十条摘要再原子写盘要好几毫秒，
    /// 放在主线程会正好撞上摘要到达时的展开动画，表现为点开后「卡一下」。主线程只拷一份值。
    private func save() {
        let cache = Cache(hot: hot, hotFetchedAt: hotFetchedAt, hotETag: hotETag, digests: digests,
                          dates: dates, datesFetchedAt: datesFetchedAt, dailies: dailies)
        let url = cacheURL
        Self.ioQueue.async {
            guard let data = try? NewsDecoding.encoder().encode(cache), data.count <= Self.cacheByteLimit else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    deinit { stopAll() }
}
