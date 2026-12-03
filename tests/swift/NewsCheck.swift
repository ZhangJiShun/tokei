import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw NSError(domain: message, code: 1) }
}

/// 拦下所有请求（包括不允许的去处），这个检查从不真的联网。
private final class NewsFixture: URLProtocol {
    private static let lock = NSLock()
    private static var routes: [String: (NewsFixture) -> Void] = [:]
    private static var recorded: [URLRequest] = []

    static func reset(_ routes: [String: (NewsFixture) -> Void]) {
        lock.lock(); defer { lock.unlock() }
        self.routes = routes
        recorded = []
    }

    static var requests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        Self.recorded.append(request)
        let url = request.url!
        let key = url.path + (url.query.map { "?" + $0 } ?? "")
        let handler = Self.routes[key]
        Self.lock.unlock()
        if let handler { handler(self) } else { respond(404, Data("{}".utf8)) }
    }
    override func stopLoading() {}

    func respond(_ status: Int, _ body: Data, headers: [String: String] = [:], type: String = "application/json") {
        var all = ["Content-Type": type]
        headers.forEach { all[$0] = $1 }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
                            httpVersion: nil, headerFields: all)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    func redirect(to url: URL) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil,
                                       headerFields: ["Location": url.absoluteString])!
        client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: url), redirectResponse: response)
    }
}

private func json(_ s: String) -> Data { Data(s.utf8) }

private let storyID = "03c0909d-80e6-4593-803c-f10a5af664bd"

private func hotJSON(_ ids: [String], latestAt: String = "2026-11-30T23:55:19.000Z") -> Data {
    let items = ids.enumerated().map { i, id in
        """
        {"rank":\(i + 1),"id":"\(id)","storyPublicId":\(i == 0 ? "\"\(storyID)\"" : "null"),"title":"标题\(i + 1)",
         "source":{"name":"X：indigo (@indigox)"},
         "links":{"aihot":"https://aihot.news/items/\(id)","original":"https://example.com/\(id)","story":\(i == 0 ? "\"https://aihot.news/story/\(storyID)\"" : "null")},
         "sourceCount":\(8 - i),"signalCount":3,"participantCount":\(45 - i * 5),
         "sourceNames":["X：indigo (@indigox)","Ars Technica：AI（RSS）","TechCrunch：AI（RSS）","IT之家·人工智能","X：indigo (@indigox)"],
         "latestAt":"\(latestAt)"}
        """
    }
    return json("{\"schemaVersion\":1,\"count\":\(ids.count),\"items\":[\(items.joined(separator: ","))]}")
}

private let dailiesJSON = json("""
{"schemaVersion":1,"count":3,"items":[{"date":"2026-12-01","leadTitle":"a"},{"date":"2026-11-30","leadTitle":"b"},{"date":"../etc","leadTitle":"bad"}]}
""")

private let dailyJSON = json("""
{"schemaVersion":1,"report":{"date":"2026-12-01","generatedAt":"2026-12-01T00:00:34.759Z",
 "links":{"aihot":"https://aihot.news/daily/2026-12-01"},
 "lead":{"title":"模型一","leadParagraph":"摘要"},
 "sections":[{"label":"模型发布/更新","items":[
   {"id":"m1","title":"模型一","summary":"摘要","source":{"id":"s","name":"字节 Seed 研究动态"},"links":{"aihot":"https://aihot.news/items/m1","original":"javascript:alert(1)"}},
   {"id":"m2","title":"模型二","source":{"name":"Mistral AI"},"links":{"aihot":"https://aihot.news/items/m2"}}]},
  {"label":"论文研究","items":[{"id":"p1","title":"论文一","links":{"aihot":"https://aihot.news/items/p1"}}]},
  {"label":"新的版块","items":[{"id":"o1","title":"其他一","links":{}}]}],
 "flashes":[{"id":"f1","title":"快讯一","source":{"name":"Recraft"},"links":{"aihot":"https://aihot.news/items/f1","original":"https://example.com/flash1"},"publishedAt":"2026-11-30T16:17:58.000Z"}],
 "highlights":[{"id":"m2","title":"模型二","links":{"aihot":"https://aihot.news/items/m2"}}]}}
""")

