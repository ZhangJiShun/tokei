import Foundation

// 采集器输出（last_usage.json、各设备同步快照）的解码模型，以及全 App 共用的数字、时间、金额写法。
// 字段、默认值、坏数据怎么处理全按 docs/app-spec/model.md；改这里先改那一页。

// MARK: - 时间范围

enum RangeKey: String, CaseIterable, Identifiable {
    case yesterday, today, week, lastWeek = "last_week", month, year, all

    /// 界面上能选的范围（不含「全部」）。
    static let displayCases: [RangeKey] = [.today, .yesterday, .week, .lastWeek, .month, .year]

    var id: String { rawValue }

    var label: String {
        switch self {
        case .yesterday: return L("昨日")
        case .today: return L("今日")
        case .week: return L("本周")
        case .lastWeek: return L("上周")
        case .month: return L("本月")
        case .year: return L("本年")
        case .all: return L("全部")
        }
    }
}

/// 能给出「一个范围都没有数据」的区间值。
protocol BlankPeriod {
    static var blank: Self { get }
}

/// 区间表解码时宽容的区间：哪个范围缺了、坏了都当空的，不连累整个工具。
protocol TolerantPeriod: BlankPeriod, Decodable {}

/// 一个工具在各时间范围上的数据。六个常用范围必有；「全部」老数据可能没有，取的时候拿本年顶上。
/// 属性名就是采集器 JSON 的键（last_week 带下划线），全 App 都按这个名字取。
struct PeriodTable<Period: Codable>: Codable {
    var today: Period
    var yesterday: Period
    var week: Period
    var last_week: Period
    var month: Period
    var year: Period
    var all: Period?

    init(today: Period, yesterday: Period, week: Period, last_week: Period,
         month: Period, year: Period, all: Period? = nil) {
        (self.today, self.yesterday, self.week) = (today, yesterday, week)
        (self.last_week, self.month, self.year, self.all) = (last_week, month, year, all)
    }

    /// 工具的区间类型声明了「宽容」时，缺了或坏了的范围各自当空的；否则任何一个常用范围坏了都整体报错。
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        if let tolerant = Period.self as? any TolerantPeriod.Type, let blank = tolerant.blank as? Period {
            self.init(today: box.lenient(forKey: .today, default: blank), yesterday: box.lenient(forKey: .yesterday, default: blank),
                      week: box.lenient(forKey: .week, default: blank), last_week: box.lenient(forKey: .last_week, default: blank),
                      month: box.lenient(forKey: .month, default: blank), year: box.lenient(forKey: .year, default: blank),
                      all: box.lenient(forKey: .all))
            return
        }
        self.init(today: try box.decode(Period.self, forKey: .today),
                  yesterday: try box.decode(Period.self, forKey: .yesterday),
                  week: try box.decode(Period.self, forKey: .week),
                  last_week: try box.decode(Period.self, forKey: .last_week),
                  month: try box.decode(Period.self, forKey: .month),
                  year: try box.decode(Period.self, forKey: .year),
                  all: try box.decodeIfPresent(Period.self, forKey: .all))
    }

    /// 范围对应的存放位置；「全部」不在固定六项里，返回 nil。
    private static func location(of key: RangeKey) -> WritableKeyPath<PeriodTable, Period>? {
        switch key {
        case .today: \.today
        case .yesterday: \.yesterday
        case .week: \.week
        case .lastWeek: \.last_week
        case .month: \.month
        case .year: \.year
        case .all: nil
        }
    }

    /// 取某个范围；「全部」没有数据时拿本年顶上。
    func get(_ key: RangeKey) -> Period {
        if let path = Self.location(of: key) { return self[keyPath: path] }
        return all ?? year
    }

    mutating func set(_ key: RangeKey, _ value: Period) {
        if let path = Self.location(of: key) {
            self[keyPath: path] = value
        } else {
            all = value
        }
    }
}

extension PeriodTable where Period: BlankPeriod {
    /// 六个范围都是空的，没有「全部」。
    init() {
        let blank = Period.blank
        self.init(today: blank, yesterday: blank, week: blank, last_week: blank, month: blank, year: blank)
    }

    static var empty: PeriodTable { PeriodTable() }
}

typealias ClaudeRanges = PeriodTable<ClaudeRange>
typealias CodexRanges = PeriodTable<CodexRange>
typealias GeminiRanges = PeriodTable<GeminiRange>
typealias GrokRanges = PeriodTable<GrokRange>
typealias QoderRanges = PeriodTable<QoderRange>
typealias QoderIdeRanges = PeriodTable<QoderIdeRange>
typealias HermesRanges = PeriodTable<HermesRange>
typealias OpenClawRanges = PeriodTable<OpenClawRange>
typealias TokenUsageRanges = PeriodTable<TokenUsageRange>
typealias DoubaoWorkRanges = PeriodTable<DoubaoWorkRange>

extension QoderRange: BlankPeriod { static var blank: QoderRange { QoderRange() } }
extension QoderIdeRange: BlankPeriod { static var blank: QoderIdeRange { QoderIdeRange() } }
extension TokenUsageRange: BlankPeriod { static var blank: TokenUsageRange { TokenUsageRange() } }
extension DoubaoWorkRange: TolerantPeriod { static var blank: DoubaoWorkRange { DoubaoWorkRange() } }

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
final class PerfStat: Codable, Equatable {
    let tps: Double
    let ttft: Double?
    let n: Int
    let o: Int?
    let g: Double?
    let tn: Int?
    let th: [String: Int]?
    let models: [String: PerfModelStat]?
    let en: Int?
    let estimated: Int?

    init(tps: Double, ttft: Double?, n: Int, o: Int? = nil, g: Double? = nil, tn: Int? = nil,
         th: [String: Int]? = nil, models: [String: PerfModelStat]? = nil, en: Int? = nil,
         estimated: Int? = nil) {
        self.tps = tps; self.ttft = ttft; self.n = n
        self.o = o; self.g = g; self.tn = tn; self.th = th
        self.models = models; self.en = en; self.estimated = estimated
    }

    /// 不分模型的总体读数。
    var overall: PerfModelStat {
        PerfModelStat(tps: tps, ttft: ttft, n: n, o: o, g: g, tn: tn, th: th, en: en, estimated: estimated)
    }

    static func == (lhs: PerfStat, rhs: PerfStat) -> Bool {
        lhs.overall == rhs.overall && lhs.models == rhs.models
    }

    /// 按模型行的显示名找速度。两边的名字出自同一套归并规则，但大小写、标点可能不一样
    /// （GLM-5.3 / glm 5.3），精确找不到时只比字母和数字。
    func model(named name: String) -> PerfModelStat? {
        guard let models else { return nil }
        if let exact = models[name] { return exact }
        let target = Self.matchKey(name)
        return models.first(where: { Self.matchKey($0.key) == target })?.value
    }

    static func matchKey(_ name: String) -> String {
        String(String.UnicodeScalarView(name.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains)))
    }

    /// 两台设备的读数合并：总体和每个模型各自重算（见 `PerfModelStat.merged`），模型取并集。
    static func merged(_ lhs: PerfStat?, _ rhs: PerfStat?) -> PerfStat? {
        guard let lhs, let rhs else { return lhs ?? rhs }
        let combined = (lhs.models ?? [:]).merging(rhs.models ?? [:]) { mine, theirs in mine.merged(with: theirs) }
        let total = lhs.overall.merged(with: rhs.overall)
        return PerfStat(tps: total.tps, ttft: total.ttft, n: total.n, o: total.o, g: total.g, tn: total.tn,
                        th: total.th, models: combined.isEmpty ? nil : combined, en: total.en,
                        estimated: total.estimated)
    }
}

