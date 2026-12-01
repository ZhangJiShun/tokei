import Foundation
import UserNotifications

enum RenderMode { static var offscreen = false }

@main struct QuotaNotificationCheck {
    static func main() throws {
        L10n.forcedLanguage = .zh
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
        var usage = try JSONDecoder().decode(Usage.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        let now = Int(Date().timeIntervalSince1970)
        usage.claude.q5 = 80; usage.claude.q_updated = now - 1801; usage.claude.q5_stale = false
        precondition(usage.quotasForPresentation(at: now).claude.q5_stale == true)
        usage.claude.q_updated = nil
        precondition(usage.quotasForPresentation(at: now).claude.q5_stale == true)
        usage.claude.q_updated = now
        usage.claude.q5_reset = now - 1
        precondition(usage.quotasForPresentation(at: now).claude.q5_stale == true)
        // 额度用尽、还没重置：一小时前的读数仍算有效（与 DataLoader 的两小时规则一致），超过两小时才过期
        usage.claude.q5 = 100; usage.claude.q5_reset = now + 3600; usage.claude.q5_stale = false
        usage.claude.q_updated = now - 3600
        precondition(usage.quotasForPresentation(at: now).claude.q5_stale == false)
        usage.claude.q_updated = now - 7201
        precondition(usage.quotasForPresentation(at: now).claude.q5_stale == true)
        usage.antigravity = ProviderQuotaStat()
        usage.antigravity.available = true
        usage.antigravity.stale = false
        usage.antigravity.updated = now - 60
        usage.antigravity.windows = [
            try JSONDecoder().decode(ProviderQuotaWindow.self, from: Data("""
            {"id":"antigravity-gemini-5h","title":"Gemini 5h","used_pct":11,"reset":\(now + 3600),"updated":\(now - 60),"stale":false}
            """.utf8)),
            try JSONDecoder().decode(ProviderQuotaWindow.self, from: Data("""
            {"id":"antigravity-gemini-weekly","title":"Gemini 周","used_pct":0,"reset":\(now + 86400),"updated":\(now - 3600),"stale":false}
            """.utf8))
        ]
        let presentedAgy = usage.quotasForPresentation(at: now)
        precondition(!presentedAgy.antigravity.stale, "top-level antigravity remains fresh from newest window")
        precondition(presentedAgy.antigravity.windows[0].stale != true, "fresh antigravity window stays fresh")
        precondition(presentedAgy.antigravity.windows[1].stale == true, "antigravity window past antigravityStaleTTL marks stale")
        let agySamples = presentedAgy.alertSamples.filter { $0.tool == "antigravity" }
        precondition(agySamples.first(where: { $0.window == "gemini-5h" })?.stale == false)
        precondition(agySamples.first(where: { $0.window == "gemini-week" })?.stale == true)
        precondition(agySamples.first(where: { $0.window == "gemini-week" })?.updated == now - 3600)
        usage.claude.q_updated = now
        usage.quotaIdentity = ["claude": String(repeating: "a", count: 64)]
        usage.claude.q5 = 80; usage.claude.q_updated = now
        usage.claude.q5_reset = now + 7200; usage.claude.q5_stale = false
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
        usage.claude.q5 = 90; usage.claude.q_updated = now + 60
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
        usage.quotaIdentity["claude"] = String(repeating: "b", count: 64)
        usage.claude.q5 = 80; usage.claude.q_updated = now
        service.observe(usage, activeTools: ["claude"])
        usage.claude.q5 = 90; usage.claude.q_updated = now + 60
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
