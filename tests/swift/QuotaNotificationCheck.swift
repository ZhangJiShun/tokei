import Foundation
import UserNotifications

enum RenderMode { static var offscreen = false }

@main struct QuotaNotificationCheck {
    static func main() throws {
        Lingo.forcedLanguage = .zh
        // 偏好设置域用临时目录里的绝对路径：写在这里而不是 ~/Library/Preferences，
        // 那边即使 removePersistentDomain 也会被系统留下一个空 .plist（每跑一次测试多一个）。
        let suiteDir = FileManager.default.temporaryDirectory.appendingPathComponent("tokei-defaults-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: suiteDir, withIntermediateDirectories: true)
        let suite = suiteDir.appendingPathComponent("defaults").path
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: suiteDir) }
        var authorizations = 0, permissionReads = 0, submissions = 0, clears = 0
        var accept = true, failDelivery = true
        var delayPermission = false, delayAuthorization = false
        var pendingPermissions: [(UNAuthorizationStatus) -> Void] = []
        var pendingAuthorization: ((Bool) -> Void)?
        var captured: UNNotificationRequest?
        let client = QuotaNotificationClient(authorize: { completion in
            authorizations += 1
            if delayAuthorization { pendingAuthorization = completion } else { completion(accept) }
        }, permission: { completion in
            permissionReads += 1
            if delayPermission { pendingPermissions.append(completion) } else { completion(.authorized) }
        }, submit: { request, completion in
            submissions += 1; captured = request
            completion(failDelivery ? LedgerBackupError.unavailable : nil)
        }, clear: { clears += 1 }, attach: { _ in })
        let service = QuotaAlertCoordinator(defaults: defaults, client: client)
        var usage = try JSONDecoder().decode(UsageSnapshot.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        let now = Int(Date().timeIntervalSince1970)
        usage.claudeStat.fiveHourPct = 80; usage.claudeStat.quotaUpdatedAt = now - 1801; usage.claudeStat.fiveHourStale = false
        precondition(usage.quotasForPresentation(at: now).claudeStat.fiveHourStale == true)
        usage.claudeStat.quotaUpdatedAt = nil
        precondition(usage.quotasForPresentation(at: now).claudeStat.fiveHourStale == true)
        usage.claudeStat.quotaUpdatedAt = now
        usage.claudeStat.fiveHourResetAt = now - 1
        precondition(usage.quotasForPresentation(at: now).claudeStat.fiveHourStale == true)
        // 额度用尽、还没重置：一小时前的读数仍算有效（与 DataLoader 的两小时规则一致），超过两小时才过期
        usage.claudeStat.fiveHourPct = 100; usage.claudeStat.fiveHourResetAt = now + 3600; usage.claudeStat.fiveHourStale = false
        usage.claudeStat.quotaUpdatedAt = now - 3600
        precondition(usage.quotasForPresentation(at: now).claudeStat.fiveHourStale == false)
        usage.claudeStat.quotaUpdatedAt = now - 7201
        precondition(usage.quotasForPresentation(at: now).claudeStat.fiveHourStale == true)
        usage.antigravityStat = ProviderQuotaReport()
        usage.antigravityStat.isAvailable = true
        usage.antigravityStat.staleFlag = false
        usage.antigravityStat.updatedEpoch = now - 60
        usage.antigravityStat.quotaWindows = [
            try JSONDecoder().decode(ProviderQuotaSlot.self, from: Data("""
            {"id":"antigravity-gemini-5h","title":"Gemini 5h","used_pct":11,"reset":\(now + 3600),"updated":\(now - 60),"stale":false}
            """.utf8)),
            try JSONDecoder().decode(ProviderQuotaSlot.self, from: Data("""
            {"id":"antigravity-gemini-weekly","title":"Gemini 周","used_pct":0,"reset":\(now + 86400),"updated":\(now - 3600),"stale":false}
            """.utf8))
        ]
        let presentedAgy = usage.quotasForPresentation(at: now)
        precondition(!presentedAgy.antigravityStat.staleFlag, "top-level antigravity remains fresh from newest window")
        precondition(presentedAgy.antigravityStat.quotaWindows[0].staleFlag != true, "fresh antigravity window stays fresh")
        precondition(presentedAgy.antigravityStat.quotaWindows[1].staleFlag == true, "antigravity window past antigravityStaleTTL marks stale")
        let agySamples = presentedAgy.alertSamples.filter { $0.tool == "antigravity" }
        precondition(agySamples.first(where: { $0.window == "gemini-5h" })?.stale == false)
        precondition(agySamples.first(where: { $0.window == "gemini-week" })?.stale == true)
        precondition(agySamples.first(where: { $0.window == "gemini-week" })?.updated == now - 3600)
        usage.claudeStat.quotaUpdatedAt = now
        usage.accountFingerprints = ["claude": String(repeating: "a", count: 64)]
        usage.claudeStat.fiveHourPct = 80; usage.claudeStat.quotaUpdatedAt = now
        usage.claudeStat.fiveHourResetAt = now + 7200; usage.claudeStat.fiveHourStale = false
        service.observe(usage, activeTools: ["claude"])
        precondition(authorizations == 0 && permissionReads == 0 && submissions == 0)
        defaults.set(false, forKey: "quotaAlertQuiet")
        defaults.set(false, forKey: "quotaAlertPredict")
        func drain() {
            var done = false
            DispatchQueue.main.async { done = true }
            let deadline = Date().addingTimeInterval(1)
            while !done && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        service.setEnabled(true); drain()
        precondition(authorizations == 1 && service.settings.enabled && !service.permissionStatus.isEmpty)
        service.observe(usage, activeTools: ["claude"])
        usage.claudeStat.fiveHourPct = 90; usage.claudeStat.quotaUpdatedAt = now + 60
        service.observe(usage, activeTools: ["claude"], now: Date(timeIntervalSince1970: Double(now + 60))); drain()
        precondition(submissions == 1 && defaults.stringArray(forKey: "quotaAlertSent") == nil)
        precondition(captured?.content.userInfo["tokeiQuotaTool"] as? String == "claude")
        precondition(!(captured?.content.body.contains(String(repeating: "a", count: 64)) ?? true))
        failDelivery = false
        service.observe(usage, activeTools: ["claude"], now: Date(timeIntervalSince1970: Double(now + 60))); drain()
        precondition(submissions == 2 && defaults.stringArray(forKey: "quotaAlertSent")?.count == 1)
        service.observe(usage, activeTools: ["claude"], now: Date(timeIntervalSince1970: Double(now + 60))); drain()
        precondition(submissions == 2)
        service.setEnabled(false); drain()
        precondition(clears == 1 && !service.settings.enabled)
        service.observe(usage, activeTools: ["claude"]); drain()
        precondition(submissions == 2)
        accept = false
        service.setEnabled(true); drain()
        precondition(!service.settings.enabled && authorizations == 2)
        RenderMode.offscreen = true
        service.setEnabled(true); service.observe(usage, activeTools: ["claude"]); drain()
        precondition(authorizations == 2 && !service.settings.enabled)
        RenderMode.offscreen = false
        accept = true; delayPermission = true
        service.setEnabled(true); drain()
        usage.accountFingerprints["claude"] = String(repeating: "b", count: 64)
        usage.claudeStat.fiveHourPct = 80; usage.claudeStat.quotaUpdatedAt = now
        service.observe(usage, activeTools: ["claude"])
        usage.claudeStat.fiveHourPct = 90; usage.claudeStat.quotaUpdatedAt = now + 60
        service.observe(usage, activeTools: ["claude"], now: Date(timeIntervalSince1970: Double(now + 60)))
        precondition(pendingPermissions.count == 1)
        defaults.set(10, forKey: "quotaAlertThreshold")
        pendingPermissions.removeFirst()(.authorized); drain()
        precondition(submissions == 2, "queued 15% notification must not send after changing the threshold")
        delayAuthorization = true
        service.setEnabled(true)
        service.resetBaselines() // Window selection while the permission prompt is open.
        pendingAuthorization?(false); drain()
        precondition(!service.settings.enabled, "settings changes must not invalidate a denied permission result")
        service.setEnabled(true)
        service.setEnabled(false)
        pendingAuthorization?(true); drain()
        precondition(!service.settings.enabled, "late permission grant must not re-enable notifications")
        print("quota notification mock checks passed")
    }
}