struct PerfModelStat: Codable, Equatable {
    var tps: Double
    var ttft: Double?
    var n: Int
    var o: Int? = nil
    var g: Double? = nil
    var tn: Int? = nil
    var th: [String: Int]? = nil
    var en: Int? = nil
    var estimated: Int? = nil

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
    func merged(with other: PerfModelStat) -> PerfModelStat {
        let totalRequests = n + other.n
        var result = PerfModelStat(tps: 0, ttft: nil, n: totalRequests)
        result.en = Self.sum(en, other.en)
        result.estimated = Self.sum(estimated, other.estimated)

        // 速度：两边都带原料就用「输出合计 ÷ 秒数合计」；旧数据没有原料，只能按请求数加权平均。
        if let o, let g, let otherO = other.o, let otherG = other.g, g + otherG > 0 {
            result.o = o + otherO
            result.g = g + otherG
            result.tps = Self.rounded(Double(o + otherO) / (g + otherG), to: 10)
        } else if totalRequests > 0 {
            let weightedSum = tps * Double(n) + other.tps * Double(other.n)
            result.tps = Self.rounded(weightedSum / Double(totalRequests), to: 10)
        }

        // 首字延迟：两边都有直方图就合并后重取中位数；否则用各自的样本数给两个中位数加权。
        if let th, let otherHist = other.th {
            let histogram = th.merging(otherHist, uniquingKeysWith: +)
            result.th = histogram
            result.tn = histogram.values.reduce(0, +)
            result.ttft = Self.median(histogram)
        } else {
            let mine = tn ?? (ttft == nil ? 0 : n)
            let theirs = other.tn ?? (other.ttft == nil ? 0 : other.n)
            let samples = mine + theirs
            if samples > 0 {
                result.tn = samples
                let weightedSum = (ttft ?? 0) * Double(mine) + (other.ttft ?? 0) * Double(theirs)
                result.ttft = Self.rounded(weightedSum / Double(samples), to: 100)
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
            return 0
        }
        // 偶数个样本取中间两个的平均。
        let middle = (sample(atRank: (population + 1) / 2) + sample(atRank: (population + 2) / 2)) / 2
        return rounded(middle, to: 100)
    }
}

// MARK: - Claude

struct ClaudeModelStat: Codable, Identifiable {
    var name: String
    var `in`: Int
    var out: Int
    var cr: Int
    var cw: Int
    var cost: Double
    /// 单价，美元 / 百万 token：输入、输出、缓存读（老数据没有缓存读单价）。
    var pin: Double
    var pout: Double
    var pcr: Double?
    var web_searches: Int? = nil
    var web_fetches: Int? = nil

    var id: String { name }
    var total: Int { `in` + out + cr + cw }
}

struct ClaudeRange: Codable {
    var hit: Double
    var `in`: Int
    var out: Int
    var cr: Int
    var cw: Int
    var cost: Double
    var models: [ClaudeModelStat] = []
    var sessions: Int = 0
    var perf: PerfStat? = nil

    var tokens: Int { `in` + out + cr + cw }
}

struct ClaudeStat: Codable {
    var ranges: ClaudeRanges
    var session_name: String
    var session_total: Int
    // 额度：5 小时、7 天、Fable 周额度，各自的重置时刻和「读数过期」标记
    var q5: Double?
    var q5_reset: Int?
    var q7: Double?
    var q7_reset: Int?
    var qf: Double?
    var qf_reset: Int?
    var q_updated: Int?
    var q5_stale: Bool?
    var q7_stale: Bool?
    var qf_stale: Bool?
    /// 订阅到期与计费信息：网页信用卡订阅读自桌面缓存，Apple 内购由用户在账号管理里确认。
    var subscription_until: Int?
    var subscription_source: String?
    var billing_type: String?
    var billing_interval: String?
    var subscription_created_at: Int?
    var subscription_details_url: String?
    /// 桌面版轮流登录过多个账号时按账号拆开的额度；上面的 q5/q7… 是最近读到的那个账号。
    var accounts: [ClaudeAccountStat]?
}

/// 一个 Claude 账号（组织）的额度。`number` 是界面上的角标数字（①②…）。
struct ClaudeAccountStat: Codable, Equatable, Identifiable {
    var org: String
    var number: Int
    var live: Bool
    var q5: Double?
    var q5_reset: Int?
    var q7: Double?
    var q7_reset: Int?
    var qf: Double?
    var qf_reset: Int?
    var q_updated: Int?
    var q5_stale: Bool?
    var q7_stale: Bool?
    var qf_stale: Bool?
    /// 设置里手填的账号名（邮箱）和套餐，日志里没有。
    var email: String?
    var plan: String?
    var subscription_until: Int?
    var subscription_source: String?
    var billing_type: String?
    var billing_interval: String?
    var subscription_created_at: Int?
    var subscription_details_url: String?

    var id: String { org }
}

extension Array where Element == ClaudeAccountStat {
    /// 正在登录的排最前，其余按编号：界面上账号的先后都按这个来。
    var liveFirst: [ClaudeAccountStat] {
        sorted { a, b in
            if a.live != b.live { return a.live }
            return a.number < b.number
        }
    }
}

// MARK: - Codex

struct CodexRange: Codable {
    var hit: Double
    var `in`: Int
    var cached: Int
    var out: Int
    var reason: Int
    var cost: Double
    var sessions: Int = 0
    var models: [TokenModelStat] = []
    var perf: PerfStat? = nil

    var tokens: Int { `in` + cached + out }
    /// 账本在原始会话删掉后还会留着 token，所以会话为 0 也可能有用量。
    var hasUsage: Bool { sessions > 0 || [`in`, cached, out, reason].contains { $0 > 0 } }

    init(hit: Double = 0, `in` input: Int = 0, cached: Int = 0, out: Int = 0,
         reason: Int = 0, cost: Double = 0, sessions: Int = 0, models: [TokenModelStat] = []) {
        self.hit = hit
        self.in = input
        self.cached = cached
        self.out = out
        self.reason = reason
        self.cost = cost
        self.sessions = sessions
        self.models = models
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        self.init(hit: try box.value(.hit, default: 0), in: try box.value(.in, default: 0),
                  cached: try box.value(.cached, default: 0), out: try box.value(.out, default: 0),
                  reason: try box.value(.reason, default: 0), cost: try box.value(.cost, default: 0),
                  sessions: try box.value(.sessions, default: 0), models: try box.value(.models, default: []))
        perf = box.lenient(forKey: .perf)
    }
}

struct CodexStat: Codable {
    var ranges: CodexRanges
    /// Luna Reserve 的用量与额度（单独一行，不并进 Codex）。
    var reserveRanges: CodexRanges?
    var reserveQuota: CodexReserveQuota?
    var p5: Double?
    var pw: Double?
    var r5: Int?
    var rw: Int?
    var q_updated: Int?
    var p5_stale: Bool?
    var pw_stale: Bool?
    var plan: String?
    /// 本机登录令牌里的邮箱和订阅到期时间，只给「账号」页显示。
    var account: CodexAccountInfo?
    var reset_cards: CodexResetCards?
    /// 实时额度查询被拒（HTTP 401/403，登录失效）：提前提示重登，不必等自动唤醒失败。
    var auth_expired: Bool?

    enum CodingKeys: String, CodingKey {
        case reserveRanges = "reserve_ranges"
        case reserveQuota = "reserve_quota"
        case ranges, p5, pw, r5, rw, q_updated, p5_stale, pw_stale, plan, account, reset_cards, auth_expired
    }

    var hasQuotaData: Bool {
        p5 != nil || pw != nil || reserveQuota != nil || (reset_cards?.count ?? 0) > 0
    }
}

struct CodexAccountInfo: Codable, Equatable {
    var email: String?
    var subscription_until: Int?
}

struct CodexResetCards: Codable {
    var count: Int
    var expires: [Int]
    var updated: Int?
}

struct CodexReserveQuota: Codable {
    var usedPercent: Double?
    var resetsAt: Int?
    var windowMinutes: Int?
    var plan: String?
    var updated: Int?
    var stale: Bool?

