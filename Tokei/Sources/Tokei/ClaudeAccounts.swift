import CryptoKit
import Foundation

// Claude 桌面版可以轮流登录多个账号（每个账号一个组织 ID）。缓存里的 /usage 响应地址带着组织 ID，
// 所以额度能按账号分开：每次读到某个账号的额度，就按组织 ID 记一份；账号换走之后，
// 它的最后一次读数还留着（标成「读数过期」），不会在两个账号之间来回跳。
//
// 顶层的 `claude.q5/q7/qf…` 仍是「最新读到的那个账号」，菜单栏、通知、同步等老逻辑都不用动；
// 这里只多给界面一份按账号拆开的列表（`claude.accounts`），不足两个账号时不输出。

struct ClaudeAccountEntry: Codable, Equatable {
    var number: Int
    var q5: Double?
    var q5Reset: Int?
    var q7: Double?
    var q7Reset: Int?
    var qf: Double?
    var qfReset: Int?
    var updated: Int
    /// 手填的账号名（邮箱）和套餐；记账时不动它们。
    var email: String?
    var plan: String?
    /// 自动唤醒用命令行读到的额度（该账号没在客户端登录时，桌面缓存里没有它的新读数）。
    /// 只在比桌面读数更新时用来显示；不参与「当前登录」判断，也不动换号时间线。
    var cliQ5: Double?
    var cliQ5Reset: Int?
    var cliQ7: Double?
    var cliQ7Reset: Int?
    var cliUpdated: Int?
    /// 命令行读到的单模型周额度（Fable）。唤醒时用的发消息接口不带它，所以单独记读到的时间，
    /// 没读到时保留上一次的数，不跟着 `cliUpdated` 一起变新。
    var cliQf: Double?
    var cliQfReset: Int?
    var cliQfUpdated: Int?
    /// 桌面缓存 `subscription_details` 里读到的官方到期日（网页信用卡订阅有值，Apple 内购为 nil）。
    var subscriptionUntil: Int?
    var subscriptionUpdated: Int?
    /// 用户在「账号管理」确认保存的订阅到期日（用于 Apple 内购等官方不返回到期日的订阅）。
    var manualSubscriptionUntil: Int?
    /// 计费方式与参考信息（如 `"apple_subscription"`、`"monthly"`、首次开通时间、订阅管理链接）。
    var billingType: String?
    var billingInterval: String?
    var subscriptionCreatedAt: Int?
    var subscriptionDetailsURL: String?
}

/// 「从 t 起，当前登录的是 org」。额度页把 token 分给账号时按它切时间段。
struct ClaudeAccountSwitch: Codable, Equatable {
    var t: Int
    var org: String
}

struct ClaudeAccountRegistry: Codable, Equatable {
    var version = 1
    /// 键是组织 ID（小写 UUID）。
    var accounts: [String: ClaudeAccountEntry] = [:]
    /// 上一次到缓存里找「别的账号」的时间（秒）。
    var lastDiscovery = 0
    /// 换号时间线，按时间升序；第一条之前的时间归不了账号。
    var timeline: [ClaudeAccountSwitch] = []
    /// 桌面版最近一次发请求用的组织 ID 和时间（任何 `organizations/<id>/…` 请求都算，不只是额度）。
    /// 刚换号时桌面版不一定马上查额度，靠它才能及时认出「当前登录」换了人。
    var activeOrg: String?
    var activeSeen = 0

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        accounts = try c.decodeIfPresent([String: ClaudeAccountEntry].self, forKey: .accounts) ?? [:]
        lastDiscovery = try c.decodeIfPresent(Int.self, forKey: .lastDiscovery) ?? 0
        timeline = try c.decodeIfPresent([ClaudeAccountSwitch].self, forKey: .timeline) ?? []
        activeOrg = try c.decodeIfPresent(String.self, forKey: .activeOrg)
        activeSeen = try c.decodeIfPresent(Int.self, forKey: .activeSeen) ?? 0
    }
}

