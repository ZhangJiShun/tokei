import Foundation

/// Strongly-typed UserDefaults key + authoritative default value.
struct PrefKey<Value> {
    let name: String
    let defaultValue: Value

    init(_ name: String, default defaultValue: Value) {
        self.name = name
        self.defaultValue = defaultValue
    }
}

extension UserDefaults {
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
enum AppPreferences {
    // Panel & appearance
    static let panelSkin = PrefKey("panelSkin", default: "rotate")
    static let panelAutoCollapse = PrefKey("panelAutoCollapse", default: true)
    static let panelBackdropMotion = PrefKey("panelBackdropMotion", default: true)
    static let panelFontSize = PrefKey("panelFontSize", default: "small")
    static let hideProjects = PrefKey("hideProjects", default: false)
    static let claudeHideSignedOut = PrefKey("claudeHideSignedOut", default: false)
    static let brightnessControlEnabled = PrefKey("brightnessControlEnabled", default: true)

    // Sync
    static let syncEnabled = PrefKey("syncEnabled", default: false)
    static let showAllDevices = PrefKey("showAllDevices", default: true)
    static let syncDir = PrefKey("syncDir", default: "")
    static let deviceName = PrefKey("deviceName", default: "")
    static let autoSync = PrefKey("autoSync", default: false)
    static let syncInterval = PrefKey("syncInterval", default: 30)

    // Network & provider quota lookups
    static let autoPricingEnabled = PrefKey("autoPricingEnabled", default: true)
    static let codexLiveQuotaEnabled = PrefKey("codexLiveQuotaEnabled", default: true)
    static let codexSubscriptionLookupEnabled = PrefKey("codexSubscriptionLookupEnabled", default: true)
    static let codexResetAnnouncementsEnabled = PrefKey("codexResetAnnouncementsEnabled", default: true)
    static let grokLiveQuotaEnabled = PrefKey("grokLiveQuotaEnabled", default: false)
    static let grokBotQuotaEnabled = PrefKey("grokBotQuotaEnabled", default: false)
    static let qwenWorkQuotaEnabled = PrefKey("qwenWorkQuotaEnabled", default: false)
    static let doubaoWorkQuotaEnabled = PrefKey("doubaoWorkQuotaEnabled", default: false)

    // Quota alerts
    static let quotaAlertsEnabled = PrefKey("quotaAlertsEnabled", default: false)
    static let quotaAlertThreshold = PrefKey("quotaAlertThreshold", default: 15.0)
    static let quotaAlertPredict = PrefKey("quotaAlertPredict", default: true)
    static let quotaAlertQuiet = PrefKey("quotaAlertQuiet", default: true)
    static let quotaAlertQuietStart = PrefKey("quotaAlertQuietStart", default: 23)
    static let quotaAlertQuietEnd = PrefKey("quotaAlertQuietEnd", default: 8)

    // Reminders & utilities
    static let sitReminderOn = PrefKey("sitReminderOn", default: false)
    static let sitReminderInterval = PrefKey("sitReminderInterval", default: 90)
    static let keepAwakeLowBattery = PrefKey("keepAwakeLowBattery", default: true)
    static let keyboardLockMinutes = PrefKey("keyboardLockMinutes", default: 2)
    static let keyboardLockBlockMouse = PrefKey("keyboardLockBlockMouse", default: true)
    static let keyboardLockHoldToUnlock = PrefKey("keyboardLockHoldToUnlock", default: true)
    static let codexAutoWakeEnabled = PrefKey("codexAutoWakeEnabled", default: true)

    // Tool card visibility (convenience accessor backed by ToolRegistry)
    static func isToolVisible(_ id: String, in defaults: UserDefaults = .standard) -> Bool {
        guard let spec = ToolRegistry.lookup(id) else { return true }
        return defaults.object(forKey: spec.showKey) as? Bool ?? spec.defaultVisible
    }
}