    enum CodingKeys: String, CodingKey {
        case usedPercent = "used_percent", resetsAt = "resets_at", windowMinutes = "window_minutes"
        case plan, updated, stale
    }
}

// MARK: - Gemini

struct GeminiModelStat: Codable, Identifiable {
    var name: String
    var `in`: Int
    var out: Int
    var cached: Int
    var thoughts: Int
    var cost: Double
    /// 单价，美元 / 百万 token：输入、输出、缓存读（老数据没有缓存读单价）。
    var pin: Double
    var pout: Double
    var pcr: Double?

    var id: String { name }
}

struct GeminiRange: Codable {
    var hit: Double
    var `in`: Int
    var out: Int
    var cached: Int
    var thoughts: Int
    var cost: Double
    var models: [GeminiModelStat] = []
    var sessions: Int = 0
    var perf: PerfStat? = nil

    var totalTokens: Int { `in` + out + cached + thoughts }
    var hasUsage: Bool { sessions > 0 || totalTokens > 0 }
}

struct GeminiStat: Codable {
    var ranges: GeminiRanges
}

// MARK: - Grok

struct GrokRange: Codable {
    var tokens: Int
    var hit: Double = 0
    var `in`: Int = 0
    var out: Int = 0
    var cr: Int = 0
    var cw: Int = 0
    var reason: Int = 0
    var cost: Double = 0
    var models: [TokenModelStat] = []
    /// 日志里有逐项用量（输入 / 输出 / 缓存）时为真，否则只有 `tokens`。
    var usage_available: Bool = false
    var usage_calls: Int = 0
    var usage_sessions: Int = 0
    var sessions: Int = 0
    // 会话细节，旧版日志没有
    var turns: Int?
    var tools: Int?
    var duration: Int?
    var ctx_used: Int?
    var ctx_window: Int?
    var ctx: Double?
    var errors: Int?
    var cancellations: Int?
    var ttft: Int?
    var response: Int?
    var perf: PerfStat? = nil

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        tokens = try box.value(.tokens, default: 0)
        hit = try box.value(.hit, default: 0)
        self.in = try box.value(.in, default: 0)
        out = try box.value(.out, default: 0)
        cr = try box.value(.cr, default: 0)
        cw = try box.value(.cw, default: 0)
        reason = try box.value(.reason, default: 0)
        cost = try box.value(.cost, default: 0)
        models = try box.value(.models, default: [])
        usage_available = try box.value(.usage_available, default: false)
        usage_calls = try box.value(.usage_calls, default: 0)
        usage_sessions = try box.value(.usage_sessions, default: 0)
        sessions = try box.value(.sessions, default: 0)
        turns = try box.decodeIfPresent(Int.self, forKey: .turns)
        tools = try box.decodeIfPresent(Int.self, forKey: .tools)
        duration = try box.decodeIfPresent(Int.self, forKey: .duration)
        ctx_used = try box.decodeIfPresent(Int.self, forKey: .ctx_used)
        ctx_window = try box.decodeIfPresent(Int.self, forKey: .ctx_window)
        ctx = try box.decodeIfPresent(Double.self, forKey: .ctx)
        errors = try box.decodeIfPresent(Int.self, forKey: .errors)
        cancellations = try box.decodeIfPresent(Int.self, forKey: .cancellations)
        ttft = try box.decodeIfPresent(Int.self, forKey: .ttft)
        response = try box.decodeIfPresent(Int.self, forKey: .response)
        perf = box.lenient(forKey: .perf)
    }
}

struct GrokProductUsage: Codable, Identifiable {
    var name: String
    var pct: Double?

    var id: String { name }
}

struct GrokStat: Codable {
    var ranges: GrokRanges
    var model: String?
    /// 本周期已用百分比（0–100）与周期重置时刻（epoch 秒）。
    var pct: Double?
    var reset: Int?
    /// 套餐名，如 SuperGrok。
    var plan: String?
    /// 分产品的已用百分比（GrokBuild / Api 等）。
    var products: [GrokProductUsage] = []
    /// week / month。
    var window: String?
    /// 读数来自哪里：log / live / cache。
    var source: String?
    var q_updated: Int?
    var stale: Bool?
    /// 实时查询开着但 Grok 登录已过期：没发请求，显示的是本地日志里的额度。
    var auth_expired: Bool?

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        // 先后与旧版一致：几个字段同时坏时，报出来的是同一个错
        ranges = try box.decode(GrokRanges.self, forKey: .ranges)
        model = try box.decodeIfPresent(String.self, forKey: .model)
        pct = try box.decodeIfPresent(Double.self, forKey: .pct)
        reset = try box.decodeIfPresent(Int.self, forKey: .reset)
        plan = try box.decodeIfPresent(String.self, forKey: .plan)
        products = try box.value(.products, default: [])
        window = try box.decodeIfPresent(String.self, forKey: .window)
        source = try box.decodeIfPresent(String.self, forKey: .source)
        q_updated = try box.decodeIfPresent(Int.self, forKey: .q_updated)
        stale = try box.decodeIfPresent(Bool.self, forKey: .stale)
        auth_expired = try box.decodeIfPresent(Bool.self, forKey: .auth_expired)
    }
}

// MARK: - Qoder 系（CLI、QoderWork、国内版、Grok Bot 本机统计）

struct QoderRange: Codable {
    var `in`: Int = 0
    var out: Int = 0
    var cr: Int = 0
    var cw: Int = 0
    var credits: Double = 0
    var usage_calls: Int = 0
    var usage_available: Bool = false
    var hit: Double = 0
    var models: [TokenModelStat] = []
    var sessions: Int = 0
    var calls: Int = 0
    var sub_agents: Int = 0
    var turns: Int = 0
    var duration: Int = 0
    var ctx: Double = 0
    var tools: Int = 0
    var est: Int = 0
    var perf: PerfStat? = nil

    var totalTokens: Int { `in` + out + cr + cw }

    init(`in` input: Int = 0, out: Int = 0, cr: Int = 0, cw: Int = 0,
         credits: Double = 0, usage_calls: Int = 0, usage_available: Bool = false,
         hit: Double = 0, models: [TokenModelStat] = [],
         sessions: Int = 0, calls: Int = 0, sub_agents: Int = 0,
         turns: Int = 0, duration: Int = 0, ctx: Double = 0,
         tools: Int = 0, est: Int = 0) {
        (self.in, self.out, self.cr, self.cw) = (input, out, cr, cw)
        (self.credits, self.usage_calls, self.usage_available, self.hit) = (credits, usage_calls, usage_available, hit)
        self.models = models
        (self.sessions, self.calls, self.sub_agents, self.turns) = (sessions, calls, sub_agents, turns)
        (self.duration, self.ctx, self.tools, self.est) = (duration, ctx, tools, est)
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        self.init(in: try box.value(.in, default: 0), out: try box.value(.out, default: 0),
                  cr: try box.value(.cr, default: 0), cw: try box.value(.cw, default: 0),
                  credits: try box.value(.credits, default: 0),
                  usage_calls: try box.value(.usage_calls, default: 0),
                  usage_available: try box.value(.usage_available, default: false),
                  hit: try box.value(.hit, default: 0), models: try box.value(.models, default: []),
                  sessions: try box.value(.sessions, default: 0), calls: try box.value(.calls, default: 0),
                  sub_agents: try box.value(.sub_agents, default: 0), turns: try box.value(.turns, default: 0),
                  duration: try box.value(.duration, default: 0), ctx: try box.value(.ctx, default: 0),
                  tools: try box.value(.tools, default: 0), est: try box.value(.est, default: 0))
        perf = box.lenient(forKey: .perf)
    }
}

