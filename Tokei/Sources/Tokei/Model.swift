import Foundation

// 采集器输出（last_usage.json、各设备同步快照）的解码模型，以及全 App 共用的数字、时间、金额写法。
// 字段、默认值、坏数据怎么处理全按 docs/app-spec/model.md；改这里先改那一页。

// MARK: - 时间范围

enum TimeSpan: String, CaseIterable, Identifiable {
    case yesterday
    case today
    case week
    case priorWeek = "last_week"
    case month
    case year
    case all

    /// 选择器里列出的范围，「全部」只在内部使用。
    static let displayCases: [TimeSpan] = [.today, .yesterday, .week, .priorWeek, .month, .year]

    var id: String { rawValue }

    var label: String { Self.caption(of: self) }

    private static func caption(of span: TimeSpan) -> String {
        switch span {
        case .today: L("今日")
        case .yesterday: L("昨日")
        case .week: L("本周")
        case .priorWeek: L("上周")
        case .month: L("本月")
        case .year: L("本年")
        case .all: L("全部")
        }
    }
}

/// 能给出「一个范围都没有数据」的区间值。
protocol EmptyablePeriod {
    static var blank: Self { get }
}

/// 区间表解码时宽容的区间：哪个范围缺了、坏了都当空的，不连累整个工具。
protocol ForgivingPeriod: EmptyablePeriod, Decodable {}

/// 一个工具在各时间范围上的数据。六个常用范围必有；「全部」老数据可能没有，取的时候拿本年顶上。
/// 属性名就是采集器 JSON 的键（last_week 带下划线），全 App 都按这个名字取。
struct SpanTable<Period: Codable>: Codable {
    var today: Period
    var yesterday: Period
    var week: Period
    var previousWeek: Period
    var month: Period
    var year: Period
    var all: Period?

    private enum CodingKeys: String, CodingKey {
        case today, yesterday, week, previousWeek = "last_week", month, year, all
    }

    init(today: Period, yesterday: Period, week: Period, previousWeek: Period,
         month: Period, year: Period, all: Period? = nil) {
        (self.today, self.yesterday, self.week) = (today, yesterday, week)
        (self.previousWeek, self.month, self.year, self.all) = (previousWeek, month, year, all)
    }

    /// 工具的区间类型声明了「宽容」时，缺了或坏了的范围各自当空的；否则任何一个常用范围坏了都整体报错。
    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        if let tolerant = Period.self as? any ForgivingPeriod.Type, let blank = tolerant.blank as? Period {
            self.init(today: box.lenient(forKey: .today, default: blank), yesterday: box.lenient(forKey: .yesterday, default: blank),
                      week: box.lenient(forKey: .week, default: blank), previousWeek: box.lenient(forKey: .previousWeek, default: blank),
                      month: box.lenient(forKey: .month, default: blank), year: box.lenient(forKey: .year, default: blank),
                      all: box.lenient(forKey: .all))
            return
        }
        self.init(today: try box.decode(Period.self, forKey: .today),
                  yesterday: try box.decode(Period.self, forKey: .yesterday),
                  week: try box.decode(Period.self, forKey: .week),
                  previousWeek: try box.decode(Period.self, forKey: .previousWeek),
                  month: try box.decode(Period.self, forKey: .month),
                  year: try box.decode(Period.self, forKey: .year),
                  all: try box.decodeIfPresent(Period.self, forKey: .all))
    }

    /// 范围对应的存放位置；「全部」不在固定六项里，返回 nil。
    private static func location(of key: TimeSpan) -> WritableKeyPath<SpanTable, Period>? {
        switch key {
        case .today: \.today
        case .yesterday: \.yesterday
        case .week: \.week
        case .priorWeek: \.previousWeek
        case .month: \.month
        case .year: \.year
        case .all: nil
        }
    }

    /// 取某个范围；「全部」没有数据时拿本年顶上。
    func get(_ key: TimeSpan) -> Period {
        if let path = Self.location(of: key) { return self[keyPath: path] }
        return all ?? year
    }

    mutating func set(_ key: TimeSpan, _ value: Period) {
        if let path = Self.location(of: key) {
            self[keyPath: path] = value
        } else {
            all = value
        }
    }
}

extension SpanTable where Period: EmptyablePeriod {
    /// 六个范围都是空的，没有「全部」。
    init() {
        let blank = Period.blank
        self.init(today: blank, yesterday: blank, week: blank, previousWeek: blank, month: blank, year: blank)
    }

    static var empty: SpanTable { SpanTable() }
}

typealias ClaudeSpans = SpanTable<ClaudeSpan>
typealias CodexSpans = SpanTable<CodexSpan>
typealias GeminiSpans = SpanTable<GeminiSpan>
typealias GrokSpans = SpanTable<GrokSpan>
typealias QoderSpans = SpanTable<QoderSpan>
typealias QoderIdeSpans = SpanTable<QoderIdeSpan>
typealias HermesSpans = SpanTable<HermesSpan>
typealias OpenClawSpans = SpanTable<OpenClawSpan>
typealias TokenUsageSpans = SpanTable<TokenUsageSpan>
typealias DoubaoWorkSpans = SpanTable<DoubaoWorkSpan>

extension QoderSpan: EmptyablePeriod { static var blank: QoderSpan { QoderSpan() } }
extension QoderIdeSpan: EmptyablePeriod { static var blank: QoderIdeSpan { QoderIdeSpan() } }
extension TokenUsageSpan: EmptyablePeriod { static var blank: TokenUsageSpan { TokenUsageSpan() } }
extension DoubaoWorkSpan: ForgivingPeriod { static var blank: DoubaoWorkSpan { DoubaoWorkSpan() } }

// MARK: - 解码小工具

extension KeyedDecodingContainer {
    /// 缺了或为 null 就用 `fallback`；写了但类型不对照样抛错（用在「必须长对」的字段上）。
    func value<T: Decodable>(_ key: Key, default fallback: @autoclosure () -> T) throws -> T {
        if let present = try decodeIfPresent(T.self, forKey: key) { return present }
        return fallback()
    }

    /// 能读就读：缺了、为 null、类型不对都当没有，不影响同一对象里的其他字段。
    func lenient<T: Decodable>(forKey key: Key) -> T? {
        guard let attempt = try? decodeIfPresent(T.self, forKey: key) else { return nil }
        return attempt
    }

    /// 同上，读不出来时用 `fallback`。
    func lenient<T: Decodable>(forKey key: Key, default fallback: @autoclosure () -> T) -> T {
        lenient(forKey: key) ?? fallback()
    }
}

// MARK: - 速度

/// 平均输出速度（token/秒）和首字延迟中位数（秒）；没有计时样本时整个字段缺省。
/// o / g / th 是算出它们的原料（输出 token 数、生成秒数、首字延迟直方图），多台设备合并时要据此重算。
/// 做成不可变的引用类型：Usage 里有一百多处 perf，值类型会把本来就很大的 Usage 再撑大。
final class SpeedReading: Codable, Equatable {
    let outputSpeed: Double
    let firstTokenLatency: Double?
    let timedRequests: Int
    let outputTokenSum: Int?
    let generationSeconds: Double?
    let ttftSampleCount: Int?
    let ttftHistogram: [String: Int]?
    let byModel: [String: ModelSpeedReading]?
    let waitIncludedCount: Int?
    let estimatedSampleCount: Int?

    private enum CodingKeys: String, CodingKey {
        case outputSpeed = "tps", firstTokenLatency = "ttft", timedRequests = "n"
        case outputTokenSum = "o", generationSeconds = "g", ttftSampleCount = "tn"
        case ttftHistogram = "th", byModel = "models", waitIncludedCount = "en"
        case estimatedSampleCount = "estimated"
    }

    init(outputSpeed: Double, firstTokenLatency: Double?, timedRequests: Int, outputTokenSum: Int? = nil, generationSeconds: Double? = nil, ttftSampleCount: Int? = nil,
         ttftHistogram: [String: Int]? = nil, byModel: [String: ModelSpeedReading]? = nil, waitIncludedCount: Int? = nil,
         estimatedSampleCount: Int? = nil) {
        self.outputSpeed = outputSpeed; self.firstTokenLatency = firstTokenLatency; self.timedRequests = timedRequests
        self.outputTokenSum = outputTokenSum; self.generationSeconds = generationSeconds; self.ttftSampleCount = ttftSampleCount; self.ttftHistogram = ttftHistogram
        self.byModel = byModel; self.waitIncludedCount = waitIncludedCount; self.estimatedSampleCount = estimatedSampleCount
    }

    /// 不分模型的总体读数。
    var overall: ModelSpeedReading {
        ModelSpeedReading(outputSpeed: outputSpeed, firstTokenLatency: firstTokenLatency, timedRequests: timedRequests, outputTokenSum: outputTokenSum, generationSeconds: generationSeconds, ttftSampleCount: ttftSampleCount, ttftHistogram: ttftHistogram, waitIncludedCount: waitIncludedCount, estimatedSampleCount: estimatedSampleCount)
    }

    static func == (lhs: SpeedReading, rhs: SpeedReading) -> Bool {
        lhs.overall == rhs.overall && lhs.byModel == rhs.byModel
    }

    /// 按模型行的显示名找速度。两边的名字出自同一套归并规则，但大小写、标点可能不一样
    /// （GLM-5.3 / glm 5.3），精确找不到时只比字母和数字。
    func model(named name: String) -> ModelSpeedReading? {
        guard let byModel else { return nil }
        if let exact = byModel[name] { return exact }
        let target = Self.looseKey(name)
        return byModel.first(where: { Self.looseKey($0.key) == target })?.value
    }

    static func looseKey(_ name: String) -> String {
        String(String.UnicodeScalarView(name.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains)))
    }

    /// 两台设备的读数合并：总体和每个模型各自重算（见 `PerfModelStat.merged`），模型取并集。
    static func merged(_ lhs: SpeedReading?, _ rhs: SpeedReading?) -> SpeedReading? {
        guard let lhs, let rhs else { return lhs ?? rhs }
        let combined = (lhs.byModel ?? [:]).merging(rhs.byModel ?? [:]) { mine, theirs in mine.merged(with: theirs) }
        let total = lhs.overall.merged(with: rhs.overall)
        return SpeedReading(outputSpeed: total.outputSpeed, firstTokenLatency: total.firstTokenLatency, timedRequests: total.timedRequests, outputTokenSum: total.outputTokenSum, generationSeconds: total.generationSeconds, ttftSampleCount: total.ttftSampleCount,
                        ttftHistogram: total.ttftHistogram, byModel: combined.isEmpty ? nil : combined, waitIncludedCount: total.waitIncludedCount,
                        estimatedSampleCount: total.estimatedSampleCount)
    }
}

struct ModelSpeedReading: Codable, Equatable {
    var outputSpeed: Double
    var firstTokenLatency: Double?
    var timedRequests: Int
    var outputTokenSum: Int? = nil
    var generationSeconds: Double? = nil
    var ttftSampleCount: Int? = nil
    var ttftHistogram: [String: Int]? = nil
    var waitIncludedCount: Int? = nil
    var estimatedSampleCount: Int? = nil

    private enum CodingKeys: String, CodingKey {
        case outputSpeed = "tps", firstTokenLatency = "ttft", timedRequests = "n"
        case outputTokenSum = "o", generationSeconds = "g", ttftSampleCount = "tn"
        case ttftHistogram = "th", waitIncludedCount = "en", estimatedSampleCount = "estimated"
    }

    /// 四舍五入到 1/scale（scale = 10 是一位小数，100 是两位）。
    private static func rounded(_ value: Double, to scale: Double) -> Double {
        (value * scale).rounded() / scale
    }

    /// 两边都没有就保持没有；有一边就相加（缺的当 0）。
    private static func sum(_ a: Int?, _ b: Int?) -> Int? {
        guard a != nil || b != nil else { return nil }
        return (a ?? 0) + (b ?? 0)
    }

