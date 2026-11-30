import Foundation

@main
struct ClaudeDesktopSwitcherCheck {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tokei-claude-switch-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let appDir = root.appendingPathComponent("ClaudeApp", isDirectory: true)
        let vaultDir = root.appendingPathComponent("Vault", isDirectory: true)
        let backupsDir = root.appendingPathComponent("Backups", isDirectory: true)
        try fm.createDirectory(at: appDir, withIntermediateDirectories: true)

        func writeText(_ text: String, at url: URL) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        func readConfig() throws -> [String: Any] {
            let data = try Data(contentsOf: appDir.appendingPathComponent("config.json"))
            return (try JSONSerialization.jsonObject(with: data)) as! [String: Any]
        }

        // Seed shared files that must never be deleted or overwritten by switch
        try writeText("mcp-shared", at: appDir.appendingPathComponent("claude_desktop_config.json"))
        try writeText("cache-entry", at: appDir.appendingPathComponent("Cache/Cache_Data/entry_0"))
        try writeText("{}", at: appDir.appendingPathComponent("claude-code-sessions/acct-aaaa-1111/org-1111/local_1.json"))
        try writeText("{}", at: appDir.appendingPathComponent("claude-code-sessions/acct-bbbb-2222/org-2222/local_2.json"))

        // Seed Account A
        try writeText("cookie-A", at: appDir.appendingPathComponent("Cookies"))
        try writeText("ls-A", at: appDir.appendingPathComponent("Local Storage/leveldb/001.ldb"))
        try writeText("fcache-A", at: appDir.appendingPathComponent("fcache"))
        let cfgA: [String: Any] = [
            "lastKnownAccountUuid": "acct-aaaa-1111",
            "oauth:tokenCacheV2": "enc-A",
            "windowSizeWasSignedIn": true,
            "locale": "zh-CN",
            "coworkTrustedDeviceToken:acct-aaaa-1111": "dev-A",
        ]
        try JSONSerialization.data(withJSONObject: cfgA).write(to: appDir.appendingPathComponent("config.json"))

        // 1. Save A + check org mapping & permissions
        let metaA = try ClaudeDesktopSwitcher.saveCurrent(appDir: appDir, vaultDir: vaultDir, now: 1_700_000_000)
        assert(metaA.accountUuid == "acct-aaaa-1111")
        assert(metaA.orgId == "org-1111")
        assert(metaA.items.contains("Cookies"))
        assert(metaA.items.contains("Local Storage"))
        assert(metaA.configKeys.contains("oauth:tokenCacheV2"))

        let map = ClaudeDesktopSwitcher.orgToAccountMap(appDir: appDir, vaultDir: vaultDir)
        assert(map["org-1111"] == "acct-aaaa-1111")
        assert(map["org-2222"] == "acct-bbbb-2222")

        let sliceAPerm = (try fm.attributesOfItem(atPath: vaultDir.appendingPathComponent("acct-aaaa-1111").path)[.posixPermissions] as? NSNumber)?.intValue
        assert(sliceAPerm == 0o700, "slice dir must be 0700")
        let keysPerm = (try fm.attributesOfItem(atPath: vaultDir.appendingPathComponent("acct-aaaa-1111/config-keys.json").path)[.posixPermissions] as? NSNumber)?.intValue
        assert(keysPerm == 0o600, "config-keys.json must be 0600")

        // 2. Clear local login without touching shared files or non-auth config keys
        try ClaudeDesktopSwitcher.clearLocalLogin(appDir: appDir)
        assert(!fm.fileExists(atPath: appDir.appendingPathComponent("Cookies").path))
        assert(!fm.fileExists(atPath: appDir.appendingPathComponent("Local Storage").path))
        assert(fm.fileExists(atPath: appDir.appendingPathComponent("claude_desktop_config.json").path))
        assert(fm.fileExists(atPath: appDir.appendingPathComponent("Cache/Cache_Data/entry_0").path))
        let clearedCfg = try readConfig()
        assert(clearedCfg["lastKnownAccountUuid"] == nil)
        assert(clearedCfg["oauth:tokenCacheV2"] == nil)
        assert((clearedCfg["locale"] as? String) == "zh-CN")
        assert((clearedCfg["coworkTrustedDeviceToken:acct-aaaa-1111"] as? String) == "dev-A")
        assert(ClaudeDesktopSwitcher.currentAccountUuid(appDir: appDir) == nil)

        // 3. Seed Account B (without fcache, with Preferences instead) and save B
        try writeText("cookie-B", at: appDir.appendingPathComponent("Cookies"))
        try writeText("prefs-B", at: appDir.appendingPathComponent("Preferences"))
        var cfgB = clearedCfg
        cfgB["lastKnownAccountUuid"] = "acct-bbbb-2222"
        cfgB["oauth:tokenCacheV2"] = "enc-B"
        cfgB["coworkTrustedDeviceToken:acct-bbbb-2222"] = "dev-B"
        try JSONSerialization.data(withJSONObject: cfgB).write(to: appDir.appendingPathComponent("config.json"))

        let metaB = try ClaudeDesktopSwitcher.saveCurrent(appDir: appDir, vaultDir: vaultDir, now: 1_700_100_000)
        assert(metaB.accountUuid == "acct-bbbb-2222")
        assert(metaB.orgId == "org-2222")