/// 一次读数：哪个账号、各窗口多少、什么时候读到。
struct ClaudeAccountObservation: Equatable {
    var org: String
    var q5: Double?
    var q5Reset: Int?
    var q7: Double?
    var q7Reset: Int?
    var qf: Double?
    var qfReset: Int?
    var updated: Int
}

enum ClaudeAccounts {
    /// 读数超过这么久没更新，就不再认为这个账号「当前登录」（与额度读数的过期口径一致）。
    static let liveTTL = 30 * 60
    /// 去缓存里找别的账号的间隔。
    static let discoveryInterval = 6 * 60 * 60
    /// 一次找账号最多看多少个缓存文件（按修改时间从新到旧）。
    static let discoveryFileLimit = 4000

    // MARK: 组织 ID

    /// 缓存文件里请求地址形如 `…/api/organizations/<uuid>/usage`。只认这一种，别的组织路径不算。
    static func organizationID(in data: Data) -> String? {
        let marker = Data("organizations/".utf8)
        let suffix = Data("/usage".utf8)
        var from = data.startIndex
        while let range = data.range(of: marker, in: from..<data.endIndex) {
            let start = range.upperBound
            guard let end = data.index(start, offsetBy: 36, limitedBy: data.endIndex) else { return nil }
            let tail = data.index(end, offsetBy: suffix.count, limitedBy: data.endIndex)
            if let tail, data[end..<tail] == suffix,
               let text = String(data: data[start..<end], encoding: .utf8), isUUID(text) {
                return text.lowercased()
            }
            from = range.upperBound
        }
        return nil
    }