    /// 两台设备的读数合并成一份。
    func merged(with other: ModelSpeedReading) -> ModelSpeedReading {
        let totalRequests = timedRequests + other.timedRequests
        var result = ModelSpeedReading(outputSpeed: 0, firstTokenLatency: nil, timedRequests: totalRequests)
        result.waitIncludedCount = Self.sum(waitIncludedCount, other.waitIncludedCount)
        result.estimatedSampleCount = Self.sum(estimatedSampleCount, other.estimatedSampleCount)

        // 速度：两边都带原料就用「输出合计 ÷ 秒数合计」；旧数据没有原料，只能按请求数加权平均。
        if let outputTokenSum, let generationSeconds, let otherO = other.outputTokenSum, let otherG = other.generationSeconds, generationSeconds + otherG > 0 {
            result.outputTokenSum = outputTokenSum + otherO
            result.generationSeconds = generationSeconds + otherG
            result.outputSpeed = Self.rounded(Double(outputTokenSum + otherO) / (generationSeconds + otherG), to: 10)
        } else if totalRequests > 0 {
            let weightedSum = outputSpeed * Double(timedRequests) + other.outputSpeed * Double(other.timedRequests)
            result.outputSpeed = Self.rounded(weightedSum / Double(totalRequests), to: 10)
        }

        // 首字延迟：两边都有直方图就合并后重取中位数；否则用各自的样本数给两个中位数加权。
        if let ttftHistogram, let otherHist = other.ttftHistogram {
            let histogram = ttftHistogram.merging(otherHist, uniquingKeysWith: +)
            result.ttftHistogram = histogram
            result.ttftSampleCount = histogram.values.reduce(0, +)
            result.firstTokenLatency = Self.median(histogram)
        } else {
            let mine = ttftSampleCount ?? (firstTokenLatency == nil ? 0 : timedRequests)
            let theirs = other.ttftSampleCount ?? (other.firstTokenLatency == nil ? 0 : other.timedRequests)
            let samples = mine + theirs
            if samples > 0 {
                result.ttftSampleCount = samples
                let weightedSum = (firstTokenLatency ?? 0) * Double(mine) + (other.firstTokenLatency ?? 0) * Double(theirs)
                result.firstTokenLatency = Self.rounded(weightedSum / Double(samples), to: 100)
            }
        }
        return result
    }

    /// 直方图的中位数。分桶与采集器相同：第 0 桶是 [0, 0.05)，第 k 桶是 [0.05×1.05^(k-1), 0.05×1.05^k)，桶内线性插值。
    static func median(_ histogram: [String: Int]) -> Double? {
        var buckets: [(index: Int, count: Int)] = []
        for (key, count) in histogram where count > 0 {
            if let index = Int(key) { buckets.append((index, count)) }
        }
        buckets.sort { $0.index < $1.index }
        let population = buckets.reduce(0) { $0 + $1.count }
        if population == 0 { return nil }

        /// 按名次（从 1 起）取样本值：先找名次落在哪个桶，再在桶内按名次比例插值。
        func sample(atRank rank: Int) -> Double {
            var passed = 0
            for bucket in buckets {
                if passed + bucket.count >= rank {
                    let lowEdge = bucket.index <= 0 ? 0 : 0.05 * pow(1.05, Double(bucket.index - 1))
                    let highEdge = 0.05 * pow(1.05, Double(max(bucket.index, 0)))
                    let fraction = (Double(rank - passed) - 0.5) / Double(bucket.count)
                    return lowEdge + (highEdge - lowEdge) * fraction
                }
                passed += bucket.count
            }
            return 0.0
        }
        // 偶数个样本取中间两个的平均。
        let middle = (sample(atRank: (population + 1) / 2) + sample(atRank: (population + 2) / 2)) / 2
        return rounded(middle, to: 100)
    }
}

// MARK: - Claude

struct ClaudeModelRow: Codable, Identifiable {
    var modelName: String
    var inputTokens: Int
    var outputTokens: Int
    var cacheReadTokens: Int
    var cacheWriteTokens: Int
    var costUSD: Double
    /// 单价，美元 / 百万 token：输入、输出、缓存读（老数据没有缓存读单价）。
    var inputPrice: Double
    var outputPrice: Double
    var cacheReadPrice: Double?
    var webSearchCount: Int? = nil
    var webFetchCount: Int? = nil

    private enum CodingKeys: String, CodingKey {
        case modelName = "name", inputTokens = "in", outputTokens = "out", cacheReadTokens = "cr"
        case cacheWriteTokens = "cw", costUSD = "cost", inputPrice = "pin", outputPrice = "pout"
        case cacheReadPrice = "pcr", webSearchCount = "web_searches"
        case webFetchCount = "web_fetches"
    }

    var id: String { modelName }
    var totalPoints: Int { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens }
}

struct ClaudeSpan: Codable {
    var cacheHitRate: Double
    var inputTokens: Int
    var outputTokens: Int
    var cacheReadTokens: Int
    var cacheWriteTokens: Int
    var costUSD: Double
    var modelRows: [ClaudeModelRow] = []
    var sessionCount: Int = 0
    var speed: SpeedReading? = nil

    private enum CodingKeys: String, CodingKey {
        case cacheHitRate = "hit", inputTokens = "in", outputTokens = "out"
        case cacheReadTokens = "cr", cacheWriteTokens = "cw", costUSD = "cost"
        case modelRows = "models", sessionCount = "sessions", speed = "perf"
    }

    var tokensReported: Int { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens }
}

struct ClaudeReport: Codable {
    var periods: ClaudeSpans
    var latestSessionName: String
    var latestSessionTokens: Int
    // 额度：5 小时、7 天、Fable 周额度，各自的重置时刻和「读数过期」标记
    var fiveHourPct: Double?
    var fiveHourResetAt: Int?
    var weekPct: Double?
    var weekResetAt: Int?
    var fableWeekPct: Double?
    var fableWeekResetAt: Int?
    var quotaUpdatedAt: Int?
    var fiveHourStale: Bool?
    var weekStale: Bool?
    var fableWeekStale: Bool?
    /// 订阅到期与计费信息：网页信用卡订阅读自桌面缓存，Apple 内购由用户在账号管理里确认。
    var subscriptionEndsAt: Int?
    var subscriptionOrigin: String?
    var billingKind: String?
    var billingCycle: String?
    var subscriptionStartedAt: Int?
    var subscriptionPageURL: String?
    /// 桌面版轮流登录过多个账号时按账号拆开的额度；上面的 q5/q7… 是最近读到的那个账号。
    var accountRows: [ClaudeAccountReport]?

    private enum CodingKeys: String, CodingKey {
        case periods = "ranges", latestSessionName = "session_name"
        case latestSessionTokens = "session_total", fiveHourPct = "q5"
        case fiveHourResetAt = "q5_reset", weekPct = "q7", weekResetAt = "q7_reset"
        case fableWeekPct = "qf", fableWeekResetAt = "qf_reset", quotaUpdatedAt = "q_updated"
        case fiveHourStale = "q5_stale", weekStale = "q7_stale", fableWeekStale = "qf_stale"
        case subscriptionEndsAt = "subscription_until", subscriptionOrigin = "subscription_source"
        case billingKind = "billing_type", billingCycle = "billing_interval"
        case subscriptionStartedAt = "subscription_created_at"
        case subscriptionPageURL = "subscription_details_url", accountRows = "accounts"
    }
}

/// 一个 Claude 账号（组织）的额度。`number` 是界面上的角标数字（①②…）。
struct ClaudeAccountReport: Codable, Equatable, Identifiable {
    var orgKey: String
    var accountBadge: Int
    var isSignedIn: Bool
    var fiveHourPct: Double?
    var fiveHourResetAt: Int?
    var weekPct: Double?
    var weekResetAt: Int?
    var fableWeekPct: Double?
    var fableWeekResetAt: Int?
    var quotaUpdatedAt: Int?
    var fiveHourStale: Bool?
    var weekStale: Bool?
    var fableWeekStale: Bool?
    /// 设置里手填的账号名（邮箱）和套餐，日志里没有。
    var accountEmail: String?
    var planName: String?
    var subscriptionEndsAt: Int?
    var subscriptionOrigin: String?
    var billingKind: String?
    var billingCycle: String?
    var subscriptionStartedAt: Int?
    var subscriptionPageURL: String?

    private enum CodingKeys: String, CodingKey {
        case orgKey = "org", accountBadge = "number", isSignedIn = "live", fiveHourPct = "q5"
        case fiveHourResetAt = "q5_reset", weekPct = "q7", weekResetAt = "q7_reset"
        case fableWeekPct = "qf", fableWeekResetAt = "qf_reset", quotaUpdatedAt = "q_updated"
        case fiveHourStale = "q5_stale", weekStale = "q7_stale", fableWeekStale = "qf_stale"
        case accountEmail = "email", planName = "plan", subscriptionEndsAt = "subscription_until"
        case subscriptionOrigin = "subscription_source", billingKind = "billing_type"
        case billingCycle = "billing_interval", subscriptionStartedAt = "subscription_created_at"
        case subscriptionPageURL = "subscription_details_url"
    }

    var id: String { orgKey }
}

extension Array where Element == ClaudeAccountReport {
    /// 正在登录的排最前，其余按编号：界面上账号的先后都按这个来。
    var liveFirst: [ClaudeAccountReport] {
        sorted { a, b in
            if a.isSignedIn != b.isSignedIn { return a.isSignedIn }
            return a.accountBadge < b.accountBadge
        }
    }
}

// MARK: - Codex

struct CodexSpan: Codable {
    var cacheHitRate: Double
    var inputTokens: Int
    var cachedTokens: Int
    var outputTokens: Int
    var reasoningTokens: Int
    var costUSD: Double
    var sessionCount: Int = 0
    var modelRows: [TokenModelRow] = []
    var speed: SpeedReading? = nil

    private enum CodingKeys: String, CodingKey {
        case cacheHitRate = "hit", inputTokens = "in", cachedTokens = "cached"
        case outputTokens = "out", reasoningTokens = "reason", costUSD = "cost"
        case sessionCount = "sessions", modelRows = "models", speed = "perf"
    }

    var tokensReported: Int { inputTokens + cachedTokens + outputTokens }
    /// 账本在原始会话删掉后还会留着 token，所以会话为 0 也可能有用量。
    var hasUsage: Bool { sessionCount > 0 || [inputTokens, cachedTokens, outputTokens, reasoningTokens].contains { $0 > 0 } }

    init(cacheHitRate: Double = 0, inputTokens: Int = 0, cachedTokens: Int = 0, outputTokens: Int = 0,
         reasoningTokens: Int = 0, costUSD: Double = 0, sessionCount: Int = 0, modelRows: [TokenModelRow] = []) {
        self.cacheHitRate = cacheHitRate
        self.inputTokens = inputTokens
        self.cachedTokens = cachedTokens
        self.outputTokens = outputTokens
        self.reasoningTokens = reasoningTokens
        self.costUSD = costUSD
        self.sessionCount = sessionCount
        self.modelRows = modelRows
    }

    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        self.init(cacheHitRate: try box.value(.cacheHitRate, default: 0), inputTokens: try box.value(.inputTokens, default: 0),
                  cachedTokens: try box.value(.cachedTokens, default: 0), outputTokens: try box.value(.outputTokens, default: 0),
                  reasoningTokens: try box.value(.reasoningTokens, default: 0), costUSD: try box.value(.costUSD, default: 0),
                  sessionCount: try box.value(.sessionCount, default: 0), modelRows: try box.value(.modelRows, default: []))
        speed = box.lenient(forKey: .speed)
    }
}

