import Foundation

/// Strongly-typed UserDefaults key + authoritative default value.
public struct PrefKey<Value> {
    public let name: String
    public let defaultValue: Value

    public init(_ name: String, default defaultValue: Value) {
        self.name = name
        self.defaultValue = defaultValue
    }
}

public extension UserDefaults {
    func value(for key: PrefKey<Bool>) -> Bool {
        object(forKey: key.name) as? Bool ?? key.defaultValue
    }

    func value(for key: PrefKey<Int>) -> Int {
        guard object(forKey: key.name) != nil else { return key.defaultValue }
        return integer(forKey: key.name)
    }

    func value(for key: PrefKey<Double>) -> Double {
        guard object(forKey: key.name) != nil else { return key.defaultValue }
        return double(forKey: key.name)
    }

    func value(for key: PrefKey<String>) -> String {
        string(forKey: key.name) ?? key.defaultValue
    }

    func setValue<T>(_ value: T, for key: PrefKey<T>) {
        set(value, forKey: key.name)
    }
}

/// Single Source of Truth for cross-file UserDefaults preference keys and default values.
public enum AppPreferences {
    // Panel & appearance
    public static let panelSkin = PrefKey("panelSkin", default: "rotate")
    public static let panelAutoCollapse = PrefKey("panelAutoCollapse", default: true)
    public static let panelBackdropMotion = PrefKey("panelBackdropMotion", default: true)
    public static let panelFontSize = PrefKey("panelFontSize", default: "small")
    public static let hideProjects = PrefKey("hideProjects", default: false)
    public static let claudeHideSignedOut = PrefKey("claudeHideSignedOut", default: false)
    public static let brightnessControlEnabled = PrefKey("brightnessControlEnabled", default: true)

    // Sync
    public static let syncEnabled = PrefKey("syncEnabled", default: false)
    public static let showAllDevices = PrefKey("showAllDevices", default: true)
    public static let syncDir = PrefKey("syncDir", default: "")
    public static let deviceName = PrefKey("deviceName", default: "")
    public static let autoSync = PrefKey("autoSync", default: false)
    public static let syncInterval = PrefKey("syncInterval", default: 30)

    // Network & provider quota lookups
    public static let autoPricingEnabled = PrefKey("autoPricingEnabled", default: true)
    public static let codexLiveQuotaEnabled = PrefKey("codexLiveQuotaEnabled", default: true)
    public static let codexSubscriptionLookupEnabled = PrefKey("codexSubscriptionLookupEnabled", default: true)
    public static let codexResetAnnouncementsEnabled = PrefKey("codexResetAnnouncementsEnabled", default: true)
    public static let antigravityResetAnnouncementsEnabled = PrefKey("antigravityResetAnnouncementsEnabled", default: true)
    public static let claudeResetAnnouncementsEnabled = PrefKey("claudeResetAnnouncementsEnabled", default: true)
    public static let grokBotResetAnnouncementsEnabled = PrefKey("grokBotResetAnnouncementsEnabled", default: true)
    /// 底栏「资讯」页：AIHOT 热点榜与日报（只在打开这一页时联网）。
    public static let aihotNewsEnabled = PrefKey("aihotNewsEnabled", default: true)
    public static let grokLiveQuotaEnabled = PrefKey("grokLiveQuotaEnabled", default: false)
    public static let grokBotQuotaEnabled = PrefKey("grokBotQuotaEnabled", default: false)
    public static let qwenWorkQuotaEnabled = PrefKey("qwenWorkQuotaEnabled", default: false)
    public static let doubaoWorkQuotaEnabled = PrefKey("doubaoWorkQuotaEnabled", default: false)

    // Quota alerts
    public static let quotaAlertsEnabled = PrefKey("quotaAlertsEnabled", default: false)
    public static let quotaAlertThreshold = PrefKey("quotaAlertThreshold", default: 15.0)
    public static let quotaAlertPredict = PrefKey("quotaAlertPredict", default: true)
    public static let quotaAlertQuiet = PrefKey("quotaAlertQuiet", default: true)
    public static let quotaAlertQuietStart = PrefKey("quotaAlertQuietStart", default: 23)
    public static let quotaAlertQuietEnd = PrefKey("quotaAlertQuietEnd", default: 8)

    // Reminders & utilities
    public static let sitReminderOn = PrefKey("sitReminderOn", default: false)
    public static let sitReminderInterval = PrefKey("sitReminderInterval", default: 90)
    public static let keepAwakeLowBattery = PrefKey("keepAwakeLowBattery", default: true)
    public static let keyboardLockMinutes = PrefKey("keyboardLockMinutes", default: 2)
    public static let keyboardLockBlockMouse = PrefKey("keyboardLockBlockMouse", default: true)
    public static let keyboardLockHoldToUnlock = PrefKey("keyboardLockHoldToUnlock", default: true)

    // Auto-wake & background quota refresh
    public static let autoWakeEnabled = PrefKey("autoWakeEnabled", default: true)
    public static let autoWakeClaudePath = PrefKey("autoWakeClaudePath", default: "")
    public static let claudeBackgroundQuotaRefresh = PrefKey("claudeBackgroundQuotaRefresh", default: true)
    public static let codexAutoWakeEnabled = PrefKey("codexAutoWakeEnabled", default: true)

    public static func autoWakeAccountEnabledKey(_ slot: Int) -> String {
        "autoWakeAccount\(slot)Enabled"
    }

    public static func wakeTargetEnabledKey(tool: String, key: String) -> String {
        if tool == "codex" && key == "default" {
            return codexAutoWakeEnabled.name
        }
        if tool == "claude", key.hasPrefix("acct"), let slot = Int(key.dropFirst(4)) {
            return autoWakeAccountEnabledKey(slot)
        }
        return "wake_\(tool)_\(key)_enabled"
    }

    // Tool card visibility (convenience accessor backed by ToolRegistry)
    public static func isToolVisible(_ id: String, in defaults: UserDefaults = .standard) -> Bool {
        guard let spec = ToolRegistry.lookup(id) else { return true }
        return defaults.object(forKey: spec.showKey) as? Bool ?? spec.defaultVisible
    }
}
