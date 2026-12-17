import Foundation
import Combine
import UserNotifications

struct QuotaNotificationClient {
    var authorize: (@escaping (Bool) -> Void) -> Void
    var permission: (@escaping (UNAuthorizationStatus) -> Void) -> Void
    var submit: (UNNotificationRequest, @escaping (Error?) -> Void) -> Void
    var clear: () -> Void
    var attach: (UNUserNotificationCenterDelegate) -> Void

    static var system: Self {
        .init(authorize: { completion in
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in completion(granted) }
        }, permission: { completion in
            UNUserNotificationCenter.current().getNotificationSettings { completion($0.authorizationStatus) }
        }, submit: { request, completion in
            UNUserNotificationCenter.current().add(request, withCompletionHandler: completion)
        }, clear: {
            UNUserNotificationCenter.current().getPendingNotificationRequests { requests in
                UNUserNotificationCenter.current().removePendingNotificationRequests(
                    withIdentifiers: requests.filter { $0.identifier.hasPrefix("tokei-quota-") }.map(\.identifier))
            }
        }, attach: { UNUserNotificationCenter.current().delegate = $0 })
    }
}

extension QuotaAlertSample {
    var toolName: String { QuotaAlertPolicy.alertToolNames[tool] ?? tool }
    var windowName: String {
        switch window {
        case "week": return L("周窗口")
        case "subscription": return L("订阅窗口")
        case "quota": return L("额度窗口")
        case "gemini-5h": return L("Gemini 5h")
        case "gemini-week": return L("Gemini 周")
        case "claude-gpt-5h": return L("Claude / GPT 5h")
        case "claude-gpt-week": return L("Claude / GPT 周")
        case "argon-week": return L("Gemini 4 Argon 周")
        default: return window
        }
    }
}