struct CodexReport: Codable {
    var periods: CodexSpans
    /// Luna Reserve 的用量与额度（单独一行，不并进 Codex）。
    var reservePeriods: CodexSpans?
    var reserveLimit: CodexReserveReading?
    var fiveHourPercent: Double?
    var weekPercent: Double?
    var fiveHourResetTime: Int?
    var weekResetTime: Int?
    var quotaUpdatedAt: Int?
    var fiveHourIsStale: Bool?
    var weekIsStale: Bool?
    var planName: String?
    /// 本机登录令牌里的邮箱和订阅到期时间，只给「账号」页显示。
    var accountLabel: CodexLoginInfo?
    var resetCards: CodexResetCardSet?
    /// 实时额度查询被拒（HTTP 401/403，登录失效）：提前提示重登，不必等自动唤醒失败。
    var loginExpired: Bool?

    private enum CodingKeys: String, CodingKey {
        case periods = "ranges", reservePeriods = "reserve_ranges", reserveLimit = "reserve_quota"
        case fiveHourPercent = "p5", weekPercent = "pw", fiveHourResetTime = "r5", weekResetTime = "rw"
        case quotaUpdatedAt = "q_updated", fiveHourIsStale = "p5_stale", weekIsStale = "pw_stale"
        case planName = "plan", accountLabel = "account", resetCards = "reset_cards"
        case loginExpired = "auth_expired"
    }


    var hasQuotaData: Bool {
        fiveHourPercent != nil || weekPercent != nil || reserveLimit != nil || (resetCards?.cardCount ?? 0) > 0
    }
}

struct CodexLoginInfo: Codable, Equatable {
    var accountEmail: String?
    var subscriptionEndsAt: Int?

    private enum CodingKeys: String, CodingKey {
        case accountEmail = "email", subscriptionEndsAt = "subscription_until"
    }
}

struct CodexResetCardSet: Codable {
    var cardCount: Int
    var expiryTimes: [Int]
    var updatedEpoch: Int?

    private enum CodingKeys: String, CodingKey {
        case cardCount = "count", expiryTimes = "expires", updatedEpoch = "updated"
    }
}

struct CodexReserveReading: Codable {
    var percentUsed: Double?
    var resetsAtEpoch: Int?
    var windowSpanMin: Int?
    var planName: String?
    var updatedEpoch: Int?
    var staleFlag: Bool?

    private enum CodingKeys: String, CodingKey {
        case percentUsed = "used_percent", resetsAtEpoch = "resets_at"
        case windowSpanMin = "window_minutes", planName = "plan", updatedEpoch = "updated"
        case staleFlag = "stale"
    }
}

// MARK: - Gemini

struct GeminiModelRow: Codable, Identifiable {
    var modelName: String
    var inputTokens: Int
    var outputTokens: Int
    var cachedTokens: Int
    var thoughtTokens: Int
    var costUSD: Double
    /// 单价，美元 / 百万 token：输入、输出、缓存读（老数据没有缓存读单价）。
    var inputPrice: Double
    var outputPrice: Double
    var cacheReadPrice: Double?

    private enum CodingKeys: String, CodingKey {
        case modelName = "name", inputTokens = "in", outputTokens = "out", cachedTokens = "cached"
        case thoughtTokens = "thoughts", costUSD = "cost", inputPrice = "pin"
        case outputPrice = "pout", cacheReadPrice = "pcr"
    }

    var id: String { modelName }
}

struct GeminiSpan: Codable {
    var cacheHitRate: Double
    var inputTokens: Int
    var outputTokens: Int
    var cachedTokens: Int
    var thoughtTokens: Int
    var costUSD: Double
    var modelRows: [GeminiModelRow] = []
    var sessionCount: Int = 0
    var speed: SpeedReading? = nil

    private enum CodingKeys: String, CodingKey {
        case cacheHitRate = "hit", inputTokens = "in", outputTokens = "out"
        case cachedTokens = "cached", thoughtTokens = "thoughts", costUSD = "cost"
        case modelRows = "models", sessionCount = "sessions", speed = "perf"
    }

    var totalTokens: Int { inputTokens + outputTokens + cachedTokens + thoughtTokens }
    var hasUsage: Bool { sessionCount > 0 || totalTokens > 0 }
}

struct GeminiReport: Codable {
    var periods: GeminiSpans

    private enum CodingKeys: String, CodingKey {
        case periods = "ranges"
    }
}

// MARK: - Grok

struct GrokSpan: Codable {
    var tokensReported: Int
    var cacheHitRate: Double = 0
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var cacheReadTokens: Int = 0
    var cacheWriteTokens: Int = 0
    var reasoningTokens: Int = 0
    var costUSD: Double = 0
    var modelRows: [TokenModelRow] = []
    /// 日志里有逐项用量（输入 / 输出 / 缓存）时为真，否则只有 `tokens`。
    var hasUsageDetail: Bool = false
    var usageCallCount: Int = 0
    var usageSessionCount: Int = 0
    var sessionCount: Int = 0
    // 会话细节，旧版日志没有
    var turnCount: Int?
    var toolCallCount: Int?
    var durationMs: Int?
    var contextUsedTokens: Int?
    var contextWindowTokens: Int?
    var contextFill: Double?
    var errorCount: Int?
    var cancelCount: Int?
    var firstTokenLatency: Int?
    var responseLatency: Int?
    var speed: SpeedReading? = nil

    private enum CodingKeys: String, CodingKey {
        case tokensReported = "tokens", cacheHitRate = "hit", inputTokens = "in"
        case outputTokens = "out", cacheReadTokens = "cr", cacheWriteTokens = "cw"
        case reasoningTokens = "reason", costUSD = "cost", modelRows = "models"
        case hasUsageDetail = "usage_available", usageCallCount = "usage_calls"
        case usageSessionCount = "usage_sessions", sessionCount = "sessions", turnCount = "turns"
        case toolCallCount = "tools", durationMs = "duration", contextUsedTokens = "ctx_used"
        case contextWindowTokens = "ctx_window", contextFill = "ctx", errorCount = "errors"
        case cancelCount = "cancellations", firstTokenLatency = "ttft"
        case responseLatency = "response", speed = "perf"
    }

    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        tokensReported = try box.value(.tokensReported, default: 0)
        cacheHitRate = try box.value(.cacheHitRate, default: 0)
        self.inputTokens = try box.value(.inputTokens, default: 0)
        outputTokens = try box.value(.outputTokens, default: 0)
        cacheReadTokens = try box.value(.cacheReadTokens, default: 0)
        cacheWriteTokens = try box.value(.cacheWriteTokens, default: 0)
        reasoningTokens = try box.value(.reasoningTokens, default: 0)
        costUSD = try box.value(.costUSD, default: 0)
        modelRows = try box.value(.modelRows, default: [])
        hasUsageDetail = try box.value(.hasUsageDetail, default: false)
        usageCallCount = try box.value(.usageCallCount, default: 0)
        usageSessionCount = try box.value(.usageSessionCount, default: 0)
        sessionCount = try box.value(.sessionCount, default: 0)
        turnCount = try box.decodeIfPresent(Int.self, forKey: .turnCount)
        toolCallCount = try box.decodeIfPresent(Int.self, forKey: .toolCallCount)
        durationMs = try box.decodeIfPresent(Int.self, forKey: .durationMs)
        contextUsedTokens = try box.decodeIfPresent(Int.self, forKey: .contextUsedTokens)
        contextWindowTokens = try box.decodeIfPresent(Int.self, forKey: .contextWindowTokens)
        contextFill = try box.decodeIfPresent(Double.self, forKey: .contextFill)
        errorCount = try box.decodeIfPresent(Int.self, forKey: .errorCount)
        cancelCount = try box.decodeIfPresent(Int.self, forKey: .cancelCount)
        firstTokenLatency = try box.decodeIfPresent(Int.self, forKey: .firstTokenLatency)
        responseLatency = try box.decodeIfPresent(Int.self, forKey: .responseLatency)
        speed = box.lenient(forKey: .speed)
    }
}

struct GrokProductShare: Codable, Identifiable {
    var productName: String
    var usedPctNow: Double?

    private enum CodingKeys: String, CodingKey {
        case productName = "name", usedPctNow = "pct"
    }

    var id: String { productName }
}

struct GrokReport: Codable {
    var periods: GrokSpans
    var activeModel: String?
    /// 本周期已用百分比（0–100）与周期重置时刻（epoch 秒）。
    var usedPctNow: Double?
    var resetEpoch: Int?
    /// 订阅档位名称（例：SuperGrok）。
    var planName: String?
    /// 分产品的已用百分比（GrokBuild / Api 等）。
    var productRows: [GrokProductShare] = []
    /// 额度周期类型：week 或 month。
    var cycleKind: String?
    /// 读数来自哪里：log / live / cache。
    var dataSource: String?
    var quotaUpdatedAt: Int?
    var staleFlag: Bool?
    /// 实时查询开着但 Grok 登录已过期：没发请求，显示的是本地日志里的额度。
    var loginExpired: Bool?

    private enum CodingKeys: String, CodingKey {
        case periods = "ranges", activeModel = "model", usedPctNow = "pct", resetEpoch = "reset"
        case planName = "plan", productRows = "products", cycleKind = "window"
        case dataSource = "source", quotaUpdatedAt = "q_updated", staleFlag = "stale"
        case loginExpired = "auth_expired"
    }

    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        // 先后与旧版一致：几个字段同时坏时，报出来的是同一个错
        periods = try box.decode(GrokSpans.self, forKey: .periods)
        activeModel = try box.decodeIfPresent(String.self, forKey: .activeModel)
        usedPctNow = try box.decodeIfPresent(Double.self, forKey: .usedPctNow)
        resetEpoch = try box.decodeIfPresent(Int.self, forKey: .resetEpoch)
        planName = try box.decodeIfPresent(String.self, forKey: .planName)
        productRows = try box.value(.productRows, default: [])
        cycleKind = try box.decodeIfPresent(String.self, forKey: .cycleKind)
        dataSource = try box.decodeIfPresent(String.self, forKey: .dataSource)
        quotaUpdatedAt = try box.decodeIfPresent(Int.self, forKey: .quotaUpdatedAt)
        staleFlag = try box.decodeIfPresent(Bool.self, forKey: .staleFlag)
        loginExpired = try box.decodeIfPresent(Bool.self, forKey: .loginExpired)
    }
}

// MARK: - Qoder 系（CLI、QoderWork、国内版、Grok Bot 本机统计）

struct QoderSpan: Codable {
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var cacheReadTokens: Int = 0
    var cacheWriteTokens: Int = 0
    var creditPoints: Double = 0
    var usageCallCount: Int = 0
    var hasUsageDetail: Bool = false
    var cacheHitRate: Double = 0
    var modelRows: [TokenModelRow] = []
    var sessionCount: Int = 0
    var callCount: Int = 0
    var subAgentCount: Int = 0
    var turnCount: Int = 0
    var durationMs: Int = 0
    var contextFill: Double = 0
    var toolCallCount: Int = 0
    var estimatedCount: Int = 0
    var speed: SpeedReading? = nil

    private enum CodingKeys: String, CodingKey {
        case inputTokens = "in", outputTokens = "out", cacheReadTokens = "cr"
        case cacheWriteTokens = "cw", creditPoints = "credits", usageCallCount = "usage_calls"
        case hasUsageDetail = "usage_available", cacheHitRate = "hit", modelRows = "models"
        case sessionCount = "sessions", callCount = "calls", subAgentCount = "sub_agents"
        case turnCount = "turns", durationMs = "duration", contextFill = "ctx"
        case toolCallCount = "tools", estimatedCount = "est", speed = "perf"
    }

    var totalTokens: Int { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens }

