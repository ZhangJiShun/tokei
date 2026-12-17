import Combine
import Foundation

/// 趋势图里的一根柱：某一天各工具的 token / 积分（来自账本，旧会话被 CLI 清掉也不会变少）。
struct QuotaDailyPoint: Identifiable, Codable {
    /// 日期，`yyyy-MM-dd`。
    let day: String
    /// 早期采集器只给这三个固定字段；新版按工具 id 放进 `byTool`，这三个只在读老缓存时兜底。
    private(set) var legacyClaude = 0
    private(set) var legacyCodex = 0
    private(set) var legacyGrok = 0
    /// 当天各工具的 token，键是工具 id（采集器 _QUOTA_TREND_TOOLS）；新增工具不必再加字段。
    private(set) var byTool: [String: Int]?
    /// 当天各工具的积分，只有按积分计费的工具才会出现。
    private(set) var creditsByTool: [String: Double]?

    var id: String { day }

    private enum CodingKeys: String, CodingKey {
        case day = "d", legacyClaude = "c", legacyCodex = "x", legacyGrok = "g"
        case byTool = "t", creditsByTool = "cr"
    }

    /// 除了日期，哪个字段缺都当作没有：老缓存没有按工具的字段，新缓存也可能没有老的三个。
    init(from decoder: Decoder) throws {
        let keyed = try decoder.container(keyedBy: CodingKeys.self)
        day = try keyed.decode(String.self, forKey: .day)
        legacyClaude = try keyed.decodeIfPresent(Int.self, forKey: .legacyClaude) ?? 0
        legacyCodex = try keyed.decodeIfPresent(Int.self, forKey: .legacyCodex) ?? 0
        legacyGrok = try keyed.decodeIfPresent(Int.self, forKey: .legacyGrok) ?? 0
        byTool = try keyed.decodeIfPresent([String: Int].self, forKey: .byTool)
        creditsByTool = try keyed.decodeIfPresent([String: Double].self, forKey: .creditsByTool)
    }

    /// 某工具当天的 token：有按工具的记录就用它，没有再看老的固定字段。
    func tokens(for tool: String) -> Int {
        if let direct = byTool?[tool] { return direct }
        switch tool {
        case "claude": return legacyClaude
        case "codex": return legacyCodex
        case "grok": return legacyGrok
        default: return 0
        }
    }

    func credits(for tool: String) -> Double { creditsByTool?[tool] ?? 0 }

    /// 当天合计：只算趋势图里会画出来的工具。
    var total: Int {
        ActivityTool.trendTools.map { tokens(for: $0.id) }.reduce(0, +)
    }
}

/// 一个额度周期，指相邻两次「余量回到 100%」之间的那段时间；token 已合并所有设备。
struct QuotaCycle: Identifiable, Codable {
    // 归属
    var toolID: String = ""
    /// 窗口类型，目前只有 "month" 有特殊含义，其余按周额度处理。
    var windowKind: String?
    /// 同一工具下有多个额度池（如 Antigravity 的各档位）时，池的稳定 id 与展示名。
    var windowID: String?
    var windowTitle: String?
    /// 多账号的 Claude：周期属于哪个账号（组织 ID）；其他情况为空。
    var account: String?
    /// 读数来源范围（如 "local" 表示只统计了本机）。
    var usageScope: String?

    // 时间范围（Unix 秒）
    let start: Int
    let end: Int
    /// 是否为进行中的周期。
    let current: Bool

    // 用量
    var tokens: Int = 0
    /// 按 API 价折算的美元成本；老版脚本写的缓存里没有。
    var apiCost: Double?
    /// 百分比读数（0–100）。
    var usedPct: Double?
    /// 各设备的 token。
    let devices: [String: Int]
    /// token 是否只是近似值。
    let approx: Bool
    /// 周期边界落在换号记录之前时，没法把 token 准确分给该账号，这里为 false。
    let tokensKnownFlag: Bool?

    // 外推资格
    var projectionAvailable: Bool?
    /// 读数是缓存里上次确认的（而不是这次实时读到的），值为当时的时间戳。
    var cachedReadingAt: Int?

    private enum CodingKeys: String, CodingKey {
        case toolID = "tool", windowKind = "window", windowID = "window_id", windowTitle = "window_title"
        case account, usageScope = "usage_scope"
        case start, end, current
        case tokens, apiCost = "cost", usedPct = "used_pct", devices, approx, tokensKnownFlag = "tokens_known"
        case projectionAvailable = "projection_available", cachedReadingAt = "cached_reading_at"
    }

