import Foundation
import Security
import Darwin
import LocalAuthentication

// Grok Bot 额度桥的检查：钥匙串交互策略（后台绝不弹框、用完恢复原设置）、读取失败时不动已有授权、
// 本地令牌解密、用量事件脱敏。任何一项不满足都直接 precondition 失败。

@main struct GrokBotQuotaBridgeCheck {
    static func main() -> Void {
        guard !GrokBotQuotaBridge.runIfRequested() else { return }
        interactionPolicy()
        failedReadsKeepConsent()
        tokenDecryption()
        usageSanitizing()
        print("ok")
    }

    // MARK: 钥匙串交互策略

    private static func interactionAllowed() -> Bool {
        var flag = DarwinBoolean(false)
        precondition(SecKeychainGetUserInteractionAllowed(&flag) == errSecSuccess, "读不到进程的钥匙串交互设置")
        return flag.boolValue
    }

    /// 在抑制/不抑制交互的包装里跑一段，并记下里面看到的交互开关。
    private static func inside<T>(allowInteraction: Bool, _ body: () -> T?) -> (result: T?, sawAllowed: Bool) {
        var saw = false
        let result: T? = GrokBotQuotaBridge.withKeychainInteractionSuppressed(allowInteraction: allowInteraction) {
            saw = interactionAllowed()
            return body()
        }
        return (result, saw)
    }

    private static func interactionPolicy() {
        let original = interactionAllowed()
        defer { _ = SecKeychainSetUserInteractionAllowed(original) }
        precondition(SecKeychainSetUserInteractionAllowed(true) == errSecSuccess)

        for _ in 0..<3 {
            let ok = inside(allowInteraction: false) { "read" }
            precondition(ok.result == "read" && !ok.sawAllowed, "后台读取在任何系统上都不能弹框")
            precondition(interactionAllowed(), "读取完要恢复原来的设置")
            let failed = inside(allowInteraction: false) { nil as String? }
            precondition(failed.result == nil && !failed.sawAllowed)
            precondition(interactionAllowed(), "读取失败也要恢复原来的设置")
        }
        for _ in 0..<2 {
            let explicit = inside(allowInteraction: true) { "interactive" }
            precondition(explicit.result == "interactive" && explicit.sawAllowed, "用户明确授权时才允许弹框")
            precondition(interactionAllowed())
        }
        precondition(SecKeychainSetUserInteractionAllowed(false) == errSecSuccess)
        let wasOff = inside(allowInteraction: false) { 1 }
        precondition(wasOff.result == 1 && !wasOff.sawAllowed && !interactionAllowed(), "原本就关着的设置必须保持关着")
    }

    // MARK: 读取失败不动授权

    private static func failedReadsKeepConsent() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tokei-grok-consent-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let marker = dir.appendingPathComponent("authorized")
        let consent = Data("historical-authorization".utf8)
        try! consent.write(to: marker)
        func stamp() -> Date? { try! marker.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        let originalStamp = stamp()
        let markerVariable = "TOKEI_GROK_BOT_AUTH_MARKER"
        setenv(markerVariable, marker.path, 1)
        func cleanUp() {
            unsetenv(markerVariable)
            try? FileManager.default.removeItem(at: dir)
        }
        defer { cleanUp() }

        var lookups = 0
        let failures = [errSecInteractionNotAllowed, errSecAuthFailed, errSecNotAvailable, errSecItemNotFound]
        for status in failures {
            GrokBotQuotaBridge.copyKeychainItem = { request, _ in
                lookups += 1
                let dict = request as! [String: Any]
                precondition((dict[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed == true,
                             "后台查询必须带「不许交互」的上下文")
                precondition(dict[kSecUseAuthenticationUI as String] != nil)
                return status
            }
            for _ in 1...3 {
                let quotaOut = GrokBotQuotaBridge.fetchQuotaJSON(allowInteraction: false)
                let dataOut = GrokBotQuotaBridge.fetchDataJSON(allowInteraction: false)
                precondition(quotaOut == nil)
                precondition(dataOut == nil)
                precondition(GrokBotQuotaBridge.verifyPersistentAuthorization() == false)
                precondition(try! Data(contentsOf: marker) == consent, "读取失败不能改动授权标记内容")
                precondition(stamp() == originalStamp, "读取失败不能碰授权标记的修改时间")
            }
        }
        precondition(lookups == failures.count * 3 * 3, "每轮应恰好查询 3 次")

        GrokBotQuotaBridge.copyKeychainItem = { _, _ in return errSecUserCanceled }
        precondition(!GrokBotQuotaBridge.authorize(), "取消新的授权弹框，要保留已有授权")
        precondition(try! Data(contentsOf: marker) == consent)

        try! FileManager.default.removeItem(atPath: marker.path)
        GrokBotQuotaBridge.copyKeychainItem = { (_: CFDictionary, _: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus in
            preconditionFailure("没有授权标记时，任何钥匙串查询都不该发生")
        }
        let quotaAfterRevoke = GrokBotQuotaBridge.fetchQuotaJSON(allowInteraction: false)
        let dataAfterRevoke = GrokBotQuotaBridge.fetchDataJSON(allowInteraction: false)
        precondition(quotaAfterRevoke == nil)
        precondition(dataAfterRevoke == nil)
    }

    // MARK: 令牌解密

    private static func tokenDecryption() {
        let sealed = "djEwWQZAlsI15AYVuYhxWuDnjtvLtdxVhAFCrSG6HezmEw0="
        guard let blob = Data(base64Encoded: sealed),
              let token = GrokBotQuotaBridge.decryptElectronSafeStorage(blob, password: Data("test-password".utf8)),
              token == "fixture-access-token" else { exit(1) }
    }

    // MARK: 用量事件脱敏

    private static func usageSanitizing() {
        let raw = Data(#"""
        {"usageEventsDisplay": [
          {"timestamp": "1800000000000", "model": "grok-code-fast-1", "clientType": "sand",
           "userEmail": "private@example.com", "conversationId": "private-conversation",
           "tokenUsage": {"inputTokens": 120, "outputTokens": 30, "cacheReadTokens": 400,
                          "cacheWriteTokens": 10, "totalCents": 1.25}},
          {"timestamp": "1800000001000", "model": "cursor-model", "clientType": "cursor",
           "tokenUsage": {"inputTokens": 99}}
        ]}
        """#.utf8)
        guard let events = GrokBotQuotaBridge.sanitizedUsageEvents(from: raw), events.count == 1 else { exit(1) }
        let kept = events[0]
        let cleaned = kept["model"] as? String == "grok-code-fast-1"        // 只留 Grok Bot 自己的事件
            && kept["userEmail"] == nil && kept["conversationId"] == nil      // 去掉邮箱和会话编号
            && (kept["eventKey"] as? String)?.count == 64                     // 换成不可逆的事件键
            && (kept["tokenUsage"] as? [String: Any])?["cacheReadTokens"] as? Int == 400
        if !cleaned { exit(1) }

        // 事件键由内容算出：同一事件两次清洗得到同一个键，token 变了键就变。
        func key(input: Int) -> String? {
            let json = #"{"usageEventsDisplay":[{"timestamp":"1800000000000","model":"grok-code-fast-1","clientType":"sand","tokenUsage":{"inputTokens":\#(input),"outputTokens":30}}]}"#
            return GrokBotQuotaBridge.sanitizedUsageEvents(from: Data(json.utf8))?.first?["eventKey"] as? String
        }
        guard let first = key(input: 120), first == key(input: 120), first != key(input: 121) else { exit(1) }
    }
}
