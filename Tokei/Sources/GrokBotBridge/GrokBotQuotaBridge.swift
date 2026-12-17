import Foundation
import Security
import CommonCrypto
import Darwin
import LocalAuthentication

/// Grok Bot 桌面端的额度与用量读取，跑在单独签名的小助手进程里（规格 docs/app-spec/credentials.md）。
///
/// 流程：从钥匙串取 Grok Bot 的「Safe Storage」主密码 → 解开它本地保存的登录令牌和机器 ID →
/// 带着令牌直接问它的服务器要额度和用量事件 → 只把清洗过的数字交给采集器。
/// 令牌、密码只在内存里用，不写盘、不打印。后台读取一律不弹钥匙串授权框；
/// 只有用户在设置里点「授权」时才允许弹一次，并把本助手加进该条目的解密白名单。
public enum GrokBotQuotaBridge: Swift.Sendable {
    /// 助手协议版本，App 据此判断要不要换新助手。5：`--grok-bot-data-json` 支持 `--since <毫秒>`。
    private static let helperVersion = "5"

    private static let safeStorageService = "Grok Bot Safe Storage"
    private static let host = "api2.cursor.sh"
    private static let quotaURL = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetSandUsageStatus")!
    private static let usageURL = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetFilteredUsageEvents")!
    /// 单个响应、请求体、本地密文文件的上限；用量分页的响应单独放宽。
    private static let responseByteLimit = 2 * 1024 * 1024
    private static let usagePageByteLimit = 16 * 1024 * 1024
    private static let eventsPerPage = 1_000
    /// 平时只补最近两天（`--since`），这是第一次从年初全量拉时的页数上限：十万条。
    private static let pageCountLimit = 100

    fileprivate struct Credential {
        let token, machineID: String
    }

    // MARK: - 命令行入口

    public static func runIfRequested() -> Swift.Bool {
        let arguments = CommandLine.arguments
        if arguments.contains("--grok-bot-helper-version") {
            print(helperVersion)
            Darwin.exit(0)
        }
        if arguments.contains("--grok-bot-authorize") { finish(ok: authorize()) }
        if arguments.contains("--grok-bot-verify") { finish(ok: verifyPersistentAuthorization()) }
        if arguments.contains("--grok-bot-data-json") { emit(fetchDataJSON(allowInteraction: false)) }
        if arguments.contains("--grok-bot-quota-json") { emit(fetchQuotaJSON(allowInteraction: false)) }
        let handled: Bool = false
        return handled
    }

    private static func finish(ok: Bool) -> Never {
        print(ok ? "ok" : "unavailable")
        exit(ok ? 0 : 2)
    }

    private static func emit(_ json: Data?) -> Never {
        guard let json else { exit(2) }
        FileHandle.standardOutput.write(json)
        exit(0)
    }

    // MARK: - 授权

    /// 用户点「授权」：允许系统弹框。点「允许」可能只放行这一次读取，所以再把本助手写进
    /// 条目的解密白名单；真正是否长期有效交给随后的 `--grok-bot-verify`（新进程）去验证。
    static func authorize() -> Bool {
        guard let found = credentialResult(allowInteraction: true, requireMarker: false, returnKeychainItem: true)
        else { return false }
        if let item = found.keychainItem { _ = persistCurrentAppAccess(to: item) }
        return true
    }

    /// 不弹框读得到，说明授权已长期生效：记下授权标记，之后后台读取才会进行。
    static func verifyPersistentAuthorization() -> Bool {
        guard credential(allowInteraction: false, requireMarker: false) != nil else { return false }
        recordAuthorization()
        return true
    }