    var id: String { [toolID, account ?? "", windowID ?? "", String(start)].joined(separator: "-") }
    var isMonthly: Bool { windowKind == "month" }
    var tokensKnown: Bool { tokensKnownFlag ?? true }

    /// 周期实际跨了多少天（重新对齐会把周期截短，月窗口本身也长短不一，所以照实显示）。
    var durationDays: Double { (Double(end) - Double(start)) / 86_400 }

    /// 可以拿来外推的已用百分比。要求：是实时读数、没被标成不可外推、落在 (0, 100]；
    /// 除 Antigravity 外还得至少 3%，样本太少外推会很不准。
    private var extrapolationBase: Double? {
        guard cachedReadingAt == nil, projectionAvailable != false,
              let pct = usedPct, pct.isFinite, pct > 0, pct <= 100 else { return nil }
        let minimum = toolID == "antigravity" ? 0 : 3.0
        return pct >= minimum ? pct : nil
    }

    /// 按目前的比例推算用满整个额度大约要多少 token。
    var fullQuotaTokens: Int? {
        guard let pct = extrapolationBase, tokens > 0 else { return nil }
        let full = Double(tokens) / pct * 100
        return full.isFinite && full < Double(Int.max) ? Int(full) : nil
    }

    /// 同样的比例推算用满时按 API 价折算的成本。
    var fullQuotaCost: Double? {
        guard let pct = extrapolationBase, let spent = apiCost, spent.isFinite, spent > 0 else { return nil }
        let full = spent / pct * 100
        return full.isFinite ? full : nil
    }

    /// 成本的展示文字，如 "$12.50"；没有成本或数值不合法时为空。
    var costLabel: String? { dollarText }

    private var dollarText: String? {
        guard let amount = apiCost, amount.isFinite, amount >= 0 else { return nil }
        return String(format: "$%.2f", amount)
    }

    /// 各设备的 token，用量为 0 的不列，多的排前面。
    var perDevice: [(name: String, tokens: Int)] {
        let used = devices.filter { $0.value > 0 }
        return used.keys.sorted { used[$0]! > used[$1]! }.map { (name: $0, tokens: used[$0]!) }
    }
}

/// 采集器 `--quota-detail` 的整体输出，也是落盘缓存的格式。
struct QuotaDetailPayload {
    let daily: [QuotaDailyPoint]
    var cycles: Array<QuotaCycle>
    /// 参与统计的设备名，以及缺数据的设备名。
    let devices: [String]
    let missing: [String]
    /// 生成这份数据的时间（Unix 秒）。
    let now: Int

    /// 找到与一条额度读数对应的进行中周期。结束时间允许差 120 秒（与采集器的重置抖动容差一致）；
    /// 已经过期的周期不能配给新读数。
    func currentCycle(for tool: String, account: String? = nil, windowID: String? = nil,
                      endingAt reset: Int?,
                      at moment: Int = Int(Date().timeIntervalSince1970)) -> QuotaCycle? {
        guard let reset, reset > moment else { return nil }
        let tolerance = 120
        return cycles.first { item in
            guard item.toolID == tool, item.account == account, item.current else { return false }
            if let windowID, item.windowID != windowID { return false }
            return item.start <= moment && item.end > moment && abs(item.end - reset) <= tolerance
        }
    }
}

/// 额度周期明细的内存 + 磁盘缓存，负责按需调采集脚本刷新。
final class QuotaDetailRepository: ObservableObject {
    /// 离屏截图的合成数据入口（`--quota-detail-json`）：只读，不跑脚本也不写回。
    static var fixtureURL: URL? = nil
    static var fixtureMode: Bool = false
    static let shared = makeShared()

    private static func makeShared() -> QuotaDetailRepository {
        guard fixtureMode else { return QuotaDetailRepository() }
        // 没提供周期假数据时界面要呈现空状态：本机缓存不能混进 --usage 截图，所以指向一个并不存在的临时文件。
        let missingFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokei-shot-\(UUID().uuidString)/quota_detail.json")
        return QuotaDetailRepository(fileURL: fixtureURL ?? missingFile, readOnly: true)
    }

    /// 当前展示的数据；还没读到时为空。
    @Published private(set) var payload: QuotaDetailPayload? = nil
    /// 后台正在跑采集脚本。
    @Published private(set) var refreshing: Bool = false

    private let isReadOnly: Bool
    private let fileURL: URL
    /// 缓存多久内算新鲜（秒）。
    private let freshnessWindow: TimeInterval = 60
    private var lastLoadedAt: Date?
    private var cyclesFileStamp: Date?
    /// 取数进行中又来了新请求时记下来，取完补一次。
    private var forcedReloadPending = false
    private var reloadAfterTrimPending = false
    /// 清内存缓存时加一，用来识别「清缓存之前就开始的取数」，其结果要丢掉。
    private var memoryGeneration = 0
    private var inFlightGeneration: Int?

