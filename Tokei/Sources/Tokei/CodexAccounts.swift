import Foundation
import CryptoKit

/// Codex（ChatGPT 登录）多账号：把 `~/.codex/auth.json` 存成多份，一键换回去。
///
/// 切号 = 换文件。Codex 的刷新令牌是一次性的，用过就轮换，所以只要有一份「活」的
/// auth.json（Codex 正在用的），存档里的同一账号就可能过期。规则：
/// - 切走之前，先把活的那份写回它自己的存档（令牌更新时间更晚才写）；
/// - 当前登录的账号没存过就拒绝切换，免得把还没存档的登录覆盖掉；
/// - 覆盖前把活的 auth.json 备份成 `auth.json.tokei-bak`，覆盖后读回核对。
/// 令牌文件和 auth.json 同级别保护：目录 0700、文件 0600。
struct CodexAccountRecord: Codable, Identifiable, Equatable {
    var id: String
    var email: String
    var plan: String?
    var chatgptAccountID: String
    var label: String?
    var savedAt: Date
    var lastRefresh: Date?
}

enum CodexAccountError: Error, Equatable {
    case noLiveLogin
    case notChatGPTLogin
    case unreadable
    case currentNotSaved
    case unknownAccount
    case writeFailed
    case verifyFailed
}

struct CodexAccountStore {
    struct Identity: Equatable {
        var id: String
        var email: String
        var plan: String?
        var chatgptAccountID: String
        var lastRefresh: Date?
    }

    /// 含 `auth.json` 的目录，默认 `~/.codex`。
    let codexHome: URL
    /// 账号索引和令牌文件所在目录，默认 `~/.tokei`。
    let storeRoot: URL

    init(codexHome: URL? = nil, storeRoot: URL? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.codexHome = codexHome ?? home.appendingPathComponent(".codex")
        self.storeRoot = storeRoot ?? home.appendingPathComponent(".tokei")
    }

    var liveAuthURL: URL { codexHome.appendingPathComponent("auth.json") }
    var backupURL: URL { codexHome.appendingPathComponent("auth.json.tokei-bak") }
    private var indexURL: URL { storeRoot.appendingPathComponent("codex_accounts.json") }
    private var tokenDir: URL { storeRoot.appendingPathComponent("codex_accounts", isDirectory: true) }
    private func tokenURL(_ id: String) -> URL { tokenDir.appendingPathComponent(id + ".json") }

    // MARK: - 解析

