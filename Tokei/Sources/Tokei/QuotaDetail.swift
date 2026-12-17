import Combine
import Foundation

/// 一天的 token 消耗(来自账本,权威;旧 session 被 CLI 清理也不缩水)。
struct QuotaDailyPoint: Codable, Identifiable {
    var d: String
    /// 老字段：Claude / Codex / Grok。新版采集器按工具 id 给 `t`，这三个只在读老缓存时兜底。
    var c: Int = 0
    var x: Int = 0
    var g: Int = 0
    /// 按工具 id 的当天 token（采集器的 _QUOTA_TREND_TOOLS）；加新工具不用再加字段。
    var t: [String: Int]?
    /// 按工具 id 的当天积分（只有按积分计费的工具才有）。
    var cr: [String: Double]?

    var id: String { d }

    enum CodingKeys: String, CodingKey { case d, c, x, g, t, cr }

    /// 缺哪个字段都不报错（老缓存没有 t / cr，新版也可能没有 c / x / g）。
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        d = try box.decode(String.self, forKey: .d)
        c = try box.decodeIfPresent(Int.self, forKey: .c) ?? 0
        x = try box.decodeIfPresent(Int.self, forKey: .x) ?? 0
        g = try box.decodeIfPresent(Int.self, forKey: .g) ?? 0
        t = try box.decodeIfPresent([String: Int].self, forKey: .t)
        cr = try box.decodeIfPresent([String: Double].self, forKey: .cr)
    }

    /// 某个工具当天的 token：优先用按工具 id 给的 `t`，没有就退回老的三个字段。
    func tokens(for tool: String) -> Int {
        if let counted = t?[tool] { return counted }
        let legacy = ["claude": c, "codex": x, "grok": g]
        return legacy[tool] ?? 0
    }

    func credits(for tool: String) -> Double { cr?[tool] ?? 0 }

    /// 合计：登记表里在趋势图里出现的所有工具。
    var total: Int { ActivityTool.trendTools.reduce(0) { $0 + tokens(for: $1.id) } }
}

/// 一个额度周期 = 两次「余量 100%」之间。token 已合并所有设备。
struct QuotaCycle: Codable, Identifiable {
    var tool: String
    var window: String?
    var start: Int
    var end: Int
    var used_pct: Double?
    var tokens: Int
    /// 按 API 价折算的美元成本；旧版脚本写的缓存没有这个字段。
    var cost: Double?
    var devices: [String: Int]
    var approx: Bool
    var current: Bool
    /// Claude 桌面版登录了多个账号时，这个周期属于哪个账号（组织 ID）；其余为 nil。
    var account: String?
    /// 这个周期的 token 能不能分给该账号：换号记录比周期晚才开始时说不清，为 false。
    var tokens_known: Bool?
    var window_id: String?
    var window_title: String?
    var usage_scope: String?
    var projection_available: Bool?
    var cached_reading_at: Int?

    var id: String { "\(tool)-\(account ?? "")-\(window_id ?? "")-\(start)" }
    var isMonthly: Bool { window == "month" }

    var tokensKnown: Bool { tokens_known != false }

    /// 重锚会把周期截短,月窗口也有长短 —— 照实标出来。
    var durationDays: Double { Double(end - start) / 86400 }

    /// 能拿来外推的「已用百分比」：必须是真实读数（不是缓存里的旧读数）、没被标成不可外推、在 (0, 100] 里；
    /// 除 Antigravity 外还要用到至少 3%，样本太少外推不准。
    private var projectionUsage: Double? {
        guard cached_reading_at == nil, projection_available != false,
              let used = used_pct, used.isFinite, used > 0, used <= 100 else { return nil }
        return (tool == "antigravity" || used >= 3) ? used : nil
    }

    /// 按已记录的用量外推「用满整个额度」大约是多少 token。
    var projectedTotal: Int? {
        guard let used = projectionUsage, tokens > 0 else { return nil }
        let estimate = Double(tokens) / used * 100
        guard estimate.isFinite, estimate < Double(Int.max) else { return nil }
        return Int(estimate)
    }

    /// 同样的比例外推用满时的 API 折算成本。
    var projectedCost: Double? {
        guard let used = projectionUsage, let cost, cost.isFinite, cost > 0 else { return nil }
        let estimate = cost / used * 100
        return estimate.isFinite ? estimate : nil
    }

    var costLabel: String? {
        guard let cost, cost.isFinite, cost >= 0 else { return nil }
        return String(format: "$%.2f", cost)
    }

    /// 各设备的 token 占用，没用量的设备不列，多的在前。
    var deviceBreakdown: [(name: String, tokens: Int)] {
        devices.compactMap { $0.value > 0 ? (name: $0.key, tokens: $0.value) : nil }
            .sorted { $0.tokens > $1.tokens }
    }
}

struct QuotaDetailPayload: Codable {
    var daily: [QuotaDailyPoint]
    var cycles: [QuotaCycle]
    var devices: [String]
    var missing: [String]
    var now: Int