private let singleLeadDailyJSON = json("""
{"schemaVersion":1,"report":{"date":"2026-11-29",
 "links":{"aihot":"https://aihot.news/daily/2026-11-29"},
 "lead":{"title":"唯一头条","leadParagraph":"唯一一段正文。"},
 "sections":[{"label":"论文研究","items":[{"id":"s1","title":"唯一头条","summary":"唯一一段正文。","source":{"name":"公众号"},"links":{"aihot":"https://aihot.news/items/s1","original":"https://example.com/s1"}}]}],
 "flashes":[],"highlights":[]}}
""")

private let quietJSON = json("""
{"schemaVersion":1,"report":{"date":"2026-11-30","lead":{"title":"今日安静，无大事发生","leadParagraph":"没有新的 AI 大事。"},"sections":[],"flashes":[],"highlights":[]}}
""")

private let storyJSON = json("""
{"schemaVersion":1,"story":{"publicId":"\(storyID)","digest":"第一段。\\n\\n第二段。\\n\\n  ","reports":[]}}
""")

@main
struct NewsCheck {
    static func wait(_ condition: () -> Bool, _ message: String) throws {
        let deadline = Date().addingTimeInterval(4)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        try expect(condition(), "timed out: \(message)")
    }

    static func main() throws {
        try checkParsing()
        try checkStore()
        print("news checks passed")
    }

