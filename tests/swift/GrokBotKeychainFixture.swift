// 只在明确指定的临时测试钥匙串上运行，绝不碰真实的登录钥匙串。
// 用法：
//   watch-windows <结果文件> <停止标记文件>   轮询屏幕，记录出现过哪些系统授权窗口
//   windows                                   一次性列出当前窗口和授权窗口
//   window-preflight                          确认本机能观察到窗口（CI 前置检查）
//   create <x.keychain-db> <服务名> <助手路径>   建临时钥匙串并放入一条只信任该助手的条目
//   delete|lock|unlock|acl <x.keychain-db> <服务名>   对已有的临时钥匙串做对应操作
import AppKit
import Foundation
import Security
import Darwin

/// 系统里负责弹授权框的几个进程名。
private let authorizationOwners: Set<String> = ["SecurityAgent", "CoreServicesUIAgent", "LocalAuthenticationRemoteService"]
private let fixturePassword = "tokei-isolated-test-keychain"

private func requireSuccess(_ status: OSStatus, _ step: String) {
    if status == errSecSuccess { return }
    fputs("\(step): \(status)\n", stderr)
    exit(1)
}

private func windowList(_ options: CGWindowListOption) -> [[String: Any]]? {
    CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]
}

private func ownerName(_ window: [String: Any]) -> String? {
    window[kCGWindowOwnerName as String] as? String
}

// MARK: - 窗口观察

private func watchWindows(resultFile: String, stopFile: String) throws {
    var sampleCount = 0
    var owners = Set<String>()
    while !FileManager.default.fileExists(atPath: stopFile) {
        guard let windows = windowList(.optionOnScreenOnly) else { exit(2) }
        owners.formUnion(windows.compactMap(ownerName).filter { authorizationOwners.contains($0) })
        sampleCount += 1
        let summary: [String: Any] = ["samples": sampleCount, "authorizationWindows": owners.sorted()]
        try JSONSerialization.data(withJSONObject: summary).write(to: URL(fileURLWithPath: resultFile), options: .atomic)
        usleep(100_000)
    }
}

private func listWindows() throws {
    guard let windows = windowList(.optionAll) else { exit(2) }
    let authorization = windows.compactMap(ownerName).filter { authorizationOwners.contains($0) }
    let summary: [String: Any] = ["windows": windows.count, "authorizationWindows": authorization]
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: summary))
}

private func preflightWindowObservation() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.finishLaunching()
    let probe = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 180, height: 80),
                         styleMask: [.titled], backing: .buffered, defer: false)
    probe.windowHeading = "Tokei isolated CI check"
    probe.isReleasedWhenClosed = false
    probe.orderFrontRegardless()
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    let ours = (windowList(.optionOnScreenOnly) ?? []).contains {
        ($0[kCGWindowOwnerPID as String] as? Int32) == getpid()
    }
    probe.close()
    guard ours else {
        fputs("Window observation unavailable\n", stderr)
        exit(2)
    }
    print("window observation available")
}

// MARK: - 临时钥匙串

private func openOrCreateKeychain(create: Bool, at path: String) -> SecKeychain {
    var keychain: SecKeychain?
    if create {
        let status = path.withCString { filePath in
            fixturePassword.withCString { secret in
                SecKeychainCreate(filePath, UInt32(fixturePassword.utf8.count), secret, false, nil, &keychain)
            }
        }
        requireSuccess(status, "create isolated keychain")
    } else {
        requireSuccess(SecKeychainOpen(path, &keychain), "open isolated keychain")
    }
    guard let keychain else { exit(1) }
    return keychain
}

