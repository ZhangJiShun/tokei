import Foundation

// 资讯页的数据：AIHOT 公开接口 /api/v1 的热点榜、事件详情和日报（字段见 https://aihot.news/openapi-v1.json）。
// 只解码界面用到的字段；可选字段缺了不算错，必需字段缺了整份丢弃、沿用上一份。

struct NewsLinks: Codable, Equatable {
    var aihot: String?
    var original: String?

    /// 只放行 http(s) 链接，界面上的「看原文 / 在 AIHOT 打开」点出去才安全。
    static func safe(_ string: String?) -> URL? {
        guard let string, let url = URL(string: string),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host?.isEmpty == false else { return nil }
        return url
    }
    var aihotURL: URL? { Self.safe(aihot) }
    var originalURL: URL? { Self.safe(original) }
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
    var links: NewsLinks?

    /// 按版块顺序摊平，快讯放最后。当天没大事时为空。
    var entries: [(category: NewsCategory, item: DailyItem)] {
        var out = sections.flatMap { section in section.items.map { (NewsCategory(label: section.label), $0) } }
        out += (flashes ?? []).map { (NewsCategory.flash, $0) }
        return out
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

    /// 北京时间的日期 "yyyy-MM-dd"（日报按北京时间切日）。
    static func shanghaiDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = shanghai
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    /// 北京时间今天 08:00 之前（今天的日报还没发）。
    static func beforeDailyPublish(_ now: Date) -> Bool {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = shanghai
        return cal.component(.hour, from: now) < 8
    }

    /// 日报日期 "2026-12-01" → (月, 日, 周几)。
    static func dayParts(_ date: String) -> (month: Int, day: Int, weekday: String)? {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = shanghai
        f.dateFormat = "yyyy-MM-dd"
        guard let d = f.date(from: date) else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = shanghai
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

    /// 正文排版（2026-12-01 效果图 B「一句话 + 分条」）：第一句当一句话摘要，其余按句拆成短条目。
    /// 按「。！？；」断句，紧跟的右引号、右括号归前一句；段落之间天然断开。只拆不改字，空白句丢掉。
    static func outline(_ paragraphs: [String]) -> (lead: String, points: [String]) {
        let sentences = paragraphs.flatMap(splitSentences)
        guard let lead = sentences.first else { return ("", []) }
        return (lead, Array(sentences.dropFirst()))
    }

    static func splitSentences(_ text: String) -> [String] {
        let enders: Set<Character> = ["。", "！", "？", "；", "!", "?"]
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

    /// 正文里要加亮的数字（「3–10 倍」「约 6 周」「12 月 7 日」「40%」「$20」）。只认数字带单位，裸数字不亮，免得满屏都是。
    static let numberPattern = try! NSRegularExpression(pattern:
        "[$¥￥]?\\d+(?:[.,]\\d+)?(?:\\s*[–\\-~～至到]\\s*\\d+(?:[.,]\\d+)?)?\\s*(?:%|％|倍|周|天|日|小时|分钟|秒|个月|月\\s*\\d+\\s*日|月|年|万|亿|千|百万|美元|元|款|家|人|次|项|名|B\\b|M\\b|K\\b|GB|TB|tokens?)")

    static func numberRanges(in text: String) -> [Range<String.Index>] {
        let ns = text as NSString
        return numberPattern.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .compactMap { Range($0.range, in: text) }
    }

    static func clock(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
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
