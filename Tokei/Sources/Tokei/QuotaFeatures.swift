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
    var toolName: String { ["claude": "Claude", "codex": "Codex", "kimicode": "Kimi", "grok": "Grok"][tool] ?? tool }
    var windowName: String {
        switch window {
        case "week": return L("周窗口")
        case "subscription": return L("订阅窗口")
        case "quota": return L("额度窗口")
        default: return window
        }
    }
}

extension Usage {
    /// Refreshing local logs does not make an old account quota current.
    /// Feed the same freshness rule to the existing stale display and history.
    func quotasForPresentation(at now: Int = Int(Date().timeIntervalSince1970)) -> Usage {
        var value = self
        func expired(_ used: Double?, _ updated: Int?, _ reset: Int?, _ stale: Bool?,
                     maxAge: Int = 1800) -> Bool? {
            guard let used else { return stale }
            guard used.isFinite, (0...100).contains(used),
                  case .current = PresentationFreshness.resolve(updated: updated, stale: stale == true, hasValue: true,
                                                                reset: reset, now: now, maxAge: maxAge) else { return true }
            return false
        }
        func providerStale(_ updated: Int?, _ stale: Bool, maxAge: Int = 1800) -> Bool {
            if stale { return true }
            guard let updated, updated > 0 else { return false }
            let age = now - updated
            return age > maxAge || age < -300
        }
        // 与 DataLoader.normalizeClaudeQuota 同一条规则：5h 或周额度用尽、还没重置时，
        // 额度桥改成每小时查一次，过期线放宽到两小时，否则用尽期间菜单栏和表盘一直显示过期。
        let claudeExhausted = [(claude.q5, claude.q5_reset), (claude.q7, claude.q7_reset)].contains { used, reset in
            (used ?? 0) >= 100 && (reset ?? 0) > now
        }
        let claudeMaxAge = claudeExhausted ? 2 * 60 * 60 : 1800
        value.claude.q5_stale = expired(claude.q5, claude.q_updated, claude.q5_reset, claude.q5_stale, maxAge: claudeMaxAge)
        value.claude.q7_stale = expired(claude.q7, claude.q_updated, claude.q7_reset, claude.q7_stale, maxAge: claudeMaxAge)
        value.claude.qf_stale = expired(claude.qf, claude.q_updated, claude.qf_reset, claude.qf_stale, maxAge: claudeMaxAge)
        if var accounts = value.claude.accounts {
            for idx in accounts.indices {
                let acct = accounts[idx]
                let acctExhausted = [(acct.q5, acct.q5_reset), (acct.q7, acct.q7_reset)].contains { used, reset in
                    (used ?? 0) >= 100 && (reset ?? 0) > now
                }
                let acctMaxAge = acctExhausted ? 2 * 60 * 60 : 1800
                accounts[idx].q5_stale = expired(acct.q5, acct.q_updated, acct.q5_reset, acct.q5_stale, maxAge: acctMaxAge)
                accounts[idx].q7_stale = expired(acct.q7, acct.q_updated, acct.q7_reset, acct.q7_stale, maxAge: acctMaxAge)
                accounts[idx].qf_stale = expired(acct.qf, acct.q_updated, acct.qf_reset, acct.qf_stale, maxAge: acctMaxAge)
            }
            value.claude.accounts = accounts
        }
        let codexExhausted = [(codex.p5, codex.r5), (codex.pw, codex.rw)].contains { used, reset in
            (used ?? 0) >= 100 && (reset ?? 0) > now
        }
        let codexMaxAge = codexExhausted ? 3600 : 1800
        value.codex.p5_stale = expired(codex.p5, codex.q_updated, codex.r5, codex.p5_stale, maxAge: codexMaxAge)
        value.codex.pw_stale = expired(codex.pw, codex.q_updated, codex.rw, codex.pw_stale, maxAge: codexMaxAge)
        if var reserve = value.codex.reserveQuota {
            let reserveResetPassed = reserve.resetsAt.map { $0 <= now } ?? false
            reserve.stale = providerStale(reserve.updated, reserve.stale == true || reserveResetPassed)
            value.codex.reserveQuota = reserve
        }
        let kimiExhausted = [(kimicode.p5, kimicode.r5), (kimicode.pw, kimicode.rw)].contains { used, reset in
            (used ?? 0) >= 100 && (reset ?? 0) > now
        }
        let kimiMaxAge = kimiExhausted ? 3600 : 1800
        value.kimicode.p5_stale = expired(kimicode.p5, kimicode.q_updated, kimicode.r5, kimicode.p5_stale, maxAge: kimiMaxAge)
        value.kimicode.pw_stale = expired(kimicode.pw, kimicode.q_updated, kimicode.rw, kimicode.pw_stale, maxAge: kimiMaxAge)
        let grokExhausted = (grok.pct ?? 0) >= 100 && (grok.reset ?? 0) > now
        value.grok.stale = expired(grok.pct, grok.q_updated, grok.reset, grok.stale, maxAge: grokExhausted ? 3600 : 1800)
        if value.antigravity.available, !value.antigravity.stale {
            if let updated = value.antigravity.updated {
                if now - updated > 2400 {
                    value.antigravity.stale = true
                }
            } else {
                value.antigravity.stale = true
            }
        }
        if value.cursor.available { value.cursor.stale = providerStale(value.cursor.updated, value.cursor.stale) }
        if value.zed.available { value.zed.stale = providerStale(value.zed.updated, value.zed.stale) }
        if value.sub2api.available { value.sub2api.stale = providerStale(value.sub2api.updated, value.sub2api.stale) }
        if value.zai.available { value.zai.stale = providerStale(value.zai.updated, value.zai.stale) }
        if value.devin.quota.available { value.devin.quota.stale = providerStale(value.devin.quota.updated, value.devin.quota.stale) }
        if value.minimax.quota.available { value.minimax.quota.stale = providerStale(value.minimax.quota.updated, value.minimax.quota.stale) }
        if value.grokBot.quota.available { value.grokBot.quota.stale = providerStale(value.grokBot.quota.updated, value.grokBot.quota.stale) }
        if value.qwenwork.available { value.qwenwork.stale = providerStale(value.qwenwork.updated, value.qwenwork.stale) }
        if var doubao = value.doubaoWork.quota, doubao.status == "connected",
           !doubao.isFresh(now: Date(timeIntervalSince1970: TimeInterval(now))) {
            doubao.status = "unavailable"
            value.doubaoWork.quota = doubao
        }
        return value
    }

