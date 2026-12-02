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
        try checkTiming()
        try checkLocalEvidence()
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

        // 阶段（状态设计 v5）：离开始 ≥ 3 小时是「新预告」，< 3 小时是「临近」，时段内是「进行中」。
        guard case .imminent(_, let start)? = pending.highlight(at: now) else { throw NSError(domain: "imminent within 3h", code: 1) }
        try expect(start == now.addingTimeInterval(3600), "imminent uses window start")
        try expect(pending.highlight(at: now)!.shortLabel(at: now) == "1h后重置", "hour label")
        try expect(pending.highlight(at: now.addingTimeInterval(1500))!.shortLabel(at: now.addingTimeInterval(1500)) == "35m后重置",
                   "minutes round up")
        let early = now.addingTimeInterval(-3 * 3600)   // 离开始正好 4 小时
        guard case .announced(_, _)? = pending.highlight(at: early) else { throw NSError(domain: "far announcement", code: 1) }
        try expect(pending.highlight(at: early)!.shortLabel(at: early) == "有新预告", "far label")
        try expect(!pending.highlight(at: early)!.showsBadge, "far announcement never puts a badge on the tool row")
        try expect(pending.highlight(at: early)!.showsCapsule(seen: false) && !pending.highlight(at: early)!.showsCapsule(seen: true),
                   "new announcement shows once, gone after seen")
        let edge = now.addingTimeInterval(-2 * 3600)    // 离开始正好 3 小时：还不算临近
        guard case .announced? = pending.highlight(at: edge) else { throw NSError(domain: "3h boundary", code: 1) }
        guard case .imminent? = pending.highlight(at: edge.addingTimeInterval(1)) else { throw NSError(domain: "just under 3h", code: 1) }
        let soonH = pending.highlight(at: now)!
        try expect(soonH.showsBadge && soonH.showsCapsule(seen: true) && soonH.seenKey == nil, "imminent always shows, cannot be dismissed")
        guard case .active? = pending.highlight(at: now.addingTimeInterval(3700)) else { throw NSError(domain: "active in window", code: 1) }
        try expect(pending.highlight(at: now.addingTimeInterval(3700))!.shortLabel(at: now) == "重置中", "active label")
        try expect(ResetFeed.Highlight.compact(2 * 3600 - 60) == "2h", "1h59m rounds to 2h, matching the 2h00m card")
        try expect(ResetFeed.Highlight.compact(3 * 86400) == "3天" && ResetFeed.Highlight.compact(47 * 3600) == "47h", "long countdowns")

        let landedOnly = try ResetFeed.decode(feed([confirmedEvent()]))
        try expect(landedOnly.current == nil, "no next reset invented from last event")
        guard case .landed(_, let at, _)? = landedOnly.highlight(at: now) else { throw NSError(domain: "landed highlight", code: 1) }
        try expect(at == ISO8601DateFormatter().date(from: "2026-10-15T06:00:00Z"), "landed at confirmation time")
        let landedH = landedOnly.highlight(at: now)!
        try expect(landedH.shortLabel(at: now) == "已重置" && landedH.showsBadge, "landed label and badge")
        try expect(landedH.showsCapsule(seen: false) && !landedH.showsCapsule(seen: true), "landed capsule gone after seen")
        try expect(landedOnly.highlight(at: now.addingTimeInterval(3 * 3600 - 1)) != nil, "landed lasts just under 3h")
        try expect(landedOnly.highlight(at: now.addingTimeInterval(3 * 3600)) == nil, "landed highlight expires after 3h")
        try expect(try ResetFeed.decode(feed([])).highlight(at: now) == nil, "empty history has nothing to show")

        // 多家同时有事谁上标题栏：进行中 > 临近（越近越先）> 刚重置 > 新预告。
        let ranks = [ResetFeed.Highlight.announced(item, now.addingTimeInterval(9 * 3600)), .landed(item, now, local: nil),
                     .imminent(item, now.addingTimeInterval(7200)), .imminent(item, now.addingTimeInterval(60)), .active(item)]
            .sorted { $0.rank < $1.rank }.map { $0.shortLabel(at: now) }
        try expect(ranks == ["重置中", "1m后重置", "2h后重置", "已重置", "有新预告"], "priority order: \(ranks)")
        try expect(ResetFeed.Highlight.announced(item, nil).rank > ResetFeed.Highlight.announced(item, now).rank, "time TBD sorts last")

        var credit = event
        credit["type"] = "reset_credit"
        let creditFeed = try ResetFeed.decode(feed([credit]))
        try expect(creditFeed.highlight(at: now)!.shortLabel(at: now) == "1h后发卡", "reset cards say 发卡")
        try checkSeen(pendingData: try feed([event]), landedData: try feed([confirmedEvent()]))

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
        try expect(noTime.highlight(at: now)!.shortLabel(at: now) == "有发卡预告", "announced without time")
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

    // MARK: v6（2026-12-02）：准点 / 截止两类、先报已重置、「重置中」封顶 6 小时

    static func checkTiming() throws {
        let now = Self.now   // 北京 14:00
        // 截止型：同帖「明天再重置一次、当天结束前完成」，AIHOT 给 16:00 – 明天 16:00、precision=deadline。
        let deadline: [String: Any] = [
            "id": "tomorrow", "type": "direct_reset", "status": "announced",
            "presentation": ["status": "announced"],
            "schedule": ["from": "2026-10-15T16:00:00+08:00", "through": "2026-10-16T16:00:00+08:00",
                         "precision": "deadline"],
        ]
        var morning = confirmedEvent()
        morning["confirmedAt"] = "2026-10-15T12:44:00+08:00"   // 中午已确认重置
        let feed = try ResetFeed.decode(feed([deadline, morning]))
        let next = feed.current!
        try expect(next.timing == .deadline, "precision=deadline is a deadline-type event")
        let end = ISO8601DateFormatter().date(from: "2026-10-16T08:00:00Z")!
        try expect(next.phase(at: now) == .deadline(end), "deadline phase before the window opens")
        try expect(next.phase(at: now.addingTimeInterval(5 * 3600)) == .deadline(end), "still deadline inside the window, never 重置中")
        try expect(next.phase(at: end) == .overdue, "past the deadline it is unconfirmed")

        // 旧 bug：14:00 显示「1h后重置」。现在先报上午的已重置，下一条只是新预告。
        let hs = feed.highlights(at: now)
        try expect(hs.count == 2, "landed and next announcement both present: \(hs.count)")
        guard case .landed(let e, _, let local)? = hs.first else { throw NSError(domain: "landed first", code: 1) }
        try expect(e.id == "confirmed" && local == nil, "landed comes before the new announcement")
        guard case .announced(let a, _) = hs[1] else { throw NSError(domain: "deadline far is announced", code: 1) }
        try expect(a.id == "tomorrow" && hs[1].shortLabel(at: now) == "有新预告", "far deadline only says 有新预告")
        try expect(!hs[1].showsBadge, "far deadline never puts a badge on the tool row")
        // 截止型时段开了以后（16:30）：不倒计时，不算重置中，标题栏只剩看过即收的新预告。
        let afternoon = now.addingTimeInterval(2.5 * 3600)
        guard case .announced? = feed.highlight(at: afternoon) else { throw NSError(domain: "open deadline window stays quiet", code: 1) }
        // 离截止不到 3 小时：「16:00前重置」，看过即收。
        let close = end.addingTimeInterval(-2 * 3600 - 50 * 60)
        guard case .deadlineSoon(_, let due)? = feed.highlight(at: close) else { throw NSError(domain: "deadline soon", code: 1) }
        try expect(due == end, "deadline soon uses the deadline")
        let soon = feed.highlight(at: close)!
        try expect(soon.shortLabel(at: close) == "16:00前重置" && soon.badgeLabel(at: close) == "16:00前", "deadline labels")
        try expect(soon.showsBadge && soon.showsCapsule(seen: false) && !soon.showsCapsule(seen: true), "deadline soon dismissable")
        try expect(soon.seenKey == "deadline|tomorrow", "deadline seen key")
        try expect(feed.highlight(at: end.addingTimeInterval(60)) == nil, "past deadline never hangs as 重置中")
        try expect(feed.isOverdueCapped(next, at: end.addingTimeInterval(60)), "past deadline is capped")

        // 只有「不晚于」也是截止型；时段 > 2 小时没标 precision 也按截止型。
        var wide = deadline
        wide["schedule"] = ["from": "2026-10-15T15:00:00+08:00", "through": "2026-10-15T19:00:00+08:00"]
        try expect(try ResetFeed.decode(Self.feed([wide])).current!.timing == .deadline, "window over 2h is deadline type")
        wide["schedule"] = ["through": "2026-10-15T19:00:00+08:00"]
        try expect(try ResetFeed.decode(Self.feed([wide])).current!.timing == .deadline, "only a latest time is deadline type")
        wide["schedule"] = nil
        try expect(try ResetFeed.decode(Self.feed([wide])).current!.timing == nil, "no time is undetermined")

        // 准点型过了预计时间：重置中最多挂 6 小时，之后不再上标题栏。
        let point: [String: Any] = [
            "id": "point", "type": "direct_reset", "status": "announced",
            "presentation": ["status": "announced"],
            "estimate": ["from": "2026-10-15T08:00:00+08:00", "through": "2026-10-15T09:00:00+08:00"],
        ]
        let pf = try ResetFeed.decode(Self.feed([point]))
        let pointStart = ISO8601DateFormatter().date(from: "2026-10-15T00:00:00Z")!
        try expect(pf.current!.timing == .point, "1h window is point type")
        guard case .active? = pf.highlight(at: pointStart.addingTimeInterval(3600 + 5 * 3600)) else {
            throw NSError(domain: "overdue within 6h is still 重置中", code: 1)
        }
        try expect(pf.highlight(at: pointStart.addingTimeInterval(3600 + 6 * 3600)) == nil, "overdue capped after 6h")
        try expect(pf.isOverdueCapped(pf.current!, at: pointStart.addingTimeInterval(3600 + 6 * 3600)), "capped flag")
    }

    // MARK: 本机额度佐证：周额度在原定时间之前回满 = 提前重置

    static func checkLocalEvidence() throws {
        let suiteDir = FileManager.default.temporaryDirectory.appendingPathComponent("tokei-local-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: suiteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: suiteDir) }
        let defaults = UserDefaults(suiteName: suiteDir.appendingPathComponent("defaults").path)!
        let local = ResetLocalEvidence(defaults: defaults)
        let t = Int(Self.now.timeIntervalSince1970)   // 北京 14:00
        let day = 86400
        typealias R = ResetLocalEvidence.Reading
        try expect(!local.observe("codex", R(key: "codex", used: 62, reset: t + 3 * day, at: t - 600)), "first reading")
        try expect(!local.observe("codex", R(key: "codex", used: 63, reset: t + 3 * day + 30, at: t - 300)), "jitter is not a reset")
        try expect(local.observe("codex", R(key: "codex", used: 0, reset: t + 7 * day, at: t)), "early refill detected")
        try expect(local.detections("codex") == [Self.now], "detection time recorded")
        try expect(ResetLocalEvidence(defaults: defaults).detections("codex") == [Self.now], "detections persist")
        // 自然到期、空窗口漂移、换账号都不算。
        try expect(!ResetLocalEvidence.isEarlyReset(from: R(key: "c", used: 50, reset: t, at: t - 60),
                                                     to: R(key: "c", used: 0, reset: t + 7 * day, at: t + 60)), "natural reset")
        try expect(!ResetLocalEvidence.isEarlyReset(from: R(key: "c", used: 0, reset: t + day, at: t - 60),
                                                     to: R(key: "c", used: 0, reset: t + 7 * day, at: t)), "idle drift")
        try expect(!ResetLocalEvidence.isEarlyReset(from: R(key: "claude|a", used: 40, reset: t + day, at: t - 60),
                                                     to: R(key: "claude|b", used: 5, reset: t + 6 * day, at: t)), "account switch")

        // 准点型预告 15:00，本机 14:00 就发现回满（预计前后 6 小时内）：直接算已重置，来源写本机检测。
        let point: [String: Any] = [
            "id": "point", "type": "direct_reset", "status": "announced",
            "presentation": ["status": "announced"],
            "estimate": ["from": "2026-10-15T15:00:00+08:00", "through": "2026-10-15T16:00:00+08:00"],
        ]
        let pf = try ResetFeed.decode(Self.feed([point]))
        guard case .landed(let e, let at, let by)? = pf.highlight(at: Self.now, local: local.detections("codex")) else {
            throw NSError(domain: "local evidence lands the announcement", code: 1)
        }
        try expect(e.id == "point" && at == Self.now && by == Self.now, "landed by local detection")
        try expect(pf.highlight(at: Self.now, local: [Self.now.addingTimeInterval(-8 * 3600)])?.isLandedCase == false,
                   "refill outside the possible window does not count")
        // 已确认那条认领了这次回满，就不能再拿去证明下一条。
        var confirmed = confirmedEvent()
        confirmed["confirmedAt"] = "2026-10-15T13:58:00+08:00"
        let both = try ResetFeed.decode(feed([point, confirmed]))
        let hs = both.highlights(at: Self.now, local: [Self.now])
        try expect(hs.count == 2, "one landed + one imminent: \(hs.count)")
        try expect(hs.contains { if case .landed(let e, _, let l) = $0 { return e.id == "confirmed" && l == Self.now }; return false },
                   "confirmed event claims the refill")
        try expect(hs.contains { if case .imminent(let e, _) = $0 { return e.id == "point" }; return false },
                   "next announcement keeps counting down")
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

        // 566（每小时封 1 小时）和带 Retry-After 的 503 也进入限流退避；无头的 503 仅普通失败。
        MockFeed.replies = [.init(status: 566, body: Data())]
        monitor.refresh(enabled: true, now: now.addingTimeInterval(13000))
        try wait(monitor)
        try expect(monitor.lastFailure == .http(566) && monitor.isRateLimited, "566 marks rate limited")
        monitor.refresh(enabled: true, force: true, now: now.addingTimeInterval(13000 + 3599))
        try expect(!monitor.isRefreshing, "566 backs off one hour")
        monitor.refresh(enabled: true, now: now.addingTimeInterval(13000 + 3600))
        try wait(monitor)
        try expect(!monitor.lastFetchFailed, "resumes after 566 hour")

        MockFeed.replies = [.init(status: 503, body: Data(), headers: ["Retry-After": "180"])]
        monitor.refresh(enabled: true, now: now.addingTimeInterval(18000))
        try wait(monitor)
        try expect(monitor.lastFailure == .http(503) && monitor.isRateLimited, "503 with Retry-After marks rate limited")
        monitor.refresh(enabled: true, force: true, now: now.addingTimeInterval(18000 + 179))
        try expect(!monitor.isRefreshing, "503 with Retry-After respected")
        monitor.refresh(enabled: true, now: now.addingTimeInterval(18000 + 180))
        try wait(monitor)
        try expect(!monitor.lastFetchFailed, "resumes after 503 Retry-After")

        monitor.refresh(enabled: true, now: now.addingTimeInterval(20000))
        monitor.refresh(enabled: false, now: now.addingTimeInterval(20000))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        try expect(!monitor.isRefreshing && !monitor.lastFetchFailed, "disabling cancels without a stale failure callback")
    }

    // MARK: 看过即收：ResetBoard 记着看过的新预告 / 刚重置，看过的不再上标题栏，临近一直在

    static func checkSeen(pendingData: Data, landedData: Data) throws {
        let now = Self.now
        let suiteDir = FileManager.default.temporaryDirectory.appendingPathComponent("tokei-seen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: suiteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: suiteDir) }
        let defaults = UserDefaults(suiteName: suiteDir.appendingPathComponent("defaults").path)!
        func monitor(_ source: ResetSource, _ data: Data?) throws -> ResetMonitor {
            let m = ResetMonitor(source: source, cacheURL: suiteDir.appendingPathComponent("\(source.slug).json"))
            if let data { m.usePreview(try ResetFeed.decode(data), at: now) }
            return m
        }
        let codex = try monitor(.codex, pendingData), gemini = try monitor(.antigravity, landedData)
        let claude = try monitor(.claude, nil), grok = try monitor(.grokBot, nil)
        let board = ResetBoard(monitors: [codex, gemini, claude, grok], defaults: defaults)
        let all = ResetSource.allCases
        let early = now.addingTimeInterval(-3 * 3600)
        // 4 小时前：Codex 是新预告，Gemini 的重置还没发生 → 标题栏说 Codex 有新预告。
        try expect(board.top(among: all, at: early)?.source == .codex, "new announcement reaches the title bar")
        board.markSeen(all, at: early)
        try expect(board.top(among: all, at: early) == nil, "seen announcement leaves the title bar quiet")
        try expect(defaults.stringArray(forKey: ResetBoard.seenDefaultsKey) == ["codex|announced|example"], "seen persisted")
        let reloaded = ResetBoard(monitors: [codex, gemini, claude, grok], defaults: defaults)
        try expect(reloaded.top(among: all, at: early) == nil, "seen survives restart")
        // 到了 now：Codex 进入临近（不受看过影响），Gemini 刚重置（没看过）→ 临近排前面。
        try expect(reloaded.top(among: all, at: now)?.source == .codex, "imminent beats landed and ignores seen")
        try expect(reloaded.top(among: [.antigravity], at: now)?.source == .antigravity, "landed shows until seen")
        reloaded.markSeen([.antigravity], at: now)
        try expect(reloaded.top(among: [.antigravity], at: now) == nil, "landed gone after seen")
        try expect(reloaded.top(among: [.claude, .grokBot], at: now) == nil, "quiet sources never show")
        try expect(reloaded.top(among: [], at: now) == nil, "disabled sources never show")
        // 临近时看过，之后改期退回 ≥3h 的「新预告」也不再冒出来。
        let other = UserDefaults(suiteName: suiteDir.appendingPathComponent("defaults2").path)!
        let late = ResetBoard(monitors: [codex, gemini, claude, grok], defaults: other)
        late.markSeen([.codex], at: now)
        try expect(late.top(among: [.codex], at: now)?.source == .codex, "imminent still shows after seen")
        try expect(late.top(among: [.codex], at: early) == nil, "seen while imminent also covers a later 新预告")

        // 记录有上限：塞满旧记录后再记一条，只留最近 seenLimit 条，新的那条在。
        defaults.set((0..<(ResetBoard.seenLimit + 10)).map { "old|\($0)" }, forKey: ResetBoard.seenDefaultsKey)
        let full = ResetBoard(monitors: [codex, gemini, claude, grok], defaults: defaults)
        full.markSeen([.antigravity], at: now)
        let kept = defaults.stringArray(forKey: ResetBoard.seenDefaultsKey) ?? []
        try expect(kept.count == ResetBoard.seenLimit && kept.last == "antigravity|landed|confirmed", "seen list is bounded: \(kept.count)")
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

private extension ResetFeed.Highlight {
    var isLandedCase: Bool { if case .landed = self { return true } else { return false } }
}
