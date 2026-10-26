import Foundation

/// 某个 Codex 账号最近一次读到的额度。只存百分比和重置时间，不含令牌。
struct CodexQuotaReading: Codable, Equatable {
    var fiveUsed: Double?
    var fiveResetAt: Date?
    var weekUsed: Double?
    var weekResetAt: Date?
    var fetchedAt: Date

    /// 重置时间已过，说明那个窗口已经重新开始，旧的已用比例不再有效。
    func fiveRemaining(now: Date = Date()) -> Double? { Self.remaining(fiveUsed, resetAt: fiveResetAt, now: now) }
    func weekRemaining(now: Date = Date()) -> Double? { Self.remaining(weekUsed, resetAt: weekResetAt, now: now) }

    private static func remaining(_ used: Double?, resetAt: Date?, now: Date) -> Double? {
        guard let used else { return nil }
        if let resetAt, resetAt <= now { return 100 }
        return max(0, min(100, 100 - used))
    }
}

/// 读各账号的额度：用存档里该账号自己的 access token 请求 wham/usage。
/// 不刷新令牌（刷新令牌是一次性的，由 Codex 自己续）；令牌过期就读不到，界面标「读数过期」。
enum CodexAccountQuota {
    static let usageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

    /// 从 wham/usage 的返回里取 5 小时（primary）和每周（secondary）窗口。
    static func parse(_ data: Data, now: Date = Date()) -> CodexQuotaReading? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let limit = root["rate_limit"] as? [String: Any] else { return nil }
        func window(_ key: String) -> (used: Double?, reset: Date?) {
            guard let w = limit[key] as? [String: Any] else { return (nil, nil) }
            let used = (w["used_percent"] as? NSNumber)?.doubleValue
            var reset: Date?
            if let at = (w["reset_at"] as? NSNumber)?.doubleValue {
                reset = Date(timeIntervalSince1970: at)
            } else if let after = (w["reset_after_seconds"] as? NSNumber)?.doubleValue {
                reset = now.addingTimeInterval(after)
            }
            return (used, reset)
        }
        let five = window("primary_window"), week = window("secondary_window")
        if five.used == nil && week.used == nil { return nil }
        return CodexQuotaReading(fiveUsed: five.used, fiveResetAt: five.reset,
                                 weekUsed: week.used, weekResetAt: week.reset, fetchedAt: now)
    }

    /// 从 auth.json 里取请求要用的 access token 和 account id。
    static func credentials(fromAuth data: Data) -> (token: String, accountID: String?)? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let token = tokens["access_token"] as? String, !token.isEmpty else { return nil }
        return (token, tokens["account_id"] as? String)
    }

    static func fetch(authData: Data, session: URLSession = .shared) async -> CodexQuotaReading? {
        guard let creds = credentials(fromAuth: authData) else { return nil }
        var request = URLRequest(url: usageURL, timeoutInterval: 8)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Tokei", forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(creds.token)", forHTTPHeaderField: "Authorization")
        if let id = creds.accountID { request.setValue(id, forHTTPHeaderField: "ChatGPT-Account-Id") }
        guard let (body, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              response.url?.host == "chatgpt.com" else { return nil }
        return parse(body)
    }
}

/// 额度读数缓存：`~/.tokei/codex_accounts_quota.json`，账号 id → 读数。
extension CodexAccountStore {
    private var quotaURL: URL { storeRoot.appendingPathComponent("codex_accounts_quota.json") }

    func loadReadings() -> [String: CodexQuotaReading] {
        guard let data = try? Data(contentsOf: quotaURL) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([String: CodexQuotaReading].self, from: data)) ?? [:]
    }

    func saveReading(_ reading: CodexQuotaReading, for id: String) {
        var all = loadReadings()
        all[id] = reading
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(all) else { return }
        try? FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
        try? data.write(to: quotaURL, options: .atomic)
    }

    /// 取某账号存档里的 auth.json 内容（读额度用）。当前登录的账号优先用活的那份，令牌更新。
    func authForQuota(_ id: String) -> Data? {
        if liveIdentity()?.id == id, let live = liveAuthData() { return live }
        return try? Data(contentsOf: storeRoot.appendingPathComponent("codex_accounts/\(id).json"))
    }
}

/// 重启 Codex 桌面版（ChatGPT.app，标识 com.openai.codex）：先正常退出，等它关掉再打开。
enum CodexApp {
    static let bundleID = "com.openai.codex"
}
