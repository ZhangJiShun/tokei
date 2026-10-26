import Foundation
import CryptoKit

@main struct CodexAccountsCheck {
    static func expect(_ ok: Bool, _ message: String) {
        if !ok { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }

    static func b64url(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object)
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func auth(email: String, account: String, plan: String, refresh: String, token: String) -> Data {
        let claims: [String: Any] = [
            "email": email,
            "https://api.openai.com/auth": ["chatgpt_account_id": account, "chatgpt_plan_type": plan],
        ]
        let jwt = "h.\(b64url(claims)).s"
        let root: [String: Any] = [
            "auth_mode": "chatgpt", "OPENAI_API_KEY": NSNull(),
            "tokens": ["id_token": jwt, "access_token": token, "refresh_token": "r-" + token, "account_id": account],
            "last_refresh": refresh,
        ]
        return try! JSONSerialization.data(withJSONObject: root)
    }

    static func perms(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? NSNumber)?.intValue ?? -1
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("codex")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let store = CodexAccountStore(codexHome: home, storeRoot: root.appendingPathComponent("tokei"))

        // 没登录
        do { _ = try store.saveCurrent(); expect(false, "save without login should throw") }
        catch { expect(error as? CodexAccountError == .noLiveLogin, "noLiveLogin") }

        // API Key 登录不算
        try Data(#"{"auth_mode":"apikey","OPENAI_API_KEY":"sk-x"}"#.utf8).write(to: store.liveAuthURL)
        do { _ = try store.saveCurrent(); expect(false, "api key should throw") }
        catch { expect(error as? CodexAccountError == .notChatGPTLogin, "notChatGPTLogin") }

        // 保存账号 A
        let a1 = auth(email: "A@x.com", account: "acc-a", plan: "plus", refresh: "2026-10-01T00:00:00Z", token: "a1")
        try a1.write(to: store.liveAuthURL)
        let recA = try store.saveCurrent(label: "主号")
        expect(recA.email == "a@x.com" && recA.plan == "plus" && recA.label == "主号", "record A")
        expect(store.list().count == 1, "one account")
        expect(perms(store.liveAuthURL) >= 0, "live exists")
        let tokenFile = root.appendingPathComponent("tokei/codex_accounts/\(recA.id).json")
        expect(perms(tokenFile) == 0o600, "token file 0600: \(perms(tokenFile))")
        expect(perms(tokenFile.deletingLastPathComponent()) == 0o700, "token dir 0700")

        // 重复保存同一账号：不新增，保留 label 与首次保存时间
        let again = try store.saveCurrent()
        expect(store.list().count == 1 && again.label == "主号" && again.savedAt == recA.savedAt, "idempotent save")

        // 切换前当前账号没存过 → 拒绝，auth.json 原样
        let b1 = auth(email: "b@x.com", account: "acc-b", plan: "pro", refresh: "2026-10-02T00:00:00Z", token: "b1")
        try b1.write(to: store.liveAuthURL)
        do { try store.switchTo(recA.id); expect(false, "unsaved current should block") }
        catch { expect(error as? CodexAccountError == .currentNotSaved, "currentNotSaved") }
        expect(try Data(contentsOf: store.liveAuthURL) == b1, "live untouched when blocked")

        // 保存 B，然后 B 刷新了令牌，再切回 A：B 的新令牌要写回存档
        let recB = try store.saveCurrent()
        expect(recA.id != recB.id, "distinct ids")
        let b2 = auth(email: "b@x.com", account: "acc-b", plan: "pro", refresh: "2026-10-03T00:00:00Z", token: "b2")
        try b2.write(to: store.liveAuthURL)
        try store.switchTo(recA.id)
        expect(store.liveIdentity()?.id == recA.id, "live is A after switch")
        expect(try Data(contentsOf: store.liveAuthURL) == a1, "live content is A's stored auth")
        expect(try Data(contentsOf: store.backupURL) == b2, "backup holds previous live")
        expect(perms(store.liveAuthURL) == 0o600 && perms(store.backupURL) == 0o600, "0600 on live and backup")

        // 切回 B 拿到的是写回过的新令牌
        try store.switchTo(recB.id)
        expect(try Data(contentsOf: store.liveAuthURL) == b2, "B written back before leaving")

        // 活的令牌比存档旧，不能覆盖存档
        let bOld = auth(email: "b@x.com", account: "acc-b", plan: "pro", refresh: "2026-10-01T00:00:00Z", token: "b0")
        try bOld.write(to: store.liveAuthURL)
        try store.switchTo(recA.id)
        try store.switchTo(recB.id)
        expect(try Data(contentsOf: store.liveAuthURL) == b2, "older live must not clobber newer stored")

        // 已经是当前账号：什么都不做
        try store.switchTo(recB.id)

        // 改名、删除
        try store.rename(recB.id, to: "  备用  ")
        expect(store.list().first(where: { $0.id == recB.id })?.label == "备用", "rename trims")
        try store.remove(recB.id)
        expect(store.list().count == 1, "removed")
        do { try store.switchTo(recB.id); expect(false, "removed account unknown") }
        catch { expect(error as? CodexAccountError == .unknownAccount, "unknownAccount") }

        // 额度解析：primary=5 小时，secondary=每周；重置时间已过则视为满额
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let body = Data("""
        {"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":38,"limit_window_seconds":18000,"reset_after_seconds":3600},
        "secondary_window":{"used_percent":61.5,"limit_window_seconds":604800,"reset_at":1800100000}}}
        """.utf8)
        let reading = CodexAccountQuota.parse(body, now: now)!
        expect(reading.fiveUsed == 38 && reading.weekUsed == 61.5, "parse used")
        expect(reading.fiveResetAt == now.addingTimeInterval(3600), "reset_after_seconds")
        expect(reading.weekResetAt == Date(timeIntervalSince1970: 1_800_100_000), "reset_at")
        expect(reading.fiveRemaining(now: now) == 62 && reading.weekRemaining(now: now) == 38.5, "remaining")
        expect(reading.fiveRemaining(now: now.addingTimeInterval(7200)) == 100, "past reset = fresh window")
        expect(CodexAccountQuota.parse(Data("{}".utf8)) == nil, "empty response")
        expect(CodexAccountQuota.credentials(fromAuth: a1)?.accountID == "acc-a", "credentials")

        // 读数缓存往返
        store.saveReading(reading, for: recA.id)
        expect(store.loadReadings()[recA.id] == reading, "reading cache roundtrip")

        // 唤醒：是否到点
        let reset = now.addingTimeInterval(-60)
        let past = CodexQuotaReading(fiveUsed: 100, fiveResetAt: reset, weekUsed: 10, weekResetAt: nil, fetchedAt: now)
        let future = CodexQuotaReading(fiveUsed: 50, fiveResetAt: now.addingTimeInterval(600), weekUsed: 10, weekResetAt: nil, fetchedAt: now)
        expect(CodexWakeup.isDue(enabled: true, reading: past, lastRun: nil, now: now), "due after reset")
        expect(!CodexWakeup.isDue(enabled: false, reading: past, lastRun: nil, now: now), "disabled")
        expect(!CodexWakeup.isDue(enabled: true, reading: future, lastRun: nil, now: now), "window still open")
        expect(!CodexWakeup.isDue(enabled: true, reading: past, lastRun: reset.addingTimeInterval(10), now: now), "already woke after this reset")
        expect(CodexWakeup.isDue(enabled: true, reading: past, lastRun: reset.addingTimeInterval(-3 * 3600), now: now), "woke before reset")
        expect(!CodexWakeup.isDue(enabled: true, reading: nil, lastRun: now.addingTimeInterval(-600), now: now), "min gap")
        expect(CodexWakeup.isDue(enabled: true, reading: nil, lastRun: nil, now: now), "never started, never run")
        expect(CodexWakeup.nextRun(reading: future, lastRun: nil, now: now) == future.fiveResetAt, "next = reset")
        expect(CodexWakeup.arguments(workDir: home).contains("model_reasoning_effort=\"low\""), "low effort")

        // 唤醒：用假的 codex 跑一遍。非当前账号走独立目录，令牌被「刷新」后要写回存档。
        try a1.write(to: store.liveAuthURL)         // 当前登录 A
        let bAuth = auth(email: "b@x.com", account: "acc-b", plan: "pro", refresh: "2026-10-03T00:00:00Z", token: "b2")
        try bAuth.write(to: store.liveAuthURL); _ = try store.saveCurrent()
        try a1.write(to: store.liveAuthURL)
        let refreshed = auth(email: "b@x.com", account: "acc-b", plan: "pro", refresh: "2026-10-09T00:00:00Z", token: "b9")
        var usedHome: URL?
        let rec = store.wake(CodexAccountStore.identity(fromAuth: bAuth)!.id, now: now, runner: { _, h, _ in
            usedHome = h
            try? refreshed.write(to: h.appendingPathComponent("auth.json"))
            return (true, 1.5, nil)
        }, binary: URL(fileURLWithPath: "/bin/echo"))
        expect(rec.ok && usedHome != store.codexHome, "other account runs in isolated home")
        let bID = CodexAccountStore.identity(fromAuth: bAuth)!.id
        expect(store.authForQuota(bID) == refreshed, "refreshed token written back")
        expect(!FileManager.default.fileExists(atPath: usedHome!.appendingPathComponent("auth.json").path), "temp auth removed")
        expect(try Data(contentsOf: store.liveAuthURL) == a1, "live auth untouched by other account's wake")
        expect(store.loadWakeConfig().history.first?.accountID == bID && store.loadWakeConfig().lastRunAt[bID] == now, "history + lastRun")
        // 当前登录的账号：直接用真实目录
        var liveHome: URL?
        _ = store.wake(recA.id, now: now, runner: { _, h, _ in liveHome = h; return (false, 0.2, "boom") }, binary: URL(fileURLWithPath: "/bin/echo"))
        expect(liveHome == store.codexHome, "live account uses real codex home")
        expect(store.loadWakeConfig().history.first?.ok == false, "failure recorded")
        store.setWake(recA.id, enabled: true)
        expect(store.loadWakeConfig().enabled[recA.id] == true, "enable persists")

        // 添加账号：假的 codex login 往 CODEX_HOME 写一份 auth.json；存档新增，真实登录不动
        let cAuth = String(decoding: auth(email: "c@x.com", account: "acc-c", plan: "plus", refresh: "2026-10-05T00:00:00Z", token: "c1"), as: UTF8.self)
        let stub = root.appendingPathComponent("fake-codex.sh")
        try "#!/bin/sh\nprintf '%s' '\(cAuth)' > \"$CODEX_HOME/auth.json\"\n".write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        let before = store.list().count
        let added = try store.addViaLogin(binary: stub, path: "/usr/bin:/bin")
        expect(added.email == "c@x.com" && store.list().count == before + 1, "added via login")
        expect(try Data(contentsOf: store.liveAuthURL) == a1, "live login untouched by add")
        expect(store.authForQuota(added.id) != nil, "added token stored")
        let failStub = root.appendingPathComponent("fail-codex.sh")
        try "#!/bin/sh\nexit 1\n".write(to: failStub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: failStub.path)
        do { _ = try store.addViaLogin(binary: failStub, path: "/usr/bin:/bin"); expect(false, "failed login should throw") }
        catch { expect(store.list().count == before + 1, "failed login adds nothing") }

        // 设备码授权：从 codex 的输出里取网址和代码；假 codex 打印提示并写出登录
        let sample = "Follow these steps\n1. Open\n   https://auth.openai.com/codex/device\n2. Enter\n   \u{1B}[94mIH4N-D2E9Y\u{1B}[0m\n"
        let prompt = CodexWakeup.parseDevicePrompt(sample)
        expect(prompt?.url == "https://auth.openai.com/codex/device" && prompt?.code == "IH4N-D2E9Y", "device prompt parse")
        let devStub = root.appendingPathComponent("device-codex.sh")
        try "#!/bin/sh\necho 'https://auth.openai.com/codex/device'\necho 'ABCD-EFGH1'\nsleep 1\nprintf '%s' '\(cAuth)' > \"$CODEX_HOME/auth.json\"\n".write(to: devStub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: devStub.path)
        var gotCode: String?
        _ = try store.addViaLogin(binary: devStub, path: "/usr/bin:/bin", deviceCode: true, onPrompt: { _, c in gotCode = c })
        expect(gotCode == "ABCD-EFGH1", "device code surfaced to UI")

        // 从 Cockpit 导入：造一个同格式的加密目录（AES-256-GCM，密文末尾带 16 字节标签）
        let ck = root.appendingPathComponent("cockpit")
        try FileManager.default.createDirectory(at: ck.appendingPathComponent("codex_accounts"), withIntermediateDirectories: true)
        let keyBytes = SymmetricKey(size: .bits256)
        try keyBytes.withUnsafeBytes { Data($0).base64EncodedString() }.write(to: ck.appendingPathComponent("secure-account-storage.key"), atomically: true, encoding: .utf8)
        let dAuth = try JSONSerialization.jsonObject(with: auth(email: "d@x.com", account: "acc-d", plan: "free", refresh: "2026-10-06T00:00:00Z", token: "d1")) as! [String: Any]
        let dTokens = dAuth["tokens"] as! [String: Any]
        let inner: [String: Any] = ["auth_mode": "oauth", "account_id": "acc-d", "token_updated_at": 1_790_000_000,
                                    "tokens": ["id_token": dTokens["id_token"]!, "access_token": "d1", "refresh_token": "r-d1"]]
        let sealed = try AES.GCM.seal(try JSONSerialization.data(withJSONObject: inner), using: keyBytes)
        let envelope: [String: Any] = ["version": 1, "kind": "codex", "algorithm": "AES-256-GCM", "key_id": "x",
            "nonce": Data(sealed.nonce).base64EncodedString(), "ciphertext": (sealed.ciphertext + sealed.tag).base64EncodedString()]
        try JSONSerialization.data(withJSONObject: envelope).write(to: ck.appendingPathComponent("codex_accounts/codex_d.json"))
        let beforeImport = store.list().count
        let got = try store.importFromCockpit(dir: ck)
        expect(got.count == 1 && got[0].email == "d@x.com" && got[0].plan == "free", "imported from cockpit")
        expect(store.list().count == beforeImport + 1, "cockpit account stored")
        expect(try store.importFromCockpit(dir: ck).isEmpty, "re-import skips unchanged")
        expect(CodexAccountQuota.credentials(fromAuth: store.authForQuota(got[0].id)!)?.token == "d1", "token carried over")
        expect(try Data(contentsOf: store.liveAuthURL) == a1, "live login untouched by import")

        print("Codex accounts checks passed")
    }
}