    static func checkParsing() throws {
        try expect(NewsText.shortSource("X：indigo (@indigox)") == "indigo", "X 账号去前后缀")
        try expect(NewsText.shortSource("Ars Technica：AI（RSS）") == "Ars Technica", "媒体去栏目和（RSS）")
        try expect(NewsText.shortSource("IT之家·人工智能") == "IT之家·人工智能", "没有冒号的原样")
        try expect(NewsText.shortSource("Dario Amodei：Blog（网页）") == "Dario Amodei", "个人博客取名字")

        // 正文「导读段 + 分条」：只在句号/问号/感叹号断句，不在分号处强拆，右引号归前一句，段落之间断开，不改字。
        let outline = NewsText.outline(["甲宣布更名。速度提升 3–10 倍；内存更低。", "这些功能标注为“即将推出”。未说明时间"])
        try expect(outline.lead == "甲宣布更名。", "第一句当导读：\(outline.lead)")
        try expect(outline.points == ["速度提升 3–10 倍；内存更低。", "这些功能标注为“即将推出”。", "未说明时间"], "其余分条不按分号腰斩：\(outline.points)")
        try expect(NewsText.outline([]).lead.isEmpty && NewsText.outline(["  "]).points.isEmpty, "空正文不出条目")
        let text = "提升 3–10 倍，约 6 周，从 12 月 7 日起，每 1,000,000 tokens 输入 $1.00、融资 $1,000,000、$10B估值、70B模型、128K上下文、内存 1.55 GiB，B2B、H100B、GPT 5.5 与 Step 5 照常"
        let lit = NewsText.numberRanges(in: text).map { String(text[$0]) }
        try expect(lit == ["3–10 倍", "6 周", "12 月 7 日", "1,000,000 tokens", "$1.00", "$1,000,000", "$10B", "70B", "128K", "1.55 GiB"],
                   "多段千分位、汉字紧贴单位与金额高亮，拒绝 B2B/H100B/版本号误亮：\(lit)")

        // URL 安全白名单：AIHOT 链接只放行 https://aihot.news:443，所有链接拒 userinfo。
        let badLinks = NewsLinks(aihot: "https://evil.example/items/1",
                                 original: "https://user:pass@example.com/a",
                                 story: "http://aihot.news/story/1")
        try expect(badLinks.aihotURL == nil && badLinks.storyURL == nil && badLinks.originalURL == nil,
                   "非 aihot.news / 明文 http / 含 userinfo 链接均被拒")
        let spoofAIHot = NewsLinks(aihot: "https://aihot.news@evil.example/x", original: "https://example.com/ok", story: nil)
        try expect(spoofAIHot.aihotURL == nil && spoofAIHot.originalURL?.host == "example.com", "userinfo 域名欺骗被拒")

        let hot = try NewsDecoding.hot(hotJSON(["a", "b", "c"]))
        try expect(hot.map(\.rank) == [1, 2, 3] && hot[0].participantCount == 45, "热点榜按名次")
        try expect(hot[0].links.preferredAIHotURL?.path == "/story/\(storyID)", "热点优先跳事件聚合页")
        try expect(hot[1].links.preferredAIHotURL?.path == "/items/b", "无 story 链接时退回单条报道页")
        try expect(hot[0].sourceSummary() == "indigo、Ars Technica、TechCrunch 等 8 个来源", "来源去重并写总数：\(hot[0].sourceSummary())")
        try expect(hot[0].latestAt != nil, "带毫秒的时间能解析")
        try expect((try? NewsDecoding.hot(json("{\"items\":[]}"))) == nil, "空榜不接受（沿用上一份）")

        let daily = try NewsDecoding.daily(dailyJSON)
        try expect(daily.entries.map(\.category) == [.models, .models, .papers, .other, .flash], "版块顺序、未知版块归其他、快讯最后")
        try expect(daily.categoryCounts.map(\.count) == [2, 1, 1, 1], "分类计数")
        try expect(daily.entries[0].item.links.originalURL == nil, "javascript: 链接不放行")
        try expect(daily.entries[0].item.links.aihotURL?.host == "aihot.news", "https 链接放行")
        try expect(daily.entries[0].item.sourceName == "字节 Seed 研究动态", "日报来源名")
        try expect(daily.matchedLeadEntry?.item.id == "m1", "头条匹配到当日对应条目")
        try expect(daily.highlightIDs == ["m2"], "编辑精选 highlights 识别")
        try expect(!daily.isSingleLeadOnly, "多条日报非单头条日")
        try expect(daily.entries[0].item.hasSummary && !daily.entries[4].item.hasSummary, "快讯无摘要识别")
        try expect(daily.entries[4].item.directURL?.absoluteString == "https://example.com/flash1", "快讯直达优先原文")
        // 头条链接逐字段回退：匹配条目缺 aihot 链接时回退到整期日报 links.aihot。
        var partialLead = daily
        partialLead.sections[0].items[0].links = NewsLinks(aihot: nil, original: "https://example.com/lead-orig", story: nil)
        try expect(partialLead.resolvedLeadLinks?.originalURL?.absoluteString == "https://example.com/lead-orig" &&
                   partialLead.resolvedLeadLinks?.aihotURL?.path == "/daily/2026-12-01",
                   "头条缺失 aihot 链接时逐字段回退到整期日报链接")
        let singleLead = try NewsDecoding.daily(singleLeadDailyJSON)
        try expect(singleLead.isSingleLeadOnly && singleLead.matchedLeadEntry?.category == .papers, "全天仅 1 条且与头条重复")
        let quiet = try NewsDecoding.daily(quietJSON)
        try expect(quiet.entries.isEmpty, "安静的一天没有条目")
        let story = try NewsDecoding.story(storyJSON)
        try expect(story.paragraphs == ["第一段。", "第二段。"], "摘要按空行分段、去空段")

        try expect(NewsStore.isSafePathSegment(storyID), "UUID 合法")
        for bad in ["", "../x", "a/b", "a?b", "a%2F", "é", String(repeating: "a", count: 65)] {
            try expect(!NewsStore.isSafePathSegment(bad), "不安全的路径段被拒：\(bad)")
        }
        try expect(NewsStore.isSafeDate("2026-12-01") && !NewsStore.isSafeDate("../etc") && !NewsStore.isSafeDate("2026-12-1"), "日期白名单")
        try expect(!NewsStore.isSafeDate("٢٠٢٦-١٢-٠١") && !NewsStore.isSafeDate("２０２６-１２-０１"), "非 ASCII 数字的日期不放行（macOS 13 拼 URL 会得到 nil）")

        // 北京时间：2026-12-01 23:30Z = 12-02 07:30（日报未发）；12-02 00:30Z = 08:30（已发）
        let early = ISO8601DateFormatter().date(from: "2026-12-01T23:30:00Z")!
        let late = ISO8601DateFormatter().date(from: "2026-12-02T00:30:00Z")!
        try expect(NewsText.shanghaiDate(early) == "2026-12-02" && NewsText.beforeDailyPublish(early), "08:00 前")
        try expect(!NewsText.beforeDailyPublish(late), "08:00 后")
        try expect(NewsText.relativeDay("2026-12-01", now: early) == "昨天", "相对日期")
        try expect(NewsText.dayParts("2026-12-01")?.weekday == "周二", "周几")
        let clockStr = NewsText.clock(late)
        try expect(clockStr.count == 5 && clockStr.dropFirst(2).first == ":", "HH:mm 时钟格式")
    }

