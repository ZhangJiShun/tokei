import Foundation
import Darwin

private struct Mismatch: Error, CustomStringConvertible {
    let description: String
}

private func require(_ ok: Bool, _ label: String) throws {
    guard ok else { throw Mismatch(description: label) }
}

private func switchEnv(_ provider: ProviderSecret, on: Bool) {
    setenv("TOKEI_\(provider.rawValue.uppercased())_QUOTA", on ? "1" : "0", 1)
}

@main struct ProviderCredentialStoreCheck {
    static func main() throws -> Void {
        func purge() { ProviderCredentialStore.purgeTestItems() }
        func tearDown() {
            purge()
            ProviderCredentialStore.self.destroyTestKeychain()
        }
        purge()
        defer { tearDown() }
        for name in ["SUB2API", "ZAI", "MINIMAX", "ZED"] { setenv("TOKEI_\(name)_QUOTA", "0", 1) }

        let original = "tokei-provider-test-" + UUID().uuidString
        for provider in [ProviderSecret.sub2api, ProviderSecret.zai, ProviderSecret.minimax] {
            try lifecycle(provider, original: original)
        }
        try openCodeGoNeedsExplicitConsent()
        print("provider credential keychain checks passed")
    }

    /// 存 → 读 → （关闭时不导出，打开时导出）→ 改 → 读 → 删 → 读不到。
    private static func lifecycle(_ provider: ProviderSecret, original: String) throws {
        let name = provider.rawValue
        let changed = original + "-updated"

        try require(ProviderCredentialStore.setToken(original, for: provider), "\(name) 保存")
        try require(ProviderCredentialStore.token(for: provider) == original, "\(name) 读取")

        try require(ProviderCredentialStore.environmentOverrides().isEmpty, "\(name) 关闭时不应导出凭据")
        switchEnv(provider, on: true)
        try require(ProviderCredentialStore.environmentOverrides().values.contains(original),
                    "\(name) 打开后应复用已存凭据")
        switchEnv(provider, on: false)

        try require(ProviderCredentialStore.setToken(changed, for: provider), "\(name) 更新")
        try require(ProviderCredentialStore.token(for: provider) == changed, "\(name) 更新后读取")
        try require(ProviderCredentialStore.setToken("", for: provider), "\(name) 删除")
        try require(ProviderCredentialStore.token(for: provider) == nil, "\(name) 删除后仍可读")
    }

    /// Go 额度查询只认应用配置里明确写的 true；环境变量打开也不行，且从不导出覆盖项。
    private static func openCodeGoNeedsExplicitConsent() throws {
        let goSwitch = "TOKEI_OPENCODE_GO_QUOTA"
        setenv(goSwitch, "1", 1)
        let configFile = ProviderCredentialStore.providerConfigURL
        let configs: [String: Bool] = [
            "{}": false,
            #"{"opencode_go_quota_enabled":false}"#: false,
            #"{"opencode_go_quota_enabled":1}"#: false,
            #"{"opencode_go_quota_enabled":true}"#: true,
        ]
        for (text, allowed) in configs {
            try Data(text.utf8).write(to: configFile, options: .atomic)
            try require(ProviderCredentialStore.openCodeGoQuotaEnabled == allowed, "Go 授权判断：\(text)")
            try require(ProviderCredentialStore.environmentOverrides().isEmpty, "Go 不应导出覆盖项")
        }
    }
}