struct QoderStat: Codable {
    var ranges: QoderRanges
    var model: String?
}

/// Qoder 桌面版：只有输入 / 输出 / 缓存与会话计数，没有成本和速度。
struct QoderIdeRange: Codable {
    var `in`: Int
    var out: Int
    var cached: Int = 0
    var sessions: Int = 0
    var sub_agents: Int = 0
    var calls: Int = 0
    var messages: Int = 0
    var ctx: Double = 0
    var duration: Int = 0

    init(`in` input: Int = 0, out: Int = 0, cached: Int = 0, sessions: Int = 0,
         sub_agents: Int = 0, calls: Int = 0, messages: Int = 0,
         ctx: Double = 0, duration: Int = 0) {
        (self.in, self.out, self.cached) = (input, out, cached)
        (self.sessions, self.sub_agents, self.calls, self.messages) = (sessions, sub_agents, calls, messages)
        (self.ctx, self.duration) = (ctx, duration)
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        self.init(in: try box.value(.in, default: 0), out: try box.value(.out, default: 0),
                  cached: try box.value(.cached, default: 0), sessions: try box.value(.sessions, default: 0),
                  sub_agents: try box.value(.sub_agents, default: 0), calls: try box.value(.calls, default: 0),
                  messages: try box.value(.messages, default: 0), ctx: try box.value(.ctx, default: 0),
                  duration: try box.value(.duration, default: 0))
    }
}

struct QoderIdeStat: Codable {
    var ranges: QoderIdeRanges
    var model: String?
}

// MARK: - 通用 token 类工具（Hermes、OpenClaw 及其余按模型记账的工具）

/// 一个模型一行。身份是 `model_id`，老数据没有就用显示名。
struct TokenModelStat: Codable, Identifiable {
    var modelId: String?
    var name: String
    var tokens: Int?
    var `in`: Int
    var out: Int
    var cr: Int = 0
    var cw: Int = 0
    var reason: Int = 0
    var cost_cny: Double? = nil
    var cost: Double
    var credits: Double = 0
    var pin: Double = 0
    var pout: Double = 0
    var pcr: Double = 0
    /// 这个模型没有公开价、按别的模型估算成本时，参照的那个模型名。
    var pref: String? = nil

    var id: String { modelId ?? name }

    private enum CodingKeys: String, CodingKey {
        case modelId = "model_id"
        case name, tokens, `in`, out, cr, cw, reason, cost_cny, cost, credits, pin, pout, pcr, pref
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        modelId = try box.decodeIfPresent(String.self, forKey: .modelId)
        name = try box.decode(String.self, forKey: .name)
        tokens = try box.decodeIfPresent(Int.self, forKey: .tokens)
        self.in = try box.value(.in, default: 0)
        out = try box.value(.out, default: 0)
        cr = try box.value(.cr, default: 0)
        cw = try box.value(.cw, default: 0)
        reason = try box.value(.reason, default: 0)
        cost = try box.value(.cost, default: 0)
        credits = try box.value(.credits, default: 0)
        cost_cny = try box.decodeIfPresent(Double.self, forKey: .cost_cny)
        pin = try box.value(.pin, default: 0)
        pout = try box.value(.pout, default: 0)
        pcr = try box.value(.pcr, default: 0)
        pref = try box.decodeIfPresent(String.self, forKey: .pref)
    }
}

struct HermesRange: Codable {
    var hit: Double
    var `in`: Int
    var out: Int
    var cr: Int
    var cw: Int
    var reason: Int
    var cost: Double
    var sessions: Int = 0
    var models: [TokenModelStat] = []
    var perf: PerfStat? = nil
}

struct HermesStat: Codable { var ranges: HermesRanges }

struct OpenClawRange: Codable {
    var tasks: Int
    var completed: Int
    var failed: Int
    var hit: Double
    var `in`: Int
    var out: Int
    var cr: Int
    var cw: Int
    var reason: Int = 0
    var cost: Double
    var sessions: Int
    var models: [TokenModelStat]
    var perf: PerfStat? = nil

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        // 任务三项是 OpenClaw 自己的计数，必须有；token 部分缺了按 0
        tasks = try box.decode(Int.self, forKey: .tasks)
        completed = try box.decode(Int.self, forKey: .completed)
        failed = try box.decode(Int.self, forKey: .failed)
        hit = try box.value(.hit, default: 0)
        self.in = try box.value(.in, default: 0)
        out = try box.value(.out, default: 0)
        cr = try box.value(.cr, default: 0)
        cw = try box.value(.cw, default: 0)
        reason = try box.value(.reason, default: 0)
        cost = try box.value(.cost, default: 0)
        sessions = try box.value(.sessions, default: 0)
        models = try box.value(.models, default: [])
        perf = box.lenient(forKey: .perf)
    }
}

struct OpenClawStat: Codable { var ranges: OpenClawRanges }

struct TokenUsageRange: Codable {
    var tokens: Int
    var hit: Double
    var `in`: Int
    var out: Int
    var cr: Int
    var cw: Int
    var reason: Int
    var cost_cny: Double? = nil
    var cost: Double
    var credits: Double
    var requests: Int
    var sessions: Int = 0
    var models: [TokenModelStat] = []
    var coverage: String?
    var perf: PerfStat? = nil

    /// 五项明细之和。
    private var componentSum: Int { `in` + out + cr + cw + reason }
    /// 采集器给了总数就用总数，否则把明细加起来。
    var totalTokens: Int { tokens > 0 ? tokens : componentSum }
    var hasComponents: Bool { componentSum > 0 }

    init(tokens: Int = 0, hit: Double = 0, `in` input: Int = 0, out: Int = 0,
         cr: Int = 0, cw: Int = 0, reason: Int = 0, cost: Double = 0,
         credits: Double = 0, requests: Int = 0, sessions: Int = 0, models: [TokenModelStat] = [],
         coverage: String? = nil) {
        (self.tokens, self.hit) = (tokens, hit)
        (self.in, self.out, self.cr, self.cw, self.reason) = (input, out, cr, cw, reason)
        (self.cost, self.credits, self.requests, self.sessions) = (cost, credits, requests, sessions)
        self.models = models
        self.coverage = coverage
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        tokens = try box.value(.tokens, default: 0)
        hit = try box.value(.hit, default: 0)
        self.in = try box.value(.in, default: 0)
        out = try box.value(.out, default: 0)
        cr = try box.value(.cr, default: 0)
        cw = try box.value(.cw, default: 0)
        reason = try box.value(.reason, default: 0)
        cost = try box.value(.cost, default: 0)
        credits = try box.value(.credits, default: 0)
        cost_cny = try box.decodeIfPresent(Double.self, forKey: .cost_cny)
        requests = try box.value(.requests, default: 0)
        sessions = try box.value(.sessions, default: 0)
        models = try box.value(.models, default: [])
        coverage = try box.decodeIfPresent(String.self, forKey: .coverage)
        perf = box.lenient(forKey: .perf)
    }
}

struct TokenUsageStat: Codable { var ranges: TokenUsageRanges }

/// Kimi Code：本地 token 统计 + 官方额度（5 小时滚动窗口 + 订阅周期）。
/// 接口没给订阅周期的长度，所以只转述它给的重置时刻，不替它给周期起名。
struct KimiCodeStat: Codable {
    var ranges: TokenUsageRanges
    var p5: Double? = nil
    var pw: Double? = nil
    var r5: Int? = nil
    var rw: Int? = nil
    var q_updated: Int? = nil
    var p5_stale: Bool? = nil
    var pw_stale: Bool? = nil
    var plan: String? = nil

    var hasQuota: Bool { p5 != nil || pw != nil }
    var hasStaleQuota: Bool { p5_stale == true || pw_stale == true }
}