    static func checkStore() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NewsFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("news.json")
        let suite = "news-check-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var hotStatus = 200
        var hotIDs = ["a", "b", "c"]
        NewsFixture.reset([
            "/api/v1/hot-topics": { p in
                if hotStatus == 304 { p.respond(304, Data()) }
                else if hotStatus == 429 { p.respond(429, json("{}"), headers: ["Retry-After": "nan"]) }
                else { p.respond(200, hotJSON(hotIDs), headers: ["ETag": "W/\"hot-1\""]) }
            },
            "/api/v1/dailies?limit=30": { p in p.respond(200, dailiesJSON) },
            "/api/v1/dailies/2026-12-01": { p in p.respond(200, dailyJSON) },
            "/api/v1/dailies/2026-11-30": { p in p.respond(200, quietJSON) },
            "/api/v1/stories/\(storyID)": { p in p.respond(200, storyJSON) },
        ])

        // 关着开关：一个请求都不发。
        defaults.set(false, forKey: "aihotNewsEnabled")
        let store = NewsStore(session: session, cacheURL: cache, defaults: defaults)
        let noon = ISO8601DateFormatter().date(from: "2026-12-01T04:00:00Z")!   // 北京 12:00
        store.refreshVisible(now: noon)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        try expect(NewsFixture.requests.isEmpty, "关掉资讯后不联网")

        defaults.set(true, forKey: "aihotNewsEnabled")
        NewsFixture.reset(["/api/v1/hot-topics": { _ in }, "/api/v1/dailies?limit=30": { _ in }])
        store.beginViewing()
        store.refreshVisible(now: noon)
        try expect(store.isLoading, "打开资讯时开始请求")
        store.endViewing()
        try expect(!store.isLoading, "离开资讯时取消请求")
        NewsFixture.reset([
            "/api/v1/hot-topics": { p in
                if hotStatus == 304 { p.respond(304, Data()) }
                else if hotStatus == 429 { p.respond(429, json("{}"), headers: ["Retry-After": "nan"]) }
                else { p.respond(200, hotJSON(hotIDs), headers: ["ETag": "W/\"hot-1\""]) }
            },
            "/api/v1/dailies?limit=30": { p in p.respond(200, dailiesJSON) },
            "/api/v1/dailies/2026-12-01": { p in p.respond(200, dailyJSON) },
            "/api/v1/dailies/2026-11-30": { p in p.respond(200, quietJSON) },
            "/api/v1/stories/\(storyID)": { p in p.respond(200, storyJSON) },
        ])
        store.beginViewing()
        store.refreshVisible(now: noon)
        try wait({ store.dailies["2026-12-01"] != nil && store.digests[storyID] != nil && !store.isLoading }, "首轮拉取")
        let paths = Set(NewsFixture.requests.map { $0.url!.path })
        try expect(paths == ["/api/v1/hot-topics", "/api/v1/dailies", "/api/v1/dailies/2026-12-01", "/api/v1/stories/\(storyID)"],
                   "首轮只拉热点、日报目录、最新一期、第 1 名摘要：\(paths)")
        for request in NewsFixture.requests {
            try expect(request.url?.host == "aihot.news" && request.url?.scheme == "https", "只连 https://aihot.news")
            try expect(request.value(forHTTPHeaderField: "Cookie") == nil && request.value(forHTTPHeaderField: "Authorization") == nil,
                       "匿名请求")
        }
        try expect(store.dates == ["2026-12-01", "2026-11-30"], "日报目录过滤掉不安全的日期")
        try expect(store.hot.count == 3 && store.digests[storyID] == ["第一段。", "第二段。"], "热点和摘要")

        // 节流：马上再来一次不发请求。
        let before = NewsFixture.requests.count
        store.refreshVisible(now: noon.addingTimeInterval(60))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        try expect(NewsFixture.requests.count == before, "10 分钟内不重复拉")

