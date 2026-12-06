import Foundation

/// 资讯页的数据仓库：AIHOT 热点榜、事件摘要、日报。
///
/// 联网规则（由 tests/test_aihot_news.py 与 AIHotClient 守卫）：
/// - 只在资讯页开着、面板可见时才拉（`refreshVisible`，页面每分钟叫一次，这里自己节流）；关着面板、关掉开关都不联网。
/// - 热点榜每 10 分钟一次，带 If-None-Match（没变 304）；顶部手动刷新遵守 AIHOT 最短 60 秒间隔；
///   日报目录 30 分钟一次且只在还没拿到北京时间今天那期时才拉；某一期日报只在要显示时拉一次，另外看着某一期时预拉它的前后一天（已有缓存的不拉）；
///   热点榜前 10 名的摘要在资讯页开着时依次预取（一次一条），之后用本地缓存；热点有新进展（latestAt 推进 ≥ 30 分钟）按需保鲜刷新。
/// - 任一请求 429 / 566 / 567 或带 Retry-After 的 503：整个资讯页按退避时长停（最长 1 小时）。AIHOT 按 IP 每小时约 150 次，
///   额外重置提醒也算在里面；两边各自退避（重置提醒四家合计每小时最多 24 次），没有共享限流状态。
/// - 失败时界面继续显示上次缓存（`~/.tokei/aihot_news_cache.json`），并标「离线」。
final class NewsStore: ObservableObject {
    static let shared = NewsStore()