// MARK: - QwenWork 额度

/// QwenWork 桌面端报的一个额度分段。`total == 0` 不代表用完：有的套餐只给剩余点数。
struct QwenWorkQuotaSegment: Codable, Identifiable {
    var id = ""
    var kind = ""
    var total: Double?
    var used: Double?
    var remaining: Double?
    var percentage_used: Double?
    var unit: String?
    var renews_at: Int?
    var expires_at: Int?

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        id = try box.value(.id, default: "")
        kind = try box.value(.kind, default: "")
        total = box.lenient(forKey: .total)
        used = box.lenient(forKey: .used)
        remaining = box.lenient(forKey: .remaining)
        percentage_used = box.lenient(forKey: .percentage_used)
        unit = box.lenient(forKey: .unit)
        renews_at = box.lenient(forKey: .renews_at)
        expires_at = box.lenient(forKey: .expires_at)
    }
}

/// 团队 / 共享包：单独显示，永远不加进个人余额。
struct QwenWorkSharedQuota: Codable {
    var total: Double?
    var used: Double?
    var remaining: Double?
    var percentage_used: Double?
    var unit: String?
    var expires_at: Int?

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        total = box.lenient(forKey: .total)
        used = box.lenient(forKey: .used)
        remaining = box.lenient(forKey: .remaining)
        percentage_used = box.lenient(forKey: .percentage_used)
        unit = box.lenient(forKey: .unit)
        expires_at = box.lenient(forKey: .expires_at)
    }
}

struct QwenWorkQuota: Codable {
    var available = false
    var remaining: Double?
    var remaining_pct: Double?
    var exceeded = false
    var is_team = false
    var expires_at: Int?
    var plan_expiration: Int?
    var segments: [QwenWorkQuotaSegment] = []
    var shared: QwenWorkSharedQuota?
    var source: String?
    var updated: Int?
    var stale = false

    init() {}

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        available = box.lenient(forKey: .available, default: false)
        exceeded = box.lenient(forKey: .exceeded, default: false)
        is_team = box.lenient(forKey: .is_team, default: false)
        stale = box.lenient(forKey: .stale, default: false)
        segments = box.lenient(forKey: .segments, default: [])
        remaining = box.lenient(forKey: .remaining)
        remaining_pct = box.lenient(forKey: .remaining_pct)
        expires_at = box.lenient(forKey: .expires_at)
        plan_expiration = box.lenient(forKey: .plan_expiration)
        shared = box.lenient(forKey: .shared)
        source = box.lenient(forKey: .source)
        updated = box.lenient(forKey: .updated)
    }
}

// MARK: - 通用额度（Antigravity、Cursor、Zed、sub2api、z.ai 以及各工具的 quota）

struct ProviderQuotaWindow: Codable, Identifiable {
    var id = ""
    var title = ""
    var used_pct: Double?
    var reset: Int?
    var window_minutes: Int?
    var detail: String?
    var usage_known = true
    var cadence: String?
    var group: String?
    var scope: String?
    var updated: Double?
    var stale: Bool?

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        id = try box.value(.id, default: "")
        title = try box.value(.title, default: id)
        usage_known = box.lenient(forKey: .usage_known, default: true)
        used_pct = box.lenient(forKey: .used_pct)
        reset = box.lenient(forKey: .reset)
        window_minutes = box.lenient(forKey: .window_minutes)
        detail = box.lenient(forKey: .detail)
        cadence = box.lenient(forKey: .cadence)
        group = box.lenient(forKey: .group)
        scope = box.lenient(forKey: .scope)
        updated = box.lenient(forKey: .updated)
        stale = box.lenient(forKey: .stale)
    }
}

struct ProviderQuotaDetail: Codable {
    var label = ""
    var value = ""
    var secondary: String?

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        label = try box.value(.label, default: "")
        value = try box.value(.value, default: "")
        secondary = box.lenient(forKey: .secondary)
    }
}

/// Grok Bot 账号用量的拉取进度：收到多少事件、最新到哪天、从哪天起完整。
struct GrokBotUsageFetch: Codable {
    let status: String
    let reported_events: Int?
    let received_events: Int?
    let latest_day: String?
    let latest_usage: TokenUsageRange?
    let complete_from_day: String?
}

struct ProviderQuotaStat: Codable {
    var available = false
    var status: String?
    var plan: String?
    var account: String?
    var windows: [ProviderQuotaWindow] = []
    var details: [ProviderQuotaDetail] = []
    var usage: TokenUsageStat? = nil
    var usage_fetch: GrokBotUsageFetch?
    var source: String?
    var updated: Int?
    var stale = false

    init() {}

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        available = box.lenient(forKey: .available, default: false)
        stale = box.lenient(forKey: .stale, default: false)
        windows = box.lenient(forKey: .windows, default: [])
        details = box.lenient(forKey: .details, default: [])
        status = box.lenient(forKey: .status)
        plan = box.lenient(forKey: .plan)
        account = box.lenient(forKey: .account)
        usage = box.lenient(forKey: .usage)
        usage_fetch = box.lenient(forKey: .usage_fetch)
        source = box.lenient(forKey: .source)
        updated = box.lenient(forKey: .updated)
    }

    func windowIsStale(_ window: ProviderQuotaWindow) -> Bool {
        stale || window.stale == true
    }

    func windowUpdated(_ window: ProviderQuotaWindow) -> Int? {
        if let own = window.updated { return Int(own) }
        return updated
    }

    /// 能记进额度历史的读数（窗口 id → 剩余百分比）：只收当前有效、用量已知的。
    func remainingByWindow(at date: Date = Date()) -> [String: Double] {
        guard available, !stale else { return [:] }
        let now = Int(date.timeIntervalSince1970)
        var result: [String: Double] = [:]
        for window in windows {
            let usable = !window.id.isEmpty && window.usage_known && !windowIsStale(window)
            guard usable, let used = window.used_pct, used.isFinite, (0...100).contains(used) else { continue }
            if let reset = window.reset, reset <= now { continue }
            result[window.id] = 100 - used
        }
        return result
    }
}

struct OpenCodeStat: Codable {
    var ranges: TokenUsageRanges
    var quota: ProviderQuotaStat?

    /// 只用来看 quota 对象里有没有这两个键。
    private enum QuotaProbe: String, CodingKey { case available, status }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        ranges = try box.decode(TokenUsageRanges.self, forKey: .ranges)
        // 空的 quota 表示没开额度查询；查询失败也会写出 available / status，照常解
        guard let probe = try? box.nestedContainer(keyedBy: QuotaProbe.self, forKey: .quota),
              probe.contains(.available) || probe.contains(.status) else { return }
        quota = try box.decode(ProviderQuotaStat.self, forKey: .quota)
    }
}

/// Grok Bot：本机统计（Qoder 同形的区间）+ 账号额度。
struct GrokBotStat: Codable {
    var ranges: QoderRanges
    var quota: ProviderQuotaStat

    static var empty: GrokBotStat { GrokBotStat(ranges: .empty, quota: ProviderQuotaStat()) }

    init(ranges: QoderRanges, quota: ProviderQuotaStat) {
        self.ranges = ranges
        self.quota = quota
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        self.init(ranges: box.lenient(forKey: .ranges, default: .empty),
                  quota: box.lenient(forKey: .quota, default: ProviderQuotaStat()))
    }
}

// MARK: - Doubao Work

/// 只有缓存下来的 Agent 会话数；没有 token、模型、成本和耗时。
struct DoubaoWorkRange: Codable, Equatable {
    var sessions: Int = 0
    /// 会话 ID（64 位十六进制）。nil = 老快照没带 ID，不知道是哪些会话。
    var session_ids: [String]?

