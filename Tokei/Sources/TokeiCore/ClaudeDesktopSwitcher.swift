import Foundation

/// 元数据：某一个 Claude 桌面端登录态切片的账号标识、组织 ID 与保存时间（不含凭据）。
public struct ClaudeDesktopSliceMeta: Codable, Equatable, Sendable {
    public var accountUuid: String
    public var orgId: String?
    public var savedAt: Int
    public var items: [String]
    public var configKeys: [String]

    public init(accountUuid: String, orgId: String?, savedAt: Int, items: [String], configKeys: [String]) {
        self.accountUuid = accountUuid
        self.orgId = orgId
        self.savedAt = savedAt
        self.items = items
        self.configKeys = configKeys
    }
}

public enum ClaudeDesktopSwitchError: Error, Equatable {
    case invalidAccountId
    case configMissing
    case configUnreadable
    case notSignedIn
    case missingCookies
    case sliceNotFound(String)
    case sliceCorrupted(String)
    case backupMissing
    case ioFailed(String)

    public var localizedDescriptionZh: String {
        switch self {
        case .invalidAccountId:
            return "账号标识无效"
        case .configMissing:
            return "找不到 Claude 桌面端配置文件"
        case .configUnreadable:
            return "无法读取 Claude 桌面端配置文件"
        case .notSignedIn:
            return "Claude 桌面端当前未登录，无法保存登录态"
        case .missingCookies:
            return "当前目录缺少登录凭证文件，无法保存登录状态"
        case .sliceNotFound:
            return "尚未保存目标账号的登录状态，请先首次登录"
        case .sliceCorrupted:
            return "目标账号的登录状态已损坏，请点「重新登录」"
        case .backupMissing:
            return "找不到可回滚的备份目录"
        case .ioFailed(let detail):
            return "读写登录文件失败：\(detail)"
        }
    }
}

/// Claude 桌面端本地登录态热切换纯逻辑（仅读写本地文件，不触碰网络、不发 `/logout`）。
/// 调用方须先确保 `/Applications/Claude.app` 已完全退出，再调用 `saveCurrent` / `clearLocalLogin` / `restore` / `rollback`。
public enum ClaudeDesktopSwitcher {
    /// 与身份登录直接相关的 Electron 文件/目录；`Cache/`、`claude-code-sessions/`、`claude_desktop_config.json` 等保持共用不动。
    public static let sliceItems: [String] = [
        "Cookies",
        "Cookies-journal",
        "Local Storage",
        "Session Storage",
        "IndexedDB",
        "WebStorage",
        "Service Worker",
        "SharedStorage",
        "SharedStorage-wal",
        "DIPS",
        "DIPS-wal",
        "Trust Tokens",
        "Trust Tokens-journal",
        "Network Persistent State",
        "Preferences",
        "fcache",
    ]

    /// `config.json` 里随账号切换的键；其余键（窗口状态、按 UUID 分桶的设备令牌与插件白名单等）保留不动。
    public static let configAuthKeys: [String] = [
        "lastKnownAccountUuid",
        "oauth:tokenCache",
        "oauth:tokenCacheV2",
        "bootSideSessions",
        "bootSidebarPlaceholder",
        "windowSizeWasSignedIn",
    ]

    /// Claude 桌面端 `sessionKey` 有效期约 672 小时（28 天）；超过 25 天提醒可能临近过期。
    public static let cookieWarnDays = 25
    public static let defaultBackupKeep = 10

    // MARK: - 账号识别与映射