    private static var authorizationMarkerURL: URL {
        if let custom = ProcessInfo.processInfo.environment["TOKEI_GROK_BOT_AUTH_MARKER"], !custom.isEmpty {
            return URL(fileURLWithPath: NSString(string: custom).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tokei/grok_bot_keychain_authorized")
    }

    /// 写入授权时刻（只有本人可读写）。写失败就保留原来的标记，不当成撤销授权。
    private static func recordAuthorization() {
        let marker = authorizationMarkerURL
        let files = FileManager.default
        do {
            try files.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try String(Int(Date().timeIntervalSince1970)).write(to: marker, atomically: true, encoding: .utf8)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
        } catch {
            // 原子写入失败时旧标记还在，授权照旧有效
        }
    }

    /// 把当前可执行文件加进条目每一条含「解密」权限的访问控制项。临时签名的新版本路径不变但代码签名变了，
    /// 所以先去掉同路径的旧记录再加新的。
    private static func persistCurrentAppAccess(to item: SecKeychainItem) -> Bool {
        guard let executablePath = Bundle.main.executablePath else { return false }
        var trusted: SecTrustedApplication?
        guard executablePath.withCString({ SecTrustedApplicationCreateFromPath($0, &trusted) }) == errSecSuccess,
              let trustedApp = trusted else { return false }

        var accessRef: SecAccess?
        var aclListRef: CFArray?
        guard SecKeychainItemCopyAccess(item, &accessRef) == errSecSuccess, let access = accessRef,
              SecAccessCopyACLList(access, &aclListRef) == errSecSuccess,
              let acls = aclListRef as? [SecACL] else { return false }

        var touched = false
        for acl in acls where (SecACLCopyAuthorizations(acl) as NSArray).contains(kSecACLAuthorizationDecrypt) {
            var listRef: CFArray?
            var description: CFString?
            var prompt = SecKeychainPromptSelector(rawValue: 0)
            guard SecACLCopyContents(acl, &listRef, &description, &prompt) == errSecSuccess,
                  var applications = listRef as? [SecTrustedApplication] else { return false }
            applications.removeAll { trustedApplicationPath($0) == executablePath }
            applications.append(trustedApp)
            let label = description ?? safeStorageService as CFString
            guard SecACLSetContents(acl, applications as CFArray, label, prompt) == errSecSuccess else { return false }
            touched = true
        }
        return touched && SecKeychainItemSetAccess(item, access) == errSecSuccess
    }

    private static func trustedApplicationPath(_ application: SecTrustedApplication) -> String? {
        var dataRef: CFData?
        guard SecTrustedApplicationCopyData(application, &dataRef) == errSecSuccess,
              let data = dataRef as Data?,
              let path = String(data: data, encoding: .utf8) else { return nil }
        return path.trimmingCharacters(in: .controlCharacters)
    }

    // MARK: - 取凭据

    private static func credential(allowInteraction: Bool, requireMarker: Bool) -> Credential? {
        credentialResult(allowInteraction: allowInteraction, requireMarker: requireMarker,
                         returnKeychainItem: false)?.credential
    }

    /// 后台读取（requireMarker）要先有授权标记。钥匙串锁着、用户取消、临时读不到都只返回 nil，
    /// 绝不清除已有的授权。令牌必须是 1 分钟后仍未过期的合格 JWT。
    private static func credentialResult(allowInteraction: Bool, requireMarker: Bool, returnKeychainItem: Bool)
        -> (credential: Credential, keychainItem: SecKeychainItem?)? {
        if requireMarker, !FileManager.default.fileExists(atPath: authorizationMarkerURL.path) { return nil }
        guard let secret = safeStoragePassword(allowInteraction: allowInteraction,
                                               returnKeychainItem: returnKeychainItem),
              let stored = storedLogin(password: secret.password),
              let token = stored.token,
              let expiry = tokenExpiry(token),
              expiry > Date().timeIntervalSince1970 + 60 else { return nil }
        return (Credential(token: token, machineID: stored.machineID), secret.item)
    }

    /// 只有用户主动授权时才放行系统弹框。其余情况：光靠「认证界面失败」和不许交互的上下文，
    /// 旧式访问控制的对话框照样可能弹出，所以再把进程级交互开关关掉；关不掉就直接放弃读取。
    static func withKeychainInteractionSuppressed<Value>(allowInteraction: Bool,
                                                         _ operation: () -> Value?) -> Value? {
        if allowInteraction { return operation() }
        interactionLock.lock()
        defer { interactionLock.unlock() }
        var previous = DarwinBoolean(false)
        guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
              SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { return nil }
        defer { _ = SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        let outcome = operation()
        return outcome
    }

    private static let interactionLock = NSLock()

#if TOKEI_GROK_BOT_KEYCHAIN_TEST
    // 测试必须换成隔离的钥匙串查询，任何情况下都不会落到用户真实的登录钥匙串。
    static var copyKeychainItem: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = { _, _ in
        fatalError("The test must provide an isolated keychain query")
    }
#else
    private static let copyKeychainItem = SecItemCopyMatching
#endif

    private static func safeStoragePassword(allowInteraction: Bool, returnKeychainItem: Bool)
        -> (password: Data, item: SecKeychainItem?)? {
        withKeychainInteractionSuppressed(allowInteraction: allowInteraction) {
            var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword]
            query[kSecAttrService as String] = safeStorageService
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            query[kSecReturnData as String] = true
            if returnKeychainItem { query[kSecReturnRef as String] = true }
            if allowInteraction == false {
                // 后台读取：带上「不许交互」的认证上下文，要弹框就直接失败。
                let quietContext = LAContext()
                quietContext.interactionNotAllowed = true
                query[kSecUseAuthenticationUI as String] = authenticationUIFail as CFString
                query[kSecUseAuthenticationContext as String] = quietContext
            }
            var found: CFTypeRef?
            guard copyKeychainItem(query as CFDictionary, &found) == errSecSuccess else { return nil }
            // 只要数据时直接拿到 Data；同时要条目引用时拿到的是属性字典
            if let password = found as? Data, !password.isEmpty { return (password, nil) }
            guard let attributes = found as? [String: Any],
                  let password = attributes[kSecValueData as String] as? Data, !password.isEmpty else { return nil }
            return (password, keychainItem(attributes[kSecValueRef as String]))
        }
    }

    private static func keychainItem(_ value: Any?) -> SecKeychainItem? {
        guard let value, CFGetTypeID(value as CFTypeRef) == SecKeychainItemGetTypeID() else { return nil }
        return unsafeBitCast(value as CFTypeRef, to: SecKeychainItem.self)
    }

    /// 系统里「需要认证就直接失败」的取值；取不到符号时用它的字面值。
    private static let authenticationUIFail: String = {
        let fallback = "u_AuthUIF"
        guard let security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW) else {
            return fallback
        }
        defer { dlclose(security) }
        guard let symbol = dlsym(security, "kSecUseAuthenticationUIFail") else { return fallback }
        return symbol.assumingMemoryBound(to: CFString?.self).pointee as String? ?? fallback
    }()

    /// Grok Bot 本地的加密登录资料（默认 ~/Library/Application Support/Grok Bot/sand-secrets.json，
    /// 测试可用 TOKEI_GROK_BOT_SECRETS 指定）：取当前账号的令牌和本机 ID。
    /// 令牌解不开时 token 为 nil（机器 ID 仍要合格）。
    private static func storedLogin(password: Data) -> (token: String?, machineID: String)? {
        let secretsURL: URL
        if let custom = ProcessInfo.processInfo.environment["TOKEI_GROK_BOT_SECRETS"], !custom.isEmpty {
            secretsURL = URL(fileURLWithPath: NSString(string: custom).expandingTildeInPath)
        } else {
            secretsURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Grok Bot/sand-secrets.json")
        }
        guard let file = try? Data(contentsOf: secretsURL), file.count <= responseByteLimit,
              let secrets = try? JSONSerialization.jsonObject(with: file) as? [String: Any],
              let sealedMachineID = secrets["cursor-machine-id"] as? String,
              let machineID = unsealStoredSecret(sealedMachineID, password: password),
              isMachineID(machineID),
              let accountsText = secrets["cursor-accounts"] as? String,
              let accountsData = accountsText.data(using: .utf8), accountsData.count <= responseByteLimit,
              let book = try? JSONSerialization.jsonObject(with: accountsData) as? [String: Any],
              let activeName = book["active"] as? String,
              let accounts = book["accounts"] as? [String: Any],
              let active = accounts[activeName] as? [String: Any],
              let sealedToken = active["cursor-access-token"] as? String else { return nil }
        return (unsealStoredSecret(sealedToken, password: password), machineID)
    }

    /// 存储格式：base64 的 Electron 密文，或 `scoped:v1:<作用域>:<base64>`（取最后一段）。
    private static func unsealStoredSecret(_ stored: String, password: Data) -> String? {
        var payload = stored
        if stored.hasPrefix("scoped:v1:"), let lastColon = stored.lastIndex(of: ":") {
            payload = String(stored[stored.index(after: lastColon)...])
        }
        guard payload.count <= responseByteLimit,
              let sealed = Data(base64Encoded: payload),
              let plain = decryptElectronSafeStorage(sealed, password: password),
              !plain.isEmpty else { return nil }
        return plain
    }

    private static func isMachineID(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 512 else { return false }
        return value.unicodeScalars.allSatisfy(machineIDCharacters.contains)
    }

    private static let machineIDCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._:-")
    private static let tokenCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")

    /// JWT 的过期时刻（秒）。只认 URL 安全字符、长度 ≤ 32768、负载里 `sub` 最后一段（`|` 分隔）
    /// 是合格用户 ID、`exp` 是数字的令牌；不合格返回 nil。不校验签名（服务器会校验）。
    private static func tokenExpiry(_ token: String) -> Double? {
        guard token.count <= 32_768, token.unicodeScalars.allSatisfy(tokenCharacters.contains) else { return nil }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2,
              let payload = base64URLDecoded(String(parts[1])),
              let claims = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let subject = claims["sub"] as? String,
              let expiry = (claims["exp"] as? NSNumber)?.doubleValue else { return nil }
        let userID = subject.split(separator: "|").last.map(String.init) ?? ""
        guard !userID.isEmpty, userID.unicodeScalars.allSatisfy(tokenCharacters.contains) else { return nil }
        return expiry
    }

    private static func base64URLDecoded(_ text: String) -> Data? {
        var standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let overhang = standard.count % 4
        if overhang > 0 { standard += String(repeating: "=", count: 4 - overhang) }
        return Data(base64Encoded: standard)
    }

    // MARK: - Electron Safe Storage 解密

    /// Chromium 在 macOS 上的本地加密：`v10` / `v11` 前缀 + AES-128-CBC（PKCS#7 填充，IV 为 16 个空格），
    /// 密钥 = PBKDF2-SHA1(钥匙串主密码, "saltysalt", 1003 轮, 16 字节)。
    static func decryptElectronSafeStorage(_ blob: Data, password: Data) -> String? {
        guard blob.count > 3, let tag = String(data: blob.prefix(3), encoding: .utf8),
              tag == "v10" || tag == "v11" else { return nil }
        let sealed = Data(blob.dropFirst(3))
        guard !sealed.isEmpty, sealed.count % kCCBlockSizeAES128 == 0,
              let key = electronKey(password) else { return nil }
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        let capacity = sealed.count + kCCBlockSizeAES128
        var plain = Data(count: capacity)
        var written = 0
        let status = plain.withUnsafeMutableBytes { out in
            sealed.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                                input.baseAddress, sealed.count, out.baseAddress, capacity, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess, written > 0, written <= plain.count else { return nil }
        return String(data: plain.prefix(written), encoding: .utf8)
    }

    private static func electronKey(_ password: Data) -> Data? {
        let salt = Data("saltysalt".utf8)
        var key = Data(count: kCCKeySizeAES128)
        let status = key.withUnsafeMutableBytes { keyBytes in
            password.withUnsafeBytes { passwordBytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         passwordBytes.bindMemory(to: Int8.self).baseAddress, password.count,
                                         saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                                         keyBytes.bindMemory(to: UInt8.self).baseAddress, kCCKeySizeAES128)
                }
            }
        }
        return status == kCCSuccess ? key : nil
    }