    /// 找出和某条额度读数对得上的「当前周期」。结束时间允许差 120 秒（与采集器的重置抖动容差一致）；
    /// 已经过期的周期不能配给新读数。
    func currentCycle(for tool: String, account: String? = nil, windowID: String? = nil,
                      endingAt reset: Int?,
                      at now: Int = Int(Date().timeIntervalSince1970)) -> QuotaCycle? {
        guard let reset, reset > now else { return nil }
        return cycles.first { cycle in
            cycle.tool == tool && cycle.account == account
                && (windowID == nil || cycle.window_id == windowID)
                && cycle.current && cycle.start <= now && cycle.end > now
                && abs(cycle.end - reset) <= 120
        }
    }
}

final class QuotaDetailRepository: ObservableObject {
    /// 离屏截图用的合成数据（`--quota-detail-json`）：只读，不跑脚本也不回写。
    static var fixtureURL: URL?
    static var fixtureMode = false
    static let shared: QuotaDetailRepository = {
        if fixtureMode {
            // 未提供周期 fixture 时显示空态，不能把本机缓存混入 --usage 截图。
            let emptyURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("tokei-shot-\(UUID().uuidString)/quota_detail.json")
            return QuotaDetailRepository(fileURL: fixtureURL ?? emptyURL, readOnly: true)
        }
        return QuotaDetailRepository()
    }()

    @Published private(set) var payload: QuotaDetailPayload?
    @Published private(set) var refreshing = false

    private let fileURL: URL
    private let readOnly: Bool
    private var loadedAt: Date?
    private var loadedCyclesMtime: Date?
    private var forcedReloadPending = false
    private var reloadAfterTrimPending = false
    private var inFlightGeneration: Int?
    private var memoryGeneration: Int = 0
    private let freshness: TimeInterval = 60

    func clearMemoryCache() {
        memoryGeneration &+= 1
        forcedReloadPending = false
        reloadAfterTrimPending = false
        payload = nil
        loadedAt = nil
        loadedCyclesMtime = nil
    }

    /// 读磁盘上的缓存。非只读模式下，旧缓存里「当前周期」的已用百分比是历史峰值、不可信，读出来就清掉。
    private func readCachedPayload() -> QuotaDetailPayload? {
        guard let bytes = try? Data(contentsOf: fileURL),
              var cached = try? JSONDecoder().decode(QuotaDetailPayload.self, from: bytes) else { return nil }
        if !readOnly {
            for i in cached.cycles.indices where cached.cycles[i].current && cached.cycles[i].projection_available == nil {
                cached.cycles[i].used_pct = nil
            }
        }
        return cached
    }

    func rehydrateIfNeeded() {
        guard payload == nil else { return }
        payload = readCachedPayload()
    }

    private static func quotaCyclesMtime() -> Date? {
        let cyclesPath = TokeiPaths.tokeiDir().appendingPathComponent("quota_cycles.json").path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: cyclesPath) else { return nil }
        return attrs[.modificationDate] as? Date
    }

    /// 环境变量 TOKEI_QUOTA_DETAIL_FILE 可改指到别的文件（离屏截图用假数据验证，不碰真数据）。
    private static var defaultFileURL: URL {
        TokeiPaths.quotaDetailFile()
    }

    init(fileURL: URL = QuotaDetailRepository.defaultFileURL, readOnly: Bool = false) {
        self.fileURL = fileURL
        self.readOnly = readOnly
        if readOnly {
            payload = readCachedPayload()
        }
    }

    /// 内存里的数据还新（一分钟内、周期文件没变、确实有数据）就不必再取。
    private func isStillFresh(cyclesMtime: Date?) -> Bool {
        guard let loadedAt, payload != nil else { return false }
        return Date().timeIntervalSince(loadedAt) < freshness && loadedCyclesMtime == cyclesMtime
    }

    func load(force: Bool = false) {
        if payload == nil { payload = readCachedPayload() }
        if readOnly { return }
        let mtime = Self.quotaCyclesMtime()
        if !force && isStillFresh(cyclesMtime: mtime) { return }
        if refreshing {
            // 正在取：记下「取完再来一次」。如果这次取数是清缓存之前开始的，结果会被丢掉，也要补一次。
            forcedReloadPending = forcedReloadPending || force
            if inFlightGeneration != memoryGeneration { reloadAfterTrimPending = true }
            return
        }
        refreshing = true
        let generation = memoryGeneration
        inFlightGeneration = generation
        DispatchQueue.global(qos: .utility).async { self.fetch(generation: generation) }
    }

    /// 后台跑采集脚本取周期明细；取到合法结果才写回磁盘缓存。
    private func fetch(generation: Int) {
        let run = DataLoader.runScriptRaw(args: ["--quota-detail"], timeout: 30)
        let bytes = Data(run.stdout.utf8)
        let fresh = (run.exitCode == 0 && !run.timedOut)
            ? try? JSONDecoder().decode(QuotaDetailPayload.self, from: bytes) : nil
        if fresh != nil { try? bytes.write(to: fileURL, options: .atomic) }
        let mtimeAfter = Self.quotaCyclesMtime()
        DispatchQueue.main.async {
            self.refreshing = false
            self.inFlightGeneration = nil
            // 取数期间缓存被清过（代数变了）就不采用这份结果。
            if self.memoryGeneration == generation {
                if let fresh {
                    self.loadedAt = Date()
                    self.loadedCyclesMtime = mtimeAfter
                    self.payload = fresh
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
