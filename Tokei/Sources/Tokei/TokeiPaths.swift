import Foundation

/// Single Source of Truth for Tokei's filesystem locations (`~/.tokei/`, `Application Support/Tokei/`).
/// Keeps environment variable overrides consistent across Swift services and tests.
enum TokeiPaths {
    static func homeDirectory(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let home = env["HOME"], !home.isEmpty {
            return URL(fileURLWithPath: home, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    static func tokeiDir(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        homeDirectory(env: env).appendingPathComponent(".tokei", isDirectory: true)
    }

    static func cacheDir(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = env["TOKEI_CACHE_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        return tokeiDir(env: env).appendingPathComponent("cache", isDirectory: true)
    }

    static func appSupportDir(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        homeDirectory(env: env)
            .appendingPathComponent("Library/Application Support/Tokei", isDirectory: true)
    }

    // Core ~/.tokei files
    static var configFile: URL { tokeiDir().appendingPathComponent("config.json") }
    static var configLockFile: URL { tokeiDir().appendingPathComponent("config.lock") }
    static var ledgerFile: URL { tokeiDir().appendingPathComponent("ledger.json") }
    static var lastUsageFile: URL { tokeiDir().appendingPathComponent("last_usage.json") }
    static var restorePendingFile: URL { tokeiDir().appendingPathComponent("restore-pending.json") }
    static var backupsDir: URL { tokeiDir().appendingPathComponent("backups", isDirectory: true) }
    static var collectorScriptFile: URL { tokeiDir().appendingPathComponent("usage.30s.py") }
    static var scriptVersionFile: URL { tokeiDir().appendingPathComponent("script.version") }
    static var pricingFile: URL { tokeiDir().appendingPathComponent("pricing.json") }
    static var syncDir: URL { tokeiDir().appendingPathComponent("sync", isDirectory: true) }

    static var claudeQuotaSwiftCacheFile: URL { tokeiDir().appendingPathComponent("claude_quota_swift_cache.json") }
    static var codexResetAnnouncementsFile: URL { tokeiDir().appendingPathComponent("codex_reset_announcements.json") }
    static var doubaoWorkQuotaCacheFile: URL { tokeiDir().appendingPathComponent("doubaowork_quota_cache.json") }
    static var antigravityDirsFile: URL { tokeiDir().appendingPathComponent("antigravity_dirs.json") }
    static var grokBotAuthMarkerFile: URL { tokeiDir().appendingPathComponent("grok_bot_keychain_authorized") }

    static var pycacheDir: URL { cacheDir().appendingPathComponent("pycache", isDirectory: true) }
    static var dshDecompressedDir: URL { cacheDir().appendingPathComponent("dsh-sessions", isDirectory: true) }
    static var scanCacheLockFile: URL { cacheDir().appendingPathComponent("scan_cache.json.lock") }

    static func quotaHistoryFile(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = env["TOKEI_QUOTA_HISTORY_FILE"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return tokeiDir(env: env).appendingPathComponent("quota_history.json")
    }

    static func quotaDetailFile(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = env["TOKEI_QUOTA_DETAIL_FILE"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return tokeiDir(env: env).appendingPathComponent("quota_detail.json")
    }

    static func claudeAccountsFile(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = env["TOKEI_CLAUDE_ACCOUNTS_FILE"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return tokeiDir(env: env).appendingPathComponent("claude_accounts.json")
    }

    static func autoWakeRoot(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = env["TOKEI_AUTOWAKE_ROOT"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        return tokeiDir(env: env)
    }

    static func autoWakeWorkDir(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        autoWakeRoot(env: env).appendingPathComponent("autowake-cwd", isDirectory: true)
    }

    static var telemetryStateFile: URL {
        appSupportDir().appendingPathComponent("Telemetry/state.json")
    }

    static var grokBotHelperURL: URL {
        appSupportDir().appendingPathComponent("Helpers/TokeiGrokBotHelper")
    }
}