    init(inputTokens: Int = 0, outputTokens: Int = 0, cacheReadTokens: Int = 0, cacheWriteTokens: Int = 0,
         creditPoints: Double = 0, usageCallCount: Int = 0, hasUsageDetail: Bool = false,
         cacheHitRate: Double = 0, modelRows: [TokenModelRow] = [],
         sessionCount: Int = 0, callCount: Int = 0, subAgentCount: Int = 0,
         turnCount: Int = 0, durationMs: Int = 0, contextFill: Double = 0,
         toolCallCount: Int = 0, estimatedCount: Int = 0) {
        (self.inputTokens, self.outputTokens, self.cacheReadTokens, self.cacheWriteTokens) = (inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens)
        (self.creditPoints, self.usageCallCount, self.hasUsageDetail, self.cacheHitRate) = (creditPoints, usageCallCount, hasUsageDetail, cacheHitRate)
        self.modelRows = modelRows
        (self.sessionCount, self.callCount, self.subAgentCount, self.turnCount) = (sessionCount, callCount, subAgentCount, turnCount)
        (self.durationMs, self.contextFill, self.toolCallCount, self.estimatedCount) = (durationMs, contextFill, toolCallCount, estimatedCount)
    }

    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        self.init(inputTokens: try box.value(.inputTokens, default: 0), outputTokens: try box.value(.outputTokens, default: 0),
                  cacheReadTokens: try box.value(.cacheReadTokens, default: 0), cacheWriteTokens: try box.value(.cacheWriteTokens, default: 0),
                  creditPoints: try box.value(.creditPoints, default: 0),
                  usageCallCount: try box.value(.usageCallCount, default: 0),
                  hasUsageDetail: try box.value(.hasUsageDetail, default: false),
                  cacheHitRate: try box.value(.cacheHitRate, default: 0), modelRows: try box.value(.modelRows, default: []),
                  sessionCount: try box.value(.sessionCount, default: 0), callCount: try box.value(.callCount, default: 0),
                  subAgentCount: try box.value(.subAgentCount, default: 0), turnCount: try box.value(.turnCount, default: 0),
                  durationMs: try box.value(.durationMs, default: 0), contextFill: try box.value(.contextFill, default: 0),
                  toolCallCount: try box.value(.toolCallCount, default: 0), estimatedCount: try box.value(.estimatedCount, default: 0))
        speed = box.lenient(forKey: .speed)
    }
}

struct QoderReport: Codable {
    var periods: QoderSpans
    var activeModel: String?

    private enum CodingKeys: String, CodingKey {
        case periods = "ranges", activeModel = "model"
    }
}

/// Qoder 桌面版：只有输入 / 输出 / 缓存与会话计数，没有成本和速度。
struct QoderIdeSpan: Codable {
    var inputTokens: Int
    var outputTokens: Int
    var cachedTokens: Int = 0
    var sessionCount: Int = 0
    var subAgentCount: Int = 0
    var callCount: Int = 0
    var messageCount: Int = 0
    var contextFill: Double = 0
    var durationMs: Int = 0

    private enum CodingKeys: String, CodingKey {
        case inputTokens = "in", outputTokens = "out", cachedTokens = "cached"
        case sessionCount = "sessions", subAgentCount = "sub_agents", callCount = "calls"
        case messageCount = "messages", contextFill = "ctx", durationMs = "duration"
    }

    init(inputTokens: Int = 0, outputTokens: Int = 0, cachedTokens: Int = 0, sessionCount: Int = 0,
         subAgentCount: Int = 0, callCount: Int = 0, messageCount: Int = 0,
         contextFill: Double = 0, durationMs: Int = 0) {
        (self.inputTokens, self.outputTokens, self.cachedTokens) = (inputTokens, outputTokens, cachedTokens)
        (self.sessionCount, self.subAgentCount, self.callCount, self.messageCount) = (sessionCount, subAgentCount, callCount, messageCount)
        (self.contextFill, self.durationMs) = (contextFill, durationMs)
    }

    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        self.init(inputTokens: try box.value(.inputTokens, default: 0), outputTokens: try box.value(.outputTokens, default: 0),
                  cachedTokens: try box.value(.cachedTokens, default: 0), sessionCount: try box.value(.sessionCount, default: 0),
                  subAgentCount: try box.value(.subAgentCount, default: 0), callCount: try box.value(.callCount, default: 0),
                  messageCount: try box.value(.messageCount, default: 0), contextFill: try box.value(.contextFill, default: 0),
                  durationMs: try box.value(.durationMs, default: 0))
    }
}

struct QoderIdeReport: Codable {
    var periods: QoderIdeSpans
    var activeModel: String?

    private enum CodingKeys: String, CodingKey {
        case periods = "ranges", activeModel = "model"
    }
}

// MARK: - 通用 token 类工具（Hermes、OpenClaw 及其余按模型记账的工具）

/// 一个模型一行。身份是 `model_id`，老数据没有就用显示名。
struct TokenModelRow: Codable, Identifiable {
    var modelKey: String?
    var modelName: String
    var tokensReported: Int?
    var inputTokens: Int
    var outputTokens: Int
    var cacheReadTokens: Int = 0
    var cacheWriteTokens: Int = 0
    var reasoningTokens: Int = 0
    var costYuan: Double? = nil
    var costUSD: Double
    var creditPoints: Double = 0
    var inputPrice: Double = 0
    var outputPrice: Double = 0
    var cacheReadPrice: Double = 0
    /// 模型缺少公开定价时，成本按哪个模型的价格估算，这里记那个模型的名字。
    var priceBasis: String? = nil

    private enum CodingKeys: String, CodingKey {
        case modelKey = "model_id", modelName = "name", tokensReported = "tokens"
        case inputTokens = "in", outputTokens = "out", cacheReadTokens = "cr"
        case cacheWriteTokens = "cw", reasoningTokens = "reason", costYuan = "cost_cny"
        case costUSD = "cost", creditPoints = "credits", inputPrice = "pin", outputPrice = "pout"
        case cacheReadPrice = "pcr", priceBasis = "pref"
    }

    var id: String { modelKey ?? modelName }


    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        modelKey = try box.decodeIfPresent(String.self, forKey: .modelKey)
        modelName = try box.decode(String.self, forKey: .modelName)
        tokensReported = try box.decodeIfPresent(Int.self, forKey: .tokensReported)
        self.inputTokens = try box.value(.inputTokens, default: 0)
        outputTokens = try box.value(.outputTokens, default: 0)
        cacheReadTokens = try box.value(.cacheReadTokens, default: 0)
        cacheWriteTokens = try box.value(.cacheWriteTokens, default: 0)
        reasoningTokens = try box.value(.reasoningTokens, default: 0)
        costUSD = try box.value(.costUSD, default: 0)
        creditPoints = try box.value(.creditPoints, default: 0)
        costYuan = try box.decodeIfPresent(Double.self, forKey: .costYuan)
        inputPrice = try box.value(.inputPrice, default: 0)
        outputPrice = try box.value(.outputPrice, default: 0)
        cacheReadPrice = try box.value(.cacheReadPrice, default: 0)
        priceBasis = try box.decodeIfPresent(String.self, forKey: .priceBasis)
    }
}

struct HermesSpan: Codable {
    var cacheHitRate: Double
    var inputTokens: Int
    var outputTokens: Int
    var cacheReadTokens: Int
    var cacheWriteTokens: Int
    var reasoningTokens: Int
    var costUSD: Double
    var sessionCount: Int = 0
    var modelRows: [TokenModelRow] = []
    var speed: SpeedReading? = nil

    private enum CodingKeys: String, CodingKey {
        case cacheHitRate = "hit", inputTokens = "in", outputTokens = "out"
        case cacheReadTokens = "cr", cacheWriteTokens = "cw", reasoningTokens = "reason"
        case costUSD = "cost", sessionCount = "sessions", modelRows = "models", speed = "perf"
    }
}

struct HermesReport: Codable {
    var periods: HermesSpans

    private enum CodingKeys: String, CodingKey {
        case periods = "ranges"
    }
}

struct OpenClawSpan: Codable {
    var taskCount: Int
    var completedCount: Int
    var failedCount: Int
    var cacheHitRate: Double
    var inputTokens: Int
    var outputTokens: Int
    var cacheReadTokens: Int
    var cacheWriteTokens: Int
    var reasoningTokens: Int = 0
    var costUSD: Double
    var sessionCount: Int
    var modelRows: [TokenModelRow]
    var speed: SpeedReading? = nil

    private enum CodingKeys: String, CodingKey {
        case taskCount = "tasks", completedCount = "completed", failedCount = "failed"
        case cacheHitRate = "hit", inputTokens = "in", outputTokens = "out"
        case cacheReadTokens = "cr", cacheWriteTokens = "cw", reasoningTokens = "reason"
        case costUSD = "cost", sessionCount = "sessions", modelRows = "models", speed = "perf"
    }

    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        // 任务三项是 OpenClaw 自己的计数，必须有；token 部分缺了按 0
        taskCount = try box.decode(Int.self, forKey: .taskCount)
        completedCount = try box.decode(Int.self, forKey: .completedCount)
        failedCount = try box.decode(Int.self, forKey: .failedCount)
        cacheHitRate = try box.value(.cacheHitRate, default: 0)
        self.inputTokens = try box.value(.inputTokens, default: 0)
        outputTokens = try box.value(.outputTokens, default: 0)
        cacheReadTokens = try box.value(.cacheReadTokens, default: 0)
        cacheWriteTokens = try box.value(.cacheWriteTokens, default: 0)
        reasoningTokens = try box.value(.reasoningTokens, default: 0)
        costUSD = try box.value(.costUSD, default: 0)
        sessionCount = try box.value(.sessionCount, default: 0)
        modelRows = try box.value(.modelRows, default: [])
        speed = box.lenient(forKey: .speed)
    }
}

struct OpenClawReport: Codable {
    var periods: OpenClawSpans

    private enum CodingKeys: String, CodingKey {
        case periods = "ranges"
    }
}

struct TokenUsageSpan: Codable {
    var tokensReported: Int
    var cacheHitRate: Double
    var inputTokens: Int
    var outputTokens: Int
    var cacheReadTokens: Int
    var cacheWriteTokens: Int
    var reasoningTokens: Int
    var costYuan: Double? = nil
    var costUSD: Double
    var creditPoints: Double
    var requestCount: Int
    var sessionCount: Int = 0
    var modelRows: [TokenModelRow] = []
    var coverageNote: String?
    var speed: SpeedReading? = nil

    private enum CodingKeys: String, CodingKey {
        case tokensReported = "tokens", cacheHitRate = "hit", inputTokens = "in"
        case outputTokens = "out", cacheReadTokens = "cr", cacheWriteTokens = "cw"
        case reasoningTokens = "reason", costYuan = "cost_cny", costUSD = "cost"
        case creditPoints = "credits", requestCount = "requests", sessionCount = "sessions"
        case modelRows = "models", coverageNote = "coverage", speed = "perf"
    }

    /// 五项明细之和。
    private var componentSum: Int { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens + reasoningTokens }
    /// 采集器给了总数就用总数，否则把明细加起来。
    var totalTokens: Int { tokensReported > 0 ? tokensReported : componentSum }
    var hasComponents: Bool { componentSum > 0 }

    init(tokensReported: Int = 0, cacheHitRate: Double = 0, inputTokens: Int = 0, outputTokens: Int = 0,
         cacheReadTokens: Int = 0, cacheWriteTokens: Int = 0, reasoningTokens: Int = 0, costUSD: Double = 0,
         creditPoints: Double = 0, requestCount: Int = 0, sessionCount: Int = 0, modelRows: [TokenModelRow] = [],
         coverageNote: String? = nil) {
        (self.tokensReported, self.cacheHitRate) = (tokensReported, cacheHitRate)
        (self.inputTokens, self.outputTokens, self.cacheReadTokens, self.cacheWriteTokens, self.reasoningTokens) = (inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens, reasoningTokens)
        (self.costUSD, self.creditPoints, self.requestCount, self.sessionCount) = (costUSD, creditPoints, requestCount, sessionCount)
        self.modelRows = modelRows
        self.coverageNote = coverageNote
    }

    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        tokensReported = try box.value(.tokensReported, default: 0)
        cacheHitRate = try box.value(.cacheHitRate, default: 0)
        self.inputTokens = try box.value(.inputTokens, default: 0)
        outputTokens = try box.value(.outputTokens, default: 0)
        cacheReadTokens = try box.value(.cacheReadTokens, default: 0)
        cacheWriteTokens = try box.value(.cacheWriteTokens, default: 0)
        reasoningTokens = try box.value(.reasoningTokens, default: 0)
        costUSD = try box.value(.costUSD, default: 0)
        creditPoints = try box.value(.creditPoints, default: 0)
        costYuan = try box.decodeIfPresent(Double.self, forKey: .costYuan)
        requestCount = try box.value(.requestCount, default: 0)
        sessionCount = try box.value(.sessionCount, default: 0)
        modelRows = try box.value(.modelRows, default: [])
        coverageNote = try box.decodeIfPresent(String.self, forKey: .coverageNote)
        speed = box.lenient(forKey: .speed)
    }
}

