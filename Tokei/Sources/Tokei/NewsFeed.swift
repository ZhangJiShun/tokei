import Foundation

// 资讯页的数据：AIHOT 公开接口 /api/v1 的热点榜、事件详情和日报（字段见 https://aihot.news/openapi-v1.json）。
// 只解码界面用到的字段；可选字段缺了不算错，必需字段缺了整份丢弃、沿用上一份。

struct NewsLinks: Codable, Equatable {
    var aihot: String?
    var original: String?
    var story: String?

    /// 外部原文链接：只放行无 userinfo 的 http(s) 链接，防止 javascript: / file: 或 user@ 欺骗链接。
    static func safe(_ string: String?) -> URL? {
        guard let string, let url = URL(string: string),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }

    /// 界面标成「AIHOT ↗」的链接严格限定在 https://aihot.news:443（且无 userinfo），避免被异常响应或脏缓存导去外部域名。
    static func safeAIHot(_ string: String?) -> URL? {
        guard let string, let url = URL(string: string), AIHot.allowed(url) else { return nil }
        return url
    }

    var aihotURL: URL? { Self.safeAIHot(aihot) }
    var originalURL: URL? { Self.safe(original) }
    var storyURL: URL? { Self.safeAIHot(story) }
    /// 热点优先跳多来源事件汇总页（/story/{publicId}），没有时回退到单条报道页。
    var preferredAIHotURL: URL? { storyURL ?? aihotURL }
}

struct NewsSource: Codable, Equatable {
    var name: String
}

/// 热点榜一条：名次、标题、多少个来源和账号在讨论、最近一次有新报道的时间。
struct HotTopic: Codable, Equatable, Identifiable {
    var rank: Int
    var id: String
    var storyPublicId: String?
    var title: String
    var links: NewsLinks
    var sourceCount: Int
    var participantCount: Int
    var sourceNames: [String]?
    var latestAt: Date?

    /// 「indigo、Ars Technica、TechCrunch 等 8 个来源」：去掉「X：」「（RSS）」这类前后缀、去重。
    func sourceSummary(limit: Int = 3) -> String {
        var seen: [String] = []
        for name in sourceNames ?? [] {
            let short = NewsText.shortSource(name)
            if !short.isEmpty, !seen.contains(short) { seen.append(short) }
        }
        let head = seen.prefix(limit).joined(separator: "、")
        guard !head.isEmpty else { return L("%@ 个来源", sourceCount) }
        return sourceCount > min(limit, seen.count) ? L("%@ 等 %@ 个来源", head, sourceCount) : head
    }
}

struct HotTopicsResponse: Codable {
    var items: [HotTopic]
}

/// 事件详情只取 AI 摘要（`digest`，段落之间空一行）。
struct NewsStory: Codable {
    var publicId: String?
    var digest: String?