    var alertSamples: [QuotaAlertSample] {
        func sample(_ tool: String, _ window: String, _ used: Double?, _ updated: Int?, _ reset: Int?, _ stale: Bool?) -> QuotaAlertSample {
            .init(tool: tool, window: window, identity: quotaIdentity[tool], used: used,
                  updated: updated, reset: reset, stale: stale == true)
        }
        let agy5h = antigravity.windows.first(where: { $0.id == "antigravity-gemini-5h" })
        let agyWeek = antigravity.windows.first(where: { $0.id == "antigravity-gemini-weekly" })
        return [
            sample("claude", "5h", claude.q5, claude.q_updated, claude.q5_reset, claude.q5_stale),
            sample("claude", "week", claude.q7, claude.q_updated, claude.q7_reset, claude.q7_stale),
            sample("claude", "fable", claude.qf, claude.q_updated, claude.qf_reset, claude.qf_stale),
            sample("codex", "5h", codex.p5, codex.q_updated, codex.r5, codex.p5_stale),
            sample("codex", "week", codex.pw, codex.q_updated, codex.rw, codex.pw_stale),
            sample("kimicode", "5h", kimicode.p5, kimicode.q_updated, kimicode.r5, kimicode.p5_stale),
            sample("kimicode", "subscription", kimicode.pw, kimicode.q_updated, kimicode.rw, kimicode.pw_stale),
            sample("grok", "quota", grok.pct, grok.q_updated, grok.reset, grok.stale),
            sample("antigravity", "gemini-5h", agy5h?.usage_known == true ? agy5h?.used_pct : nil,
                   antigravity.updated, agy5h?.reset, antigravity.stale),
            sample("antigravity", "gemini-week", agyWeek?.usage_known == true ? agyWeek?.used_pct : nil,
                   antigravity.updated, agyWeek?.reset, antigravity.stale),
        ]
    }
}

final class QuotaAlertCoordinator: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let enabledKey = "quotaAlertsEnabled"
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

    var settings: QuotaAlertSettings {
        var value = QuotaAlertSettings()
        value.enabled = defaults.bool(forKey: Self.enabledKey)
        if let selected = defaults.stringArray(forKey: Self.windowsKey) { value.windows = Set(selected) }
        if defaults.object(forKey: "quotaAlertThreshold") != nil { value.threshold = defaults.double(forKey: "quotaAlertThreshold") }
        value.threshold = min(50, max(1, value.threshold))
        value.predict = defaults.object(forKey: "quotaAlertPredict") == nil || defaults.bool(forKey: "quotaAlertPredict")
        value.quiet = defaults.object(forKey: "quotaAlertQuiet") == nil || defaults.bool(forKey: "quotaAlertQuiet")
        if defaults.object(forKey: "quotaAlertQuietStart") != nil { value.quietStart = defaults.integer(forKey: "quotaAlertQuietStart") }
        if defaults.object(forKey: "quotaAlertQuietEnd") != nil { value.quietEnd = defaults.integer(forKey: "quotaAlertQuietEnd") }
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

    func observe(_ usage: Usage, activeTools: Set<String>, now: Date = Date()) {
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
        if let tool = response.notification.request.content.userInfo["tokeiQuotaTool"] as? String,
           ["claude", "codex", "kimicode", "grok"].contains(tool) {
            DispatchQueue.main.async { [weak self] in self?.onOpenTool?(tool) }
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