extension UsageSnapshot {
    /// Refreshing local logs does not make an old account quota current.
    /// Feed the same freshness rule to the existing stale display and history.
    func quotasForPresentation(at now: Int = Int(Date().timeIntervalSince1970)) -> UsageSnapshot {
        var value = self
        func expired(_ used: Double?, _ updated: Int?, _ reset: Int?, _ stale: Bool?,
                     maxAge: Int = QuotaPolicy.standardStaleTTL) -> Bool? {
            guard let used else { return stale }
            guard used.isFinite, (0...100).contains(used),
                  case .current = PresentationFreshness.resolve(updated: updated, stale: stale == true, hasValue: true,
                                                                reset: reset, now: now, maxAge: maxAge) else { return true }
            return false
        }
        func providerStale(_ updated: Int?, _ stale: Bool, maxAge: Int = QuotaPolicy.standardStaleTTL) -> Bool {
            if stale { return true }
            guard let updated, updated > 0 else { return false }
            return !QuotaPolicy.isTimestampFresh(updated, now: now, maxAge: maxAge)
        }
        let claudeMaxAge = QuotaPolicy.claudeMaxAge(
            q5: claudeStat.fiveHourPct, q5Reset: claudeStat.fiveHourResetAt,
            q7: claudeStat.weekPct, q7Reset: claudeStat.weekResetAt,
            now: now
        )
        value.claudeStat.fiveHourStale = expired(claudeStat.fiveHourPct, claudeStat.quotaUpdatedAt, claudeStat.fiveHourResetAt, claudeStat.fiveHourStale, maxAge: claudeMaxAge)
        value.claudeStat.weekStale = expired(claudeStat.weekPct, claudeStat.quotaUpdatedAt, claudeStat.weekResetAt, claudeStat.weekStale, maxAge: claudeMaxAge)
        value.claudeStat.fableWeekStale = expired(claudeStat.fableWeekPct, claudeStat.quotaUpdatedAt, claudeStat.fableWeekResetAt, claudeStat.fableWeekStale, maxAge: claudeMaxAge)
        if var accounts = value.claudeStat.accountRows {
            for idx in accounts.indices {
                let acct = accounts[idx]
                let acctMaxAge = acct.isSignedIn
                    ? QuotaPolicy.claudeMaxAge(
                        q5: acct.fiveHourPct, q5Reset: acct.fiveHourResetAt,
                        q7: acct.weekPct, q7Reset: acct.weekResetAt,
                        now: now
                    )
                    : QuotaPolicy.claudeBackgroundMaxAge(
                        q5: acct.fiveHourPct, q5Reset: acct.fiveHourResetAt,
                        q7: acct.weekPct, q7Reset: acct.weekResetAt,
                        now: now
                    )
                accounts[idx].fiveHourStale = expired(acct.fiveHourPct, acct.quotaUpdatedAt, acct.fiveHourResetAt, acct.fiveHourStale, maxAge: acctMaxAge)
                accounts[idx].weekStale = expired(acct.weekPct, acct.quotaUpdatedAt, acct.weekResetAt, acct.weekStale, maxAge: acctMaxAge)
                accounts[idx].fableWeekStale = expired(acct.fableWeekPct, acct.quotaUpdatedAt, acct.fableWeekResetAt, acct.fableWeekStale, maxAge: acctMaxAge)
            }
            value.claudeStat.accountRows = accounts
        }
        let codexExhausted = [(codexStat.fiveHourPercent, codexStat.fiveHourResetTime), (codexStat.weekPercent, codexStat.weekResetTime)].contains { used, reset in
            (used ?? 0) >= 100 && (reset ?? 0) > now
        }
        let codexMaxAge = codexExhausted ? QuotaPolicy.exhaustedStaleTTL : QuotaPolicy.standardStaleTTL
        value.codexStat.fiveHourIsStale = expired(codexStat.fiveHourPercent, codexStat.quotaUpdatedAt, codexStat.fiveHourResetTime, codexStat.fiveHourIsStale, maxAge: codexMaxAge)
        value.codexStat.weekIsStale = expired(codexStat.weekPercent, codexStat.quotaUpdatedAt, codexStat.weekResetTime, codexStat.weekIsStale, maxAge: codexMaxAge)
        if var reserve = value.codexStat.reserveLimit {
            let reserveResetPassed = reserve.resetsAtEpoch.map { $0 <= now } ?? false
            reserve.staleFlag = providerStale(reserve.updatedEpoch, reserve.staleFlag == true || reserveResetPassed)
            value.codexStat.reserveLimit = reserve
        }
        let kimiExhausted = [(kimicodeStat.fiveHourPercent, kimicodeStat.fiveHourResetTime), (kimicodeStat.weekPercent, kimicodeStat.weekResetTime)].contains { used, reset in
            (used ?? 0) >= 100 && (reset ?? 0) > now
        }
        let kimiMaxAge = kimiExhausted ? QuotaPolicy.exhaustedStaleTTL : QuotaPolicy.standardStaleTTL
        value.kimicodeStat.fiveHourIsStale = expired(kimicodeStat.fiveHourPercent, kimicodeStat.quotaUpdatedAt, kimicodeStat.fiveHourResetTime, kimicodeStat.fiveHourIsStale, maxAge: kimiMaxAge)
        value.kimicodeStat.weekIsStale = expired(kimicodeStat.weekPercent, kimicodeStat.quotaUpdatedAt, kimicodeStat.weekResetTime, kimicodeStat.weekIsStale, maxAge: kimiMaxAge)
        let grokExhausted = (grokStat.usedPctNow ?? 0) >= 100 && (grokStat.resetEpoch ?? 0) > now
        value.grokStat.staleFlag = expired(grokStat.usedPctNow, grokStat.quotaUpdatedAt, grokStat.resetEpoch, grokStat.staleFlag, maxAge: grokExhausted ? QuotaPolicy.exhaustedStaleTTL : QuotaPolicy.standardStaleTTL)
        if value.antigravityStat.isAvailable {
            if !value.antigravityStat.staleFlag {
                if let updated = value.antigravityStat.updatedEpoch {
                    if now - updated > QuotaPolicy.antigravityStaleTTL {
                        value.antigravityStat.staleFlag = true
                    }
                } else {
                    value.antigravityStat.staleFlag = true
                }
            }
            for idx in value.antigravityStat.quotaWindows.indices {
                let win = value.antigravityStat.quotaWindows[idx]
                let winUpdated = win.updatedEpoch.map { Int($0) } ?? value.antigravityStat.updatedEpoch
                if value.antigravityStat.staleFlag || win.staleFlag == true
                    || !QuotaPolicy.isTimestampFresh(winUpdated, now: now, maxAge: QuotaPolicy.antigravityStaleTTL) {
                    value.antigravityStat.quotaWindows[idx].staleFlag = true
                }
            }
        }
        if value.cursorStat.isAvailable { value.cursorStat.staleFlag = providerStale(value.cursorStat.updatedEpoch, value.cursorStat.staleFlag) }
        if value.zedStat.isAvailable { value.zedStat.staleFlag = providerStale(value.zedStat.updatedEpoch, value.zedStat.staleFlag) }
        if value.sub2apiStat.isAvailable { value.sub2apiStat.staleFlag = providerStale(value.sub2apiStat.updatedEpoch, value.sub2apiStat.staleFlag) }
        if value.zaiStat.isAvailable { value.zaiStat.staleFlag = providerStale(value.zaiStat.updatedEpoch, value.zaiStat.staleFlag) }
        if value.devinStat.quotaSnapshot.isAvailable { value.devinStat.quotaSnapshot.staleFlag = providerStale(value.devinStat.quotaSnapshot.updatedEpoch, value.devinStat.quotaSnapshot.staleFlag) }
        if value.minimaxStat.quotaSnapshot.isAvailable { value.minimaxStat.quotaSnapshot.staleFlag = providerStale(value.minimaxStat.quotaSnapshot.updatedEpoch, value.minimaxStat.quotaSnapshot.staleFlag) }
        if var openCodeGo = value.opencodeStat.quotaSnapshot, openCodeGo.isAvailable {
            openCodeGo.staleFlag = providerStale(openCodeGo.updatedEpoch, openCodeGo.staleFlag)
            value.opencodeStat.quotaSnapshot = openCodeGo
        }
        if value.grokBotStat.quotaSnapshot.isAvailable { value.grokBotStat.quotaSnapshot.staleFlag = providerStale(value.grokBotStat.quotaSnapshot.updatedEpoch, value.grokBotStat.quotaSnapshot.staleFlag) }
        if value.qwenworkStat.isAvailable { value.qwenworkStat.staleFlag = providerStale(value.qwenworkStat.updatedEpoch, value.qwenworkStat.staleFlag) }
        if var doubao = value.doubaoWorkStat.quotaSnapshot, doubao.snapshotState == "connected",
           !doubao.isRecent(now: Date(timeIntervalSince1970: TimeInterval(now))) {
            doubao.snapshotState = "unavailable"
            value.doubaoWorkStat.quotaSnapshot = doubao
        }
        return value
    }

