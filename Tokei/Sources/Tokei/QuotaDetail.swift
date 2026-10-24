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

/// 一个周额度周期 = 两次「余量 100%」之间。token 已合并所有设备。
struct QuotaCycle: Codable, Identifiable {
    var tool: String
    var start: Int
    var end: Int
    var used_pct: Double?
    var tokens: Int
    var devices: [String: Int]
    var approx: Bool
    var current: Bool
    /// Claude 桌面版登录了多个账号时，这个周期属于哪个账号（组织 ID）；其余为 nil。
    var account: String?
    /// 这个周期的 token 能不能分给该账号：换号记录比周期晚才开始时说不清，为 false。
    var tokens_known: Bool?

    var id: String { "\(tool)-\(account ?? "")-\(start)" }

    var tokensKnown: Bool { tokens_known != false }

    /// 重锚会把周期截短,所以长度不一定是 7 天 —— 照实标出来,别当成整周比较。
    var durationDays: Double { Double(end - start) / 86400 }

    /// 一个满额度大约值多少 token —— 按当前进度外推。太早期外推没意义。
    var projectedTotal: Int? {
        guard let used = used_pct, used >= 3, tokens > 0 else { return nil }
        return Int(Double(tokens) / used * 100)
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
}

final class QuotaDetailRepository: ObservableObject {
    static let shared = QuotaDetailRepository()

    @Published private(set) var payload: QuotaDetailPayload?
    @Published private(set) var refreshing = false

    private let fileURL: URL
    private var loadedAt: Date?
    private var forcedReloadPending = false
    private let freshness: TimeInterval = 30

    /// 环境变量 TOKEI_QUOTA_DETAIL_FILE 可改指到别的文件（离屏截图用假数据验证，不碰真数据）。
    private static var defaultFileURL: URL {
        if let path = ProcessInfo.processInfo.environment["TOKEI_QUOTA_DETAIL_FILE"], !path.isEmpty {
            return URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tokei/quota_detail.json")
    }

    init(fileURL: URL = QuotaDetailRepository.defaultFileURL) {
        self.fileURL = fileURL
        // 脚本要跑 1~3 秒,先把上次的结果摆出来,别让人对着空面板等。
        payload = (try? Data(contentsOf: fileURL))
            .flatMap { try? JSONDecoder().decode(QuotaDetailPayload.self, from: $0) }
    }

    func load(force: Bool = false) {
        if !force, let loadedAt, Date().timeIntervalSince(loadedAt) < freshness {
            return
        }
        if refreshing {
            forcedReloadPending = forcedReloadPending || force
            return
        }
        refreshing = true

        DispatchQueue.global(qos: .utility).async {
            let result = DataLoader.runScriptRaw(args: ["--quota-detail"], timeout: 30)
            let data = Data(result.stdout.utf8)
            let decoded = result.exitCode == 0 && !result.timedOut
                ? try? JSONDecoder().decode(QuotaDetailPayload.self, from: data)
                : nil
            if decoded != nil {
                try? data.write(to: self.fileURL, options: .atomic)
            }
            DispatchQueue.main.async {
                self.refreshing = false
                if let decoded {
                    self.loadedAt = Date()
                    self.payload = decoded
                } else {
                    fputs("Tokei quota detail failed: exit=\(result.exitCode) "
                          + "timeout=\(result.timedOut)\n", stderr)
                }
                if self.forcedReloadPending {
                    self.forcedReloadPending = false
                    self.load(force: true)
                }
            }
        }
    }
}