        // 10 分钟后：带 If-None-Match，304 保留原数据。
        hotStatus = 304
        store.refreshVisible(now: noon.addingTimeInterval(601))
        try wait({ !store.isLoading && NewsFixture.requests.count > before }, "304 轮询")
        let conditional = NewsFixture.requests.last { $0.url?.path == "/api/v1/hot-topics" }
        try expect(conditional?.value(forHTTPHeaderField: "If-None-Match") == "W/\"hot-1\"", "带上次的 ETag")
        try expect(store.hot.count == 3 && !store.hotFailed, "304 保留原榜单")

        // 「新」：第一次看不标；记下看过后，新进榜的标出来。
        store.beginViewing()
        try expect(store.newIDs.isEmpty, "第一次打开不把整榜标新")
        store.endViewing()
        hotStatus = 200
        hotIDs = ["a", "d", "c"]
        store.beginViewing()
        store.refreshHot(force: true, now: noon.addingTimeInterval(700))
        try wait({ !store.isLoading && store.hot.map(\.id) == ["a", "d", "c"] }, "榜单更新")
        try expect(store.newIDs == ["d"], "只标新进榜的：\(store.newIDs)")
        store.endViewing()

        // 只在要看时拉某一期；安静的一天也能存。
        store.loadDaily("2026-11-30")
        try wait({ store.dailies["2026-11-30"] != nil }, "按需拉前一期")
        store.loadDaily("../etc")
        store.loadDigest("../../admin")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        try expect(!NewsFixture.requests.contains { $0.url!.path.contains("..") || $0.url!.path.contains("admin") }, "不安全的 id 不发请求")

        // 往回翻到比缓存的 14 期都早的日期：刚拉到的那期不能马上被裁掉。
        var routes: [String: (NewsFixture) -> Void] = [:]
        let many = (1...16).map { String(format: "2026-11-%02d", $0) } + ["2026-10-01"]
        for date in many { routes["/api/v1/dailies/\(date)"] = { p in p.respond(200, dailyJSON) } }
        NewsFixture.reset(routes)
        for date in many.dropLast() {
            store.loadDaily(date)
            try wait({ store.dailies[date] != nil }, "拉 \(date)")
        }
        store.loadDaily("2026-10-01")
        try wait({ !store.isLoading(daily: "2026-10-01") }, "拉很早的一期")
        try expect(store.dailies["2026-10-01"] != nil, "刚拉到的旧日报留着")
        try expect(store.dailies.count <= NewsStore.dailyKeep, "其余仍只留 14 期")

        // 摘要：断网没拿到 → 标「暂时拿不到」，冷却后自动补拉；404 → 记成没有摘要，不再拉。
        let flaky = "aaaaaaaa-1111-2222-3333-444444444444"
        let missing = "bbbbbbbb-1111-2222-3333-444444444444"
        var flakyStatus = 503
        NewsFixture.reset([
            "/api/v1/stories/\(flaky)": { p in
                if flakyStatus == 200 { p.respond(200, storyJSON) } else { p.respond(flakyStatus, json("{}")) }
            },
            "/api/v1/stories/\(missing)": { p in p.respond(404, json("{}")) },
        ])
        store.loadDigest(flaky, now: noon)
        store.loadDigest(missing, now: noon)
        try wait({ !store.isLoading(story: flaky) && !store.isLoading(story: missing) }, "摘要失败")
        try expect(store.failedDigests.contains(flaky) && store.digests[flaky] == nil, "5xx 记成暂时拿不到")
        try expect(store.digests[missing] == [], "404 记成没有摘要")
        flakyStatus = 200
        store.loadDigest(flaky, now: noon.addingTimeInterval(30))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        try expect(store.digests[flaky] == nil, "冷却期内不重拉")
        store.refreshVisible(now: Date().addingTimeInterval(NewsStore.digestRetryInterval + 1))
        try wait({ store.digests[flaky] != nil }, "冷却后自动补拉")
        try expect(!store.failedDigests.contains(flaky), "补拉成功后清掉失败标记")
        let missingCalls = NewsFixture.requests.filter { $0.url!.path.hasSuffix(missing) }.count
        try expect(missingCalls == 1, "没有摘要的不再重拉")

        // 缓存：新实例直接读出上次的内容。
        let reloaded = NewsStore(session: session, cacheURL: cache, defaults: defaults)
        try expect(reloaded.hot.map(\.id) == ["a", "d", "c"] && reloaded.dailies["2026-11-30"] != nil &&
                   reloaded.digests[storyID] != nil && reloaded.dates.first == "2026-12-01", "缓存可读回")

