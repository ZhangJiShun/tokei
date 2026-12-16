import Foundation

/// Single Source of Truth for Tokei's filesystem locations (`~/.tokei/`, `Application Support/Tokei/`).
/// Keeps environment variable overrides consistent across Swift services and tests.
public enum TokeiPaths {
    public static func homeDirectory(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let home = env["HOME"], !home.isEmpty {
            return URL(fileURLWithPath: home, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    public static func tokeiDir(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        homeDirectory(env: env).appendingPathComponent(".tokei", isDirectory: true)
    }

    /// 上游动态周报（scripts/upstream_watch.py 写）：latest.md、reports/、state.json。
    public static func upstreamWatchDir(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = env["TOKEI_UPSTREAM_WATCH_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        return tokeiDir(env: env).appendingPathComponent("upstream-watch", isDirectory: true)
    }

    public static func cacheDir(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = env["TOKEI_CACHE_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        return tokeiDir(env: env).appendingPathComponent("cache", isDirectory: true)
    }

    public static func appSupportDir(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        homeDirectory(env: env)
            .appendingPathComponent("Library/Application Support/Tokei", isDirectory: true)
    }

    // Core ~/.tokei files
    public static var configFile: URL { tokeiDir().appendingPathComponent("config.json") }
    public static var configLockFile: URL { tokeiDir().appendingPathComponent("config.lock") }
    public static var ledgerFile: URL { tokeiDir().appendingPathComponent("ledger.json") }
    public static var lastUsageFile: URL { tokeiDir().appendingPathComponent("last_usage.json") }
    public static var restorePendingFile: URL { tokeiDir().appendingPathComponent("restore-pending.json") }
    public static var backupsDir: URL { tokeiDir().appendingPathComponent("backups", isDirectory: true) }
    public static var claudeSessionsBackupDir: URL {
        backupsDir.appendingPathComponent("claude-code-sessions", isDirectory: true)
    }
    public static func claudeDesktopAppSupportDir(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = env["TOKEI_CLAUDE_APP_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        return homeDirectory(env: env).appendingPathComponent("Library/Application Support/Claude", isDirectory: true)
    }
    public static func claudeSwitchVaultDir(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = env["TOKEI_CLAUDE_SWITCH_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        return tokeiDir(env: env).appendingPathComponent("claude-desktop-slices", isDirectory: true)
    }
    public static func claudeSwitchBackupsDir(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        tokeiDir(env: env).appendingPathComponent("backups/claude-desktop-slices", isDirectory: true)
    }
    /// 单文件采集器（供独立命令行和其他设备用；App 自己跑包里的 collector 目录）。
    public static var collectorScriptFile: URL { tokeiDir().appendingPathComponent("tokei-collector.pyz") }
    public static var scriptVersionFile: URL { tokeiDir().appendingPathComponent("script.version") }
    public static var pricingFile: URL { tokeiDir().appendingPathComponent("pricing.json") }
    public static var syncDir: URL { tokeiDir().appendingPathComponent("sync", isDirectory: true) }

    public static var claudeQuotaSwiftCacheFile: URL { tokeiDir().appendingPathComponent("claude_quota_swift_cache.json") }
    /// AIHOT reset calendar cache per product slug (`codex`, `grok-bot`, …).
    public static func resetAnnouncementsFile(_ slug: String) -> URL {
        tokeiDir().appendingPathComponent("\(slug.replacingOccurrences(of: "-", with: "_"))_reset_announcements.json")
    }
    /// 资讯页（AIHOT 热点榜、事件摘要、日报）的本地缓存：没网时照样显示上次的内容。
    public static var newsCacheFile: URL { tokeiDir().appendingPathComponent("aihot_news_cache.json") }
    public static var doubaoWorkQuotaCacheFile: URL { tokeiDir().appendingPathComponent("doubaowork_quota_cache.json") }
    public static var antigravityDirsFile: URL { tokeiDir().appendingPathComponent("antigravity_dirs.json") }
    public static var grokBotAuthMarkerFile: URL { tokeiDir().appendingPathComponent("grok_bot_keychain_authorized") }

    public static var pycacheDir: URL { cacheDir().appendingPathComponent("pycache", isDirectory: true) }
    public static var dshDecompressedDir: URL { cacheDir().appendingPathComponent("dsh-sessions", isDirectory: true) }
    public static var scanCacheLockFile: URL { cacheDir().appendingPathComponent("scan_cache.json.lock") }

    public static func quotaHistoryFile(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = env["TOKEI_QUOTA_HISTORY_FILE"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return tokeiDir(env: env).appendingPathComponent("quota_history.json")
    }

    public static func quotaDetailFile(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = env["TOKEI_QUOTA_DETAIL_FILE"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return tokeiDir(env: env).appendingPathComponent("quota_detail.json")
    }

    public static func claudeAccountsFile(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = env["TOKEI_CLAUDE_ACCOUNTS_FILE"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return tokeiDir(env: env).appendingPathComponent("claude_accounts.json")
    }

    public static func autoWakeRoot(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = env["TOKEI_AUTOWAKE_ROOT"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        return tokeiDir(env: env)
    }

    public static func autoWakeWorkDir(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        autoWakeRoot(env: env).appendingPathComponent("autowake-cwd", isDirectory: true)
    }

    public static func wakeOrchestratorStateFile(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        autoWakeRoot(env: env).appendingPathComponent("wake_state.json")
    }

    public static func legacyClaudeWakeStateFile(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        autoWakeRoot(env: env).appendingPathComponent("autowake_state.json")
    }

    public static func legacyCodexWakeStateFile(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        autoWakeRoot(env: env).appendingPathComponent("codex_autowake_state.json")
    }

    public static func wakeLogFile(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        autoWakeRoot(env: env).appendingPathComponent("wake.log")
    }

    public static var grokBotHelperURL: URL {
        appSupportDir().appendingPathComponent("Helpers/TokeiGrokBotHelper")
    }
}