private func addFixtureCredential(to keychain: SecKeychain, service: String, helperPath: String) {
    var helper: SecTrustedApplication?
    var administrator: SecTrustedApplication?
    requireSuccess(SecTrustedApplicationCreateFromPath(helperPath, &helper), "trust fixture helper")
    requireSuccess(SecTrustedApplicationCreateFromPath(nil, &administrator), "trust fixture administrator")
    var access: SecAccess?
    let trusted = [helper!, administrator!] as CFArray
    requireSuccess(SecAccessCreate("Tokei isolated keychain test" as CFString, trusted, &access), "create fixture ACL")
    var item: [String: Any] = [kSecClass as String: kSecClassGenericPassword]
    item[kSecAttrService as String] = service
    item[kSecAttrAccount as String] = "fixture-account"
    item[kSecAttrAccess as String] = access!
    item[kSecUseKeychain as String] = keychain
    item[kSecValueData as String] = Data("fixture-safe-storage-password".utf8)
    requireSuccess(SecItemAdd(item as CFDictionary, nil), "save fixture credential")
}

/// 把条目的访问控制列表（哪些应用可以免弹框读取）以 JSON 打到标准输出。
private func dumpACL(of keychain: SecKeychain, service: String) throws {
    var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword]
    query[kSecAttrService as String] = service
    query[kSecMatchSearchList as String] = [keychain]
    query[kSecReturnRef as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var found: CFTypeRef?
    requireSuccess(SecItemCopyMatching(query as CFDictionary, &found), "find fixture metadata")
    var access: SecAccess?
    requireSuccess(SecKeychainItemCopyAccess(unsafeBitCast(found!, to: SecKeychainItem.self), &access),
                   "read fixture ACL")
    var aclList: CFArray?
    requireSuccess(SecAccessCopyACLList(access!, &aclList), "read fixture ACL entries")

    var report: [[String: Any]] = []
    for acl in (aclList as? [SecACL] ?? []) {
        var applications: CFArray?
        var label: CFString?
        var prompt = SecKeychainPromptSelector(rawValue: 0)
        requireSuccess(SecACLCopyContents(acl, &applications, &label, &prompt), "read ACL contents")
        let encoded = (applications as? [SecTrustedApplication] ?? []).map { app -> String in
            var blob: CFData?
            requireSuccess(SecTrustedApplicationCopyData(app, &blob), "read trusted application")
            return (blob! as Data).base64EncodedString()
        }
        let rights = (SecACLCopyAuthorizations(acl) as NSArray).map { String(describing: $0) }
        report.append(["applications": encoded.sorted(), "prompt": prompt.rawValue, "authorizations": rights.sorted()])
    }
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: report, options: .sortedKeys))
}

/// 需要钥匙串文件路径的命令：create / open 之外还有 delete、lock、unlock、acl。
private func runKeychainCommand(_ command: String, arguments: [String]) throws {
    guard arguments.count >= 3, arguments[1].hasSuffix(".keychain-db") else { exit(64) }
    let keychain = openOrCreateKeychain(create: command == "create", at: arguments[1])
    switch command {
    case "delete":
        requireSuccess(SecKeychainDelete(keychain), "delete fixture")
    case "lock":
        requireSuccess(SecKeychainLock(keychain), "lock fixture")
    case "unlock":
        let status = fixturePassword.withCString { SecKeychainUnlock(keychain, UInt32(fixturePassword.utf8.count), $0, true) }
        requireSuccess(status, "unlock fixture")
    case "create":
        guard arguments.count == 4 else { exit(64) }
        addFixtureCredential(to: keychain, service: arguments[2], helperPath: arguments[3])
    case "acl":
        try dumpACL(of: keychain, service: arguments[2])
    default:
        Darwin.exit(64)
    }
}

@main struct GrokBotKeychainFixture {
    static func main() throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let command = arguments.first else { exit(64) }
        switch command {
        case "watch-windows":
            guard arguments.count == 3 else { exit(64) }
            try watchWindows(resultFile: arguments[1], stopFile: arguments[2])
        case "windows":
            try listWindows()
        case "window-preflight":
            preflightWindowObservation()
        default:
            try runKeychainCommand(command, arguments: arguments)
        }
    }
}