    // MARK: - 联网

    static func fetchQuotaJSON(allowInteraction: Bool) -> Data? {
        guard let login = credential(allowInteraction: allowInteraction, requireMarker: !allowInteraction),
              let quota = fetchQuota(login) else { return nil }
        return try? JSONSerialization.data(withJSONObject: quota, options: [.sortedKeys])
    }

    /// 额度和用量一起交出去；两样都没拿到才算失败。
    static func fetchDataJSON(allowInteraction: Bool) -> Data? {
        guard let login = credential(allowInteraction: allowInteraction, requireMarker: !allowInteraction)
        else { return nil }
        let quota = fetchQuota(login)
        let usage = fetchUsage(login, since: sinceArgument())
        guard quota != nil || usage != nil else { return nil }

        var payload: [String: Any] = [
            "quotaFetched": quota != nil,
            "usageFetched": usage != nil,
            "updated": Int(Date().timeIntervalSince1970),
        ]
        payload["sandUsage"] = quota
        if let usage {
            payload["usageEventsDisplay"] = usage.events
            payload["totalUsageEventsCount"] = usage.reportedCount
            payload["usageStartDate"] = String(usage.startMilliseconds)
        }
        guard JSONSerialization.isValidJSONObject(payload) else { return nil }
        return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    private static func fetchQuota(_ login: Credential) -> [String: Any]? {
        post(quotaURL, body: [:], login: login, timeout: 4, maxBytes: responseByteLimit)
    }

    /// `--since <毫秒>`：采集器按天存着事件，只需补最近的；没给就从年初拉。
    private static func sinceArgument() -> Int64? {
        let arguments = CommandLine.arguments
        guard let flag = arguments.firstIndex(of: "--since"), flag + 1 < arguments.count else { return nil }
        return Int64(arguments[flag + 1])
    }

    /// 分页拉今年（本地时区）的用量事件。任何一页失败、服务器报的总数前后不一致、
    /// 翻到上限还没完，都当这次没拿到，免得交出半截数据。
    private static func fetchUsage(_ login: Credential, since: Int64?)
        -> (events: [[String: Any]], reportedCount: Int, startMilliseconds: Int64)? {
        let now = Date()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        guard let newYear = calendar.date(from: DateComponents(year: calendar.component(.year, from: now),
                                                                month: 1, day: 1)) else { return nil }
        let yearStart = Int64(newYear.timeIntervalSince1970 * 1_000)
        let end = Int64(now.timeIntervalSince1970 * 1_000)
        // 起点只认今年之内、不晚于现在的；越界就退回年初
        let start = since.flatMap { $0 >= yearStart && $0 <= end ? $0 : nil } ?? yearStart

        var events: [[String: Any]] = []
        var serverTotal: Int?
        for page in 1...pageCountLimit {
            let body: [String: Any] = [
                "page": page, "pageSize": eventsPerPage,
                "startDate": String(start), "endDate": String(end), "clientType": "sand",
            ]
            guard let response = post(usageURL, body: body, login: login, timeout: 10, maxBytes: usagePageByteLimit),
                  let batch = response["usageEventsDisplay"] as? [[String: Any]] else { return nil }
            if let total = intValue(response["totalUsageEventsCount"]), total >= 0 {
                if let serverTotal, serverTotal != total { return nil }
                serverTotal = total
            }
            events += batch.compactMap(sanitizeUsageEvent)
            let lastPage = batch.count < eventsPerPage || serverTotal.map { page * eventsPerPage >= $0 } ?? false
            if lastPage { return (events, serverTotal ?? events.count, start) }
        }
        return nil
    }

    /// 只发往 https://api2.cursor.sh；不跟随重定向、不存 Cookie 和缓存。只收 200 且不超过 `maxBytes` 的 JSON 对象。
    private static func post(_ url: URL, body: [String: Any], login: Credential, timeout: TimeInterval,
                             maxBytes: Int) -> [String: Any]? {
        guard url.scheme == "https", url.host?.lowercased() == host,
              let bodyData = try? JSONSerialization.data(withJSONObject: body),
              bodyData.count <= responseByteLimit else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = bodyData
        request.timeoutInterval = timeout
        let headers: [String: String] = [
            "Content-Type": "application/json",
            "Accept": "application/json",
            "Connect-Protocol-Version": "1",
            "Authorization": "Bearer \(login.token)",
            "x-cursor-client-type": "sand",
            "x-cursor-client-version": installedGrokBotVersion,
            "x-sand-box-namespace": "prod",
            "x-ghost-mode": "true",
            "x-cursor-checksum": checksumHeader(machineID: login.machineID),
            "x-request-id": UUID().uuidString,
        ]
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout + 1
        let session = URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)

        let done = DispatchSemaphore(value: 0)
        var object: [String: Any]?
        let task = session.dataTask(with: request) { data, response, _ in
            defer { done.signal() }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let data, data.count <= maxBytes else { return }
            object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        task.resume()
        guard done.wait(timeout: .now() + timeout + 2) == .success else {
            task.cancel()
            session.invalidateAndCancel()
            return nil
        }
        session.finishTasksAndInvalidate()
        return object
    }

    /// 服务器要求的 `x-cursor-checksum`：以「千秒」为单位的时间取低 6 字节（大端），
    /// 逐字节与上一个结果（起始 165）异或再加下标，URL 安全 base64（去掉补位），后面接机器 ID。
    private static func checksumHeader(machineID: String, now: Date = Date()) -> String {
        let thousandSeconds = UInt64(max(0, Int64(now.timeIntervalSince1970 / 1_000)))
        var scrambled: [UInt8] = []
        var previous: UInt8 = 165
        for index in 0..<6 {
            let byte = UInt8(truncatingIfNeeded: thousandSeconds >> UInt64((5 - index) * 8))
            let next = (byte ^ previous) &+ UInt8(index)
            scrambled.append(next)
            previous = next
        }
        var urlSafe = Data(scrambled).base64EncodedString()
        for (from, to) in [("+", "-"), ("/", "_"), ("=", "")] {
            urlSafe = urlSafe.replacingOccurrences(of: from, with: to)
        }
        return urlSafe + machineID
    }

    /// 本机安装的 Grok Bot 版本号（形如 1.2.3），找不到按 0.30.0。
    private static var installedGrokBotVersion: String {
        let userApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        let candidates = ["/Applications/Grok Bot.app/Contents/Info.plist",
                          userApps.appendingPathComponent("Grok Bot.app/Contents/Info.plist").path]
        let versionShape = #"^\d+\.\d+\.\d+$"#
        for path in candidates {
            guard let version = NSDictionary(contentsOfFile: path)?["CFBundleShortVersionString"] as? String,
                  version.range(of: versionShape, options: .regularExpression) != nil else { continue }
            return version
        }
        return ["0", "30", "0"].joined(separator: ".")
    }

    // MARK: - 用量事件清洗

    static func sanitizedUsageEvents(from data: Data) -> [[String: Any]]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let events = object["usageEventsDisplay"] as? [[String: Any]] else { return nil }
        return events.compactMap(sanitizeUsageEvent)
    }