struct TokenUsageReport: Codable {
    var periods: TokenUsageSpans

    private enum CodingKeys: String, CodingKey {
        case periods = "ranges"
    }
}

/// Kimi Code：本地 token 统计 + 官方额度（5 小时滚动窗口 + 订阅周期）。
/// 接口没给订阅周期的长度，所以只转述它给的重置时刻，不替它给周期起名。
struct KimiCodeReport: Codable {
    var periods: TokenUsageSpans
    var fiveHourPercent: Double? = nil
    var weekPercent: Double? = nil
    var fiveHourResetTime: Int? = nil
    var weekResetTime: Int? = nil
    var quotaUpdatedAt: Int? = nil
    var fiveHourIsStale: Bool? = nil
    var weekIsStale: Bool? = nil
    var planName: String? = nil

    private enum CodingKeys: String, CodingKey {
        case periods = "ranges", fiveHourPercent = "p5", weekPercent = "pw", fiveHourResetTime = "r5"
        case weekResetTime = "rw", quotaUpdatedAt = "q_updated", fiveHourIsStale = "p5_stale"
        case weekIsStale = "pw_stale", planName = "plan"
    }

    var hasQuota: Bool { fiveHourPercent != nil || weekPercent != nil }
    var hasStaleQuota: Bool { fiveHourIsStale == true || weekIsStale == true }
}

// MARK: - QwenWork 额度

/// QwenWork 桌面端报的一个额度分段。`total == 0` 不代表用完：有的套餐只给剩余点数。
struct QwenWorkQuotaPart: Codable, Identifiable {
    var partKey = ""
    var segmentKind = ""
    var totalPoints: Double?
    var usedPoints: Double?
    var remainingPoints: Double?
    var usedPercentage: Double?
    var unitName: String?
    var renewalEpoch: Int?
    var expiryEpoch: Int?

    var id: String { partKey }

    private enum CodingKeys: String, CodingKey {
        case partKey = "id", segmentKind = "kind", totalPoints = "total", usedPoints = "used"
        case remainingPoints = "remaining", usedPercentage = "percentage_used", unitName = "unit"
        case renewalEpoch = "renews_at", expiryEpoch = "expires_at"
    }

    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        partKey = try box.value(.partKey, default: "")
        segmentKind = try box.value(.segmentKind, default: "")
        totalPoints = box.lenient(forKey: .totalPoints)
        usedPoints = box.lenient(forKey: .usedPoints)
        remainingPoints = box.lenient(forKey: .remainingPoints)
        usedPercentage = box.lenient(forKey: .usedPercentage)
        unitName = box.lenient(forKey: .unitName)
        renewalEpoch = box.lenient(forKey: .renewalEpoch)
        expiryEpoch = box.lenient(forKey: .expiryEpoch)
    }
}

/// 团队 / 共享包：单独显示，永远不加进个人余额。
struct QwenWorkPoolQuota: Codable {
    var totalPoints: Double?
    var usedPoints: Double?
    var remainingPoints: Double?
    var usedPercentage: Double?
    var unitName: String?
    var expiryEpoch: Int?

    private enum CodingKeys: String, CodingKey {
        case totalPoints = "total", usedPoints = "used", remainingPoints = "remaining"
        case usedPercentage = "percentage_used", unitName = "unit", expiryEpoch = "expires_at"
    }

    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        totalPoints = box.lenient(forKey: .totalPoints)
        usedPoints = box.lenient(forKey: .usedPoints)
        remainingPoints = box.lenient(forKey: .remainingPoints)
        usedPercentage = box.lenient(forKey: .usedPercentage)
        unitName = box.lenient(forKey: .unitName)
        expiryEpoch = box.lenient(forKey: .expiryEpoch)
    }
}

struct QwenWorkQuotaReport: Codable {
    var isAvailable = false
    var remainingPoints: Double?
    var remainingPercentage: Double?
    var isExceeded = false
    var isTeam = false
    var expiryEpoch: Int?
    var planExpiresAt: Int?
    var segmentRows: [QwenWorkQuotaPart] = []
    var sharedPool: QwenWorkPoolQuota?
    var dataSource: String?
    var updatedEpoch: Int?
    var staleFlag = false

    private enum CodingKeys: String, CodingKey {
        case isAvailable = "available", remainingPoints = "remaining"
        case remainingPercentage = "remaining_pct", isExceeded = "exceeded", isTeam = "is_team"
        case expiryEpoch = "expires_at", planExpiresAt = "plan_expiration"
        case segmentRows = "segments", sharedPool = "shared", dataSource = "source"
        case updatedEpoch = "updated", staleFlag = "stale"
    }

}

extension QwenWorkQuotaReport {
    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        isAvailable = box.lenient(forKey: .isAvailable, default: false)
        isExceeded = box.lenient(forKey: .isExceeded, default: false)
        isTeam = box.lenient(forKey: .isTeam, default: false)
        staleFlag = box.lenient(forKey: .staleFlag, default: false)
        segmentRows = box.lenient(forKey: .segmentRows, default: [])
        remainingPoints = box.lenient(forKey: .remainingPoints)
        remainingPercentage = box.lenient(forKey: .remainingPercentage)
        expiryEpoch = box.lenient(forKey: .expiryEpoch)
        planExpiresAt = box.lenient(forKey: .planExpiresAt)
        sharedPool = box.lenient(forKey: .sharedPool)
        dataSource = box.lenient(forKey: .dataSource)
        updatedEpoch = box.lenient(forKey: .updatedEpoch)
    }
}

// MARK: - 通用额度（Antigravity、Cursor、Zed、sub2api、z.ai 以及各工具的 quota）

struct ProviderQuotaSlot: Codable, Identifiable {
    var slotKey = ""
    var windowHeading = ""
    var usedShare: Double?
    var resetEpoch: Int?
    var windowLengthMin: Int?
    var detailText: String?
    var usageKnown = true
    var refreshCadence: String?
    var groupName: String?
    var scopeName: String?
    var updatedEpoch: Double?
    var staleFlag: Bool?

    var id: String { slotKey }

    private enum CodingKeys: String, CodingKey {
        case slotKey = "id", windowHeading = "title", usedShare = "used_pct", resetEpoch = "reset"
        case windowLengthMin = "window_minutes", detailText = "detail", usageKnown = "usage_known"
        case refreshCadence = "cadence", groupName = "group", scopeName = "scope"
        case updatedEpoch = "updated", staleFlag = "stale"
    }

    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        slotKey = try box.value(.slotKey, default: "")
        windowHeading = try box.value(.windowHeading, default: slotKey)
        usageKnown = box.lenient(forKey: .usageKnown, default: true)
        usedShare = box.lenient(forKey: .usedShare)
        resetEpoch = box.lenient(forKey: .resetEpoch)
        windowLengthMin = box.lenient(forKey: .windowLengthMin)
        detailText = box.lenient(forKey: .detailText)
        refreshCadence = box.lenient(forKey: .refreshCadence)
        groupName = box.lenient(forKey: .groupName)
        scopeName = box.lenient(forKey: .scopeName)
        updatedEpoch = box.lenient(forKey: .updatedEpoch)
        staleFlag = box.lenient(forKey: .staleFlag)
    }
}

struct ProviderQuotaNote: Codable {
    var rowCaption = ""
    var valueText = ""
    var secondaryText: String?

    private enum CodingKeys: String, CodingKey {
        case rowCaption = "label", valueText = "value", secondaryText = "secondary"
    }

    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        rowCaption = try box.value(.rowCaption, default: "")
        valueText = try box.value(.valueText, default: "")
        secondaryText = box.lenient(forKey: .secondaryText)
    }
}

/// Grok Bot 账号用量的拉取进度：收到多少事件、最新到哪天、从哪天起完整。
struct GrokBotFetchProgress: Codable {
    let snapshotState: String
    let reportedEvents: Int?
    let receivedEvents: Int?
    let latestDay: String?
    let latestUsage: TokenUsageSpan?
    let completeFromDay: String?

    private enum CodingKeys: String, CodingKey {
        case snapshotState = "status", reportedEvents = "reported_events"
        case receivedEvents = "received_events", latestDay = "latest_day"
        case latestUsage = "latest_usage", completeFromDay = "complete_from_day"
    }
}

struct ProviderQuotaReport: Codable {
    var isAvailable = false
    var snapshotState: String?
    var planName: String?
    var accountLabel: String?
    var quotaWindows: [ProviderQuotaSlot] = []
    var detailRows: [ProviderQuotaNote] = []
    var usageStats: TokenUsageReport? = nil
    var grokUsageFetch: GrokBotFetchProgress?
    var dataSource: String?
    var updatedEpoch: Int?
    var staleFlag = false

    private enum CodingKeys: String, CodingKey {
        case isAvailable = "available", snapshotState = "status", planName = "plan"
        case accountLabel = "account", quotaWindows = "windows", detailRows = "details"
        case usageStats = "usage", grokUsageFetch = "usage_fetch", dataSource = "source"
        case updatedEpoch = "updated", staleFlag = "stale"
    }


    func windowIsStale(_ window: ProviderQuotaSlot) -> Bool {
        staleFlag || window.staleFlag == true
    }

    func windowUpdated(_ window: ProviderQuotaSlot) -> Int? {
        if let own = window.updatedEpoch { return Int(own) }
        return updatedEpoch
    }

    /// 能记进额度历史的读数（窗口 id → 剩余百分比）：只收当前有效、用量已知的。
    func remainingByWindow(at moment: Date = Date()) -> [String: Double] {
        guard isAvailable, !staleFlag else { return [:] }
        let nowEpoch = Int(moment.timeIntervalSince1970)
        var result: [String: Double] = [:]
        for window in quotaWindows {
            let usable = !window.id.isEmpty && window.usageKnown && !windowIsStale(window)
            guard usable, let used = window.usedShare, used.isFinite, (0...100).contains(used) else { continue }
            if let reset = window.resetEpoch, reset <= nowEpoch { continue }
            result[window.id] = 100 - used
        }
        return result
    }
}

extension ProviderQuotaReport {
    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        isAvailable = box.lenient(forKey: .isAvailable, default: false)
        staleFlag = box.lenient(forKey: .staleFlag, default: false)
        quotaWindows = box.lenient(forKey: .quotaWindows, default: [])
        detailRows = box.lenient(forKey: .detailRows, default: [])
        snapshotState = box.lenient(forKey: .snapshotState)
        planName = box.lenient(forKey: .planName)
        accountLabel = box.lenient(forKey: .accountLabel)
        usageStats = box.lenient(forKey: .usageStats)
        grokUsageFetch = box.lenient(forKey: .grokUsageFetch)
        dataSource = box.lenient(forKey: .dataSource)
        updatedEpoch = box.lenient(forKey: .updatedEpoch)
    }
}

struct OpenCodeReport: Codable {
    var periods: TokenUsageSpans
    var quotaSnapshot: ProviderQuotaReport?

    private enum CodingKeys: String, CodingKey {
        case periods = "ranges", quotaSnapshot = "quota"
    }

    /// 只用来看 quota 对象里有没有这两个键。
    private enum QuotaProbe: String, CodingKey { case available, status }

    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        periods = try box.decode(TokenUsageSpans.self, forKey: .periods)
        // 空的 quota 表示没开额度查询；查询失败也会写出 available / status，照常解
        guard let probe = try? box.nestedContainer(keyedBy: QuotaProbe.self, forKey: .quotaSnapshot),
              probe.contains(.available) || probe.contains(.status) else { return }
        quotaSnapshot = try box.decode(ProviderQuotaReport.self, forKey: .quotaSnapshot)
    }
}