    init(sessions: Int = 0, session_ids: [String]? = nil) {
        self.sessions = max(0, sessions)
        self.session_ids = session_ids.flatMap(Self.normalizedIDs)
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        self.init(sessions: box.lenient(forKey: .sessions, default: 0), session_ids: box.lenient(forKey: .session_ids))
    }

    /// 每个 ID 都是 64 位十六进制才收（转小写、去重、排序）；有一个不合格就整列作废。
    private static func normalizedIDs(_ ids: [String]) -> [String]? {
        let hex = Set("0123456789abcdefABCDEF".utf8)
        guard ids.allSatisfy({ $0.utf8.count == 64 && $0.utf8.allSatisfy(hex.contains) }) else { return nil }
        return Set(ids.map { $0.lowercased() }).sorted()
    }

    /// ID 列表正好对得上会话数时返回集合；对不上（个数不符、没有 ID）返回 nil。
    private var knownIDs: Set<String>? {
        if sessions == 0, session_ids?.isEmpty ?? true { return [] }
        guard let ids = session_ids, ids.count == sessions else { return nil }
        return Set(ids)
    }

    /// 两台设备的会话合并。云端缓存会互相重叠，所以两边 ID 都完整才能取并集，否则只能取较大的那个数。
    func merged(with other: DoubaoWorkRange) -> DoubaoWorkRange {
        guard let ours = knownIDs, let theirs = other.knownIDs else {
            return DoubaoWorkRange(sessions: max(sessions, other.sessions))
        }
        let combined = ours.union(theirs)
        return DoubaoWorkRange(sessions: combined.count, session_ids: Array(combined))
    }
}

struct DoubaoWorkQuotaWindow: Codable, Equatable {
    let window_type: Int
    let used_percent: Double
    let start_time_ms: Int64
    let end_time_ms: Int64
    let less_than_one_percent: Bool

    /// 公元 3000 年，比它还晚的时刻一定是坏数据。
    static let latestMillis: Int64 = 32_503_680_000_000

    /// 类型只认 1（当前时段）和 2（周）；百分比有限且在 0…100；时间不能为负、不能晚于 `latestMillis`，
    /// 有结束时间时不能早于开始时间。
    var isValid: Bool {
        let knownType = (1...2).contains(window_type)
        let percentOK = used_percent.isFinite && (0...100).contains(used_percent)
        let timesOK = start_time_ms >= 0 && (0...Self.latestMillis).contains(end_time_ms)
        let ordered = end_time_ms == 0 || end_time_ms >= start_time_ms
        return knownType && percentOK && timesOK && ordered
    }

    var remaining: Double { 100 - used_percent }
    /// 和 Claude、Codex 同一套叫法：当前时段 = 5h，另一个 = 周（`QuotaDialBuilder` 的窗口 id 同此）。
    var windowID: String { window_type == 1 ? "5h" : "week" }
    var label: String { window_type == 1 ? "5h" : L("周") }
    var reset: Int? { end_time_ms > 0 ? Int(end_time_ms / 1000) : nil }

    func hasReset(now: Date = Date()) -> Bool {
        guard let reset else { return false }
        return reset <= Int(now.timeIntervalSince1970)
    }
}

/// 豆包「免费体验 / 创作额度包 / 活动赠送」这类按点数计的额度包（官网 `quota_balance_overview`）。
/// 没有「5 小时 / 每周」窗口，菜单栏和卡片写可用点数。
struct DoubaoWorkQuotaBalance: Codable, Equatable {
    struct Summary: Codable, Equatable {
        /// 1 = 套餐，2 = 创作额度包，3 = 赠送（官网 `QuotaBalanceCategory`）。
        let category: Int
        let remaining: Double
    }

    struct Item: Codable, Equatable {
        let name: String
        let category: Int
        let used: Double?
        let total: Double?
        let used_percent: Double?
        let end_time_ms: Int64
        /// 1 = 到点重置，2 = 到点作废（官网 `QuotaBalanceTimeType`）。
        let time_type: Int

        /// 名字不超过 40 个字；点数缺着可以，写了就得是非负有限数；百分比在 0…100；到期时间在合理范围内。
        var isValid: Bool {
            func sane(_ points: Double?) -> Bool { points.map { $0.isFinite && $0 >= 0 } ?? true }
            let percentSane = used_percent.map { $0.isFinite && (0...100).contains($0) } ?? true
            let expirySane = (0...DoubaoWorkQuotaWindow.latestMillis).contains(end_time_ms)
            return name.count <= 40 && expirySane && sane(used) && sane(total) && percentSane
        }

        /// 到期（或重置）时刻，epoch 秒；没写时间为 nil。
        var end: Int? { end_time_ms > 0 ? Int(end_time_ms / 1000) : nil }

        /// 剩余点数：给了已用就是「总量 − 已用」，只给了百分比就按总量折算；没有总量算不出。
        var remaining: Double? {
            guard let total else { return nil }
            if let used { return max(0, total - used) }
            return used_percent.map { total * (100 - $0) / 100 }
        }

        /// 剩余比例 0…100（画条用）：能算出点数就按点数，否则退回「100 − 已用百分比」。
        var remainingPercent: Double? {
            if let total, total > 0, let points = remaining { return min(100, max(0, points / total * 100)) }
            return used_percent.map { 100 - $0 }
        }

        var displayName: String {
            name.isEmpty ? DoubaoWorkQuotaBalance.categoryName(category) ?? L("额度包") : name
        }
    }

    let total: Double?
    let summaries: [Summary]
    let items: [Item]
    let has_more: Bool

    /// 总数和各类汇总都是非负有限数，汇总最多 8 类、额度包最多 20 个；总数和额度包至少得有一样。
    var isValid: Bool {
        let totalSane = total.map { $0.isFinite && $0 >= 0 } ?? true
        let summariesSane = summaries.count <= 8 && summaries.allSatisfy { $0.remaining.isFinite && $0.remaining >= 0 }
        let itemsSane = items.count <= 20 && items.allSatisfy(\.isValid)
        let hasContent = total != nil || !items.isEmpty
        return totalSane && summariesSane && itemsSane && hasContent
    }

    static func categoryName(_ category: Int) -> String? {
        [1: L("套餐"), 2: L("创作包"), 3: L("赠送")][category]
    }

    /// 可用点数合计：官网给了总数就用它，否则把各包剩余加起来；都没有为 nil。
    var available: Double? {
        if let total { return total }
        let perPackage = items.compactMap(\.remaining)
        return perPackage.isEmpty ? nil : perPackage.reduce(0, +)
    }

    /// 剩余 / 已发放（0…100），菜单栏细条的长度。已发放 = 可用 + 各包已用。
    var remainingPercent: Double? {
        guard let available else { return nil }
        let issued = available + items.compactMap(\.used).reduce(0, +)
        if issued <= 0 { return nil }
        return min(100, max(0, available / issued * 100))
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
        guard let available else { return nil }
        let ordered = itemsByExpiry
        let shown = ordered.prefix(limit).compactMap(\.remaining).reduce(0, +)
        let leftover = available - shown
        let somethingHidden = ordered.count > limit || has_more
        return somethingHidden && leftover >= 1 ? leftover : nil
    }

    /// 各类汇总写成一句，如「套餐 7,200 · 赠送 7,243」；没有认得的类别为 nil。
    var summaryText: String? {
        let pieces = summaries.compactMap { entry -> String? in
            Self.categoryName(entry.category).map { "\($0) \(Fmt.grouped(Int(entry.remaining.rounded())))" }
        }
        return pieces.isEmpty ? nil : pieces.joined(separator: " · ")
    }
}

struct DoubaoWorkQuota: Codable {
    var version = 1
    var status: String
    var updated: Int?
    var windows: [DoubaoWorkQuotaWindow]
    var balance: DoubaoWorkQuotaBalance?