    var alertSamples: [QuotaAlertSample] {
        func sample(_ tool: String, _ window: String, _ used: Double?, _ updated: Int?, _ reset: Int?, _ stale: Bool?) -> QuotaAlertSample {
            .init(tool: tool, window: window, identity: accountFingerprints[tool], used: used,
                  updated: updated, reset: reset, stale: stale == true)
        }
        func agySample(_ windowKey: String, id: String) -> QuotaAlertSample {
            let w = antigravityStat.quotaWindows.first(where: { $0.id == id })
            let winUpdated = w.flatMap { antigravityStat.windowUpdated($0) } ?? antigravityStat.updatedEpoch
            let winStale = w.map { antigravityStat.windowIsStale($0) } ?? antigravityStat.staleFlag
            return sample("antigravity", windowKey, w?.usageKnown == true ? w?.usedShare : nil,
                          winUpdated, w?.resetEpoch, winStale)
        }
        return [
            sample("claude", "5h", claudeStat.fiveHourPct, claudeStat.quotaUpdatedAt, claudeStat.fiveHourResetAt, claudeStat.fiveHourStale),
            sample("claude", "week", claudeStat.weekPct, claudeStat.quotaUpdatedAt, claudeStat.weekResetAt, claudeStat.weekStale),
            sample("claude", "fable", claudeStat.fableWeekPct, claudeStat.quotaUpdatedAt, claudeStat.fableWeekResetAt, claudeStat.fableWeekStale),
            sample("codex", "5h", codexStat.fiveHourPercent, codexStat.quotaUpdatedAt, codexStat.fiveHourResetTime, codexStat.fiveHourIsStale),
            sample("codex", "week", codexStat.weekPercent, codexStat.quotaUpdatedAt, codexStat.weekResetTime, codexStat.weekIsStale),
            sample("kimicode", "5h", kimicodeStat.fiveHourPercent, kimicodeStat.quotaUpdatedAt, kimicodeStat.fiveHourResetTime, kimicodeStat.fiveHourIsStale),
            sample("kimicode", "subscription", kimicodeStat.weekPercent, kimicodeStat.quotaUpdatedAt, kimicodeStat.weekResetTime, kimicodeStat.weekIsStale),
            sample("grok", "quota", grokStat.usedPctNow, grokStat.quotaUpdatedAt, grokStat.resetEpoch, grokStat.staleFlag),
            agySample("gemini-5h", id: "antigravity-gemini-5h"),
            agySample("gemini-week", id: "antigravity-gemini-weekly"),
            agySample("claude-gpt-5h", id: "antigravity-3p-5h"),
            agySample("claude-gpt-week", id: "antigravity-3p-weekly"),
            agySample("argon-week", id: "antigravity-gemini-argon-weekly"),
        ]
    }
}