/// Grok Bot：本机统计（Qoder 同形的区间）+ 账号额度。
struct GrokBotReport: Codable {
    var periods: QoderSpans
    var quotaSnapshot: ProviderQuotaReport

    private enum CodingKeys: String, CodingKey {
        case periods = "ranges", quotaSnapshot = "quota"
    }

    static var empty: GrokBotReport { GrokBotReport(periods: .empty, quotaSnapshot: ProviderQuotaReport()) }

    init(periods: QoderSpans, quotaSnapshot: ProviderQuotaReport) {
        self.periods = periods
        self.quotaSnapshot = quotaSnapshot
    }

    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        self.init(periods: box.lenient(forKey: .periods, default: .empty),
                  quotaSnapshot: box.lenient(forKey: .quotaSnapshot, default: ProviderQuotaReport()))
    }
}

// MARK: - Doubao Work

/// 只有缓存下来的 Agent 会话数；没有 token、模型、成本和耗时。
struct DoubaoWorkSpan: Codable, Equatable {
    var sessionCount: Int = 0
    /// 会话 ID（64 位十六进制）。nil = 老快照没带 ID，不知道是哪些会话。
    var sessionIDs: [String]?

    private enum CodingKeys: String, CodingKey {
        case sessionCount = "sessions", sessionIDs = "session_ids"
    }

    init(sessionCount: Int = 0, sessionIDs: [String]? = nil) {
        self.sessionCount = max(0, sessionCount)
        self.sessionIDs = sessionIDs.flatMap(Self.normalizedIDs)
    }

    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        self.init(sessionCount: box.lenient(forKey: .sessionCount, default: 0), sessionIDs: box.lenient(forKey: .sessionIDs))
    }

    /// 每个 ID 都是 64 位十六进制才收（转小写、去重、排序）；有一个不合格就整列作废。
    private static func normalizedIDs(_ ids: [String]) -> [String]? {
        let hex = Set("0123456789abcdefABCDEF".utf8)
        guard ids.allSatisfy({ $0.utf8.count == 64 && $0.utf8.allSatisfy(hex.contains) }) else { return nil }
        return Set(ids.map { $0.lowercased() }).sorted()
    }

    /// ID 列表正好对得上会话数时返回集合；对不上（个数不符、没有 ID）返回 nil。
    private var knownIDs: Set<String>? {
        if sessionCount == 0, sessionIDs?.isEmpty ?? true { return [] }
        guard let ids = sessionIDs, ids.count == sessionCount else { return nil }
        return Set(ids)
    }

    /// 两台设备的会话合并。云端缓存会互相重叠，所以两边 ID 都完整才能取并集，否则只能取较大的那个数。
    func merged(with other: DoubaoWorkSpan) -> DoubaoWorkSpan {
        guard let ours = knownIDs, let theirs = other.knownIDs else {
            return DoubaoWorkSpan(sessionCount: max(sessionCount, other.sessionCount))
        }
        let combined = ours.union(theirs)
        return DoubaoWorkSpan(sessionCount: combined.count, sessionIDs: Array(combined))
    }
}

struct DoubaoQuotaSlot: Codable, Equatable {
    let windowCode: Int
    let usedPercentRaw: Double
    let startMs: Int64
    let endMs: Int64
    let underOnePercent: Bool

    private enum CodingKeys: String, CodingKey {
        case windowCode = "window_type", usedPercentRaw = "used_percent"
        case startMs = "start_time_ms", endMs = "end_time_ms"
        case underOnePercent = "less_than_one_percent"
    }

    /// 公元 3000 年，比它还晚的时刻一定是坏数据。
    static let latestMillis: Int64 = 32_503_680_000_000

    /// 类型只认 1（当前时段）和 2（周）；百分比有限且在 0…100；时间不能为负、不能晚于 `latestMillis`，
    /// 有结束时间时不能早于开始时间。
    var isPlausible: Bool {
        let knownType = (1...2).contains(windowCode)
        let percentOK = usedPercentRaw.isFinite && (0...100).contains(usedPercentRaw)
        let timesOK = startMs >= 0 && (0...Self.latestMillis).contains(endMs)
        let ordered = endMs == 0 || endMs >= startMs
        return knownType && percentOK && timesOK && ordered
    }

    var remainingPoints: Double { 100 - usedPercentRaw }
    /// 和 Claude、Codex 同一套叫法：当前时段 = 5h，另一个 = 周（`QuotaDialBuilder` 的窗口 id 同此）。
    var windowID: String { windowCode == 1 ? "5h" : "week" }
    var rowCaption: String { windowCode == 1 ? "5h" : L("周") }
    var resetEpoch: Int? { endMs > 0 ? Int(endMs / 1000) : nil }

    func resetHasPassed(now: Date = Date()) -> Bool {
        guard let resetEpoch else { return false }
        return resetEpoch <= Int(now.timeIntervalSince1970)
    }
}

/// 豆包「免费体验 / 创作额度包 / 活动赠送」这类按点数计的额度包（官网 `quota_balance_overview`）。
/// 没有「5 小时 / 每周」窗口，菜单栏和卡片写可用点数。
struct DoubaoPointsBalance: Codable, Equatable {
    struct Summary: Codable, Equatable {
        /// 1 = 套餐，2 = 创作额度包，3 = 赠送（官网 `QuotaBalanceCategory`）。
        let category: Int
        let remainingPoints: Double

        private enum CodingKeys: String, CodingKey {
            case category, remainingPoints = "remaining"
        }
    }

    struct Item: Codable, Equatable {
        let name: String
        let category: Int
        let usedPoints: Double?
        let totalPoints: Double?
        let usedPercentRaw: Double?
        let endMs: Int64
        /// 1 = 到点重置，2 = 到点作废（官网 `QuotaBalanceTimeType`）。
        let time_type: Int

        private enum CodingKeys: String, CodingKey {
            case name, category, usedPoints = "used", totalPoints = "total"
            case usedPercentRaw = "used_percent", endMs = "end_time_ms", time_type
        }

        /// 名字不超过 40 个字；点数缺着可以，写了就得是非负有限数；百分比在 0…100；到期时间在合理范围内。
        var isPlausible: Bool {
            func sane(_ points: Double?) -> Bool { points.map { $0.isFinite && $0 >= 0 } ?? true }
            let percentSane = usedPercentRaw.map { $0.isFinite && (0...100).contains($0) } ?? true
            let expirySane = (0...DoubaoQuotaSlot.latestMillis).contains(endMs)
            return name.count <= 40 && expirySane && sane(usedPoints) && sane(totalPoints) && percentSane
        }

        /// 到期（或重置）时刻，epoch 秒；没写时间为 nil。
        var end: Int? { endMs > 0 ? Int(endMs / 1000) : nil }

        /// 剩余点数：给了已用就是「总量 − 已用」，只给了百分比就按总量折算；没有总量算不出。
        var remainingPoints: Double? {
            guard let totalPoints else { return nil }
            if let usedPoints { return max(0, totalPoints - usedPoints) }
            return usedPercentRaw.map { totalPoints * (100 - $0) / 100 }
        }

        /// 剩余比例 0…100（画条用）：能算出点数就按点数，否则退回「100 − 已用百分比」。
        var remainingPercent: Double? {
            if let totalPoints, totalPoints > 0, let points = remainingPoints { return min(100, max(0, points / totalPoints * 100)) }
            return usedPercentRaw.map { 100 - $0 }
        }

        var displayName: String {
            name.isEmpty ? DoubaoPointsBalance.categoryName(category) ?? L("额度包") : name
        }
    }

    let totalPoints: Double?
    let summaries: [Summary]
    let items: [Item]
    let has_more: Bool

    private enum CodingKeys: String, CodingKey {
        case totalPoints = "total", summaries, items, has_more
    }

    /// 总数和各类汇总都是非负有限数，汇总最多 8 类、额度包最多 20 个；总数和额度包至少得有一样。
    var isPlausible: Bool {
        let totalSane = totalPoints.map { $0.isFinite && $0 >= 0 } ?? true
        let summariesSane = summaries.count <= 8 && summaries.allSatisfy { $0.remainingPoints.isFinite && $0.remainingPoints >= 0 }
        let itemsSane = items.count <= 20 && items.allSatisfy(\.isPlausible)
        let hasContent = totalPoints != nil || !items.isEmpty
        return totalSane && summariesSane && itemsSane && hasContent
    }

    static func categoryName(_ category: Int) -> String? {
        [1: L("套餐"), 2: L("创作包"), 3: L("赠送")][category]
    }

    /// 可用点数合计：官网给了总数就用它，否则把各包剩余加起来；都没有为 nil。
    var availablePoints: Double? {
        if let totalPoints { return totalPoints }
        let perPackage = items.compactMap(\.remainingPoints)
        return perPackage.isEmpty ? nil : perPackage.reduce(0, +)
    }

    /// 剩余 / 已发放（0…100），菜单栏细条的长度。已发放 = 可用 + 各包已用。
    var remainingPercent: Double? {
        guard let availablePoints else { return nil }
        let issued = availablePoints + items.compactMap(\.usedPoints).reduce(0, +)
        if issued <= 0 { return nil }
        return min(100, max(0, availablePoints / issued * 100))
    }

    /// 先到期的在前；没有到期时间的排最后；到期时刻相同的保持原来的先后。
    var itemsByExpiry: [Item] {
        let positions = items.indices.sorted { left, right in
            switch (items[left].end, items[right].end) {
            case let (a?, b?) where a != b: return a < b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return left < right
            }
        }
        return positions.map { items[$0] }
    }

    /// 界面只列前 `limit` 个包时，没列出的那些合计还剩多少点；没有隐藏的包、或不足 1 点时为 nil。
    func restRemaining(after limit: Int) -> Double? {
        guard let availablePoints else { return nil }
        let ordered = itemsByExpiry
        let shown = ordered.prefix(limit).compactMap(\.remainingPoints).reduce(0, +)
        let leftover = availablePoints - shown
        let somethingHidden = ordered.count > limit || has_more
        return somethingHidden && leftover >= 1 ? leftover : nil
    }

    /// 各类汇总写成一句，如「套餐 7,200 · 赠送 7,243」；没有认得的类别为 nil。
    var summaryText: String? {
        let pieces = summaries.compactMap { entry -> String? in
            Self.categoryName(entry.category).map { "\($0) \(Fmt.withCommas(Int(entry.remainingPoints.rounded())))" }
        }
        return pieces.isEmpty ? nil : pieces.joined(separator: " · ")
    }
}