    static let hotInterval: TimeInterval = 10 * 60
    static let manualRefreshInterval: TimeInterval = 60
    static let archiveInterval: TimeInterval = 30 * 60
    static let digestRefreshLead: TimeInterval = 30 * 60
    static let saveDebounceInterval: TimeInterval = 1.5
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
        var digestFetchedAt: [String: Date]?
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
    private var lastDailyAttempt = Date.distantPast
    private var requests: [String: (token: UUID, request: AIHotRequest)] = [:]
    private var seenBaseline: Set<String>?
    /// 界面要过的摘要（第 1 名、展开过的行和小卡）：拉失败或被限流时，之后的 `refreshVisible` 替它们补拉。
    private var wantedDigests: Set<String> = []
    private var digestRetryAt: [String: Date] = [:]
    private var digestFetchedAt: [String: Date] = [:]
    private var saveWorkItem: DispatchWorkItem?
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
            // 旧版缓存的热点没有 links.story：丢弃旧 ETag（保留现有榜单不闪骨架），下次刷新拿 200 补齐事件汇总页链接。
            let missingStoryLink = hot.contains { $0.storyPublicId != nil && $0.links.story == nil }
            hotETag = (cache.hot.isEmpty || missingStoryLink) ? nil : cache.hotETag
            digests = cache.digests
            if let fetched = cache.digestFetchedAt {
                digestFetchedAt = fetched
            } else if let baseline = cache.hotFetchedAt {
                for id in cache.digests.keys { digestFetchedAt[id] = baseline }
            }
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
        if let latest = dates.first { loadDaily(latest, now: now) }
        if let first = hot.first, needsDigestRefresh(first) {
            loadDigest(first.storyPublicId, force: digests[first.storyPublicId ?? ""] != nil, now: now)
        }
        for id in wantedDigests where digests[id] == nil { loadDigest(id, now: now) }
        _ = prefetchDigests(now: now)
    }

    /// 面板顶部刷新按钮在资讯页时调用：遵守 AIHOT 60 秒最短间隔（s-maxage），用 If-None-Match 轻量检查。
    func refreshManual(now: Date = Date()) {
        guard isEnabled, !blocked(now) else { return }
        if now.timeIntervalSince(lastHotAttempt) >= Self.manualRefreshInterval {
            refreshHot(force: true, now: now)
        }
        if now.timeIntervalSince(lastArchiveAttempt) >= Self.manualRefreshInterval {
            refreshArchive(force: true, now: now)
        }
        if let latest = dates.first {
            failedDailies.remove(latest)
            let canForceDaily = now.timeIntervalSince(lastDailyAttempt) >= Self.manualRefreshInterval
            loadDaily(latest, force: canForceDaily, now: now)
        }
    }

    private func needsDailyRefresh(_ date: String) -> Bool {
        guard let report = dailies[date] else { return true }
        // 旧版缓存未持久化 highlights（编辑精选）；有条目的旧缓存静默补拉一次，拉完后归一化为数组不再重拉。
        return report.highlights == nil && !report.entries.isEmpty
    }

    private func needsDigestRefresh(_ topic: HotTopic) -> Bool {
        guard let id = topic.storyPublicId, Self.isSafePathSegment(id) else { return false }
        guard digests[id] != nil else { return true }
        guard let latest = topic.latestAt, let fetched = digestFetchedAt[id] else { return false }
        return latest.timeIntervalSince(fetched) >= Self.digestRefreshLead
    }

    /// 预取榜上其余几条的摘要（含已有热点出现新进展后的保鲜刷新）：一次只拉一条，拉完再拉下一条。
    /// 返回是否真的发起了下一条请求，用于决定是否合并写盘。
    @discardableResult
    func prefetchDigests(now: Date = Date()) -> Bool {
        guard isEnabled, !blocked(now), !requests.keys.contains(where: { $0.hasPrefix("story-") }) else { return false }
        let next = hot.prefix(Self.prefetchCount).first { topic in
            guard let id = topic.storyPublicId else { return false }
            return needsDigestRefresh(topic) && (digestRetryAt[id] ?? .distantPast) <= now
        }
        guard let id = next?.storyPublicId else { return false }
        loadDigest(id, force: digests[id] != nil, now: now)
        return requests["story-\(id)"] != nil
    }

    /// 热点卡片的「重试」：立刻再拉热点（被限流时仍不发，提前请求只会续上封禁）。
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
            if let first = self.hot.first, self.needsDigestRefresh(first) {
                self.loadDigest(first.storyPublicId, force: self.digests[first.storyPublicId ?? ""] != nil, now: now)
            }
            _ = self.prefetchDigests(now: now)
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

    /// 某一期日报：缺缓存或旧版缓存缺 highlights 字段时静默拉取（已有旧缓存时保留原内容不闪骨架）。
    /// 日报页正在看的那期和它的前后一天：缓存淘汰时不删（见 `trimDailies`）。
    var pinnedDailies: Set<String> = []

    /// `prefetch`：看着某一期时顺手预拉前后一天。失败不记进 `failedDailies`——用户真点过去时还能再试，
    /// 不会因为一次后台预拉失败就直接显示「这期日报暂时拿不到」。
    func loadDaily(_ date: String, force: Bool = false, prefetch: Bool = false, now: Date = Date()) {
        guard isEnabled, Self.isSafeDate(date), force || needsDailyRefresh(date), !failedDailies.contains(date),
              requests["daily-\(date)"] == nil, !blocked(now) else { return }
        lastDailyAttempt = now
        start("daily-\(date)", path: Self.dailyPath(date), decode: NewsDecoding.daily) { [weak self] outcome in
            guard let self, case .value(var report, _) = outcome else { return }
            if report.highlights == nil { report.highlights = [] }
            self.dailies[date] = report
            self.dailyFailed = false
            self.trimDailies(keeping: date)
            self.save()
        } failure: { [weak self] _ in
            if !prefetch { self?.failedDailies.insert(date) }
        }
    }

    /// 某件事的 AI 摘要：预取或展开时拉取；已有摘要且热点出现新进展时，带 `force: true` 静默保鲜更新（不闪回骨架）。
    func loadDigest(_ storyID: String?, force: Bool = false, now: Date = Date()) {
        guard isEnabled, let id = storyID, Self.isSafePathSegment(id), force || digests[id] == nil else { return }
        wantedDigests.insert(id)
        guard requests["story-\(id)"] == nil, !blocked(now),
              (digestRetryAt[id] ?? .distantPast) <= now else { return }
        let hadDigest = !(digests[id]?.isEmpty ?? true)
        start("story-\(id)", path: Self.storyPath(id), decode: NewsDecoding.story) { [weak self] outcome in
            guard let self, case .value(let story, _) = outcome else { return }
            if !story.paragraphs.isEmpty || !hadDigest {
                self.digests[id] = story.paragraphs
            }
            // 同时封顶到该热点当前的 latestAt，防止本机时钟慢于服务器时钟导致保鲜检查无限续拉。
            let topicLatest = self.hot.first(where: { $0.storyPublicId == id })?.latestAt
            self.digestFetchedAt[id] = topicLatest.map { max(now, $0) } ?? now
            self.failedDigests.remove(id)
            self.wantedDigests.remove(id)
            self.digestRetryAt[id] = nil
            self.trimDigests()
            let hasMore = self.prefetchDigests(now: now)
            self.save(debounced: hasMore)
        } failure: { [weak self] failure in
            guard let self else { return }
            defer { _ = self.prefetchDigests(now: now) }
            if (failure == .http(404) || failure == .invalidData) && !hadDigest {
                // AIHOT 确实没有这件事的摘要：记成空，不再拉。
                self.digests[id] = []
                let topicLatest = self.hot.first(where: { $0.storyPublicId == id })?.latestAt
                self.digestFetchedAt[id] = topicLatest.map { max(now, $0) } ?? now
                self.failedDigests.remove(id)
                self.wantedDigests.remove(id)
                self.save()
            } else {
                if !hadDigest { self.failedDigests.insert(id) }
                self.digestRetryAt[id] = now.addingTimeInterval(Self.digestRetryInterval)
            }
        }
    }

    /// 关掉资讯页开关或离开资讯页：取消进行中的请求，并把已排队的防抖缓存立刻落盘。
    func stopAll() {
        if requests["hot"] != nil { lastHotAttempt = .distantPast }
        if requests["archive"] != nil { lastArchiveAttempt = .distantPast }
        if requests.keys.contains(where: { $0.hasPrefix("daily-") }) { lastDailyAttempt = .distantPast }
        for entry in requests.values { entry.request.cancel() }
        requests.removeAll()
        if saveWorkItem != nil {
            saveWorkItem?.cancel()
            saveWorkItem = nil
            flushSave()
        }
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
                    if rejection.isRateLimit {
                        let until = Date().addingTimeInterval(rejection.retryAfter ?? AIHot.rateLimitedInterval)
                        self.rateLimitedUntil = max(self.rateLimitedUntil ?? .distantPast, until)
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
            digestFetchedAt[key] = nil
        }
    }

    /// 只留最近 14 期，但刚拉到的那期（往回翻到很早的日期时）、正在看的那期和它的前后一天（`pinnedDailies`）一定留着，
    /// 否则它刚存进来就被删、页面一直是骨架；预拉邻居也不能把正在看的挤掉（2026-12-04 审查发现）。
    private func trimDailies(keeping date: String) {
        guard dailies.count > Self.dailyKeep else { return }
        let removable = dailies.keys.filter { $0 != date && $0 != dates.first && !pinnedDailies.contains($0) }.sorted()
        for key in removable.prefix(dailies.count - Self.dailyKeep) { dailies[key] = nil }
    }

    /// 写缓存放到后台串行队列，连续预取多条摘要时防抖合并为一次落盘；单条结束或离开页面时立即写盘。
    private func save(debounced: Bool = false) {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        guard debounced else { return flushSave() }
        let work = DispatchWorkItem { [weak self] in
            self?.saveWorkItem = nil
            self?.flushSave()
        }
        saveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.saveDebounceInterval, execute: work)
    }

    private func flushSave() {
        let cache = Cache(hot: hot, hotFetchedAt: hotFetchedAt, hotETag: hotETag, digests: digests,
                          digestFetchedAt: digestFetchedAt, dates: dates, datesFetchedAt: datesFetchedAt, dailies: dailies)
        let url = cacheURL
        Self.ioQueue.async {
            guard let data = try? NewsDecoding.encoder().encode(cache), data.count <= Self.cacheByteLimit else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    deinit { stopAll() }
}