    private static let knownStatuses: Set<String> = ["connected", "login_required", "unavailable"]

    init(status: String, updated: Int? = nil, windows: [DoubaoWorkQuotaWindow] = [],
         balance: DoubaoWorkQuotaBalance? = nil) {
        self.status = status
        self.updated = updated
        self.windows = windows
        self.balance = balance
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        version = try box.decode(Int.self, forKey: .version)
        status = try box.decode(String.self, forKey: .status)
        updated = try box.decodeIfPresent(Int.self, forKey: .updated)
        windows = try box.value(.windows, default: [])
        balance = try box.decodeIfPresent(DoubaoWorkQuotaBalance.self, forKey: .balance)
        if !isWellFormed {
            throw DecodingError.dataCorruptedError(forKey: .windows, in: box,
                                                   debugDescription: "Invalid Doubao quota snapshot")
        }
    }

    /// 快照是否自洽：版本和状态认得、窗口最多两个且类型不重复、额度包合法，
    /// 并且「已连接」时确实读到了东西（有窗口或额度包，且有更新时间）。
    private var isWellFormed: Bool {
        guard version == 1, Self.knownStatuses.contains(status) else { return false }
        let kinds = Set(windows.map(\.window_type))
        guard windows.count <= 2, kinds.count == windows.count, windows.allSatisfy(\.isValid) else { return false }
        if let balance, !balance.isValid { return false }
        guard status == "connected" else { return true }
        return (!windows.isEmpty || balance != nil) && (updated ?? 0) > 0
    }

    /// 只有额度包、没有窗口：界面按点数显示。
    var packageOnly: Bool { windows.isEmpty && balance?.available != nil }

    /// 已连接，且读数在现在之前半小时到之后五分钟之间。
    func isFresh(now: Date = Date()) -> Bool {
        guard status == "connected", let updated else { return false }
        let secondsOld = Int(now.timeIntervalSince1970) - updated
        return (-300...1800).contains(secondsOld)
    }

    /// 菜单栏和卡片上的一句话：只有额度包时写可用点数，否则逐个写还没重置的窗口。
    var summary: String? {
        guard isFresh() else { return nil }
        if packageOnly, let points = balance?.available {
            return L("可用额度 %@", Fmt.grouped(Int(points.rounded())))
        }
        let active = windows.filter { !$0.hasReset() }.sorted { $0.window_type < $1.window_type }
        if active.isEmpty { return nil }
        let pieces = active.map { window -> String in
            let reading = window.less_than_one_percent
                ? L("已用 <1%")
                : "\(L("剩余")) \(String(format: "%g%%", window.remaining))"
            return "\(window.label) \(reading)"
        }
        return pieces.joined(separator: " · ")
    }
}

struct DoubaoWorkStat: Codable {
    var ranges = DoubaoWorkRanges()
    var source: String?
    var updated: Int?
    var quota: DoubaoWorkQuota?

    init() {}

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        ranges = box.lenient(forKey: .ranges, default: DoubaoWorkRanges())
        source = box.lenient(forKey: .source)
        updated = box.lenient(forKey: .updated)
        quota = box.lenient(forKey: .quota)
    }

    private var hasAccountQuota: Bool { quota?.windows.isEmpty == false || quota?.balance != nil }

    /// 是否有活动按当前快照判断；选中的那个范围本来就可能是 0。
    var hasActivity: Bool {
        hasAccountQuota || RangeKey.allCases.contains { ranges.get($0).sessions > 0 }
    }

    static func activityLabel(for range: RangeKey) -> String {
        range == .all ? L("累计会话") : L("%@ 新建会话", range.label)
    }

    static var sourceCaption: String { L("仅统计已缓存的 Agent 会话，未提供 Token 用量") }

    var displaySourceCaption: String {
        hasAccountQuota ? L("账号额度来自豆包官网；会话数来自本机缓存，未提供 Token 用量") : Self.sourceCaption
    }
}

// MARK: - Devin / MiniMax

/// Devin 的两半互不相干：`ranges` 来自 CLI 自己的会话库，`quota` 来自桌面端启动时写的套餐缓存。
/// 哪一半缺了就是空的，不拿另一半顶。
struct DevinStat: Codable {
    var ranges: TokenUsageRanges
    var quota: ProviderQuotaStat

    static var empty: DevinStat { DevinStat(ranges: .empty, quota: ProviderQuotaStat()) }

    init(ranges: TokenUsageRanges, quota: ProviderQuotaStat) {
        self.ranges = ranges
        self.quota = quota
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        self.init(ranges: box.lenient(forKey: .ranges, default: .empty),
                  quota: box.lenient(forKey: .quota, default: ProviderQuotaStat()))
    }
}

/// MiniMax Code 也是两个来源：桌面端本地运行时库的用量 + 用户自愿填 Token Plan Key 后联网查的额度。
typealias MiniMaxStat = DevinStat

// MARK: - 整份用量

/// 写时复制的堆存储。Usage 有三十多个工具字段，全部内联超过 30 KB：每复制一次、每多一个临时值
/// 都要在栈上放一整份，后台线程 512 KB 的栈会被撑爆。放到堆上后 Usage 只剩一排引用，
/// 改哪个字段才复制哪个，对外仍是值语义。
@propertyWrapper
struct Boxed<Value> {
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
        set {
            // 独占时原地改，被别处共享时换一份新的，别的副本不受影响。
            if isKnownUniquelyReferenced(&storage) {
                storage.content = newValue
            } else {
                storage = Storage(newValue)
            }
        }
        _modify {
            if !isKnownUniquelyReferenced(&storage) { storage = Storage(storage.content) }
            yield &storage.content
        }
    }
}

extension Boxed: Decodable where Value: Decodable {
    init(from decoder: Decoder) throws {
        storage = Storage(try Value(from: decoder))
    }
}

extension Boxed: Encodable where Value: Encodable {
    func encode(to encoder: Encoder) throws {
        try storage.content.encode(to: encoder)
    }
}

struct Usage: Codable {
    /// 各额度来源的账户指纹（换号检测用）。
    var quotaIdentity: [String: String] = [:]
    @Boxed var claude: ClaudeStat
    @Boxed var codex: CodexStat
    @Boxed var gemini: GeminiStat
    @Boxed var grok: GrokStat
    @Boxed var grokBot: GrokBotStat
    @Boxed var doubaoWork: DoubaoWorkStat
    @Boxed var qoderwork: QoderStat
    @Boxed var qoder: QoderIdeStat
    @Boxed var qodercli: QoderStat
    /// Qoder 国内版（~/.qoder-cn），和 Qoder CLI 同格式、单独统计。
    @Boxed var qodercliCN: QoderStat
    @Boxed var hermes: HermesStat
    @Boxed var zcode: TokenUsageStat
    @Boxed var mimocode: TokenUsageStat
    @Boxed var openclaw: OpenClawStat
    @Boxed var pi: TokenUsageStat
    @Boxed var prime_agent: TokenUsageStat
    @Boxed var workbuddy: TokenUsageStat
    @Boxed var workbuddyAI: TokenUsageStat
    @Boxed var codebuddy: TokenUsageStat
    @Boxed var deepseekHarness: TokenUsageStat
    @Boxed var opencode: OpenCodeStat
    @Boxed var qwencode: TokenUsageStat
    @Boxed var qwenwork: QwenWorkQuota
    @Boxed var kimicode: KimiCodeStat
    @Boxed var musecode: TokenUsageStat
    @Boxed var cmdcode: TokenUsageStat
    @Boxed var copilot: TokenUsageStat
    @Boxed var devin: DevinStat
    @Boxed var minimax: MiniMaxStat
    @Boxed var antigravity: ProviderQuotaStat
    @Boxed var cursor: ProviderQuotaStat
    @Boxed var zed: ProviderQuotaStat
    @Boxed var sub2api: ProviderQuotaStat
    @Boxed var zai: ProviderQuotaStat