    /// 只留 Grok Bot（clientType 为 sand 或没写）的事件里采集器要的几项，其余字段（含提示词等）一律丢掉：
    /// 时间戳、四项 token（负数按 0）、非负的花费（分）、去空白后不超过 200 字的模型名，
    /// 以及原事件内容的 SHA-256 作为去重键。时间戳无效或 token 和花费全为 0 的事件不要。
    private static func sanitizeUsageEvent(_ event: [String: Any]) -> [String: Any]? {
        if let client = event["clientType"] as? String, client.caseInsensitiveCompare("sand") != .orderedSame {
            return nil
        }
        guard let timestamp = int64Value(event["timestamp"]), timestamp > 0,
              let usage = event["tokenUsage"] as? [String: Any] else { return nil }

        var tokens: [String: Any] = [:]
        for field in ["inputTokens", "outputTokens", "cacheWriteTokens", "cacheReadTokens"] {
            tokens[field] = max(0, intValue(usage[field]) ?? 0)
        }
        if let cents = doubleValue(usage["totalCents"]), cents >= 0 { tokens["totalCents"] = cents }
        guard tokens.values.contains(where: { ($0 as? Int ?? 0) > 0 }) else { return nil }

        var clean: [String: Any] = ["timestamp": String(timestamp), "tokenUsage": tokens, "clientType": "sand"]
        if let original = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]) {
            clean["eventKey"] = sha256Hex(original)
        }
        if let model = (event["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !model.isEmpty, model.count <= 200 {
            clean["model"] = model
        }
        return clean
    }

    private static func sha256Hex(_ data: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &digest) }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // 服务器的数字有时是数字、有时是字符串
    private static func intValue(_ value: Any?) -> Int? {
        (value as? NSNumber)?.intValue ?? (value as? String).flatMap { Int($0) }
    }

    private static func int64Value(_ value: Any?) -> Int64? {
        (value as? NSNumber)?.int64Value ?? (value as? String).flatMap { Int64($0) }
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap { Double($0) }
    }
}

/// 拒绝一切重定向：令牌只发给指定的服务器。
private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