    var paragraphs: [String] {
        (digest ?? "").components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

struct NewsStoryResponse: Codable {
    var story: NewsStory?
}

struct DailyItem: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var summary: String?
    var source: NewsSource?
    var links: NewsLinks
    var publishedAt: Date?

    var sourceName: String { source.map { NewsText.shortSource($0.name) } ?? "" }
    var hasSummary: Bool { !(summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// 无摘要快讯直达链接：优先原文，没有时退回 AIHOT 页。
    var directURL: URL? { links.originalURL ?? links.aihotURL }
}

struct DailySection: Codable, Equatable {
    var label: String
    var items: [DailyItem]
}

struct DailyLead: Codable, Equatable {
    var title: String
    var leadParagraph: String?
}

/// 一期日报：北京时间每天 08:00 发布，覆盖前一天 08:00 到当天 08:00。
struct DailyReport: Codable, Equatable {
    var date: String
    var lead: DailyLead?
    var sections: [DailySection]
    var flashes: [DailyItem]?
    var highlights: [DailyItem]?
    var links: NewsLinks?

    /// 按版块顺序摊平，快讯放最后。当天没大事时为空。
    var entries: [(category: NewsCategory, item: DailyItem)] {
        var out = sections.flatMap { section in section.items.map { (NewsCategory(label: section.label), $0) } }
        out += (flashes ?? []).map { (NewsCategory.flash, $0) }
        return out
    }

    /// AIHOT 当期编辑精选（「今日看点」，最多 3 条）的条目 id。
    var highlightIDs: Set<String> {
        Set((highlights ?? []).map(\.id))
    }

    /// 在当日版块中匹配出与头条同一条的条目，用于给头条补齐来源/链接并在「全部」列表去重。
    var matchedLeadEntry: (category: NewsCategory, item: DailyItem)? {
        guard let lead else { return nil }
        let leadTitle = lead.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let leadPara = (lead.leadParagraph ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let all = entries
        if !leadTitle.isEmpty, let hit = all.first(where: {
            $0.item.title.trimmingCharacters(in: .whitespacesAndNewlines) == leadTitle
        }) {
            return hit
        }
        if !leadPara.isEmpty, let hit = all.first(where: {
            ($0.item.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == leadPara
        }) {
            return hit
        }
        return nil
    }

    /// 全天只有 1 条且与顶部头条重复（如周末安静日）：界面直接展示头条卡，不再画重复的单条列表和筛选栏。
    var isSingleLeadOnly: Bool {
        entries.count == 1 && matchedLeadEntry != nil
    }

    /// 头条大卡的合并链接：逐字段优先取匹配条目的有效链接，缺失 AIHOT 链接时回退到整期日报链接。
    var resolvedLeadLinks: NewsLinks? {
        let itemLinks = matchedLeadEntry?.item.links
        let original = itemLinks?.originalURL != nil ? itemLinks?.original : nil
        let aihot = itemLinks?.aihotURL != nil ? itemLinks?.aihot : (links?.aihotURL != nil ? links?.aihot : nil)
        let story = itemLinks?.storyURL != nil ? itemLinks?.story : nil
        guard original != nil || aihot != nil || story != nil else { return nil }
        return NewsLinks(aihot: aihot, original: original, story: story)
    }

    /// 出现过的分类和条数（保持版块顺序），用于比例条和筛选胶囊。
    var categoryCounts: [(category: NewsCategory, count: Int)] {
        var order: [NewsCategory] = []
        var counts: [NewsCategory: Int] = [:]
        for entry in entries {
            if counts[entry.category] == nil { order.append(entry.category) }
            counts[entry.category, default: 0] += 1
        }
        return order.map { ($0, counts[$0] ?? 0) }
    }
}

struct DailyReportResponse: Codable {
    var report: DailyReport
}

struct DailyArchiveEntry: Codable, Equatable {
    var date: String
}

struct DailyArchiveResponse: Codable {
    var items: [DailyArchiveEntry]
}

/// 日报的版块（AIHOT 固定 5 个）+ 快讯。未知版块归到「其他」，不丢条目。
enum NewsCategory: String, Codable, CaseIterable, Hashable {
    case models, products, industry, papers, tips, flash, other

    init(label: String) {
        switch label {
        case "模型发布/更新": self = .models
        case "产品发布/更新": self = .products
        case "行业动态": self = .industry
        case "论文研究": self = .papers
        case "技巧与观点": self = .tips
        default: self = .other
        }
    }

    var title: String {
        switch self {
        case .models: return L("模型")
        case .products: return L("产品")
        case .industry: return L("行业")
        case .papers: return L("论文")
        case .tips: return L("技巧")
        case .flash: return L("快讯")
        case .other: return L("其他")
        }
    }
}

enum NewsText {
    /// 「X：indigo (@indigox)」→「indigo」，「Ars Technica：AI（RSS）」→「Ars Technica」，「IT之家·人工智能」原样。
    static func shortSource(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespaces)
        if let range = name.range(of: "（[^）]*）$", options: .regularExpression) { name.removeSubrange(range) }
        if name.hasPrefix("X："), let at = name.range(of: " (@") {
            return String(name[name.index(name.startIndex, offsetBy: 2)..<at.lowerBound])
        }
        if let colon = name.firstIndex(of: "：") {
            let head = String(name[..<colon])
            if head.count >= 2 { return head }
        }
        return name
    }

    static let shanghai = TimeZone(identifier: "Asia/Shanghai")!

    /// 北京时间 "yyyy-MM-dd" 的格式器和日历只建一次（2026-12-03 采样：日报每画一次都新建好几个格式器，
    /// 日期处理占了日报那一轮的一成左右）。时区、语言环境都是固定的，不随系统设置变；建好后只读使用，跨线程安全。
    private static let shanghaiDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = shanghai
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    private static let shanghaiCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = shanghai
        return cal
    }()
    private static let clockLock = NSLock()
    private static var clockFormatterCache: (key: String, formatter: DateFormatter)?

    /// 系统时区、系统语言环境的 "HH:mm" 格式器：运行中改设置照样跟着变，不依赖 Model.swift（NewsCheck 独立编译）。
    private static func localClockFormatter() -> DateFormatter {
        let zone = NSTimeZone.default
        let locale = Locale.current
        let key = "\(zone.identifier)|\(locale.identifier)"
        clockLock.lock(); defer { clockLock.unlock() }
        if let cached = clockFormatterCache, cached.key == key { return cached.formatter }
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        f.timeZone = zone
        f.locale = locale
        clockFormatterCache = (key, f)
        return f
    }

    /// 北京时间的日期 "yyyy-MM-dd"（日报按北京时间切日）。
    static func shanghaiDate(_ date: Date) -> String {
        shanghaiDayFormatter.string(from: date)
    }

    /// 北京时间今天 08:00 之前（今天的日报还没发）。
    static func beforeDailyPublish(_ now: Date) -> Bool {
        shanghaiCalendar.component(.hour, from: now) < 8
    }

    /// 日报日期 "2026-12-01" → (月, 日, 周几)。
    static func dayParts(_ date: String) -> (month: Int, day: Int, weekday: String)? {
        guard let d = shanghaiDayFormatter.date(from: date) else { return nil }
        let cal = shanghaiCalendar
        let names = ["", L("周日"), L("周一"), L("周二"), L("周三"), L("周四"), L("周五"), L("周六")]
        return (cal.component(.month, from: d), cal.component(.day, from: d), names[cal.component(.weekday, from: d)])
    }

    /// 和北京时间今天差几天：今天 / 昨天 / 前天，更早返回 nil。
    static func relativeDay(_ date: String, now: Date) -> String? {
        let today = shanghaiDate(now)
        if date == today { return L("今天") }
        if date == shanghaiDate(now.addingTimeInterval(-86_400)) { return L("昨天") }
        if date == shanghaiDate(now.addingTimeInterval(-2 * 86_400)) { return L("前天") }
        return nil
    }

    /// 「3 分钟前 / 9 小时前 / 2 天前」。
    static func ago(_ date: Date?, now: Date) -> String {
        guard let date else { return "" }
        let minutes = max(Int(now.timeIntervalSince(date) / 60), 1)
        if minutes < 60 { return L("%@ 分钟前", minutes) }
        if minutes < 24 * 60 { return L("%@ 小时前", minutes / 60) }
        return L("%@ 天前", minutes / 1440)
    }

    /// 正文排版（导读句 + 分条）：第一句作为导读段，其余按句拆成短条目。
    /// 仅按「。！？!?」断句（不在分号处强拆，避免分条末尾吊着孤分号或把前后对比拆散），
    /// 紧跟的右引号、右括号归前一句；段落之间天然断开。只拆不改字，空白句丢掉。
    static func outline(_ paragraphs: [String]) -> (lead: String, points: [String]) {
        let sentences = paragraphs.flatMap(splitSentences)
        guard let lead = sentences.first else { return ("", []) }
        return (lead, Array(sentences.dropFirst()))
    }

    static func splitSentences(_ text: String) -> [String] {
        let enders: Set<Character> = ["。", "！", "？", "!", "?"]
        let closers: Set<Character> = ["”", "’", "」", "』", "）", ")", "\"", "'"]
        var result: [String] = []
        var current = ""
        var pendingEnd = false
        for ch in text {
            if pendingEnd && !closers.contains(ch) && !enders.contains(ch) {
                result.append(current)
                current = ""
                pendingEnd = false
            }
            current.append(ch)
            if enders.contains(ch) { pendingEnd = true }
        }
        result.append(current)
        return result.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// 正文里要加亮的数字与金额（「$1,000,000」「$1.00」「$10B」「3–10 倍」「60 至 90 天」「12 月 7 日」「70B」「1.55 GiB」「1,000,000 tokens」）。
    /// 支持多段千分位与汉字紧贴单位，拒绝英文词内误亮（如 B2B / H100B）及裸数字/版本号（如 GPT 5.5 / Step 5 / Opus 4.6）。
    static let numberPattern = try! NSRegularExpression(pattern:
        "(?:(?:[$¥￥]|US\\$)\\s*\\d+(?:,\\d{3})*(?:\\.\\d+)?(?:\\s*[–\\-~～至到]\\s*(?:[$¥￥])?\\d+(?:,\\d{3})*(?:\\.\\d+)?)?(?:\\s*(?:万|亿|千|百万|(?:B|M|K)(?![A-Za-z0-9])))?|(?<![A-Za-z0-9.,])\\d+(?:,\\d{3})*(?:\\.\\d+)?(?:\\s*[–\\-~～至到]\\s*\\d+(?:,\\d{3})*(?:\\.\\d+)?)?\\s*(?:%|％|倍|周|天|日|小时|分钟|秒|个月|月\\s*\\d+\\s*日|月|年|万|亿|千|百万|美元|元|款|家|人|次|项|名|(?:GiB|MiB|GB|TB|MB|KB|B|M|K|tokens?)(?![A-Za-z0-9])))")

    static func numberRanges(in text: String) -> [Range<String.Index>] {
        let ns = text as NSString
        return numberPattern.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .compactMap { Range($0.range, in: text) }
    }

    static func clock(_ date: Date) -> String {
        // 共用格式器（和每次新建一个等价：系统时区、系统语言环境），页面重画时不再反复新建。
        localClockFormatter().string(from: date)
    }
}

enum NewsDecoding {
    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let s = try decoder.singleValueContainer().decode(String.self)
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = f.date(from: s) { return date }
            f.formatOptions = [.withInternetDateTime]
            if let date = f.date(from: s) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad date \(s)"))
        }
        return d
    }

    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .custom { date, encoder in
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var c = encoder.singleValueContainer()
            try c.encode(f.string(from: date))
        }
        return e
    }

    static func hot(_ data: Data) throws -> [HotTopic] {
        let items = try decoder().decode(HotTopicsResponse.self, from: data).items
        guard !items.isEmpty else { throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "empty hot list")) }
        return items.sorted { $0.rank < $1.rank }
    }

    static func story(_ data: Data) throws -> NewsStory {
        try decoder().decode(NewsStoryResponse.self, from: data).story ?? NewsStory(publicId: nil, digest: nil)
    }

    static func daily(_ data: Data) throws -> DailyReport {
        try decoder().decode(DailyReportResponse.self, from: data).report
    }

    static func archive(_ data: Data) throws -> [String] {
        try decoder().decode(DailyArchiveResponse.self, from: data).items.map(\.date)
    }
}