    public static func isSafeAccountId(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.count <= 128 else { return false }
        if s == "." || s == ".." || s.contains("/") || s.contains("\\") || s.contains("..") {
            return false
        }
        return s.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }
    }

    public static func normalizedId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return isSafeAccountId(s) ? s : nil
    }

    public static func currentAccountUuid(appDir: URL = TokeiPaths.claudeDesktopAppSupportDir()) -> String? {
        guard let cfg = try? readConfig(appDir: appDir) else { return nil }
        return normalizedId(cfg["lastKnownAccountUuid"] as? String)
    }

    /// 扫描 `<appDir>/claude-code-sessions/<accountUuid>/<orgId>` 并结合已保存切片的 `meta.json`，
    /// 建立 `orgId(小写) -> accountUuid(小写)` 的映射表。
    public static func orgToAccountMap(
        appDir: URL = TokeiPaths.claudeDesktopAppSupportDir(),
        vaultDir: URL = TokeiPaths.claudeSwitchVaultDir()
    ) -> [String: String] {
        var map: [String: String] = [:]
        // 先读已保存切片的元数据作为基线
        for (acct, meta) in listSlices(vaultDir: vaultDir) {
            if let org = normalizedId(meta.orgId) {
                map[org] = acct
            }
        }
        // 再用桌面端真实会话目录覆盖（与 AccountSync.sessionRows 同一来源）
        let sessionsRoot = appDir.appendingPathComponent("claude-code-sessions", isDirectory: true)
        let fm = FileManager.default
        if let acctNames = try? fm.contentsOfDirectory(atPath: sessionsRoot.path).sorted() {
            for rawAcct in acctNames where !rawAcct.hasPrefix(".") {
                guard let acct = normalizedId(rawAcct) else { continue }
                let acctURL = sessionsRoot.appendingPathComponent(rawAcct, isDirectory: true)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: acctURL.path, isDirectory: &isDir), isDir.boolValue else { continue }
                let orgNames = ((try? fm.contentsOfDirectory(atPath: acctURL.path)) ?? []).filter { !$0.hasPrefix(".") }
                for rawOrg in orgNames {
                    let orgURL = acctURL.appendingPathComponent(rawOrg, isDirectory: true)
                    var orgIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: orgURL.path, isDirectory: &orgIsDir), orgIsDir.boolValue,
                          let org = normalizedId(rawOrg)
                    else { continue }
                    map[org] = acct
                }
            }
        }
        return map
    }

    /// 反查某个 `accountUuid` 对应的唯一 `orgId`（若只有一个组织目录）。
    public static func orgId(
        forAccountUuid accountUuid: String,
        appDir: URL = TokeiPaths.claudeDesktopAppSupportDir(),
        vaultDir: URL = TokeiPaths.claudeSwitchVaultDir()
    ) -> String? {
        guard let acct = normalizedId(accountUuid) else { return nil }
        let acctURL = appDir
            .appendingPathComponent("claude-code-sessions", isDirectory: true)
            .appendingPathComponent(acct, isDirectory: true)
        let fm = FileManager.default
        if let entries = try? fm.contentsOfDirectory(atPath: acctURL.path) {
            let orgs = entries.filter { !$0.hasPrefix(".") }.compactMap { raw -> String? in
                var isDir: ObjCBool = false
                let url = acctURL.appendingPathComponent(raw, isDirectory: true)
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return nil }
                return normalizedId(raw)
            }
            if orgs.count == 1 { return orgs[0] }
        }
        return listSlices(vaultDir: vaultDir)[acct]?.orgId
    }

    /// 列出所有完整可用的登录态切片（必须同时包含 `Cookies` 与可解析的 `config-keys.json`）。
    public static func listSlices(vaultDir: URL = TokeiPaths.claudeSwitchVaultDir()) -> [String: ClaudeDesktopSliceMeta] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: vaultDir.path) else { return [:] }
        var result: [String: ClaudeDesktopSliceMeta] = [:]
        for name in entries where !name.hasPrefix(".") {
            guard let acct = normalizedId(name) else { continue }
            let dir = vaultDir.appendingPathComponent(name, isDirectory: true)
            guard isValidSliceDirectory(dir) else { continue }
            let metaURL = dir.appendingPathComponent("meta.json")
            if let data = try? Data(contentsOf: metaURL),
               let meta = try? JSONDecoder().decode(ClaudeDesktopSliceMeta.self, from: data) {
                result[acct] = meta
            } else {
                let mtime = (try? fm.attributesOfItem(atPath: dir.appendingPathComponent("Cookies").path)[.modificationDate] as? Date)
                    .map { Int($0.timeIntervalSince1970) } ?? 0
                result[acct] = ClaudeDesktopSliceMeta(
                    accountUuid: acct,
                    orgId: nil,
                    savedAt: mtime,
                    items: sliceItems.filter { fm.fileExists(atPath: dir.appendingPathComponent($0).path) },
                    configKeys: []
                )
            }
        }
        return result
    }

    public static func sliceAgeDays(_ meta: ClaudeDesktopSliceMeta, now: Int = Int(Date().timeIntervalSince1970)) -> Int {
        guard meta.savedAt > 0, now >= meta.savedAt else { return 0 }
        return (now - meta.savedAt) / 86_400
    }

    // MARK: - 备份 / 保存 / 清理 / 还原 / 回滚

    @discardableResult
    public static func backup(
        appDir: URL = TokeiPaths.claudeDesktopAppSupportDir(),
        backupsDir: URL = TokeiPaths.claudeSwitchBackupsDir(),
        now: Int = Int(Date().timeIntervalSince1970),
        keep: Int = defaultBackupKeep
    ) throws -> URL {
        do {
            try AtomicFileStore.ensurePrivateDirectory(backupsDir)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let stamp = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(now)))
            let suffix = String(UUID().uuidString.prefix(6)).lowercased()
            let dst = backupsDir.appendingPathComponent("backup-\(stamp)-\(suffix)", isDirectory: true)
            try AtomicFileStore.ensurePrivateDirectory(dst)
            let fm = FileManager.default
            for item in sliceItems + ["config.json"] {
                let src = appDir.appendingPathComponent(item)
                if fm.fileExists(atPath: src.path) {
                    try copyEntry(from: src, to: dst.appendingPathComponent(item))
                }
            }
            pruneBackups(in: backupsDir, keep: keep)
            return dst
        } catch let e as ClaudeDesktopSwitchError {
            throw e
        } catch {
            throw ClaudeDesktopSwitchError.ioFailed(error.localizedDescription)
        }
    }

    @discardableResult
    public static func saveCurrent(
        appDir: URL = TokeiPaths.claudeDesktopAppSupportDir(),
        vaultDir: URL = TokeiPaths.claudeSwitchVaultDir(),
        orgHint: String? = nil,
        now: Int = Int(Date().timeIntervalSince1970)
    ) throws -> ClaudeDesktopSliceMeta {
        let cfg = try readConfig(appDir: appDir)
        guard let acct = normalizedId(cfg["lastKnownAccountUuid"] as? String) else {
            throw ClaudeDesktopSwitchError.notSignedIn
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: appDir.appendingPathComponent("Cookies").path) else {
            throw ClaudeDesktopSwitchError.missingCookies
        }
        do {
            try AtomicFileStore.ensurePrivateDirectory(vaultDir)
            let stage = vaultDir.appendingPathComponent(".\(acct).tmp.\(UUID().uuidString.prefix(8))", isDirectory: true)
            try? fm.removeItem(at: stage)
            try AtomicFileStore.ensurePrivateDirectory(stage)
            defer { try? fm.removeItem(at: stage) }

            var copied: [String] = []
            for item in sliceItems {
                let src = appDir.appendingPathComponent(item)
                if fm.fileExists(atPath: src.path) {
                    try copyEntry(from: src, to: stage.appendingPathComponent(item))
                    copied.append(item)
                }
            }

            var authKeys: [String: Any] = [:]
            for key in configAuthKeys {
                if let val = cfg[key] {
                    authKeys[key] = val
                }
            }
            let keysData = try JSONSerialization.data(withJSONObject: authKeys, options: [.sortedKeys])
            try AtomicFileStore.writePrivate(keysData, to: stage.appendingPathComponent("config-keys.json"), syncDirectory: false)

            let resolvedOrg = normalizedId(orgHint) ?? orgId(forAccountUuid: acct, appDir: appDir, vaultDir: vaultDir)
            let meta = ClaudeDesktopSliceMeta(
                accountUuid: acct,
                orgId: resolvedOrg,
                savedAt: now,
                items: copied,
                configKeys: authKeys.keys.sorted()
            )
            try AtomicFileStore.writePrivateJSON(
                meta,
                to: stage.appendingPathComponent("meta.json"),
                outputFormatting: [.prettyPrinted, .sortedKeys],
                syncDirectory: false
            )

            let target = vaultDir.appendingPathComponent(acct, isDirectory: true)
            if fm.fileExists(atPath: target.path) {
                try fm.removeItem(at: target)
            }
            try fm.moveItem(at: stage, to: target)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
            return meta
        } catch let e as ClaudeDesktopSwitchError {
            throw e
        } catch {
            throw ClaudeDesktopSwitchError.ioFailed(error.localizedDescription)
        }
    }

    public static func clearLocalLogin(appDir: URL = TokeiPaths.claudeDesktopAppSupportDir()) throws {
        let fm = FileManager.default
        do {
            for item in sliceItems {
                let target = appDir.appendingPathComponent(item)
                if fm.fileExists(atPath: target.path) {
                    try fm.removeItem(at: target)
                }
            }
            if fm.fileExists(atPath: appDir.appendingPathComponent("config.json").path) {
                var cfg = try readConfig(appDir: appDir)
                for key in configAuthKeys {
                    cfg.removeValue(forKey: key)
                }
                try writeConfig(cfg, appDir: appDir)
            }
        } catch let e as ClaudeDesktopSwitchError {
            throw e
        } catch {
            throw ClaudeDesktopSwitchError.ioFailed(error.localizedDescription)
        }
    }

    /// 准备重新登录 / 首次登录：先备份；若当前已登录则先保存当前账号切片（不发 `/logout`），
    /// 若当前已处于未登录状态（例如凭证过期跳到了登录页）则跳过保存当前号，直接清理本地残留。
    public static func prepareCapture(
        appDir: URL = TokeiPaths.claudeDesktopAppSupportDir(),
        vaultDir: URL = TokeiPaths.claudeSwitchVaultDir(),
        backupsDir: URL = TokeiPaths.claudeSwitchBackupsDir(),
        now: Int = Int(Date().timeIntervalSince1970)
    ) throws -> (backupURL: URL, savedAccountUuid: String?) {
        let bk = try backup(appDir: appDir, backupsDir: backupsDir, now: now)
        let fm = FileManager.default
        var savedAccountUuid: String?
        if currentAccountUuid(appDir: appDir) != nil,
           fm.fileExists(atPath: appDir.appendingPathComponent("Cookies").path) {
            let meta = try saveCurrent(appDir: appDir, vaultDir: vaultDir, now: now)
            savedAccountUuid = meta.accountUuid
        }
        try clearLocalLogin(appDir: appDir)
        return (bk, savedAccountUuid)
    }

    public static func restore(
        accountUuid rawAccountUuid: String,
        appDir: URL = TokeiPaths.claudeDesktopAppSupportDir(),
        vaultDir: URL = TokeiPaths.claudeSwitchVaultDir()
    ) throws {
        guard let acct = normalizedId(rawAccountUuid) else {
            throw ClaudeDesktopSwitchError.invalidAccountId
        }
        let sliceDir = vaultDir.appendingPathComponent(acct, isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: sliceDir.path) else {
            throw ClaudeDesktopSwitchError.sliceNotFound(acct)
        }
        guard isValidSliceDirectory(sliceDir) else {
            throw ClaudeDesktopSwitchError.sliceCorrupted(acct)
        }
        let keysURL = sliceDir.appendingPathComponent("config-keys.json")
        guard let keysData = try? Data(contentsOf: keysURL),
              let authKeys = (try? JSONSerialization.jsonObject(with: keysData)) as? [String: Any]
        else {
            throw ClaudeDesktopSwitchError.sliceCorrupted(acct)
        }

        var cfg = try readConfig(appDir: appDir)
        do {
            for item in sliceItems {
                let src = sliceDir.appendingPathComponent(item)
                let dst = appDir.appendingPathComponent(item)
                if fm.fileExists(atPath: dst.path) {
                    try fm.removeItem(at: dst)
                }
                if fm.fileExists(atPath: src.path) {
                    try copyEntry(from: src, to: dst)
                }
            }
            for key in configAuthKeys {
                cfg.removeValue(forKey: key)
            }
            for (key, value) in authKeys {
                cfg[key] = value
            }
            try writeConfig(cfg, appDir: appDir)
        } catch let e as ClaudeDesktopSwitchError {
            throw e
        } catch {
            throw ClaudeDesktopSwitchError.ioFailed(error.localizedDescription)
        }
    }

    public static func rollback(
        from backupDir: URL,
        appDir: URL = TokeiPaths.claudeDesktopAppSupportDir()
    ) throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: backupDir.path, isDirectory: &isDir), isDir.boolValue else {
            throw ClaudeDesktopSwitchError.backupMissing
        }
        do {
            for item in sliceItems + ["config.json"] {
                let src = backupDir.appendingPathComponent(item)
                let dst = appDir.appendingPathComponent(item)
                if fm.fileExists(atPath: dst.path) {
                    try fm.removeItem(at: dst)
                }
                if fm.fileExists(atPath: src.path) {
                    try copyEntry(from: src, to: dst)
                }
            }
        } catch {
            throw ClaudeDesktopSwitchError.ioFailed(error.localizedDescription)
        }
    }

    // MARK: - 内部辅助

    private static func isValidSliceDirectory(_ dir: URL) -> Bool {
        let fm = FileManager.default
        let cookies = dir.appendingPathComponent("Cookies")
        let keys = dir.appendingPathComponent("config-keys.json")
        guard fm.fileExists(atPath: cookies.path),
              let data = try? Data(contentsOf: keys),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              normalizedId(obj["lastKnownAccountUuid"] as? String) != nil
        else { return false }
        return true
    }

    private static func readConfig(appDir: URL) throws -> [String: Any] {
        let cfgURL = appDir.appendingPathComponent("config.json")
        guard FileManager.default.fileExists(atPath: cfgURL.path) else {
            throw ClaudeDesktopSwitchError.configMissing
        }
        guard let data = try? Data(contentsOf: cfgURL),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            throw ClaudeDesktopSwitchError.configUnreadable
        }
        return obj
    }

    private static func writeConfig(_ dict: [String: Any], appDir: URL) throws {
        let cfgURL = appDir.appendingPathComponent("config.json")
        let data = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
        try AtomicFileStore.writePrivate(data, to: cfgURL, syncDirectory: false)
    }

    private static func copyEntry(from src: URL, to dst: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: dst.path) {
            try fm.removeItem(at: dst)
        }
        try fm.copyItem(at: src, to: dst)
    }

    private static func pruneBackups(in backupsDir: URL, keep: Int) {
        guard keep > 0 else { return }
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: backupsDir.path) else { return }
        let dirs = names
            .filter { $0.hasPrefix("backup-") }
            .sorted(by: >)
        if dirs.count <= keep { return }
        for old in dirs.dropFirst(keep) {
            try? fm.removeItem(at: backupsDir.appendingPathComponent(old, isDirectory: true))
        }
    }
}