    /// 缓存文件里请求地址形如 `…/api/organizations/<uuid>/subscription_details`（排除 `paused_subscription_details`）。
    static func subscriptionOrganizationID(in data: Data, scanLimit: Int = 4096) -> String? {
        let head = data.prefix(scanLimit)
        let marker = Data("organizations/".utf8)
        let suffix = Data("/subscription_details".utf8)
        var from = head.startIndex
        while let range = head.range(of: marker, in: from..<head.endIndex) {
            let start = range.upperBound
            guard let end = head.index(start, offsetBy: 36, limitedBy: head.endIndex),
                  let tail = head.index(end, offsetBy: suffix.count, limitedBy: head.endIndex) else { return nil }
            if head[end..<tail] == suffix {
                // 确认后面不是更长的路径名（允许 `?` 或非字母/下划线控制字符）
                let boundaryOK = tail == head.endIndex || {
                    let b = head[tail]
                    let isIdent = (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
                        || (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z"))
                        || b == UInt8(ascii: "_")
                    return !isIdent
                }()
                if boundaryOK, let text = String(data: head[start..<end], encoding: .utf8), isUUID(text) {
                    return text.lowercased()
                }
            }
            from = range.upperBound
        }
        return nil
    }

    /// 缓存文件开头的请求地址里的组织 ID，任何 `…/organizations/<uuid>/…` 接口都认。
    /// 只看开头一段（请求地址在那里），免得把响应正文里出现的别的组织 ID 当成当前账号。
    static func requestOrganizationID(in data: Data, scanLimit: Int = 4096) -> String? {
        let head = data.prefix(scanLimit)
        let marker = Data("organizations/".utf8)
        guard let range = head.range(of: marker),
              let end = head.index(range.upperBound, offsetBy: 36, limitedBy: head.endIndex),
              end < head.endIndex, head[end] == UInt8(ascii: "/"),
              let text = String(data: head[range.upperBound..<end], encoding: .utf8), isUUID(text)
        else { return nil }
        return text.lowercased()
    }

    static func isUUID(_ text: String) -> Bool {
        guard text.count == 36 else { return false }
        for (index, ch) in text.enumerated() {
            if [8, 13, 18, 23].contains(index) {
                if ch != "-" { return false }
            } else if !ch.isHexDigit {
                return false
            }
        }
        return true
    }

    // MARK: 记账

    /// 记下读数。同一账号只接受更新的读数；新账号按出现先后拿到下一个编号。返回是否有变化。
    @discardableResult
    static func record(_ observations: [ClaudeAccountObservation], into registry: inout ClaudeAccountRegistry) -> Bool {
        var changed = false
        // 先到的（读数更老的）排前面，所以一次发现两个账号时，老的是 ①。
        for item in observations.sorted(by: { ($0.updated, $0.org) < ($1.updated, $1.org) }) {
            let hasQuota = item.q5 != nil || item.q7 != nil || item.qf != nil
            guard hasQuota, isUUID(item.org) else { continue }
            let org = item.org.lowercased()
            if var entry = registry.accounts[org] {
                guard item.updated > entry.updated else { continue }
                entry.q5 = item.q5; entry.q5Reset = item.q5Reset
                entry.q7 = item.q7; entry.q7Reset = item.q7Reset
                entry.qf = item.qf; entry.qfReset = item.qfReset
                entry.updated = item.updated
                registry.accounts[org] = entry
                changed = true
            } else {
                let number = (registry.accounts.values.map(\.number).max() ?? 0) + 1
                registry.accounts[org] = ClaudeAccountEntry(
                    number: number, q5: item.q5, q5Reset: item.q5Reset, q7: item.q7, q7Reset: item.q7Reset,
                    qf: item.qf, qfReset: item.qfReset, updated: item.updated)
                changed = true
            }
        }
        if noteSwitches(in: &registry) { changed = true }
        return changed
    }

    /// 读数最新的账号变了，就在时间线上记一笔「从那条读数的时间起是它」。
    /// 第一次同时发现几个账号时，按读数先后各记一笔：每个账号最后一次读到的时间就是它最后一次在用的时间。
    @discardableResult
    static func noteSwitches(in registry: inout ClaudeAccountRegistry) -> Bool {
        let ordered = registry.accounts.sorted { ($0.value.updated, $0.key) < ($1.value.updated, $1.key) }
        guard !ordered.isEmpty else { return false }
        var changed = false
        if registry.timeline.isEmpty {
            for (org, entry) in ordered {
                registry.timeline.append(ClaudeAccountSwitch(t: entry.updated, org: org))
            }
            return true
        }
        if let (org, entry) = ordered.last, registry.timeline.last?.org != org,
           entry.updated >= (registry.timeline.last?.t ?? 0) {
            registry.timeline.append(ClaudeAccountSwitch(t: entry.updated, org: org))
            changed = true
        }
        return changed
    }

    /// 记下桌面版最近一次请求用的账号。`since` 是这个账号这一轮连续请求里最早的时间，
    /// 换了人就从那里在时间线上记一笔（只给已经记过额度的账号记，没见过额度的账号不进时间线）。
    @discardableResult
    static func noteActive(org rawOrg: String, at time: Int, since: Int, in registry: inout ClaudeAccountRegistry) -> Bool {
        guard isUUID(rawOrg), time >= registry.activeSeen else { return false }
        let org = rawOrg.lowercased()
        var changed = false
        if registry.activeOrg != org || registry.activeSeen != time {
            registry.activeOrg = org
            registry.activeSeen = time
            changed = true
        }
        let start = min(since, time)
        if registry.accounts[org] != nil, let last = registry.timeline.last, last.org != org, start >= last.t {
            registry.timeline.append(ClaudeAccountSwitch(t: start, org: org))
            changed = true
        }
        return changed
    }

    /// 对调两个账号的编号（设置里的「⇄」）。
    @discardableResult
    static func swapNumbers(_ a: String, _ b: String, in registry: inout ClaudeAccountRegistry) -> Bool {
        guard a != b, var x = registry.accounts[a], var y = registry.accounts[b] else { return false }
        (x.number, y.number) = (y.number, x.number)
        registry.accounts[a] = x
        registry.accounts[b] = y
        return true
    }

    /// 设置里手填的账号名（邮箱）、套餐和可选订阅到期日；空白当作清除。
    @discardableResult
    static func setProfile(
        org: String,
        email: String,
        plan: String,
        in registry: inout ClaudeAccountRegistry
    ) -> Bool {
        guard var entry = registry.accounts[org] else { return false }
        let mail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let tier = plan.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.email = mail.isEmpty ? nil : mail
        entry.plan = tier.isEmpty ? nil : tier
        registry.accounts[org] = entry
        return true
    }

    @discardableResult
    static func setProfile(
        org: String,
        email: String,
        plan: String,
        manualSubscriptionUntil: Int?,
        in registry: inout ClaudeAccountRegistry
    ) -> Bool {
        guard var entry = registry.accounts[org] else { return false }
        let mail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let tier = plan.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.email = mail.isEmpty ? nil : mail
        entry.plan = tier.isEmpty ? nil : tier
        entry.manualSubscriptionUntil = (manualSubscriptionUntil ?? 0) > 0 ? manualSubscriptionUntil : nil
        registry.accounts[org] = entry
        return true
    }

    /// 记下桌面缓存 `subscription_details` 里读到的官方订阅字段（只更新已知账号）。
    @discardableResult
    static func recordSubscription(
        org: String,
        details: ClaudeSubscriptionDetails,
        updated: Int,
        in registry: inout ClaudeAccountRegistry
    ) -> Bool {
        let key = org.lowercased()
        guard var entry = registry.accounts[key] else { return false }
        if let prev = entry.subscriptionUpdated, updated < prev { return false }
        let before = entry
        entry.subscriptionUpdated = updated
        if let until = details.until, until > 0 {
            entry.subscriptionUntil = until
        }
        if let interval = details.billingInterval, !interval.isEmpty {
            entry.billingInterval = interval
        }
        if let url = details.detailsURL, !url.isEmpty {
            entry.subscriptionDetailsURL = url
        }
        guard entry != before else { return false }
        registry.accounts[key] = entry
        return true
    }

    /// 记下从本地 CLI 配置 `.claude.json` 读到的非敏感计费元数据（如 `apple_subscription`、首次开通时间）。
    @discardableResult
    static func recordBillingMeta(
        org: String,
        billingType: String?,
        createdAt: Int?,
        in registry: inout ClaudeAccountRegistry
    ) -> Bool {
        let key = org.lowercased()
        guard var entry = registry.accounts[key] else { return false }
        let before = entry
        if let billingType, !billingType.isEmpty { entry.billingType = billingType }
        if let createdAt, createdAt > 0 { entry.subscriptionCreatedAt = createdAt }
        guard entry != before else { return false }
        registry.accounts[key] = entry
        return true
    }

    static func observeSubscription(org: String, details: ClaudeSubscriptionDetails, updated: Int) {
        mutate { registry in
            recordSubscription(org: org, details: details, updated: updated, in: &registry)
        }
    }

    /// 只读扫描 `~/.tokei/claude-acct*/.claude.json` 与默认 `~/.claude.json` 里的 `oauthAccount` 非敏感计费字段（绝不碰令牌或钥匙串）。
    static func syncLocalCLIBillingMetadata(
        root: URL = TokeiPaths.autoWakeRoot(),
        extraConfigFiles: [URL] = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")]
    ) {
        let fm = FileManager.default
        var configFiles: [URL] = []
        if let names = try? fm.contentsOfDirectory(atPath: root.path) {
            for name in names.sorted() where name.hasPrefix("claude-acct") {
                configFiles.append(root.appendingPathComponent(name).appendingPathComponent(".claude.json"))
            }
        }
        configFiles.append(contentsOf: extraConfigFiles)
        var updates: [(org: String, billingType: String?, createdAt: Int?, email: String?)] = []
        for file in configFiles {
            guard let data = try? Data(contentsOf: file),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let oa = obj["oauthAccount"] as? [String: Any],
                  let rawOrg = oa["organizationUuid"] as? String,
                  isUUID(rawOrg) else { continue }
            let billingType = oa["billingType"] as? String
            let createdAt = ClaudeSubscriptionLogic.parseDateEpoch(oa["subscriptionCreatedAt"])
            let email = oa["emailAddress"] as? String
            updates.append((rawOrg.lowercased(), billingType, createdAt, email))
        }
        guard !updates.isEmpty else { return }
        mutate { registry in
            var changed = false
            for item in updates {
                if recordBillingMeta(org: item.org, billingType: item.billingType, createdAt: item.createdAt, in: &registry) {
                    changed = true
                }
                if let email = item.email, backfillEmail(org: item.org, email: email, in: &registry) {
                    changed = true
                }
            }
            return changed
        }
    }

    /// 设为空白时不覆盖用户手动填的邮箱；只在该账号还没邮箱时从命令行身份里自动补填。
    @discardableResult
    static func backfillEmail(org: String, email: String, in registry: inout ClaudeAccountRegistry) -> Bool {
        let key = org.lowercased()
        let mail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mail.isEmpty, var entry = registry.accounts[key] else { return false }
        if let existing = entry.email, !existing.isEmpty { return false }
        entry.email = mail
        registry.accounts[key] = entry
        return true
    }

    static func observeEmail(org: String, email: String) {
        mutate { registry in backfillEmail(org: org, email: email, in: &registry) }
    }

    // MARK: 输出给界面

    /// 按账号拆开的额度；不足两个账号返回 nil（界面保持原样）。
    /// 「当前登录」：桌面版最近请求用的账号（见 `activeOrg`）；没有这条线索时，退回读数最新、且在 `liveTTL` 内的那个账号。
    /// 其余账号的桌面读数标成过期；但后台命令行读数若更新且在 `QuotaPolicy.claudeBackgroundMaxAge` 内，照常新鲜显示。
    static func payload(from registry: ClaudeAccountRegistry, now: Int) -> [[String: Any]]? {
        guard registry.accounts.count >= 2 else { return nil }
        let newest = registry.accounts.values.map(\.updated).max() ?? 0
        let ordered = registry.accounts.sorted { ($0.value.number, $0.key) < ($1.value.number, $1.key) }
        // 桌面版最近的请求比所有额度读数都新、且还在新鲜期内：它用的账号就是当前登录（刚换号还没查额度时也认得出）。
        let activeAge = now - registry.activeSeen
        let activeOrg = registry.activeOrg.flatMap { org -> String? in
            guard registry.accounts[org] != nil, registry.activeSeen >= newest,
                  activeAge <= liveTTL, activeAge >= -300 else { return nil }
            return org
        }
        var liveAssigned = false
        return ordered.map { org, entry in
            let desktopMaxAge = QuotaPolicy.claudeMaxAge(
                q5: entry.q5, q5Reset: entry.q5Reset,
                q7: entry.q7, q7Reset: entry.q7Reset,
                now: now
            )
            let fresh = entry.updated > 0 && now - entry.updated <= desktopMaxAge && now - entry.updated >= -300
            let live: Bool
            if let activeOrg {
                live = org == activeOrg
            } else {
                live = !liveAssigned && fresh && entry.updated == newest
                if live { liveAssigned = true }
            }
            // 命令行读数比桌面读数新时，5h 和周用它显示（用尽态享 2h 宽限，常规态享 35m 宽限防 30m 边界闪烁）。
            let cliUpdated = entry.cliUpdated ?? 0
            let useCLI = cliUpdated > entry.updated && (entry.cliQ5 != nil || entry.cliQ7 != nil)
            let cliMaxAge = QuotaPolicy.claudeBackgroundMaxAge(
                q5: entry.cliQ5, q5Reset: entry.cliQ5Reset,
                q7: entry.cliQ7, q7Reset: entry.cliQ7Reset,
                now: now
            )
            let cliFresh = useCLI && now - cliUpdated <= cliMaxAge && now - cliUpdated >= -300
            let shown = useCLI ? cliUpdated : entry.updated
            var item: [String: Any] = ["org": org, "number": entry.number, "live": live, "q_updated": shown]
            // 当前登录但桌面读数还是换号前的老数，照样算过期。
            let desktopCurrent = live && fresh
            func put(_ value: Double?, _ reset: Int?, _ key: String, current: Bool) {
                guard let value else { return }
                item[key] = value
                if let reset { item[key + "_reset"] = reset }
                item[key + "_stale"] = !current || (reset.map { $0 <= now } ?? false)
            }
            if useCLI {
                if entry.cliQ5 != nil {
                    put(entry.cliQ5, entry.cliQ5Reset, "q5", current: cliFresh)
                } else {
                    put(entry.q5, entry.q5Reset, "q5", current: desktopCurrent)
                }
                if entry.cliQ7 != nil {
                    put(entry.cliQ7, entry.cliQ7Reset, "q7", current: cliFresh)
                } else {
                    put(entry.q7, entry.q7Reset, "q7", current: desktopCurrent)
                }
            } else {
                put(entry.q5, entry.q5Reset, "q5", current: desktopCurrent)
                put(entry.q7, entry.q7Reset, "q7", current: desktopCurrent)
            }
            // Fable 周额度：命令行读数比桌面新就用命令行的（新鲜期单独按它自己的读取时间算）。
            let cliQfUpdated = entry.cliQfUpdated ?? 0
            if entry.cliQf != nil, cliQfUpdated > entry.updated {
                let age = now - cliQfUpdated
                put(entry.cliQf, entry.cliQfReset, "qf", current: age <= cliFreshTTL && age >= -300)
            } else {
                put(entry.qf, entry.qfReset, "qf", current: desktopCurrent)
            }
            if let email = entry.email, !email.isEmpty { item["email"] = email }
            if let plan = entry.plan, !plan.isEmpty { item["plan"] = plan }
            attachSubscriptionFields(from: entry, into: &item)
            return item
        }
    }

    private static func attachSubscriptionFields(from entry: ClaudeAccountEntry, into dict: inout [String: Any]) {
        if let official = entry.subscriptionUntil, official > 0 {
            dict["subscription_until"] = official
            dict["subscription_source"] = ClaudeSubscriptionSource.official.rawValue
        } else if let manual = entry.manualSubscriptionUntil, manual > 0 {
            dict["subscription_until"] = manual
            dict["subscription_source"] = ClaudeSubscriptionSource.manual.rawValue
        } else {
            dict.removeValue(forKey: "subscription_until")
            dict.removeValue(forKey: "subscription_source")
        }
        if let bt = entry.billingType, !bt.isEmpty { dict["billing_type"] = bt }
        if let bi = entry.billingInterval, !bi.isEmpty { dict["billing_interval"] = bi }
        if let created = entry.subscriptionCreatedAt, created > 0 { dict["subscription_created_at"] = created }
        if let url = entry.subscriptionDetailsURL, !url.isEmpty { dict["subscription_details_url"] = url }
    }

    // MARK: 存取

    static var storageURL: URL {
        TokeiPaths.claudeAccountsFile()
    }

    private struct LoadCacheKey: Equatable {
        let path: String
        let modified: Date?
        let size: UInt64?
    }

    private struct LoadCacheEntry {
        let key: LoadCacheKey
        let registry: ClaudeAccountRegistry
        let unreadable: Bool
    }

    private static let cacheLock = NSLock()
    private static var loadCache: LoadCacheEntry?

    private static func cacheKey(for url: URL) -> LoadCacheKey {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) {
            return LoadCacheKey(
                path: url.path,
                modified: attrs[.modificationDate] as? Date,
                size: (attrs[.size] as? NSNumber)?.uint64Value
            )
        }
        return LoadCacheKey(path: url.path, modified: nil, size: nil)
    }

    static func load() -> ClaudeAccountRegistry {
        loadChecked().registry
    }

    /// 读记录，同时告诉调用方文件是不是「在但读不懂」（损坏，或将来的新版本格式）。
    private static func loadChecked() -> (registry: ClaudeAccountRegistry, unreadable: Bool) {
        let url = storageURL
        let key = cacheKey(for: url)
        cacheLock.lock()
        if let cached = loadCache, cached.key == key {
            cacheLock.unlock()
            return (cached.registry, cached.unreadable)
        }
        cacheLock.unlock()

        let result: (registry: ClaudeAccountRegistry, unreadable: Bool)
        if let data = try? Data(contentsOf: url) {
            if let value = try? JSONDecoder().decode(ClaudeAccountRegistry.self, from: data),
               value.version == 1 {
                result = (value, false)
            } else {
                result = (ClaudeAccountRegistry(), true)
            }
        } else {
            result = (ClaudeAccountRegistry(), false)
        }

        cacheLock.lock()
        loadCache = LoadCacheEntry(key: key, registry: result.registry, unreadable: result.unreadable)
        cacheLock.unlock()
        return result
    }

    /// 后台扫描、自动唤醒、设置页都会写这份记录；读、改、写必须串成一次，
    /// 否则两边各读一份旧的、各写各的，后写的会把先写的编号、邮箱、换号记录冲掉。
    private static let writeLock = NSLock()

    /// 读 → 改 → 写，整段在锁里。`body` 返回 true 才落盘。
    /// 文件在但读不懂时，先把原文件改名留底，再写新的，不直接覆盖掉。
    @discardableResult
    static func mutate(_ body: (inout ClaudeAccountRegistry) -> Bool) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        var (registry, unreadable) = loadChecked()
        guard body(&registry) else { return false }
        if unreadable {
            let url = storageURL
            let backup = url.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.moveItem(at: url, to: backup)
        }
        save(registry)
        return true
    }