    init(fileURL: URL = QuotaDetailRepository.defaultFileURL, readOnly: Bool = false) {
        self.isReadOnly = readOnly
        self.fileURL = fileURL
        if isReadOnly { payload = cachedPayloadFromDisk() }
    }

    /// 默认缓存位置（环境变量 TOKEI_QUOTA_DETAIL_FILE 可改指，截图验证时用假数据，不碰真数据）。
    private static var defaultFileURL: URL { TokeiPaths.quotaDetailFile() }

    /// 周期文件的修改时间，用来判断采集结果是不是又变了。
    private static func cyclesFileModified() -> Date? {
        let path = TokeiPaths.tokeiDir().appendingPathComponent("quota_cycles.json").path
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return attributes?[.modificationDate] as? Date
    }

    func clearMemoryCache() {
        memoryGeneration &+= 1
        forcedReloadPending = false
        reloadAfterTrimPending = false
        payload = nil
        lastLoadedAt = nil
        cyclesFileStamp = nil
    }

    func rehydrateIfNeeded() {
        if payload == nil { payload = cachedPayloadFromDisk() }
    }

    /// 读磁盘缓存。非只读时，旧缓存里进行中周期的已用百分比是历史峰值，不可信，读出来先清掉。
    private func cachedPayloadFromDisk() -> QuotaDetailPayload? {
        guard let raw = try? Data(contentsOf: fileURL),
              var stored = try? JSONDecoder().decode(QuotaDetailPayload.self, from: raw) else { return nil }
        if !isReadOnly {
            for index in stored.cycles.indices {
                let item = stored.cycles[index]
                if item.current && item.projectionAvailable == nil { stored.cycles[index].usedPct = nil }
            }
        }
        return stored
    }

    /// 内存数据是否还够新：有数据、一分钟内、周期文件也没变。
    private func memoryIsFresh(cyclesStamp: Date?) -> Bool {
        guard let lastLoadedAt, payload != nil else { return false }
        return cyclesFileStamp == cyclesStamp && Date().timeIntervalSince(lastLoadedAt) < freshnessWindow
    }

    /// 读缓存并在需要时后台刷新；`force` 跳过新鲜度判断。
    func load(force reload: Bool = false) {
        if payload == nil { payload = cachedPayloadFromDisk() }
        guard !isReadOnly else { return }
        let stamp = Self.cyclesFileModified()
        if !reload, memoryIsFresh(cyclesStamp: stamp) { return }
        guard !refreshing else {
            // 正在取数：记下「取完再来一次」；这次取数若始于清缓存之前，结果会被丢弃，同样要补取。
            forcedReloadPending = forcedReloadPending || reload
            if inFlightGeneration != memoryGeneration { reloadAfterTrimPending = true }
            return
        }
        refreshing = !refreshing
        let generation = memoryGeneration
        inFlightGeneration = generation
        DispatchQueue.global(qos: .utility).async { self.fetch(generation: generation) }
    }

    /// 后台跑采集脚本取周期明细；拿到合法结果才写回磁盘缓存。
    private func fetch(generation: Int) {
        let run = DataLoader.runScriptRaw(args: ["--quota-detail"], timeout: 30)
        let output = Data(run.stdout.utf8)
        var decoded: QuotaDetailPayload?
        if run.exitCode == 0 && !run.timedOut {
            decoded = try? JSONDecoder().decode(QuotaDetailPayload.self, from: output)
        }
        if decoded != nil { try? output.write(to: fileURL, options: .atomic) }
        let stampAfter = Self.cyclesFileModified()
        DispatchQueue.main.async {
            self.refreshing = false
            self.inFlightGeneration = nil
            // 取数期间缓存被清过就不采用这份结果。
            if self.memoryGeneration == generation {
                if let decoded {
                    self.payload = decoded
                    self.lastLoadedAt = Date()
                    self.cyclesFileStamp = stampAfter
                } else {
                    fputs("Tokei quota detail failed: exit=\(run.exitCode) timeout=\(run.timedOut)\n", stderr)
                }
            }
            if self.forcedReloadPending {
                self.forcedReloadPending = false
                self.reloadAfterTrimPending = false
                self.load(force: true)
            } else if self.reloadAfterTrimPending {
                self.reloadAfterTrimPending = false
                self.load(force: false)
            }
        }
    }
}

extension QuotaDetailPayload: Codable {}
