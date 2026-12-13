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
        let k = try decoder.container(keyedBy: CodingKeys.self)
        d = try k.decode(String.self, forKey: .d)
        c = try k.decodeIfPresent(Int.self, forKey: .c) ?? 0
        x = try k.decodeIfPresent(Int.self, forKey: .x) ?? 0
        g = try k.decodeIfPresent(Int.self, forKey: .g) ?? 0
        t = try k.decodeIfPresent([String: Int].self, forKey: .t)
        cr = try k.decodeIfPresent([String: Double].self, forKey: .cr)
    }

    /// 某个工具当天的 token。
    func tokens(for tool: String) -> Int {
        if let t, let value = t[tool] { return value }
        switch tool {
        case "claude": return c
        case "codex": return x
        case "grok": return g
        default: return 0
        }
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

    private var projectionUsage: Double? {
        guard cached_reading_at == nil, projection_available != false, let used = used_pct, used.isFinite,
              used > 0, used <= 100 else { return nil }
        guard tool == "antigravity" || used >= 3 else { return nil }
        return used
    }

    /// 按已记录用量外推满额度容量；Antigravity 有有效读数就直接估算。
    var projectedTotal: Int? {
        guard let used = projectionUsage, tokens > 0 else { return nil }
        let projected = Double(tokens) / used * 100
        return projected.isFinite && projected < Double(Int.max) ? Int(projected) : nil
    }

    /// 按相同额度比例估算用满时的 API 成本。
    var projectedCost: Double? {
        guard let used = projectionUsage,
              let cost, cost.isFinite, cost > 0 else { return nil }
        let projected = cost / used * 100
        return projected.isFinite ? projected : nil
    }

    var costLabel: String? {
        guard let cost, cost.isFinite, cost >= 0 else { return nil }
        return String(format: "$%.2f", cost)
    }

    var deviceBreakdown: [(name: String, tokens: Int)] {
        devices.filter { $0.value > 0 }
            .sorted { $0.value > $1.value }
            .map { (name: $0.key, tokens: $0.value) }
    }
}

struct QuotaDetailPayload: Codable {
    var daily: [QuotaDailyPoint]
    var cycles: [QuotaCycle]
    var devices: [String]
    var missing: [String]
    var now: Int

    /// 与采集器的 120 秒重置抖动容差一致；过期周期仍然不能配到新读数。
    func currentCycle(for tool: String, account: String? = nil, windowID: String? = nil,
                      endingAt reset: Int?,
                      at now: Int = Int(Date().timeIntervalSince1970)) -> QuotaCycle? {
        guard let reset, reset > now else { return nil }
        return cycles.first {
            $0.tool == tool && $0.account == account &&
                (windowID == nil || $0.window_id == windowID) &&
                $0.current && $0.start <= now && $0.end > now &&
                abs(Double($0.end) - Double(reset)) <= 120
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

    private func readCachedPayload() -> QuotaDetailPayload? {
        (try? Data(contentsOf: fileURL))
            .flatMap { try? JSONDecoder().decode(QuotaDetailPayload.self, from: $0) }
            .map { cached in
                guard !readOnly else { return cached }
                var sanitized = cached
                // Older detail caches use a historical peak for the current cycle.
                for index in sanitized.cycles.indices
                    where sanitized.cycles[index].current && sanitized.cycles[index].projection_available == nil {
                    sanitized.cycles[index].used_pct = nil
                }
                return sanitized
            }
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

    func load(force: Bool = false) {
        if payload == nil {
            payload = readCachedPayload()
        }
        if readOnly { return }
        let currentMtime = Self.quotaCyclesMtime()
        if !force, let loadedAt, Date().timeIntervalSince(loadedAt) < freshness,
           loadedCyclesMtime == currentMtime, payload != nil {
            return
        }
        if refreshing {
            forcedReloadPending = forcedReloadPending || force
            if inFlightGeneration != memoryGeneration {
                reloadAfterTrimPending = true
            }
            return
        }
        refreshing = true
        let generation = memoryGeneration
        inFlightGeneration = generation

        DispatchQueue.global(qos: .utility).async {
            let result = DataLoader.runScriptRaw(args: ["--quota-detail"], timeout: 30)
            let data = Data(result.stdout.utf8)
            let decoded = result.exitCode == 0 && !result.timedOut
                ? try? JSONDecoder().decode(QuotaDetailPayload.self, from: data)
                : nil
            if decoded != nil {
                try? data.write(to: self.fileURL, options: .atomic)
            }
            let fetchedCyclesMtime = Self.quotaCyclesMtime()
            DispatchQueue.main.async {
                self.refreshing = false
                self.inFlightGeneration = nil
                if self.memoryGeneration == generation {
                    if let decoded {
                        self.loadedAt = Date()
                        self.loadedCyclesMtime = fetchedCyclesMtime
                        self.payload = decoded
                    } else {
                        fputs("Tokei quota detail failed: exit=\(result.exitCode) "
                              + "timeout=\(result.timedOut)\n", stderr)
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
}