    static func save(_ registry: ClaudeAccountRegistry) {
        let url = storageURL
        do {
            try AtomicFileStore.writePrivateJSON(registry, to: url, outputFormatting: [.sortedKeys], syncDirectory: false)
            let key = cacheKey(for: url)
            cacheLock.lock()
            loadCache = LoadCacheEntry(key: key, registry: registry, unreadable: false)
            cacheLock.unlock()
        } catch {
            cacheLock.lock()
            loadCache = nil
            cacheLock.unlock()
            TokeiLog.error("Claude accounts", "write failed: \(error)")
        }
    }

    /// 命令行读数新鲜多久内算「当前」：统一走 QuotaPolicy（35 分钟，比 30 分钟后台刷新留出 5 分钟余量）。
    static let cliFreshTTL = QuotaPolicy.backgroundCLIFreshTTL

    /// 顶层读数（菜单栏、通知）用的命令行读数：客户端没有新读数时，取各账号里最新的那条。
    /// 形状和客户端缓存读数一致；`_identity` 是组织 ID 的哈希，额度提醒靠它分清是不是同一个账号。
    static func freshestCLISnapshot(from registry: ClaudeAccountRegistry, now: Int) -> [String: Any]? {
        guard let (org, entry) = registry.accounts
            .filter({ ($0.value.cliUpdated ?? 0) > 0 && ($0.value.cliQ5 != nil || $0.value.cliQ7 != nil) })
            .max(by: { ($0.value.cliUpdated ?? 0, $0.key) < ($1.value.cliUpdated ?? 0, $1.key) }),
              let updated = entry.cliUpdated else { return nil }
        let age = now - updated
        let maxAge = QuotaPolicy.claudeBackgroundMaxAge(
            q5: entry.cliQ5, q5Reset: entry.cliQ5Reset,
            q7: entry.cliQ7, q7Reset: entry.cliQ7Reset,
            now: now
        )
        let sourceStale = age > maxAge || age < -300
        var result: [String: Any] = ["q_updated": updated]
        result["_identity"] = SHA256.hash(data: Data(org.utf8)).map { String(format: "%02x", $0) }.joined()
        func put(_ value: Double?, _ reset: Int?, _ key: String) {
            guard let value else { return }
            result[key] = value
            if let reset { result[key + "_reset"] = reset }
            result[key + "_stale"] = sourceStale || (reset.map { $0 <= now } ?? false)
        }
        put(entry.cliQ5, entry.cliQ5Reset, "q5")
        put(entry.cliQ7, entry.cliQ7Reset, "q7")
        if let qfUpdated = entry.cliQfUpdated, entry.cliQf != nil {
            let qfAge = now - qfUpdated
            result["qf"] = entry.cliQf
            if let reset = entry.cliQfReset { result["qf_reset"] = reset }
            result["qf_stale"] = qfAge > cliFreshTTL || qfAge < -300 || (entry.cliQfReset.map { $0 <= now } ?? false)
        }
        return result
    }

