import Foundation
import Darwin
import LocalAuthentication
import Security

/// 用户在设置里填的第三方额度查询密钥（存在钥匙串里，账户名就是这个原始值）。
enum ProviderSecret: String {
    case sub2api
    case zai
    case minimax
}

/// 额度查询密钥的存取，以及交给采集器的环境变量。规格见 docs/app-spec/credentials.md。
///
/// 读写钥匙串一律不弹授权框：后台每 30 秒刷新一次，弹框会把用户烦死，也可能让进程卡住。
/// 只有用户在设置里点「授权 Zed」（`--zed-authorize`）时才允许系统弹框。
enum ProviderCredentialStore {
    /// 「已清除」：清空密钥时写这个值而不删条目，读到它等于没有。
    private static let clearedMarker = "__TOKEI_PROVIDER_CLEARED_V1__"
    private static let openCodeGoProvider = "opencode_go"
    /// 环境变量结果最多复用这么久；配置、Zed 设置、相关环境变量一变就立即重读。
    private static let overridesCacheTTL: TimeInterval = 60

#if TOKEI_PROVIDER_CREDENTIAL_STORE_TEST
    // 测试版用一次性的服务名和临时钥匙串文件，读写永远碰不到用户真实的密钥。
    private static let service = "com.tokei.app.provider-api-key.test." + UUID().uuidString
    private static let testKeychainURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("tokei-provider-" + UUID().uuidString + ".keychain-db")
    static let providerConfigURL = testKeychainURL.deletingPathExtension().appendingPathExtension("json")
    private static let testKeychain: SecKeychain = {
        let password = Data("tokei-provider-test".utf8)
        var created: SecKeychain?
        let status = testKeychainURL.path.withCString { path in
            password.withUnsafeBytes { bytes in
                SecKeychainCreate(path, UInt32(password.count), bytes.baseAddress, false, nil, &created)
            }
        }
        guard status == errSecSuccess, let created else {
            fatalError("Unable to create isolated provider test keychain: \(status)")
        }
        return created
    }()

    static func purgeTestItems() {
        for provider in [ProviderSecret.sub2api, .zai, .minimax] {
            let query = Quiet.query(itemQuery(provider))
            _ = Quiet.run { SecItemDelete(query as CFDictionary) }
        }
    }

    static func destroyTestKeychain() {
        _ = SecKeychainDelete(testKeychain)
        try? FileManager.default.removeItem(at: testKeychainURL)
        try? FileManager.default.removeItem(at: providerConfigURL)
    }
#else
    // v2：早期临时签名版本建的条目绑在一次性的代码签名上，读它们时系统可能一直卡住（就算禁了弹框），
    // 所以换了新服务名，也不去碰旧的。
    private static let service = "com.tokei.app.provider-api-key.v2"
    private static var providerConfigURL: URL { TokeiPaths.configFile }
#endif

    // MARK: 命令行入口（设置里的 Zed 授权按钮会以子进程方式调用）

    static func runIfRequested() -> Bool {
        let arguments = CommandLine.arguments
        let interactive: Bool
        if arguments.contains("--zed-authorize") {
            interactive = true
        } else if arguments.contains("--zed-verify") {
            interactive = false
        } else {
            return false
        }
        let found = zedCredentials(allowInteraction: interactive) != nil
        print(found ? "ok" : "unavailable")
        exit(found ? 0 : 2)
    }

    // MARK: 自己保存的密钥