        // 429：整个资讯页停下（Retry-After 写坏了按 1 小时），期间连「重试」也不发。
        NewsFixture.reset([
            "/api/v1/hot-topics": { p in p.respond(429, json("{}"), headers: ["Retry-After": "nan"]) },
        ])
        store.refreshHot(force: true, now: noon.addingTimeInterval(800))
        try wait({ !store.isLoading && store.isRateLimited }, "429 限流")
        let limited = NewsFixture.requests.count
        store.retryHot()
        store.loadDigest("11111111-2222-3333-4444-555555555555")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        try expect(NewsFixture.requests.count == limited, "限流期间不再请求")
        try expect(store.rateLimitedUntil!.timeIntervalSinceNow > 3000, "坏的 Retry-After 按 1 小时")

        // 566/567（每小时 150 次超限封禁 1 小时）和带 Retry-After 的 503 也进入限流退避。
        let limit566 = NewsStore(session: session, cacheURL: root.appendingPathComponent("s566.json"), defaults: defaults)
        NewsFixture.reset(["/api/v1/hot-topics": { p in p.respond(566, json("{}")) }])
        limit566.refreshHot(force: true, now: noon)
        try wait({ !limit566.isLoading && limit566.isRateLimited }, "566 触发限流")
        try expect(limit566.rateLimitedUntil!.timeIntervalSinceNow > 3000, "566 按 1 小时退避")

        let limit503 = NewsStore(session: session, cacheURL: root.appendingPathComponent("s503.json"), defaults: defaults)
        NewsFixture.reset(["/api/v1/hot-topics": { p in p.respond(503, json("{}"), headers: ["Retry-After": "180"]) }])
        limit503.refreshHot(force: true, now: noon)
        try wait({ !limit503.isLoading && limit503.isRateLimited }, "带 Retry-After 的 503 触发限流")
        try expect(limit503.rateLimitedUntil!.timeIntervalSinceNow > 120 && limit503.rateLimitedUntil!.timeIntervalSinceNow <= 200, "503 遵守 Retry-After")

        // 手动刷新遵守 60s 最小间隔，且热点出现新进展（latestAt 推进 ≥ 30 分钟）时自动保鲜旧摘要。
        let fresh = NewsStore(session: session, cacheURL: root.appendingPathComponent("fresh.json"), defaults: defaults)
        var storyVersion = 1
        var latestISO = "2026-12-01T04:00:00.000Z"
        NewsFixture.reset([
            "/api/v1/hot-topics": { p in p.respond(200, hotJSON(["a", "b"], latestAt: latestISO), headers: ["ETag": "W/\"f-\(storyVersion)\""]) },
            "/api/v1/dailies?limit=30": { p in p.respond(200, dailiesJSON) },
            "/api/v1/dailies/2026-12-01": { p in p.respond(200, dailyJSON) },
            "/api/v1/stories/\(storyID)": { p in
                p.respond(200, json("{\"schemaVersion\":1,\"story\":{\"publicId\":\"\(storyID)\",\"digest\":\"第\(storyVersion)版摘要。\",\"reports\":[]}}"))
            },
        ])
        fresh.refreshVisible(now: noon)
        try wait({ fresh.digests[storyID] == ["第1版摘要。"] && !fresh.isLoading }, "首轮拉回第 1 版摘要")
        let countAfterFirst = NewsFixture.requests.count
        fresh.refreshManual(now: noon.addingTimeInterval(20))
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        try expect(NewsFixture.requests.count == countAfterFirst, "60 秒内手动刷新不发重复请求")
        storyVersion = 2
        latestISO = "2026-12-01T04:45:00.000Z" // 比 noon(04:00Z) 推进 45 分钟（≥ 30 分钟），即便本机时钟落后于 latestAt 也只刷新一次不死循环
        let beforeRefreshStories = NewsFixture.requests.filter { $0.url!.path.hasSuffix(storyID) }.count
        fresh.refreshManual(now: noon.addingTimeInterval(70))
        try wait({ fresh.digests[storyID] == ["第2版摘要。"] && !fresh.isLoading }, "热点新进展触发摘要保鲜刷新")
        let afterRefreshStories = NewsFixture.requests.filter { $0.url!.path.hasSuffix(storyID) }.count
        try expect(afterRefreshStories == beforeRefreshStories + 1, "保鲜刷新只拉一次不循环：\(afterRefreshStories - beforeRefreshStories)")

