import Foundation
import CryptoKit

/// 从 Cockpit Tools 导入已保存的 Codex 账号（一次性，用户同意后才读）。
/// Cockpit 把每个账号存成 AES-256-GCM 加密的文件，密钥是它数据目录里的一个普通文件；
/// 这里只读，不改它的任何文件，导入后账号存进 Tokei 自己的存档。
/// 注意：刷新令牌是一次性的。同一个账号如果 Cockpit 和 Codex 先后刷新，另一边那份会失效。
extension CodexAccountStore {
    static var cockpitDir: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".antigravity_cockpit") }

    static func cockpitAvailable(at dir: URL = cockpitDir) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent("secure-account-storage.key").path)
            && FileManager.default.fileExists(atPath: dir.appendingPathComponent("codex_accounts").path)
    }

    /// 解密一个 Cockpit 账号文件，拼成 Codex 的 auth.json 内容。非 ChatGPT 登录（比如 API Key）返回 nil。
    static func authData(fromCockpitFile file: URL, key: SymmetricKey) -> Data? {
        guard let envelope = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? [String: Any],
              envelope["algorithm"] as? String == "AES-256-GCM",
              let nonceB64 = envelope["nonce"] as? String, let nonceData = Data(base64Encoded: nonceB64),
              let ctB64 = envelope["ciphertext"] as? String, let combined = Data(base64Encoded: ctB64),
              combined.count > 16,
              let nonce = try? AES.GCM.Nonce(data: nonceData),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: combined.dropLast(16), tag: combined.suffix(16)),
              let plain = try? AES.GCM.open(box, using: key),
              let account = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any],
              let tokens = account["tokens"] as? [String: Any],
              let idToken = tokens["id_token"] as? String, !idToken.isEmpty,
              let access = tokens["access_token"] as? String, !access.isEmpty
        else { return nil }
        var stamp = (account["token_updated_at"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970
        if stamp > 1e11 { stamp /= 1000 }
        let refreshed = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: stamp))
        var outTokens: [String: Any] = ["id_token": idToken, "access_token": access]
        if let refresh = tokens["refresh_token"] as? String { outTokens["refresh_token"] = refresh }
        if let id = account["account_id"] as? String { outTokens["account_id"] = id }
        let root: [String: Any] = ["auth_mode": "chatgpt", "OPENAI_API_KEY": NSNull(),
                                   "tokens": outTokens, "last_refresh": refreshed]
        return try? JSONSerialization.data(withJSONObject: root)
    }

    /// 导入 Cockpit 里的 Codex 账号。已经在 Tokei 里、且存档不比 Cockpit 旧的账号跳过。返回新导入或更新的账号。
    @discardableResult
    func importFromCockpit(dir: URL = CodexAccountStore.cockpitDir) throws -> [CodexAccountRecord] {
        guard let keyText = try? String(contentsOf: dir.appendingPathComponent("secure-account-storage.key"), encoding: .utf8),
              let keyData = Data(base64Encoded: keyText.trimmingCharacters(in: .whitespacesAndNewlines)), keyData.count == 32
        else { throw CodexAccountError.unreadable }
        let key = SymmetricKey(data: keyData)
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent("codex_accounts"),
                                                                   includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
        var imported: [CodexAccountRecord] = []
        for file in files {
            guard let auth = Self.authData(fromCockpitFile: file, key: key),
                  let identity = Self.identity(fromAuth: auth) else { continue }
            if list().contains(where: { $0.id == identity.id }),
               let stored = authForQuota(identity.id).flatMap(Self.identity(fromAuth:)),
               let have = stored.lastRefresh, let theirs = identity.lastRefresh, have >= theirs { continue }
            imported.append(try saveAuth(auth))
        }
        return imported
    }
}