    enum CodingKeys: String, CodingKey {
        case quotaIdentity = "quota_identity"
        case grokBot = "grok_bot"
        case doubaoWork = "doubaowork"
        case qodercliCN = "qodercli_cn"
        case workbuddyAI = "workbuddy_ai"
        case deepseekHarness = "deepseek_harness"
        case claude, codex, gemini, grok, hermes, openclaw, opencode
        case qoder, qoderwork, qodercli, zcode, mimocode, pi, prime_agent, workbuddy, codebuddy
        case qwencode, qwenwork, kimicode, musecode, cmdcode, copilot, devin, minimax
        case antigravity, cursor, zed, sub2api, zai
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        quotaIdentity = box.lenient(forKey: .quotaIdentity, default: [:])

        // 会报错的字段按旧版先后解码：几个字段同时坏时，报出来的是同一个错。
        // 主力工具缺了说明数据不完整，整份不收；后来加的工具旧快照里没有就是空的，写坏了照样报错。
        func tokens(_ key: CodingKeys) throws -> TokenUsageStat {
            try box.value(key, default: TokenUsageStat(ranges: .empty))
        }
        claude = try box.decode(ClaudeStat.self, forKey: .claude)
        codex = try box.decode(CodexStat.self, forKey: .codex)
        gemini = try box.decode(GeminiStat.self, forKey: .gemini)
        grok = try box.decode(GrokStat.self, forKey: .grok)
        grokBot = try box.value(.grokBot, default: .empty)
        hermes = try box.decode(HermesStat.self, forKey: .hermes)
        zcode = try tokens(.zcode)
        mimocode = try tokens(.mimocode)
        openclaw = try box.decode(OpenClawStat.self, forKey: .openclaw)
        pi = try tokens(.pi)
        prime_agent = try tokens(.prime_agent)
        workbuddy = try tokens(.workbuddy)
        workbuddyAI = try tokens(.workbuddyAI)
        codebuddy = try tokens(.codebuddy)
        deepseekHarness = try tokens(.deepseekHarness)
        opencode = try box.decode(OpenCodeStat.self, forKey: .opencode)
        qwencode = try tokens(.qwencode)
        kimicode = try box.value(.kimicode, default: KimiCodeStat(ranges: .empty))
        musecode = try tokens(.musecode)
        cmdcode = try tokens(.cmdcode)
        copilot = try tokens(.copilot)
        antigravity = try box.value(.antigravity, default: ProviderQuotaStat())
        cursor = try box.value(.cursor, default: ProviderQuotaStat())
        zed = try box.value(.zed, default: ProviderQuotaStat())
        sub2api = try box.value(.sub2api, default: ProviderQuotaStat())
        zai = try box.value(.zai, default: ProviderQuotaStat())

        // 这几项读不出来就当空的，不连累整份数据；QoderWork 只读自己的键，不拿 Qoder 兜底
        let noQoder = QoderStat(ranges: .empty, model: nil)
        doubaoWork = box.lenient(forKey: .doubaoWork, default: DoubaoWorkStat())
        qoderwork = box.lenient(forKey: .qoderwork, default: noQoder)
        qoder = box.lenient(forKey: .qoder, default: QoderIdeStat(ranges: .empty, model: nil))
        qodercli = box.lenient(forKey: .qodercli, default: noQoder)
        qodercliCN = box.lenient(forKey: .qodercliCN, default: noQoder)
        qwenwork = box.lenient(forKey: .qwenwork, default: QwenWorkQuota())
        devin = box.lenient(forKey: .devin, default: .empty)
        minimax = box.lenient(forKey: .minimax, default: .empty)
    }
}

extension Usage {
    /// 解码 Usage 的唯一入口。编译器会把三十多个工具的解码展开在一个函数里，栈帧有上百 KB，
    /// 所以放到 16 MB 栈的专用线程上做，调用方只等结果。
    static func decode(from data: Data) throws -> Usage {
        final class Outcome: @unchecked Sendable { var value: Result<Usage, Error>? }
        let outcome = Outcome()
        let finished = DispatchSemaphore(value: 0)
        let worker = Thread {
            outcome.value = Result { try JSONDecoder().decode(Usage.self, from: data) }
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
    static func human(_ n: Int) -> String {
        let x = Double(n)
        let tier = (L10n.isChinese ? chineseTiers : westernTiers).first { x >= $0.threshold }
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
    static func grouped(_ n: Int) -> String {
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
    static func reset(_ epoch: Int?) -> String {
        guard let epoch else { return "?" }
        return mdhmFormatter.string(from: date(epoch))
    }

    /// 当天的时刻只写 `HH:mm`，其他日子同 `reset`（唤醒卡片等共用）。
    static func resetOrTodayTime(_ epoch: Int?) -> String {
        guard let epoch else { return "?" }
        let moment = date(epoch)
        return Calendar.current.isDateInToday(moment) ? hmFormatter.string(from: moment) : reset(epoch)
    }

    static func day(_ epoch: Int?) -> String {
        guard let epoch else { return "?" }
        return mdFormatter.string(from: date(epoch))
    }

    /// 按系统时区写时刻（Codex 重置卡到期时间等），和额度行的重置时间一致。
    static func localTime(_ epoch: Int) -> String { reset(epoch) }

    /// 重置卡到期列表上的时区说明，如「本地 · GMT+8」。
    static func localTimeZoneCaption() -> String {
        let zone = TimeZone.current
        let locale = Locale(identifier: AppLanguage.current.rawValue)
        let label = [NSTimeZone.NameStyle.shortStandard, .generic]
            .lazy.compactMap { zone.localizedName(for: $0, locale: locale) }.first ?? zone.identifier
        return L("本地 · %@", label)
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
    static func countdown(_ epoch: Int?) -> String {
        guard let epoch else { return "—" }
        return spanUntil(epoch, now: Date()) ?? L("即将重置")
    }

    /// 十以上取整，十以下留一位小数。
    private static func trimmed(_ value: Double, suffix: String) -> String {
        String(format: value < 10 ? "%.1f" : "%.0f", value) + suffix
    }

    /// 输出速度：98 tok/s、6.2 tok/s；估算出来的前面加「≈」。
    static func tps(_ value: Double, estimated: Bool = false) -> String {
        (estimated ? "≈ " : "") + trimmed(value, suffix: " tok/s")
    }

    /// 首字延迟这类秒数：1.4s、12s。
    static func seconds(_ value: Double) -> String { trimmed(value, suffix: "s") }

    /// 毫秒时长：1h5m、3m7s、12s。
    static func duration(_ ms: Int) -> String {
        let total = ms / 1000
        switch total {
        case 3600...: return "\(total / 3600)h\(total % 3600 / 60)m"
        case 60...: return "\(total / 60)m\(total % 60)s"
        default: return "\(total)s"
        }
    }

    static func price(_ x: Double) -> String { String(format: "%g", x) }

    /// 周一到周日的短标签：中文「一…日」，其他语言取系统缩写（Mon / lun. / 月 / 월）。
    static var weekdayLabels: [String] {
        if L10n.isChinese { return ["一", "二", "三", "四", "五", "六", "日"] } // l10n-ignore
        let probe = DateFormatter()
        probe.locale = Locale(identifier: AppLanguage.current.rawValue)
        guard let fromSunday = probe.shortStandaloneWeekdaySymbols, fromSunday.count == 7 else {
            return ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
        }
        return fromSunday.dropFirst() + [fromSunday[0]]
    }

    /// `yyyy-MM-dd` 写成离今天多远：今天 / 昨天 / N天前 / N周前 / N月前；解不开就原样返回。
    static func relativeDate(_ iso: String) -> String {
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