        // 旧版缓存（缺 digestFetchedAt / links.story / highlights）能无损解码，且重新打开后会自动补齐缺失的新字段：
        // - 热点缺 links.story：init 清掉旧 ETag，避免 304 永远沿用缺 story 的旧缓存；
        // - 有条目的日报缺 highlights：loadDaily / refreshVisible 静默重拉补齐「精选」标签，补完后不再重复拉。
        let legacyCacheURL = root.appendingPathComponent("legacy.json")
        let legacyJSON = json("""
        {"hot":[{"rank":1,"id":"a","storyPublicId":"\(storyID)","title":"旧缓存标题","links":{"aihot":"https://aihot.news/items/a"},"sourceCount":3,"participantCount":12,"latestAt":"2026-12-01T04:00:00.000Z"}],
         "hotFetchedAt":"2026-12-01T04:00:00.000Z","hotETag":"W/\\"old-hot\\"","digests":{"\(storyID)":["旧摘要。"]},"dates":["2026-12-01"],
         "dailies":{"2026-12-01":{"date":"2026-12-01","sections":[{"label":"模型发布/更新","items":[{"id":"m2","title":"模型二","links":{"aihot":"https://aihot.news/items/m2"}}]}]}}}
        """)
        try legacyJSON.write(to: legacyCacheURL)
        let legacyStore = NewsStore(session: session, cacheURL: legacyCacheURL, defaults: defaults)
        try expect(legacyStore.hot.count == 1 && legacyStore.digests[storyID] == ["旧摘要。"] && legacyStore.dailies["2026-12-01"] != nil,
                   "旧版缓存格式向后兼容")
        NewsFixture.reset([
            "/api/v1/hot-topics": { p in p.respond(200, hotJSON(["a"]), headers: ["ETag": "W/\"new-hot\""]) },
            "/api/v1/dailies/2026-12-01": { p in p.respond(200, dailyJSON) },
        ])
        legacyStore.refreshVisible(now: noon)
        try wait({ legacyStore.dailies["2026-12-01"]?.highlightIDs == ["m2"] && legacyStore.hot.first?.links.storyURL != nil && !legacyStore.isLoading },
                 "旧缓存缺 highlights 和 story 时自动静默补拉")
        let hotReq = NewsFixture.requests.first { $0.url?.path == "/api/v1/hot-topics" }
        try expect(hotReq?.value(forHTTPHeaderField: "If-None-Match") == nil, "旧缓存热点缺 story 时不带旧 ETag，确保补全 story 链接")
        let dailyCallsAfterUpgrade = NewsFixture.requests.filter { $0.url?.path == "/api/v1/dailies/2026-12-01" }.count
        legacyStore.loadDaily("2026-12-01", now: noon.addingTimeInterval(60))
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        let dailyCallsLater = NewsFixture.requests.filter { $0.url?.path == "/api/v1/dailies/2026-12-01" }.count
        try expect(dailyCallsLater == dailyCallsAfterUpgrade, "补拉出 highlights 后不再重复拉同一期日报")

        // 跳到别的主机：拒绝。
        let other = NewsStore(session: session, cacheURL: root.appendingPathComponent("other.json"), defaults: defaults)
        NewsFixture.reset([
            "/api/v1/hot-topics": { p in p.redirect(to: URL(string: "https://evil.example/api/v1/hot-topics")!) },
        ])
        other.refreshHot(force: true)
        try wait({ !other.isLoading }, "跳转被拒")
        try expect(other.hot.isEmpty && other.hotFailed, "跳去别的主机算失败")
        try expect(!NewsFixture.requests.contains { $0.url?.host == "evil.example" }, "没有向别的主机发请求")

        // 不是 JSON：拒绝，保留上一份。
        NewsFixture.reset([
            "/api/v1/hot-topics": { p in p.respond(200, json("<html>"), type: "text/html") },
        ])
        let kept = store.hot
        let plain = NewsStore(session: session, cacheURL: cache, defaults: defaults)
        plain.refreshHot(force: true)
        try wait({ !plain.isLoading }, "非 JSON")
        try expect(plain.hotFailed && plain.hot.map(\.id) == kept.map(\.id), "非 JSON 不覆盖缓存")
    }
}
