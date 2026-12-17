import Foundation
import ServiceManagement

private func expect(_ ok: @autoclosure () -> Bool, _ why: String, line: UInt = #line) {
    guard ok() else {
        FileHandle.standardError.write(Data("LoginItemManagerCheck 第 \(line) 行失败：\(why)\n".utf8))
        exit(1)
    }
}

/// 只记次数、不碰系统登录项的替身。
private final class StubLoginService: LoginItemBackend {
    let methodName = "stub"
    var status: ServiceManagement.SMAppService.Status
    private(set) var registrations = 0
    private(set) var removals = 0

    init(_ initial: SMAppService.Status) { status = initial }

    func register() throws -> Void {
        self.registrations += 1
        self.status = .enabled
    }

    func unregister() throws -> Void {
        self.removals += 1
        self.status = .notRegistered
    }
}

@main struct LoginItemManagerCheck {
    @MainActor static func main() throws -> Void {
        Lingo.forcedLanguage = .zh   // 断言写的是中文，不能随测试机的系统语言变
        try checkManagerIntent()
        try checkLaunchAgent()
        print("login item manager checks passed")
    }

    /// 开关意图要落盘，而且上次想开着、系统里却没注册时，启动要自动补注册。
    @MainActor
    private static func checkManagerIntent() throws {
        // 偏好域放在临时目录里的绝对路径：写进 ~/Library/Preferences 的话，
        // 清理后系统仍会留下空 plist，每跑一次多一个。
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tokei-defaults-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = folder.appendingPathComponent("defaults").path
        guard let defaults = UserDefaults(suiteName: suite) else {
            expect(false, "建不出隔离的偏好域")
            return
        }
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let key = LoginItemManager.wantedDefaultsKey

        let service = StubLoginService(.notRegistered)
        let toggle = LoginItemManager(service: service, defaults: defaults)
        toggle.setEnabled(true)
        expect(service.registrations == 1, "打开开关只注册一次")
        expect(toggle.enabled, "注册后应显示为已开启")
        expect(defaults.bool(forKey: key), "开启的意图要保存")

        toggle.setEnabled(false)
        expect(service.removals == 1, "关闭开关只注销一次")
        expect(!toggle.enabled, "注销后应显示为已关闭")
        expect(!defaults.bool(forKey: key), "关闭的意图要保存")

        defaults.set(true, forKey: key)
        let lost = StubLoginService(.notRegistered)
        let healed = LoginItemManager(service: lost, defaults: defaults)
        expect(lost.registrations == 1, "保存的意图是开着，系统里却没有，应补注册")
        expect(healed.enabled, "补注册之后应显示为已开启")
    }

    /// 备用方案：自己写一份启动代理（LaunchAgent）plist，并通过命令行加载。
    private static func checkLaunchAgent() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
        let app = tmp.appendingPathComponent("Tokei-\(UUID().uuidString).app")
        let agentsDir = tmp.appendingPathComponent("LaunchAgents-\(UUID().uuidString)")
        let plist = agentsDir.appendingPathComponent("\(LaunchAgentBackend.label).plist")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        func tidy() {
            try? FileManager.default.removeItem(at: app)
            try? FileManager.default.removeItem(at: agentsDir)
        }
        defer { tidy() }

        var isLoaded = false
        let agent = LaunchAgentBackend(plistURL: plist, applicationURL: app, commandRunner: { args in
            switch args.first {
            case "print": return (isLoaded ? 0 : 1, "")
            case "bootstrap": isLoaded = true; return (0, "")
            case "bootout": isLoaded = false; return (0, "")
            default: return (0, "")
            }
        })

        expect(agent.status == .notRegistered, "plist 还不存在时应是未注册")
        try agent.register()
        expect(agent.status == .enabled, "已加载的启动代理应是已开启")

        let parsed = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), options: [], format: nil)
        let program = (parsed as? [String: Any])?["ProgramArguments"] as? [String]
        expect(program == ["/usr/bin/open", app.path], "启动代理要用 open 打开这份 App 的确切路径")

        try agent.unregister()
        expect(!FileManager.default.fileExists(atPath: plist.path), "注销后 plist 要删掉")
    }
}