    static func token(for provider: ProviderSecret) -> String? {
        var query = Quiet.query(itemQuery(provider))
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: AnyObject?
        guard Quiet.run({ SecItemCopyMatching(query as CFDictionary, &found) }) == errSecSuccess,
              let data = found as? Data,
              let stored = String(data: data, encoding: .utf8),
              stored != clearedMarker else { return nil }
        let token = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// 保存密钥；传空白等于清除（写「已清除」标记）。返回是否写成功。
    @discardableResult
    static func setToken(_ token: String, for provider: ProviderSecret) -> Bool {
        defer { invalidateOverridesCache() }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let stored = trimmed.isEmpty ? clearedMarker : trimmed
        return save(Data(stored.utf8), for: provider) == errSecSuccess
    }

    /// 先改已有条目，没有再新建；新建的条目只在本机、开机解锁后可读，不随钥匙串同步。
    private static func save(_ data: Data, for provider: ProviderSecret) -> OSStatus {
        let existing = Quiet.query(itemQuery(provider))
        let updated = SecItemUpdate(existing as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard updated == errSecItemNotFound else { return updated }

        var item = itemQuery(provider)
#if TOKEI_PROVIDER_CREDENTIAL_STORE_TEST
        item.removeValue(forKey: kSecMatchSearchList as String)
        item[kSecUseKeychain as String] = testKeychain
#endif
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(Quiet.query(item) as CFDictionary, nil)
    }

    private static func itemQuery(_ provider: ProviderSecret) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.rawValue,
        ]
#if TOKEI_PROVIDER_CREDENTIAL_STORE_TEST
        query[kSecMatchSearchList as String] = [testKeychain]
#endif
        return query
    }

    // MARK: 交给采集器的环境变量

    /// 一次计算的结果，以及判断它还能不能用的依据。
    private struct OverridesSnapshot {
        var config: FileStamp
        var zedSettingsModified: Date?
        var switches: String
        var computedAt: Date
        var values: [String: String]
    }

    private struct FileStamp: Equatable {
        var modified: Date?
        var size: Int?

        init(_ url: URL) {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            modified = attributes?[.modificationDate] as? Date
            size = (attributes?[.size] as? NSNumber)?.intValue
        }
    }

    private static let cacheLock = NSLock()
    private static var overridesCache: OverridesSnapshot?

    static func invalidateOverridesCache() {
        cacheLock.lock()
        overridesCache = nil
        cacheLock.unlock()
    }