    /// 换号时间线上，`time` 那一刻当前登录的是哪个组织；落在第一条记录之前的归不了账号，返回 nil。
    static func org(at time: Int, in timeline: [ClaudeAccountSwitch]) -> String? {
        timeline.last(where: { $0.t <= time })?.org
    }

    /// 记下自动唤醒用命令行读到的额度。只更新已经认识的账号（按组织 ID），不新建账号、不动编号和换号时间线。
    @discardableResult
    static func recordCLI(
        org: String, q5: Double?, q5Reset: Int?, q7: Double?, q7Reset: Int?,
        qf: Double? = nil, qfReset: Int? = nil, at now: Int,
        into registry: inout ClaudeAccountRegistry
    ) -> Bool {
        let key = org.lowercased()
        guard var entry = registry.accounts[key], q5 != nil || q7 != nil || qf != nil else { return false }
        if q5 != nil || q7 != nil {
            if let q5 {
                entry.cliQ5 = q5
                entry.cliQ5Reset = q5Reset
            }
            if let q7 {
                entry.cliQ7 = q7
                entry.cliQ7Reset = q7Reset
            }
            entry.cliUpdated = now
        }
        if let qf {
            entry.cliQf = qf; entry.cliQfReset = qfReset
            entry.cliQfUpdated = now
        }
        registry.accounts[key] = entry
        return true
    }