struct DoubaoQuotaSnapshot: Codable {
    var schemaVersion = 1
    var snapshotState: String
    var updatedEpoch: Int?
    var quotaWindows: [DoubaoQuotaSlot]
    var balance: DoubaoPointsBalance?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "version", snapshotState = "status", updatedEpoch = "updated", quotaWindows = "windows"
        case balance
    }

    private static let knownStatuses: Set<String> = ["connected", "login_required", "unavailable"]

    init(snapshotState: String, updatedEpoch: Int? = nil, quotaWindows: [DoubaoQuotaSlot] = [],
         balance: DoubaoPointsBalance? = nil) {
        self.snapshotState = snapshotState
        self.updatedEpoch = updatedEpoch
        self.quotaWindows = quotaWindows
        self.balance = balance
    }

    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        schemaVersion = try box.decode(Int.self, forKey: .schemaVersion)
        snapshotState = try box.decode(String.self, forKey: .snapshotState)
        updatedEpoch = try box.decodeIfPresent(Int.self, forKey: .updatedEpoch)
        quotaWindows = try box.value(.quotaWindows, default: [])
        balance = try box.decodeIfPresent(DoubaoPointsBalance.self, forKey: .balance)
        if !isWellFormed {
            throw DecodingError.dataCorruptedError(forKey: .quotaWindows, in: box,
                                                   debugDescription: "Invalid Doubao quota snapshot")
        }
    }

    /// 快照是否自洽：版本和状态认得、窗口最多两个且类型不重复、额度包合法，
    /// 并且「已连接」时确实读到了东西（有窗口或额度包，且有更新时间）。
    private var isWellFormed: Bool {
        guard schemaVersion == 1, Self.knownStatuses.contains(snapshotState) else { return false }
        let kinds = Set(quotaWindows.map(\.windowCode))
        guard quotaWindows.count <= 2, kinds.count == quotaWindows.count, quotaWindows.allSatisfy(\.isPlausible) else { return false }
        if let balance, !balance.isPlausible { return false }
        guard snapshotState == "connected" else { return true }
        return (!quotaWindows.isEmpty || balance != nil) && (updatedEpoch ?? 0) > 0
    }

    /// 只有额度包、没有窗口：界面按点数显示。
    var packageOnly: Bool { quotaWindows.isEmpty && balance?.availablePoints != nil }

    /// 已连接，且读数在现在之前半小时到之后五分钟之间。
    func isRecent(now: Date = Date()) -> Bool {
        guard snapshotState == "connected", let updatedEpoch else { return false }
        let secondsOld = Int(now.timeIntervalSince1970) - updatedEpoch
        return (-300...1800).contains(secondsOld)
    }

    /// 菜单栏和卡片上的一句话：只有额度包时写可用点数，否则逐个写还没重置的窗口。
    var oneLiner: String? {
        guard isRecent() else { return nil }
        if packageOnly, let points = balance?.availablePoints {
            return L("可用额度 %@", Fmt.withCommas(Int(points.rounded())))
        }
        let active = quotaWindows.filter { !$0.resetHasPassed() }.sorted { $0.windowCode < $1.windowCode }
        if active.isEmpty { return nil }
        let pieces = active.map { window -> String in
            let reading = window.underOnePercent
                ? L("已用 <1%")
                : "\(L("剩余")) \(String(format: "%g%%", window.remainingPoints))"
            return "\(window.rowCaption) \(reading)"
        }
        return pieces.joined(separator: " · ")
    }
}

struct DoubaoWorkReport: Codable {
    var periods = DoubaoWorkSpans()
    var dataSource: String?
    var updatedEpoch: Int?
    var quotaSnapshot: DoubaoQuotaSnapshot?

    private enum CodingKeys: String, CodingKey {
        case periods = "ranges", dataSource = "source", updatedEpoch = "updated"
        case quotaSnapshot = "quota"
    }


    private var hasAccountQuota: Bool { quotaSnapshot?.quotaWindows.isEmpty == false || quotaSnapshot?.balance != nil }

    /// 是否有活动按当前快照判断；选中的那个范围本来就可能是 0。
    var hasAnyActivity: Bool {
        hasAccountQuota || TimeSpan.allCases.contains { periods.get($0).sessionCount > 0 }
    }

    static func sessionCaption(for span: TimeSpan) -> String {
        span == .all ? L("累计会话") : L("%@ 新建会话", span.label)
    }

    static var provenanceNote: String { L("仅统计已缓存的 Agent 会话，未提供 Token 用量") }

    var provenanceText: String {
        hasAccountQuota ? L("账号额度来自豆包官网；会话数来自本机缓存，未提供 Token 用量") : Self.provenanceNote
    }
}

extension DoubaoWorkReport {
    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        periods = box.lenient(forKey: .periods, default: DoubaoWorkSpans())
        dataSource = box.lenient(forKey: .dataSource)
        updatedEpoch = box.lenient(forKey: .updatedEpoch)
        quotaSnapshot = box.lenient(forKey: .quotaSnapshot)
    }
}

// MARK: - Devin / MiniMax

/// Devin 的两半互不相干：`ranges` 来自 CLI 自己的会话库，`quota` 来自桌面端启动时写的套餐缓存。
/// 哪一半缺了就是空的，不拿另一半顶。
struct DevinReport: Codable {
    var periods: TokenUsageSpans
    var quotaSnapshot: ProviderQuotaReport

    private enum CodingKeys: String, CodingKey {
        case periods = "ranges", quotaSnapshot = "quota"
    }

    static var empty: DevinReport { DevinReport(periods: .empty, quotaSnapshot: ProviderQuotaReport()) }

    init(periods: TokenUsageSpans, quotaSnapshot: ProviderQuotaReport) {
        self.periods = periods
        self.quotaSnapshot = quotaSnapshot
    }

    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        self.init(periods: box.lenient(forKey: .periods, default: .empty),
                  quotaSnapshot: box.lenient(forKey: .quotaSnapshot, default: ProviderQuotaReport()))
    }
}

/// MiniMax Code 也是两个来源：桌面端本地运行时库的用量 + 用户自愿填 Token Plan Key 后联网查的额度。
typealias MiniMaxReport = DevinReport

// MARK: - 整份用量

/// 写时复制的堆存储。Usage 有三十多个工具字段，全部内联超过 30 KB：每复制一次、每多一个临时值
/// 都要在栈上放一整份，后台线程 512 KB 的栈会被撑爆。放到堆上后 Usage 只剩一排引用，
/// 改哪个字段才复制哪个，对外仍是值语义。
@propertyWrapper
struct HeapBox<Value> {
    private final class Storage {
        var content: Value
        init(_ content: Value) { self.content = content }
    }

    private var storage: Storage

    init(wrappedValue: Value) {
        storage = Storage(wrappedValue)
    }

    var wrappedValue: Value {
        get { storage.content }
        set(replacement) {
            // 独占时原地改，被别处共享时换一份新的，别的副本不受影响。
            if isKnownUniquelyReferenced(&storage) {
                storage.content = replacement
            } else {
                storage = Storage(replacement)
            }
        }
        _modify {
            if !isKnownUniquelyReferenced(&storage) { storage = Storage(storage.content) }
            yield &storage.content
        }
    }
}

extension HeapBox: Decodable where Value: Decodable {
    init(from source: Decoder) throws {
        storage = Storage(try Value(from: source))
    }
}

extension HeapBox: Encodable where Value: Encodable {
    func encode(to encoder: Encoder) throws {
        try storage.content.encode(to: encoder)
    }
}

struct UsageSnapshot: Codable {
    /// 各额度来源的账户指纹（换号检测用）。
    var accountFingerprints: [String: String] = [:]
    @HeapBox var claudeStat: ClaudeReport
    @HeapBox var codexStat: CodexReport
    @HeapBox var geminiStat: GeminiReport
    @HeapBox var grokStat: GrokReport
    @HeapBox var grokBotStat: GrokBotReport
    @HeapBox var doubaoWorkStat: DoubaoWorkReport
    @HeapBox var qoderworkStat: QoderReport
    @HeapBox var qoderStat: QoderIdeReport
    @HeapBox var qodercliStat: QoderReport
    /// Qoder 国内版（~/.qoder-cn），和 Qoder CLI 同格式、单独统计。
    @HeapBox var qodercliCNStat: QoderReport
    @HeapBox var hermesStat: HermesReport
    @HeapBox var zcodeStat: TokenUsageReport
    @HeapBox var mimocodeStat: TokenUsageReport
    @HeapBox var openclawStat: OpenClawReport
    @HeapBox var piStat: TokenUsageReport
    @HeapBox var primeAgentStat: TokenUsageReport
    @HeapBox var workbuddyStat: TokenUsageReport
    @HeapBox var workbuddyAIStat: TokenUsageReport
    @HeapBox var codebuddyStat: TokenUsageReport
    @HeapBox var deepseekHarnessStat: TokenUsageReport
    @HeapBox var opencodeStat: OpenCodeReport
    @HeapBox var qwencodeStat: TokenUsageReport
    @HeapBox var qwenworkStat: QwenWorkQuotaReport
    @HeapBox var kimicodeStat: KimiCodeReport
    @HeapBox var musecodeStat: TokenUsageReport
    @HeapBox var cmdcodeStat: TokenUsageReport
    @HeapBox var copilotStat: TokenUsageReport
    @HeapBox var devinStat: DevinReport
    @HeapBox var minimaxStat: MiniMaxReport
    @HeapBox var antigravityStat: ProviderQuotaReport
    @HeapBox var cursorStat: ProviderQuotaReport
    @HeapBox var zedStat: ProviderQuotaReport
    @HeapBox var sub2apiStat: ProviderQuotaReport
    @HeapBox var zaiStat: ProviderQuotaReport

    private enum CodingKeys: String, CodingKey {
        case accountFingerprints = "quota_identity", claudeStat = "claude", codexStat = "codex"
        case geminiStat = "gemini", grokStat = "grok", grokBotStat = "grok_bot"
        case doubaoWorkStat = "doubaowork", qoderworkStat = "qoderwork", qoderStat = "qoder"
        case qodercliStat = "qodercli", qodercliCNStat = "qodercli_cn", hermesStat = "hermes"
        case zcodeStat = "zcode", mimocodeStat = "mimocode", openclawStat = "openclaw"
        case piStat = "pi", primeAgentStat = "prime_agent", workbuddyStat = "workbuddy"
        case workbuddyAIStat = "workbuddy_ai", codebuddyStat = "codebuddy"
        case deepseekHarnessStat = "deepseek_harness", opencodeStat = "opencode"
        case qwencodeStat = "qwencode", qwenworkStat = "qwenwork", kimicodeStat = "kimicode"
        case musecodeStat = "musecode", cmdcodeStat = "cmdcode", copilotStat = "copilot"
        case devinStat = "devin", minimaxStat = "minimax", antigravityStat = "antigravity"
        case cursorStat = "cursor", zedStat = "zed", sub2apiStat = "sub2api", zaiStat = "zai"
    }


    init(from source: Decoder) throws {
        let box = try source.container(keyedBy: CodingKeys.self)
        accountFingerprints = box.lenient(forKey: .accountFingerprints, default: [:])

        // 会报错的字段按旧版先后解码：几个字段同时坏时，报出来的是同一个错。
        // 主力工具缺了说明数据不完整，整份不收；后来加的工具旧快照里没有就是空的，写坏了照样报错。
        func tokens(_ key: CodingKeys) throws -> TokenUsageReport {
            try box.value(key, default: TokenUsageReport(periods: .empty))
        }
        claudeStat = try box.decode(ClaudeReport.self, forKey: .claudeStat)
        codexStat = try box.decode(CodexReport.self, forKey: .codexStat)
        geminiStat = try box.decode(GeminiReport.self, forKey: .geminiStat)
        grokStat = try box.decode(GrokReport.self, forKey: .grokStat)
        grokBotStat = try box.value(.grokBotStat, default: .empty)
        hermesStat = try box.decode(HermesReport.self, forKey: .hermesStat)
        zcodeStat = try tokens(.zcodeStat)
        mimocodeStat = try tokens(.mimocodeStat)
        openclawStat = try box.decode(OpenClawReport.self, forKey: .openclawStat)
        piStat = try tokens(.piStat)
        primeAgentStat = try tokens(.primeAgentStat)
        workbuddyStat = try tokens(.workbuddyStat)
        workbuddyAIStat = try tokens(.workbuddyAIStat)
        codebuddyStat = try tokens(.codebuddyStat)
        deepseekHarnessStat = try tokens(.deepseekHarnessStat)
        opencodeStat = try box.decode(OpenCodeReport.self, forKey: .opencodeStat)
        qwencodeStat = try tokens(.qwencodeStat)
        kimicodeStat = try box.value(.kimicodeStat, default: KimiCodeReport(periods: .empty))
        musecodeStat = try tokens(.musecodeStat)
        cmdcodeStat = try tokens(.cmdcodeStat)
        copilotStat = try tokens(.copilotStat)
        antigravityStat = try box.value(.antigravityStat, default: ProviderQuotaReport())
        cursorStat = try box.value(.cursorStat, default: ProviderQuotaReport())
        zedStat = try box.value(.zedStat, default: ProviderQuotaReport())
        sub2apiStat = try box.value(.sub2apiStat, default: ProviderQuotaReport())
        zaiStat = try box.value(.zaiStat, default: ProviderQuotaReport())

        // 这几项读不出来就当空的，不连累整份数据；QoderWork 只读自己的键，不拿 Qoder 兜底
        let noQoder = QoderReport(periods: .empty, activeModel: nil)
        doubaoWorkStat = box.lenient(forKey: .doubaoWorkStat, default: DoubaoWorkReport())
        qoderworkStat = box.lenient(forKey: .qoderworkStat, default: noQoder)
        qoderStat = box.lenient(forKey: .qoderStat, default: QoderIdeReport(periods: .empty, activeModel: nil))
        qodercliStat = box.lenient(forKey: .qodercliStat, default: noQoder)
        qodercliCNStat = box.lenient(forKey: .qodercliCNStat, default: noQoder)
        qwenworkStat = box.lenient(forKey: .qwenworkStat, default: QwenWorkQuotaReport())
        devinStat = box.lenient(forKey: .devinStat, default: .empty)
        minimaxStat = box.lenient(forKey: .minimaxStat, default: .empty)
    }
}