    private static var zedSettingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/zed/settings.json")
    }

    /// 已开启查询的来源，把密钥按采集器认的变量名交出去；没开的来源连钥匙串都不读。
    static func environmentOverrides() -> [String: String] {
        let config = FileStamp(providerConfigURL)
        let zedModified = FileStamp(zedSettingsURL).modified
        let environment = ProcessInfo.processInfo.environment
        let switches = ["TOKEI_SUB2API_QUOTA", "TOKEI_ZAI_QUOTA", "TOKEI_MINIMAX_QUOTA", "TOKEI_ZED_QUOTA"]
            .map { environment[$0] ?? "" }
            .joined(separator: "|")

        cacheLock.lock()
        let cached = overridesCache
        cacheLock.unlock()
        if let cached, cached.config == config, cached.zedSettingsModified == zedModified,
           cached.switches == switches, Date().timeIntervalSince(cached.computedAt) < overridesCacheTTL {
            return cached.values
        }

        var values: [String: String] = [:]
        let savedKeys: [(ProviderSecret, String)] = [
            (.sub2api, "SUB2API_API_KEY"), (.zai, "Z_AI_API_KEY"), (.minimax, "TOKEI_MINIMAX_API_KEY"),
        ]
        for (provider, variable) in savedKeys where providerQuotaEnabled(provider.rawValue) {
            values[variable] = token(for: provider)
        }
        if providerQuotaEnabled("zed"), let zed = zedCredentials() {
            values["TOKEI_ZED_USER_ID"] = zed.userID
            values["TOKEI_ZED_ACCESS_TOKEN"] = zed.accessToken
        }

        cacheLock.lock()
        overridesCache = OverridesSnapshot(config: config, zedSettingsModified: zedModified, switches: switches,
                                           computedAt: Date(), values: values)
        cacheLock.unlock()
        return values
    }

    static var openCodeGoQuotaEnabled: Bool {
        providerQuotaEnabled(openCodeGoProvider)
    }

    /// 某个来源的额度查询开没开。环境变量 `TOKEI_<来源>_QUOTA=1/0` 优先（OpenCode Go 不认），
    /// 其次是 App 配置里的 `<来源>_quota_enabled`，都没有就是关。
    private static func providerQuotaEnabled(_ provider: String) -> Bool {
        let isOpenCodeGo = provider == openCodeGoProvider
        if !isOpenCodeGo {
            switch ProcessInfo.processInfo.environment["TOKEI_\(provider.uppercased())_QUOTA"] {
            case "1": return true
            case "0": return false
            default: break
            }
        }
        guard let data = try? Data(contentsOf: providerConfigURL),
              let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        let setting = config["\(provider)_quota_enabled"]
        guard isOpenCodeGo else { return setting as? Bool ?? false }
        // OpenCode Go 要用户明确同意：只认 JSON 里真正的 true（数字 1 也能桥接成 Bool，不算）
        guard let flag = setting as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
        return flag.boolValue
    }

    // MARK: Zed 自己存在钥匙串里的登录凭据（只读）

    private struct ZedSettings: Decodable {
        var credentialsURL: String?
        var serverURL: String?

        enum CodingKeys: String, CodingKey {
            case credentialsURL = "credentials_url"
            case serverURL = "server_url"
        }
    }

    /// Zed 用服务器地址当钥匙串条目名：设置里的 credentials_url、其次 server_url，默认 https://zed.dev。
    /// 先找互联网密码，再找通用密码。
    private static func zedCredentials(allowInteraction: Bool = false) -> (userID: String, accessToken: String)? {
        let settings = (try? Data(contentsOf: zedSettingsURL))
            .flatMap { try? JSONDecoder().decode(ZedSettings.self, from: $0) }
        let server = [settings?.credentialsURL, settings?.serverURL]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "https://zed.dev"
        let lookups: [(itemClass: CFString, attribute: CFString)] = [
            (kSecClassInternetPassword, kSecAttrServer),
            (kSecClassGenericPassword, kSecAttrService),
        ]
        for lookup in lookups {
            if let found = zedItem(lookup.itemClass, lookup.attribute, server, allowInteraction: allowInteraction) {
                return found
            }
        }
        return nil
    }

    private static func zedItem(_ itemClass: CFString, _ attribute: CFString, _ server: String,
                                allowInteraction: Bool) -> (userID: String, accessToken: String)? {
        var query: [String: Any] = [
            kSecClass as String: itemClass,
            attribute as String: server,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
        ]
        var found: AnyObject?
        let status: OSStatus
        if allowInteraction {
            status = SecItemCopyMatching(query as CFDictionary, &found)
        } else {
            query = Quiet.query(query)
            status = Quiet.run { SecItemCopyMatching(query as CFDictionary, &found) }
        }
        guard status == errSecSuccess,
              let item = found as? [String: Any],
              let userID = item[kSecAttrAccount as String] as? String,
              !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let data = item[kSecValueData as String] as? Data,
              let accessToken = String(data: data, encoding: .utf8),
              !accessToken.isEmpty else { return nil }
        return (userID, accessToken)
    }

    // MARK: 不弹框的钥匙串访问

    private enum Quiet {
        /// 系统里「认证界面一律失败」的取值；新系统才有这个符号，取不到就用它的字面值。
        private static let failUI: String = {
            let fallback = "u_AuthUIF"
            guard let security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW) else {
                return fallback
            }
            defer { dlclose(security) }
            guard let symbol = dlsym(security, "kSecUseAuthenticationUIFail") else { return fallback }
            return symbol.assumingMemoryBound(to: CFString?.self).pointee as String? ?? fallback
        }()

        /// 给查询加上「不许交互」的认证上下文和「要认证就直接失败」。
        static func query(_ base: [String: Any]) -> [String: Any] {
            let context = LAContext()
            context.interactionNotAllowed = true
            var query = base
            query[kSecUseAuthenticationContext as String] = context
            query[kSecUseAuthenticationUI as String] = failUI as CFString
            return query
        }

        /// 进程级的「钥匙串交互」开关是全局的：加锁关掉，执行完恢复原值。读不到或关不掉就不执行。
        private static let lock = NSLock()

        static func run(_ body: () -> OSStatus) -> OSStatus {
            lock.lock()
            defer { lock.unlock() }
            var wasAllowed: DarwinBoolean = false
            guard SecKeychainGetUserInteractionAllowed(&wasAllowed) == errSecSuccess,
                  SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else {
                return errSecInteractionNotAllowed
            }
            defer { _ = SecKeychainSetUserInteractionAllowed(wasAllowed.boolValue) }
            return body()
        }
    }
}