    static func observeCLI(org: String, q5: Double?, q5Reset: Int?, q7: Double?, q7Reset: Int?,
                           qf: Double? = nil, qfReset: Int? = nil, at now: Int) {
        mutate { registry in
            recordCLI(org: org, q5: q5, q5Reset: q5Reset, q7: q7, q7Reset: q7Reset,
                      qf: qf, qfReset: qfReset, at: now, into: &registry)
        }
    }

    /// 读到新读数后调用：记账并落盘（有变化才写）。
    static func observe(_ observations: [ClaudeAccountObservation], discoveredAt: Int? = nil) {
        mutate { registry in
            let original = registry
            record(observations, into: &registry)
            if let discoveredAt { registry.lastDiscovery = discoveredAt }
            return registry != original
        }
    }

    /// 桌面版有新请求时调用：记下当前账号并落盘（有变化才写）。
    static func observeActive(org: String, at time: Int, since: Int) {
        mutate { registry in noteActive(org: org, at: time, since: since, in: &registry) }
    }

    /// 把按账号拆开的额度挂到 `raw["claude"]["accounts"]`；单账号时也把它的订阅信息挂到顶层。
    static func attach(to raw: inout [String: Any], now: Int = Int(Date().timeIntervalSince1970)) {
        guard var claude = raw["claude"] as? [String: Any] else { return }
        let registry = load()
        guard let list = payload(from: registry, now: now) else {
            claude.removeValue(forKey: "accounts")
            if let single = registry.accounts.values.first {
                attachSubscriptionFields(from: single, into: &claude)
            }
            raw["claude"] = claude
            return
        }
        claude["accounts"] = list
        // 顶层读数（菜单栏、额度提醒、额度轨迹、同步都读它）要讲「当前登录」的账号。
        // 否则自动唤醒用命令行读了没登录的账号后，顶层会变成那个账号的数（例如菜单栏一直写 100%）。
        if let live = list.first(where: { $0["live"] as? Bool == true }) {
            for key in ["q5", "q5_reset", "q5_stale", "q7", "q7_reset", "q7_stale",
                        "qf", "qf_reset", "qf_stale", "q_updated",
                        "subscription_until", "subscription_source",
                        "billing_type", "billing_interval",
                        "subscription_created_at", "subscription_details_url"] {
                claude[key] = live[key]
            }
            if let org = live["org"] as? String {
                var identities = raw["quota_identity"] as? [String: String] ?? [:]
                identities["claude"] = SHA256.hash(data: Data(org.utf8)).map { String(format: "%02x", $0) }.joined()
                raw["quota_identity"] = identities
            }
        }
        raw["claude"] = claude
    }
}
