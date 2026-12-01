import Foundation

private func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw NSError(domain: message, code: 1) }
}

/// 每个请求按队列取一个回复：状态码、正文、响应头（ETag、Retry-After）。
private final class MockFeed: URLProtocol {
    struct Reply { var status = 200; var body = Data(); var headers: [String: String] = [:] }
    static var replies: [Reply] = []
    static var fallback = Reply()
    static var failure: Error?
    static var requests: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        if let failure = Self.failure {
            client?.urlProtocol(self, didFailWithError: failure)
            return
        }
        let reply = Self.replies.isEmpty ? Self.fallback : Self.replies.removeFirst()
        var headers = ["Content-Type": "application/json"]
        headers.merge(reply.headers) { _, new in new }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status,
                                       httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
struct ResetAnnouncementCheck {
    static func main() throws {
        try checkSources()
        try checkFeed()
        try checkMonitor()
        print("reset announcement checks passed")
    }

    // MARK: 四家来源：开关默认开、接口地址、缓存文件名

    static func checkSources() throws {
        // 偏好设置域放临时目录（绝对路径），不在 ~/Library/Preferences 留空 .plist。
        let suiteDir = FileManager.default.temporaryDirectory.appendingPathComponent("tokei-defaults-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: suiteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: suiteDir) }
        let defaults = UserDefaults(suiteName: suiteDir.appendingPathComponent("defaults").path)!
        let expected: [(ResetSource, String, String, String)] = [
            (.codex, "codex", "codex_reset_announcements.json", "showCodex"),
            (.antigravity, "antigravity", "antigravity_reset_announcements.json", "showGemini"),
            (.claude, "claude", "claude_reset_announcements.json", "showClaude"),
            (.grokBot, "grok-bot", "grok_bot_reset_announcements.json", "showGrokBot"),
        ]
        try expect(ResetSource.allCases.count == expected.count, "four AIHOT sources")
        for (source, slug, file, showKey) in expected {
            try expect(source.isEnabled(in: defaults), "\(slug) defaults on")
            try expect(source.shouldPoll(in: defaults), "\(slug) polls with card shown by default")
            defaults.set(false, forKey: source.enabledKey)
            try expect(!source.isEnabled(in: defaults) && !source.shouldPoll(in: defaults), "\(slug) explicit off is preserved")
            defaults.removeObject(forKey: source.enabledKey)
            defaults.set(false, forKey: showKey)
            try expect(!source.shouldPoll(in: defaults), "\(slug) hidden card stops polling")
            defaults.removeObject(forKey: showKey)
            try expect(source.feedURL.absoluteString == "https://aihot.news/api/v1/\(slug)-resets/recent", "\(slug) feed URL")
            try expect(source.pageURL.absoluteString == "https://aihot.news/\(slug)-reset", "\(slug) page URL")
            try expect(source.cacheURL.lastPathComponent == file, "\(slug) cache file")
            try expect(ResetSource.forTool(source.toolID) == source, "\(slug) maps to its tool card")
        }
        try expect(ResetSource.forTool("gemini") == .antigravity, "Antigravity lives on the Gemini card")
        try expect(Set(ResetSource.allCases.map(\.enabledKey)).count == 4, "independent switches")
    }

    // MARK: 公告数据：从 events 推出待生效 / 最近落地 / 标题栏那一条

    static let stamp = "2026-10-15T14:00:00.000+08:00"
    static let now = ISO8601DateFormatter().date(from: "2026-10-15T06:00:00Z")!

    static func feed(_ events: [[String: Any]], checkedAt: String = stamp) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "timezone": "Asia/Shanghai", "today": "2026-10-15", "checkedAt": checkedAt,
            "historyFrom": "2026-10-08T00:00:00.000+08:00", "count": events.count, "events": events,
            "activities": [Any](),
            "monitor": ["status": "healthy", "lastVerifiedAt": checkedAt]
        ])
    }

    static func checkFeed() throws {
        let now = Self.now
        var event: [String: Any] = [
            "id": "example", "type": "direct_reset", "status": "announced",
            "presentation": ["status": "announced", "audienceZh": "全球用户"],
            "estimate": ["from": "2026-10-15T15:00:00.000+08:00",
                         "through": "2026-10-15T17:00:00+08:00"],
            "posts": [["url": "https://x.com/thsottiaux/status/123"]]
        ]
        let pending = try ResetFeed.decode(feed([event, confirmedEvent()]))
        let item = pending.current!
        try expect(item.id == "example" && pending.lastLanded?.id == "confirmed", "current and last landed derived from events")
        try expect(item.phase(at: now) == .scheduled(now.addingTimeInterval(3600)), "future countdown")
        try expect(item.phase(at: now.addingTimeInterval(3600)) == .withinWindow, "window starts inclusively")
        try expect(item.phase(at: now.addingTimeInterval(10800)) == .overdue, "window end is unconfirmed, not reset")
        NSTimeZone.default = TimeZone(identifier: "America/Los_Angeles")!
        try expect(item.phase(at: now) == .scheduled(now.addingTimeInterval(3600)), "offset timestamps independent of local DST")
        NSTimeZone.default = TimeZone(identifier: "Asia/Shanghai")!
        try expect(!pending.isStale(at: now, fetchedAt: now), "fresh feed")
        try expect(!pending.isStale(at: now.addingTimeInterval(1801), fetchedAt: now.addingTimeInterval(1801)),
                   "source may legitimately be ~30 minutes old (collector + CDN)")
        try expect(pending.isStale(at: now.addingTimeInterval(2401), fetchedAt: now.addingTimeInterval(2401)), "stale upstream timestamp")
        try expect(pending.isStale(at: now, fetchedAt: now.addingTimeInterval(-1801)), "stale local cache")
        try expect(pending.isStale(at: now.addingTimeInterval(-600), fetchedAt: now), "future clock skew")

        // 标题栏 / 角标的那一条与短文字。
        guard case .upcoming(_, let start?)? = pending.highlight(at: now) else { throw NSError(domain: "upcoming highlight", code: 1) }
        try expect(start == now.addingTimeInterval(3600), "upcoming uses window start")
        try expect(pending.highlight(at: now)!.shortLabel(at: now) == "1h后重置", "hour label")
        try expect(pending.highlight(at: now.addingTimeInterval(1500))!.shortLabel(at: now.addingTimeInterval(1500)) == "35m后重置",
                   "minutes round up")
        guard case .active? = pending.highlight(at: now.addingTimeInterval(3700)) else { throw NSError(domain: "active in window", code: 1) }
        try expect(pending.highlight(at: now.addingTimeInterval(3700))!.shortLabel(at: now) == "重置进行中", "active label")
        try expect(ResetFeed.Highlight.compact(3 * 86400) == "3天" && ResetFeed.Highlight.compact(47 * 3600) == "47h", "long countdowns")

        let landedOnly = try ResetFeed.decode(feed([confirmedEvent()]))
        try expect(landedOnly.current == nil, "no next reset invented from last event")
        guard case .landed(_, let at)? = landedOnly.highlight(at: now) else { throw NSError(domain: "landed highlight", code: 1) }
        try expect(at == ISO8601DateFormatter().date(from: "2026-10-15T06:00:00Z"), "landed at confirmation time")
        try expect(landedOnly.highlight(at: now)!.shortLabel(at: now) == "今天已重置", "today label")
        let tomorrow = now.addingTimeInterval(20 * 3600)
        try expect(landedOnly.highlight(at: tomorrow)!.shortLabel(at: tomorrow) == "昨天已重置", "yesterday label within 24h")
        try expect(landedOnly.highlight(at: now.addingTimeInterval(24 * 3600 + 1)) == nil, "landed highlight expires after 24h")
        try expect(try ResetFeed.decode(feed([])).highlight(at: now) == nil, "empty history has nothing to show")

        // 排序：进行中 > 待生效（越近越先）> 时间未定 > 刚确认。
        let soon = ResetFeed.Highlight.upcoming(item, now.addingTimeInterval(60))
        let later = ResetFeed.Highlight.upcoming(item, now.addingTimeInterval(7200))
        let ranks = [ResetFeed.Highlight.landed(item, now), later, .upcoming(item, nil), soon, .active(item)]
            .sorted { $0.rank < $1.rank }.map { $0.shortLabel(at: now) }
        try expect(ranks == ["重置进行中", "1m后重置", "2h后重置", "已宣布重置", "今天已重置"], "priority order: \(ranks)")

        var credit = event
        credit["type"] = "reset_credit"
        let creditFeed = try ResetFeed.decode(feed([credit]))
        try expect(creditFeed.highlight(at: now)!.shortLabel(at: now) == "1h后发卡", "reset cards say 发卡")

        event["status"] = "confirmed"
        event["confirmedAt"] = stamp
        event["presentation"] = ["status": "in_progress"]
        let confirmed = try ResetFeed.decode(feed([event]))
        try expect(confirmed.current == nil, "confirmed event is not pending")
        try expect(confirmed.lastLanded!.phase(at: now) == .confirmed, "confirmation wins over earlier progress")

        event["status"] = "announced"
        event["confirmedAt"] = nil
        for (state, expected) in [("in_progress", ResetFeed.Event.Phase.inProgress),
                                  ("new_unrecognized_status", .unknown)] {
            event["presentation"] = ["status": state]
            try expect(try ResetFeed.decode(feed([event])).current!.phase(at: now) == expected, state)
        }
        event["presentation"] = ["status": "likely_completed"]
        let likely = try ResetFeed.decode(feed([event]))
        try expect(likely.current == nil && likely.lastLanded?.phase(at: now) == .likely, "likely completed counts as landed")
        try expect(likely.highlight(at: now) == nil, "unconfirmed landing never claims 已重置")
        event["presentation"] = ["status": "expired_unconfirmed"]
        let expired = try ResetFeed.decode(feed([event]))
        try expect(expired.current == nil && expired.highlight(at: now) == nil, "expired announcements stop being pending")

        event["presentation"] = ["status": "announced"]
        event["estimate"] = nil
        event["type"] = "reset_credit"
        let noTime = try ResetFeed.decode(feed([event]))
        try expect(noTime.current!.phase(at: now) == .awaitingTime, "missing time never guessed")
        try expect(noTime.highlight(at: now)!.shortLabel(at: now) == "已宣布发卡", "announced without time")
        event["schedule"] = ["from": stamp]
        try expect(try ResetFeed.decode(feed([event])).current!.phase(at: now) == .overdue, "single timestamp expires safely")

        event["posts"] = [["url": "file:///etc/passwd"], ["url": "https://evil.example/"]]
        try expect(try ResetFeed.decode(feed([event])).current!.sourceURL == nil, "unsafe source links ignored")
        event["schedule"] = ["from": "invalid"]
        func rejects(_ data: Data) throws {
            do { _ = try ResetFeed.decode(data) }
            catch { return }
            throw NSError(domain: "invalid feed accepted", code: 1)
        }
        try rejects(feed([event]))
        event["schedule"] = ["from": "2026-10-15T15:00:00+08:00", "through": stamp]
        try rejects(feed([event]))
        try rejects(Data("{\"schemaVersion\":1,\"checkedAt\":\"\(stamp)\"}".utf8))
        try rejects(Data("<html>Access denied</html>".utf8))
        var unsupported = try JSONSerialization.jsonObject(with: feed([confirmedEvent()])) as! [String: Any]
        unsupported["schemaVersion"] = 2
        try rejects(JSONSerialization.data(withJSONObject: unsupported))
        // 旧接口（api/site/codex-reset）的缓存没有 events，读到时当作不可用，不会显示错东西。
        try rejects(Data("{\"schemaVersion\":1,\"checkedAt\":\"\(stamp)\",\"current\":null,\"lastLanded\":null}".utf8))
    }

    // MARK: 拉取：匿名只读、节流、缓存、304、429、失败退避

    static func checkMonitor() throws {
        let now = Self.now
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockFeed.self]
        let session = URLSession(configuration: config)
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let cacheURL = root.appendingPathComponent("cache-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let validData = try feed([confirmedEvent()])
        let monitor = ResetMonitor(source: .grokBot, session: session, cacheURL: cacheURL)
        MockFeed.fallback = .init(body: validData)
        MockFeed.replies = [.init(body: validData, headers: ["ETag": "\"v1\""])]
        monitor.refresh(enabled: false, now: now)
        try expect(!monitor.isRefreshing && MockFeed.requests.isEmpty, "disabled feature never requests the feed")
        monitor.refresh(enabled: true, now: now)
        monitor.refresh(enabled: true, now: now)
        try wait(monitor)
        try expect(MockFeed.requests.count == 1, "deduplicates concurrent refresh")
        try expect(monitor.snapshot?.feed.lastLanded?.id == "confirmed", "live response decoded")
        try expect(monitor.snapshot?.etag == "\"v1\"", "ETag remembered")
        let request = MockFeed.requests[0]
        try expect(request.value(forHTTPHeaderField: "Authorization") == nil &&
                   request.value(forHTTPHeaderField: "Cookie") == nil && request.httpBody == nil,
                   "anonymous read only public request")
        try expect(request.url == ResetSource.grokBot.feedURL, "only that source's public feed endpoint")
        try expect(request.value(forHTTPHeaderField: "If-None-Match") == nil, "first request is unconditional")
        monitor.refresh(enabled: true, now: now.addingTimeInterval(599))
        try expect(!monitor.isRefreshing && MockFeed.requests.count == 1, "ten minute throttle")
        let cached = ResetMonitor(source: .grokBot, session: session, cacheURL: cacheURL)
        try expect(cached.snapshot?.feed.lastLanded?.id == "confirmed" && cached.snapshot?.etag == "\"v1\"", "persisted cache loads")

        // 304：带上次的 ETag，没变就沿用上次的内容，只更新取到的时间。
        let firstFetch = monitor.snapshot!.fetchedAt
        MockFeed.replies = [.init(status: 304, body: Data())]
        monitor.refresh(enabled: true, now: now.addingTimeInterval(600))
        try wait(monitor)
        try expect(MockFeed.requests.last?.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"", "conditional request")
        try expect(!monitor.lastFetchFailed && monitor.snapshot?.feed.lastLanded?.id == "confirmed", "304 keeps last content")
        try expect(monitor.snapshot!.fetchedAt >= firstFetch && monitor.snapshot?.etag == "\"v1\"", "304 refreshes fetchedAt only")
        let noCache = ResetMonitor(source: .claude, session: session,
                                   cacheURL: root.appendingPathComponent("missing-\(UUID().uuidString).json"))
        MockFeed.replies = [.init(status: 304, body: Data())]
        noCache.refresh(enabled: true, now: now)
        try wait(noCache)
        try expect(MockFeed.requests.last?.value(forHTTPHeaderField: "If-None-Match") == nil, "no ETag without cache")
        try expect(noCache.lastFetchFailed && noCache.snapshot == nil, "unsolicited 304 is rejected")

        MockFeed.failure = URLError(.notConnectedToInternet)
        monitor.refresh(enabled: true, now: now.addingTimeInterval(1200))
        try wait(monitor)
        try expect(monitor.lastFetchFailed && monitor.snapshot != nil, "offline keeps last good snapshot")
        try expect(monitor.isStale(at: now.addingTimeInterval(1200)), "failed refresh greys the hint")
        try expect(monitor.lastFailure == .network(URLError.notConnectedToInternet.rawValue), "network failure classified")
        monitor.refresh(enabled: true, now: now.addingTimeInterval(1259))
        try expect(!monitor.isRefreshing, "failed requests are still throttled")
        MockFeed.failure = nil
        MockFeed.replies = [.init(body: Data("<html>blocked</html>".utf8))]
        monitor.refresh(enabled: true, now: now.addingTimeInterval(1260))
        try wait(monitor)
        try expect(monitor.lastFetchFailed && monitor.snapshot != nil, "bad response cannot erase cache")
        try expect(monitor.lastFailure == .invalidData, "parse failure classified")
        monitor.refresh(enabled: true, now: now.addingTimeInterval(1379))
        try expect(!monitor.isRefreshing, "second failure backs off two minutes")
        monitor.refresh(enabled: true, now: now.addingTimeInterval(1380))
        try wait(monitor)
        try expect(!monitor.lastFetchFailed && monitor.snapshot != nil, "failed refresh retries promptly after network recovery")

        // 429：照 Retry-After 退避（最少 1 分钟、最多 1 小时），期间不再请求。
        MockFeed.replies = [.init(status: 429, body: Data(), headers: ["Retry-After": "900"])]
        monitor.refresh(enabled: true, now: now.addingTimeInterval(1980))
        try wait(monitor)
        try expect(monitor.lastFailure == .http(429) && monitor.snapshot != nil, "rate limit keeps cache")
        let afterLimit = MockFeed.requests.count
        try expect(monitor.isRateLimited, "rate limit exposed so the UI hides 重试")
        monitor.refresh(enabled: true, force: true, now: now.addingTimeInterval(1980 + 10))
        try expect(!monitor.isRefreshing && MockFeed.requests.count == afterLimit, "manual retry cannot cut Retry-After short")
        monitor.refresh(enabled: true, now: now.addingTimeInterval(1980 + 899))
        try expect(!monitor.isRefreshing && MockFeed.requests.count == afterLimit, "Retry-After respected")
        monitor.refresh(enabled: true, now: now.addingTimeInterval(1980 + 900))
        try wait(monitor)
        try expect(!monitor.lastFetchFailed, "resumes after Retry-After")
        MockFeed.replies = [.init(status: 429, body: Data(), headers: ["Retry-After": "86400"])]
        monitor.refresh(enabled: true, now: now.addingTimeInterval(4000))
        try wait(monitor)
        monitor.refresh(enabled: true, now: now.addingTimeInterval(4000 + 3599))
        try expect(!monitor.isRefreshing, "huge Retry-After still waits")
        monitor.refresh(enabled: true, now: now.addingTimeInterval(4000 + 3600))
        try wait(monitor)
        try expect(!monitor.lastFetchFailed, "Retry-After capped at one hour")
        MockFeed.replies = [.init(status: 429, body: Data(), headers: ["Retry-After": "nan"])]
        monitor.refresh(enabled: true, now: now.addingTimeInterval(8300))
        try wait(monitor)
        monitor.refresh(enabled: true, now: now.addingTimeInterval(8300 + 3599))
        try expect(!monitor.isRefreshing, "non-finite Retry-After falls back to one hour")
        monitor.refresh(enabled: true, now: now.addingTimeInterval(8300 + 3600))
        try wait(monitor)
        try expect(!monitor.lastFetchFailed && !monitor.isRateLimited, "non-finite Retry-After never stalls polling forever")

        monitor.refresh(enabled: true, now: now.addingTimeInterval(13000))
        monitor.refresh(enabled: false, now: now.addingTimeInterval(13000))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        try expect(!monitor.isRefreshing && !monitor.lastFetchFailed, "disabling cancels without a stale failure callback")
    }

    static func confirmedEvent() -> [String: Any] {
        ["id": "confirmed", "type": "direct_reset", "status": "confirmed",
         "presentation": ["status": "confirmed", "audienceZh": "所有用户"],
         "confirmedAt": "2026-10-15T14:00:00+08:00"]
    }

    static func wait(_ monitor: ResetMonitor) throws {
        let deadline = Date().addingTimeInterval(5)
        while monitor.isRefreshing && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        try expect(!monitor.isRefreshing, "network callback timed out")
    }
}