    /// 从 auth.json 内容里认出是哪个账号。只认 ChatGPT 登录（有 tokens）。
    static func identity(fromAuth data: Data) -> Identity? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let idToken = tokens["id_token"] as? String,
              let claims = jwtPayload(idToken),
              let email = (claims["email"] as? String)?.lowercased(), !email.isEmpty
        else { return nil }
        let auth = claims["https://api.openai.com/auth"] as? [String: Any]
        let accountID = (tokens["account_id"] as? String)
            ?? (auth?["chatgpt_account_id"] as? String) ?? ""
        let plan = auth?["chatgpt_plan_type"] as? String
        let digest = SHA256.hash(data: Data("\(email)|\(accountID)".utf8))
        let id = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return Identity(
            id: id, email: email, plan: plan, chatgptAccountID: accountID,
            lastRefresh: (root["last_refresh"] as? String).flatMap(parseDate)
        )
    }

    private static func jwtPayload(_ jwt: String) -> [String: Any]? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func parseDate(_ value: String) -> Date? {
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = frac.date(from: value) { return date }
        return ISO8601DateFormatter().date(from: value)
    }

    // MARK: - 读

    func liveAuthData() -> Data? { try? Data(contentsOf: liveAuthURL) }

    /// Codex 现在登录的是谁。没登录、或是 API Key 登录时为 nil。
    func liveIdentity() -> Identity? { liveAuthData().flatMap(Self.identity(fromAuth:)) }

    func list() -> [CodexAccountRecord] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return ((try? decoder.decode([CodexAccountRecord].self, from: data)) ?? [])
            .sorted { $0.savedAt < $1.savedAt }
    }

    private func storedAuth(_ id: String) -> Data? { try? Data(contentsOf: tokenURL(id)) }

    /// 把更新过的令牌写回某账号的存档（唤醒后用）。
    func writeStoredAuth(_ data: Data, for id: String) throws { try writeSecure(data, to: tokenURL(id)) }

    // MARK: - 写

    /// 把 Codex 当前登录存成一个账号（已存过的就更新令牌）。
    @discardableResult
    func saveCurrent(label: String? = nil, now: Date = Date()) throws -> CodexAccountRecord {
        guard let data = liveAuthData() else { throw CodexAccountError.noLiveLogin }
        return try saveAuth(data, label: label, now: now)
    }

    /// 把一份 auth.json 内容存成账号（不碰 Codex 正在用的登录）。
    @discardableResult
    func saveAuth(_ data: Data, label: String? = nil, now: Date = Date()) throws -> CodexAccountRecord {
        guard let identity = Self.identity(fromAuth: data) else { throw CodexAccountError.notChatGPTLogin }
        try writeSecure(data, to: tokenURL(identity.id))
        var records = list()
        var record = CodexAccountRecord(
            id: identity.id, email: identity.email, plan: identity.plan,
            chatgptAccountID: identity.chatgptAccountID, label: label,
            savedAt: Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down)),
            lastRefresh: identity.lastRefresh
        )
        if let index = records.firstIndex(where: { $0.id == identity.id }) {
            record.savedAt = records[index].savedAt
            record.label = label ?? records[index].label
            records[index] = record
        } else {
            records.append(record)
        }
        try saveIndex(records)
        return record
    }

    func rename(_ id: String, to label: String?) throws {
        var records = list()
        guard let index = records.firstIndex(where: { $0.id == id }) else { throw CodexAccountError.unknownAccount }
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        records[index].label = (trimmed?.isEmpty ?? true) ? nil : trimmed
        try saveIndex(records)
    }

    func remove(_ id: String) throws {
        let records = list().filter { $0.id != id }
        try saveIndex(records)
        try? FileManager.default.removeItem(at: tokenURL(id))
    }

    /// 换成存档里的某个账号。Codex 要重启才会读到新的 auth.json。
    func switchTo(_ id: String) throws {
        guard list().contains(where: { $0.id == id }),
              let target = storedAuth(id),
              let targetIdentity = Self.identity(fromAuth: target)
        else { throw CodexAccountError.unknownAccount }

        if let liveData = liveAuthData() {
            if let live = Self.identity(fromAuth: liveData) {
                if live.id == id { return }
                guard list().contains(where: { $0.id == live.id }) else {
                    throw CodexAccountError.currentNotSaved
                }
                try writeBack(liveData, live: live)
            }
            try writeSecure(liveData, to: backupURL)
        }

        try writeSecure(target, to: liveAuthURL)
        guard liveIdentity() == targetIdentity else { throw CodexAccountError.verifyFailed }
    }

    /// 活的这份令牌比存档新才写回；时间相同或更旧，说明存档更好，不动。
    private func writeBack(_ liveData: Data, live: Identity) throws {
        if let stored = storedAuth(live.id), let storedIdentity = Self.identity(fromAuth: stored),
           let storedStamp = storedIdentity.lastRefresh,
           let liveStamp = live.lastRefresh, liveStamp <= storedStamp {
            return
        }
        try writeSecure(liveData, to: tokenURL(live.id))
        var records = list()
        if let index = records.firstIndex(where: { $0.id == live.id }) {
            records[index].lastRefresh = live.lastRefresh
            records[index].plan = live.plan
            try saveIndex(records)
        }
    }

    // MARK: - 落盘

    private func saveIndex(_ records: [CodexAccountRecord]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(records) else { throw CodexAccountError.writeFailed }
        try writeSecure(data, to: indexURL)
    }

    /// 同目录临时文件 + 改名，权限 0600；上级目录没有就以 0700 建出来。
    private func writeSecure(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        do {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
            }
            let tmp = dir.appendingPathComponent(".tokei-\(UUID().uuidString).tmp")
            guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CodexAccountError.writeFailed
            }
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: url)
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch let error as CodexAccountError {
            throw error
        } catch {
            throw CodexAccountError.writeFailed
        }
    }
}