        // 4. Restore A -> must remove B-only Preferences and restore A's Cookies + fcache + keep both device tokens
        try ClaudeDesktopSwitcher.restore(accountUuid: "acct-aaaa-1111", appDir: appDir, vaultDir: vaultDir)
        let cookieA = try String(contentsOf: appDir.appendingPathComponent("Cookies"), encoding: .utf8)
        let fcacheA = try String(contentsOf: appDir.appendingPathComponent("fcache"), encoding: .utf8)
        assert(cookieA == "cookie-A")
        assert(fcacheA == "fcache-A")
        assert(!fm.fileExists(atPath: appDir.appendingPathComponent("Preferences").path), "stale B-only item must be removed")
        let restoredA = try readConfig()
        assert((restoredA["lastKnownAccountUuid"] as? String) == "acct-aaaa-1111")
        assert((restoredA["oauth:tokenCacheV2"] as? String) == "enc-A")
        assert((restoredA["coworkTrustedDeviceToken:acct-aaaa-1111"] as? String) == "dev-A")
        assert((restoredA["coworkTrustedDeviceToken:acct-bbbb-2222"] as? String) == "dev-B")

        // 5. Backup + mutate + rollback + backup pruning
        let bk1 = try ClaudeDesktopSwitcher.backup(appDir: appDir, backupsDir: backupsDir, now: 1_700_200_000, keep: 2)
        _ = try ClaudeDesktopSwitcher.backup(appDir: appDir, backupsDir: backupsDir, now: 1_700_200_010, keep: 2)
        _ = try ClaudeDesktopSwitcher.backup(appDir: appDir, backupsDir: backupsDir, now: 1_700_200_020, keep: 2)
        let backupCount = try fm.contentsOfDirectory(atPath: backupsDir.path).filter { $0.hasPrefix("backup-") }.count
        assert(backupCount == 2, "backup pruning must keep latest 2")

        // Make a fresh backup of A, switch to B, then rollback to A
        let bkBeforeB = try ClaudeDesktopSwitcher.backup(appDir: appDir, backupsDir: backupsDir, now: 1_700_200_030, keep: 5)
        try ClaudeDesktopSwitcher.restore(accountUuid: "acct-bbbb-2222", appDir: appDir, vaultDir: vaultDir)
        assert(ClaudeDesktopSwitcher.currentAccountUuid(appDir: appDir) == "acct-bbbb-2222")
        try ClaudeDesktopSwitcher.rollback(from: bkBeforeB, appDir: appDir)
        assert(ClaudeDesktopSwitcher.currentAccountUuid(appDir: appDir) == "acct-aaaa-1111")
        let rolledCookie = try String(contentsOf: appDir.appendingPathComponent("Cookies"), encoding: .utf8)
        assert(rolledCookie == "cookie-A")
        _ = bk1

        // 6. Corrupted slice & unsafe ID rejection
        let badSlice = vaultDir.appendingPathComponent("acct-corrupt", isDirectory: true)
        try fm.createDirectory(at: badSlice, withIntermediateDirectories: true)
        try writeText("only-cookie", at: badSlice.appendingPathComponent("Cookies"))
        let listed = ClaudeDesktopSwitcher.listSlices(vaultDir: vaultDir)
        assert(listed.count == 2)
        assert(listed["acct-corrupt"] == nil)

        assert(!ClaudeDesktopSwitcher.isSafeAccountId("../escape"))
        assert(!ClaudeDesktopSwitcher.isSafeAccountId("a/b"))
        do {
            try ClaudeDesktopSwitcher.restore(accountUuid: "../escape", appDir: appDir, vaultDir: vaultDir)
            assertionFailure("unsafe id must throw")
        } catch let e as ClaudeDesktopSwitchError {
            assert(e == .invalidAccountId)
        }

        // 7. prepareCapture when signed in vs already logged out (e.g. expired cookie)
        let prepSignedIn = try ClaudeDesktopSwitcher.prepareCapture(
            appDir: appDir, vaultDir: vaultDir, backupsDir: backupsDir, now: 1_700_200_100
        )
        assert(prepSignedIn.savedAccountUuid == "acct-aaaa-1111")
        assert(ClaudeDesktopSwitcher.currentAccountUuid(appDir: appDir) == nil)
        assert(!fm.fileExists(atPath: appDir.appendingPathComponent("Cookies").path))

        // Running prepareCapture again while ALREADY logged out must succeed without losing saved slices
        let prepLoggedOut = try ClaudeDesktopSwitcher.prepareCapture(
            appDir: appDir, vaultDir: vaultDir, backupsDir: backupsDir, now: 1_700_200_200
        )
        assert(prepLoggedOut.savedAccountUuid == nil)
        assert(ClaudeDesktopSwitcher.listSlices(vaultDir: vaultDir).count == 2)

        // 8. Age calculation
        assert(ClaudeDesktopSwitcher.sliceAgeDays(metaA, now: 1_700_000_000 + 26 * 86_400) == 26)
        assert(ClaudeDesktopSwitcher.sliceAgeDays(metaA, now: 1_700_000_000 - 100) == 0)

        print("claude desktop switcher checks passed")
    }
}