final class QuotaAlertCoordinator: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let enabledKey = AppPreferences.quotaAlertsEnabled.name
    static let windowsKey = "quotaAlertWindows"
    @Published var permissionStatus = ""
    private let defaults: UserDefaults
    private let client: QuotaNotificationClient
    private var policy = QuotaAlertPolicy()
    private var inFlight: Set<String> = []
    private var permissionGeneration = 0
    private var authorizationGeneration = 0
    private var latestSamples: [String: QuotaAlertSample] = [:]
    private var latestActiveTools: Set<String> = []
    var onOpenTool: ((String) -> Void)?
    /// 订阅到期通知在 userInfo 里放工具键用的名字（SubscriptionReminderNotifier 发通知时写、这里读）。
    static let subscriptionToolKey = "tokeiSubscriptionTool"
    /// 点了订阅到期通知：打开面板跳到那张账号卡（参数是工具键）。
    var onOpenSubscription: ((String) -> Void)?

    var settings: QuotaAlertSettings {
        var value = QuotaAlertSettings()
        value.enabled = defaults.value(for: AppPreferences.quotaAlertsEnabled)
        if let selected = defaults.stringArray(forKey: Self.windowsKey) { value.windows = Set(selected) }
        value.threshold = min(50, max(1, defaults.value(for: AppPreferences.quotaAlertThreshold)))
        value.predict = defaults.value(for: AppPreferences.quotaAlertPredict)
        value.quiet = defaults.value(for: AppPreferences.quotaAlertQuiet)
        value.quietStart = defaults.value(for: AppPreferences.quotaAlertQuietStart)
        value.quietEnd = defaults.value(for: AppPreferences.quotaAlertQuietEnd)
        return value
    }

    init(defaults: UserDefaults = .standard, client: QuotaNotificationClient = .system) {
        self.defaults = defaults; self.client = client
        super.init()
        policy.sent = Set(defaults.stringArray(forKey: "quotaAlertSent") ?? [])
    }

    func attach() {
        guard !RenderMode.offscreen else { return }
        client.attach(self)
    }

    func setEnabled(_ enabled: Bool) {
        guard !RenderMode.offscreen else { return }
        defaults.set(enabled, forKey: Self.enabledKey)
        resetBaselines()
        authorizationGeneration += 1
        let generation = authorizationGeneration
        if !enabled {
            permissionStatus = L("通知已关闭")
            client.clear()
            return
        }
        attach()
        client.authorize { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, self.authorizationGeneration == generation, self.settings.enabled else { return }
                self.permissionStatus = granted ? L("通知已开启") : L("未获通知权限，请在系统设置中允许")
                if !granted { self.defaults.set(false, forKey: Self.enabledKey) }
            }
        }
    }

    func resetBaselines() { permissionGeneration += 1; policy.resetBaselines(); inFlight = [] }

    func observe(_ usage: UsageSnapshot, activeTools: Set<String>, now: Date = Date()) {
        guard !RenderMode.offscreen, settings.enabled else { return }
        latestSamples = Dictionary(uniqueKeysWithValues: usage.alertSamples.map { ($0.id, $0) })
        latestActiveTools = activeTools
        let generation = permissionGeneration
        let epoch = Int(now.timeIntervalSince1970)
        let parts = Calendar.current.dateComponents([.hour, .minute], from: now)
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        let events = policy.evaluate(usage.alertSamples, settings: settings, activeTools: activeTools, now: epoch, minute: minute)
        let schedulingSettings = settings
        for event in events where !inFlight.contains(event.key) {
            inFlight.insert(event.key)
            client.permission { [weak self] permission in
                DispatchQueue.main.async {
                    guard let self else { return }
                    let current = Calendar.current.dateComponents([.hour, .minute], from: Date())
                    let currentMinute = (current.hour ?? 0) * 60 + (current.minute ?? 0)
                    guard self.permissionGeneration == generation, self.settings.enabled,
                          self.settings.windows.contains(event.sample.id),
                          self.settings.threshold == schedulingSettings.threshold,
                          self.settings.predict == schedulingSettings.predict,
                          !self.settings.isQuiet(minute: currentMinute),
                          self.latestActiveTools.contains(event.sample.tool),
                          self.latestSamples[event.sample.id] == event.sample,
                          permission == .authorized,
                          event.sample.valid(at: Int(Date().timeIntervalSince1970)) else {
                        if self.permissionGeneration == generation { self.inFlight.remove(event.key) }; return
                    }
                    var currentEvent = event
                    if let depletion = event.depletionAt {
                        guard depletion > Date().timeIntervalSince1970 else { self.inFlight.remove(event.key); return }
                        currentEvent.minutesUntilDepleted = Int(ceil((depletion - Date().timeIntervalSince1970) / 60))
                    }
                    self.submit(currentEvent, generation: generation)
                }
            }
        }
    }

    private func submit(_ event: QuotaAlertEvent, generation: Int) {
        let content = UNMutableNotificationContent()
        let name = event.sample.toolName
        content.title = L("%@ 额度提醒", name)
        content.body = L("%@ 窗口剩余 %@%%", event.sample.windowName, Int((100 - event.sample.used!).rounded()))
        if let minutes = event.minutesUntilDepleted {
            content.body += "\n" + L("按近期消耗速度，预计 %@ 后用尽；实际速度可能变化。", Fmt.span(minutes: Double(minutes)))
        }
        content.sound = .default
        content.userInfo = ["tokeiQuotaTool": event.sample.tool]
        let request = UNNotificationRequest(identifier: "tokei-quota-" + LedgerBackupService.digest(Data(event.key.utf8)), content: content, trigger: nil)
        client.submit(request) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.permissionGeneration == generation { self.inFlight.remove(event.key) }
                if error == nil {
                    if self.permissionGeneration == generation { self.policy.acknowledge(event) }
                    else { self.policy.sent.insert(event.key) }
                    self.defaults.set(Array(self.policy.sent).sorted().suffix(1024).map { $0 }, forKey: "quotaAlertSent")
                } else if self.permissionGeneration == generation { self.permissionStatus = L("通知发送失败，将在有效读数下重试") }
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let tool = response.notification.request.content.userInfo[Self.subscriptionToolKey] as? String {
            DispatchQueue.main.async { [weak self] in self?.onOpenSubscription?(tool) }
        } else if let tool = response.notification.request.content.userInfo["tokeiQuotaTool"] as? String,
           let cardID = QuotaAlertPolicy.overviewCardID(forAlertTool: tool) {
            DispatchQueue.main.async { [weak self] in self?.onOpenTool?(cardID) }
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