extension UsageSnapshot {
    /// 解码 Usage 的唯一入口。编译器会把三十多个工具的解码展开在一个函数里，栈帧有上百 KB，
    /// 所以放到 16 MB 栈的专用线程上做，调用方只等结果。
    static func decode(from data: Data) throws -> UsageSnapshot {
        final class Outcome: @unchecked Sendable { var value: Result<UsageSnapshot, Error>? }
        let outcome = Outcome()
        let finished = DispatchSemaphore(value: 0)
        let worker = Thread {
            outcome.value = Result { try JSONDecoder().decode(UsageSnapshot.self, from: data) }
            finished.signal()
        }
        worker.stackSize = 16 << 20
        worker.start()
        finished.wait()
        return try outcome.value!.get()
    }
}

// MARK: - 共用写法

enum Fmt {
    /// 积分：是整数就写整数，否则留两位小数并去掉末尾多余的 0。
    static func credits(_ n: Double) -> String {
        guard abs(n - n.rounded()) >= 0.000_001 else { return String(format: "%.0f", n) }
        let text = String(format: "%.2f", n)
        let trimmed = text.replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
        return trimmed.hasSuffix(".") ? String(trimmed.dropLast()) : trimmed
    }

    /// 大数分档：数值不小于 `threshold` 就除以 `divisor`、按 `template` 写，档位从大到小排。
    /// 门槛取在四舍五入后会进位的位置，所以不会出现「10000.0万」「1000K」。
    private struct Tier {
        let threshold: Double
        let divisor: Double
        let template: String
    }

    private static let chineseTiers = [
        Tier(threshold: 999_950_000_000, divisor: 1_000_000_000_000, template: "%.1f万亿"), // l10n-ignore
        Tier(threshold: 99_995_000, divisor: 100_000_000, template: "%.1f亿"), // l10n-ignore
        Tier(threshold: 9_995, divisor: 10_000, template: "%.1f万"), // l10n-ignore
    ]
    private static let westernTiers = [
        Tier(threshold: 999_950_000_000, divisor: 1_000_000_000_000, template: "%.1fT"),
        Tier(threshold: 999_950_000, divisor: 1_000_000_000, template: "%.1fB"),
        Tier(threshold: 999_500, divisor: 1_000_000, template: "%.1fM"),
        Tier(threshold: 1_000, divisor: 1_000, template: "%.0fK"),
    ]

    /// token、次数的统一写法：中文用「万 / 亿 / 万亿」（345.6万、2.3亿），其他语言用 K / M / B / T。
    static func compactCount(_ n: Int) -> String {
        let x = Double(n)
        let tier = (Lingo.isChinese ? chineseTiers : westernTiers).first { x >= $0.threshold }
        guard let tier else { return String(format: "%.0f", x) }
        return String(format: tier.template, x / tier.divisor)
    }

    // 下面的格式器都是建好后只读使用，缓存表和千分位格式器共用这把锁。
    private static let guardLock = NSLock()

    private static let commaFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.usesGroupingSeparator = true
        f.groupingSeparator = ","   // 固定逗号，不随语言环境变
        return f
    }()

    /// 千分位精确写法：234,567,890。
    static func withCommas(_ n: Int) -> String {
        guardLock.lock()
        defer { guardLock.unlock() }
        return commaFormatter.string(from: NSNumber(value: n)) ?? String(n)
    }

    /// 同一「格式 + 时区 + 语言环境」只建一个格式器；每次都按当前的时区和语言环境查，运行中切换也会跟着变。
    private static var cachedDateFormatters: [String: DateFormatter] = [:]

    private static func dateFormatter(_ pattern: String) -> DateFormatter {
        let zone = NSTimeZone.default   // 新建 DateFormatter 默认用的就是它
        let locale = Locale.current
        let cacheKey = "\(pattern)|\(zone.identifier)|\(locale.identifier)"
        guardLock.lock()
        defer { guardLock.unlock() }
        if let existing = cachedDateFormatters[cacheKey] { return existing }
        let made = DateFormatter()
        made.dateFormat = pattern
        made.timeZone = zone
        made.locale = locale
        cachedDateFormatters[cacheKey] = made
        return made
    }

    static var ymdFormatter: DateFormatter { dateFormatter("yyyy-MM-dd") }
    static var hmFormatter: DateFormatter { dateFormatter("HH:mm") }
    static var hmsFormatter: DateFormatter { dateFormatter("HH:mm:ss") }
    static var mdFormatter: DateFormatter { dateFormatter("MM-dd") }
    static var mdhmFormatter: DateFormatter { dateFormatter("MM-dd HH:mm") }

    private static func date(_ epoch: Int) -> Date { Date(timeIntervalSince1970: TimeInterval(epoch)) }

    /// 重置时刻写成 `MM-dd HH:mm`；没有就写「?」。
    static func resetStamp(_ epoch: Int?) -> String {
        guard let epoch else { return "?" }
        return mdhmFormatter.string(from: date(epoch))
    }

    /// 当天的时刻只写 `HH:mm`，其他日子同 `reset`（唤醒卡片等共用）。
    static func resetOrTodayTime(_ epoch: Int?) -> String {
        guard let epoch else { return "?" }
        let moment = date(epoch)
        return Calendar.current.isDateInToday(moment) ? hmFormatter.string(from: moment) : resetStamp(epoch)
    }

    static func dayStamp(_ epoch: Int?) -> String {
        guard let epoch else { return "?" }
        return mdFormatter.string(from: date(epoch))
    }

    /// 按系统时区写时刻（Codex 重置卡到期时间等），和额度行的重置时间一致。
    static func localTime(_ epoch: Int) -> String { resetStamp(epoch) }

    /// 重置卡到期列表上的时区说明，如「本地 · GMT+8」。
    static func zoneNote() -> String {
        let tz = TimeZone.current
        let loc = Locale(identifier: AppLanguage.current.rawValue)
        let styles: [NSTimeZone.NameStyle] = [.shortStandard, .generic]
        let name = styles.lazy.compactMap { tz.localizedName(for: $0, locale: loc) }.first ?? tz.identifier
        return L("本地 · %@", name)
    }

    /// 「还有多久 / 多久后用尽」的唯一写法：一天以上 `5d18h`（按小时四舍五入，不会写出 1d24h），
    /// 一小时以上 `2h05m`，其余 `32m`。
    static func span(minutes: Double) -> String {
        let whole = max(0, Int(minutes.rounded()))
        switch whole {
        case 1440...:
            let hours = Int((Double(whole) / 60).rounded())
            return "\(hours / 24)d\(hours % 24)h"
        case 60...:
            return String(format: "%dh%02dm", whole / 60, whole % 60)
        default:
            return "\(whole)m"
        }
    }

    /// 离 `epoch` 还剩多久（最少写 1 分钟）；已经过了返回 nil。
    private static func spanUntil(_ epoch: Int, now: Date) -> String? {
        let left = TimeInterval(epoch) - now.timeIntervalSince1970
        guard left > 0 else { return nil }
        return span(minutes: max(1, left / 60))
    }

    /// 离到期还有多久（重置卡等）；已经过了写「已到期」。
    static func remaining(_ epoch: Int, now: Date = Date()) -> String {
        spanUntil(epoch, now: now) ?? L("已到期")
    }

    /// 离重置还有多久；没有时刻写「—」，已经过了写「即将重置」。
    static func timeLeft(_ epoch: Int?) -> String {
        guard let epoch else { return "—" }
        return spanUntil(epoch, now: Date()) ?? L("即将重置")
    }

    /// 十以上取整，十以下留一位小数。
    private static func trimmed(_ value: Double, suffix: String) -> String {
        String(format: value < 10 ? "%.1f" : "%.0f", value) + suffix
    }

    /// 输出速度：98 tok/s、6.2 tok/s；估算出来的前面加「≈」。
    static func speedText(_ value: Double, estimated: Bool = false) -> String {
        (estimated ? "≈ " : "") + trimmed(value, suffix: " tok/s")
    }

    /// 首字延迟这类秒数：1.4s、12s。
    static func seconds(_ value: Double) -> String { trimmed(value, suffix: "s") }

    /// 毫秒时长：1h5m、3m7s、12s。
    static func durationText(_ ms: Int) -> String {
        let total = ms / 1000
        switch total {
        case 3600...: return "\(total / 3600)h\(total % 3600 / 60)m"
        case 60...: return "\(total / 60)m\(total % 60)s"
        default: return "\(total)s"
        }
    }

    static func priceText(_ x: Double) -> String { String(format: "%g", x) }

    /// 周一到周日的短标签：中文「一…日」，其他语言取系统缩写（Mon / lun. / 月 / 월）。
    static var weekdayInitials: [String] {
        if Lingo.isChinese { return ["一", "二", "三", "四", "五", "六", "日"] } // l10n-ignore
        let probe = DateFormatter()
        probe.locale = Locale(identifier: AppLanguage.current.rawValue)
        guard let fromSunday = probe.shortStandaloneWeekdaySymbols, fromSunday.count == 7 else {
            return ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
        }
        return fromSunday.dropFirst() + [fromSunday[0]]
    }

    /// `yyyy-MM-dd` 写成离今天多远：今天 / 昨天 / N天前 / N周前 / N月前；解不开就原样返回。
    static func agoText(_ iso: String) -> String {
        guard let then = ymdFormatter.date(from: iso) else { return iso }
        let cal = Calendar.current
        let ago = cal.dateComponents([.day], from: cal.startOfDay(for: then), to: cal.startOfDay(for: Date())).day ?? 0
        switch ago {
        case 0: return L("今天")
        case 1: return L("昨天")
        case ...7: return L("%@天前", ago)
        case ...30: return L("%@周前", ago / 7)
        default: return L("%@月前", ago / 30)
        }
    }
}

/// 金额拆成「主」「次」两段，各币种按原币显示、不换汇、不混加：
/// 有美元（或两样都没有）时主段是美元、次段是「+ ¥x」；只有人民币时主段是人民币、次段为 nil。
func nativeMoneyParts(_ usd: Double, _ cny: Double? = nil) -> (primary: String, secondary: String?) {
    // 不到 1 分写「<$0.01」：写 $0.00 会像是没算钱，其实是算了、只是很少
    func write(_ symbol: String, _ amount: Double) -> String {
        if amount > 0 && amount < 0.005 { return "<\(symbol)0.01" }
        return symbol + String(format: "%.2f", amount)
    }
    let yuan = cny ?? 0
    if usd <= 0 && yuan > 0 { return (write("¥", yuan), nil) }
    return (write("$", usd), yuan > 0 ? "+ " + write("¥", yuan) : nil)
}

func nativeMoney(_ usd: Double, _ cny: Double? = nil) -> String {
    let (primary, secondary) = nativeMoneyParts(usd, cny)
    return secondary.map { primary + " " + $0 } ?? primary
}
