import Combine
import Darwin
import Foundation
import ServiceManagement

// 开机自启（规格 docs/app-spec/login-item.md）。
// 首选系统的「登录项」（SMAppService）；系统不认这个 App 时（临时签名、没放进「应用程序」等），
// 改在 ~/Library/LaunchAgents 里自己写一个启动项，开机时用 `open` 打开 App。
// 用户想不想自启另存一份（launchAtLoginRequested），登记丢了可以据此补回来。

/// 一种登记开机自启的办法。状态沿用系统的四种：未登记 / 已生效 / 等用户在系统设置里批准 / 找不到 App。
protocol LoginItemBackend: AnyObject {
    /// 命令行诊断输出里用的名字。
    var methodName: String { get }
    var status: SMAppService.Status { get }
    func register() throws -> Void
    func unregister() throws -> Void
}

extension SMAppService: LoginItemBackend {
    var methodName: String { "serviceManagement" }
}

/// 自己写 LaunchAgent 来实现开机自启。
final class LaunchAgentBackend: LoginItemBackend {
    /// 启动项在系统里的名字（plist 的 Label，也是 launchctl 认的名字）。
    static let label = "com.tokei.app.login"

    typealias ExitCode = Int32
    typealias CommandResult = (status: ExitCode, output: String)
    typealias CommandRunner = (_ arguments: [String]) -> CommandResult

    private enum Failure: LocalizedError {
        case notAnApp
        case launchctl(String)

        var errorDescription: String? {
            switch self {
            case .notAnApp:
                return L("找不到 Tokei.app，请将应用移到「应用程序」后重试")
            case .launchctl(let detail):
                return detail.isEmpty ? L("系统未能加载登录项") : L("系统未能加载登录项：%@", detail)
            }
        }
    }

    internal let plistURL: URL
    let applicationURL: URL
    let methodName = "launchAgent"

    private let runLaunchctl: CommandRunner
    private let files: FileManager

    /// 当前用户的图形会话域，以及这个启动项在其中的完整名字。
    private var domain: String { "gui/\(getuid())" }
    private var target: String { "\(domain)/\(Self.label)" }

    init(plistURL: URL? = nil,
         applicationURL: URL = Bundle.main.bundleURL,
         fileManager: FileManager = FileManager.default,
         commandRunner: @escaping CommandRunner = LaunchAgentBackend.defaultRunner) {
        let agentsFolder = fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        self.plistURL = plistURL ?? agentsFolder.appendingPathComponent(Self.label + ".plist")
        self.applicationURL = Self.normalized(applicationURL)
        self.files = fileManager
        self.runLaunchctl = commandRunner
    }

    private static func normalized(_ location: URL) -> URL { location.standardizedFileURL }

    /// 启动项里只放一条命令：用 open 打开这个 App。
    private var openCommand: [String] { ["/usr/bin/open", applicationURL.path] }

    var hasConfiguration: Bool { files.fileExists(atPath: plistURL.path) }

    /// 启动项文件不是为当前这个 App 写的 → 未登记；是的话，系统里已加载 → 已生效，没加载 → 等批准。
    var status: ServiceManagement.SMAppService.Status {
        guard writtenForThisApp else { return .notRegistered }
        return runLaunchctl(["print", target]).status == 0 ? .enabled : .requiresApproval
    }

    private var writtenForThisApp: Bool {
        guard let bytes = try? Data(contentsOf: plistURL),
              let parsed = try? PropertyListSerialization.propertyList(from: bytes, options: [], format: nil),
              let dict = parsed as? [String: Any] else { return false }
        return dict["Label"] as? String == Self.label && dict["ProgramArguments"] as? [String] == openCommand
    }

    func register() throws {
        guard applicationURL.pathExtension == "app", files.fileExists(atPath: applicationURL.path) else {
            throw Failure.notAnApp
        }
        var definition: [String: Any] = ["Label": Self.label, "ProgramArguments": openCommand]
        definition["RunAtLoad"] = true
        definition["ProcessType"] = "Interactive"
        definition["LimitLoadToSessionType"] = "Aqua"
        let bytes = try PropertyListSerialization.data(fromPropertyList: definition, format: .xml, options: 0)
        try files.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: plistURL, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plistURL.path)

        // 先卸掉可能残留的旧项、解除被禁用的状态，再按新文件加载
        _ = runLaunchctl(["bootout", target])
        _ = runLaunchctl(["enable", target])
        let loaded = runLaunchctl(["bootstrap", domain, plistURL.path])
        if loaded.status != 0 { throw Failure.launchctl(loaded.output) }
    }

    func unregister() throws {
        _ = runLaunchctl(["bootout", target])
        if files.fileExists(atPath: plistURL.path) {
            try files.removeItem(at: plistURL)
        }
    }

    private static func defaultRunner(_ arguments: [String]) -> CommandResult {
        runCommand(executableURL: URL(fileURLWithPath: "/bin/launchctl"), arguments: arguments)
    }

    /// 跑一个命令（最多等 5 秒，错误输出并进结果）。启动不了就返回 -1 和原因。
    static func runCommand(executableURL: URL, arguments: [String]) -> CommandResult {
        let run = SubprocessRunner.run(executableURL: executableURL, arguments: arguments,
                                       timeout: 5, mergeStderr: true)
        if let launchError = run.launchError { return (-1, launchError) }
        return (run.exitCode, run.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

enum LoginItemBackends {
    /// 已经在用启动项的继续用；否则用系统登录项，系统找不到这个 App 时退回启动项。
    static func make() -> LoginItemBackend {
        let agent = LaunchAgentBackend()
        guard !agent.hasConfiguration else { return agent }
        let system = SMAppService.mainApp
        if system.status == .notFound { return agent }
        return system
    }
}

/// 设置页「开机自启」开关背后的状态。
@MainActor final class LoginItemManager: ObservableObject {
    /// 用户想不想开机自启（和系统里实际登记的状态分开记）。
    nonisolated static let wantedDefaultsKey = "launchAtLoginRequested"
    static let shared = LoginItemManager()

    /// 离屏截图用：永远「未登记」，既不碰系统，也不碰真实的偏好设置。
    private final class OfflineLoginItemService: LoginItemBackend {
        var methodName: String { "offline-shot" }
        var status: SMAppService.Status { .notRegistered }
        func register() throws {}
        func unregister() throws {}
    }

    static let offlineStub = LoginItemManager(
        service: OfflineLoginItemService(),
        defaults: UserDefaults(suiteName: "com.tokei.offline-shot.\(UUID().uuidString)")!
    )

    private static var appMissingMessage: String {
        L("找不到可注册的 Tokei.app，请将应用移到「应用程序」后重试")
    }

    @Published private(set) var errorMessage: String?
    /// 已登记，但还要用户到系统设置里批准。
    @Published private(set) var requiresApproval: Bool = false
    /// 开关显示为开（已生效、等批准都算）。
    @Published private(set) var enabled = false

    private let prefs: UserDefaults
    private let service: LoginItemBackend

    private convenience init() {
        self.init(service: LoginItemBackends.make(), defaults: .standard)
    }

    init(service: LoginItemBackend, defaults: UserDefaults) {
        self.prefs = defaults
        self.service = service
        self.refresh()
        reregisterIfLost()
    }

    private var wanted: Bool {
        get { prefs.bool(forKey: Self.wantedDefaultsKey) }
        set { prefs.set(newValue, forKey: Self.wantedDefaultsKey) }
    }

    /// 按系统里的实际状态刷新开关。看到已登记就记下「想要」；想要却找不到 App 时提示。
    /// 只有真正生效了才清掉之前的错误提示。
    func refresh() -> Void {
        let reported = service.status
        requiresApproval = reported == .requiresApproval
        enabled = requiresApproval || reported == .enabled
        if !enabled {
            if reported == .notFound, wanted { errorMessage = Self.appMissingMessage }
            return
        }
        wanted = true
        if reported == .enabled { errorMessage = nil }
    }

    /// 用户拨开关：先记下意愿，再按当前状态登记或撤销，最后刷新（半秒后再确认一次，系统状态有延迟）。
    func setEnabled(_ turnOn: Bool) {
        self.errorMessage = nil
        wanted = turnOn
        let before = service.status
        func attempt() throws {
            switch (turnOn, before) {
            case (true, .notRegistered):
                try service.register()
            case (true, .notFound):
                errorMessage = Self.appMissingMessage
            case (false, .enabled), (false, .requiresApproval):
                try self.service.unregister()
            default:
                break
            }
        }
        do { try attempt() } catch let failure {
            errorMessage = failure.localizedDescription
        }
        self.refresh()
        confirmShortlyAfter()
    }

    /// 用户想要自启、登记却没了（升级换了路径、被系统清掉）：重新登记。返回补登后是否生效。
    @discardableResult func reregisterIfLost() -> Bool {
        let lost = wanted && service.status == .notRegistered
        if !lost {
            self.refresh()
            return false
        }
        do { try service.register(); self.errorMessage = nil } catch let failure {
            self.errorMessage = failure.localizedDescription
        }
        self.refresh()
        confirmShortlyAfter()
        return self.enabled
    }

    func showSystemSettings() {
        ServiceManagement.SMAppService.openSystemSettingsLoginItems()
    }

    private func confirmShortlyAfter() {
        let recheckAt = DispatchTime.now() + 0.5
        DispatchQueue.main.asyncAfter(deadline: recheckAt) { [weak self] in
            guard let owner = self else { return }
            owner.refresh()
        }
    }
}

/// 诊断和脚本用的命令行：`--login-item-status / --login-item-register / --login-item-unregister`，
/// 可加 `--login-item-output <文件>` 把结果另存一份。输出「方式:状态」，出错时再加一行「error=原因」。
internal enum LoginItemCommandLine {
    private enum Action: String, CaseIterable {
        case status = "--login-item-status"
        case register = "--login-item-register"
        case unregister = "--login-item-unregister"
    }

    static func runIfRequested(arguments: [String] = Swift.CommandLine.arguments) -> Bool {
        guard let action = Action.allCases.first(where: { arguments.contains($0.rawValue) }) else { return false }
        let backend = LoginItemBackends.make()
        func alreadyOn() -> Bool { [.enabled, .requiresApproval].contains(backend.status) }

        func perform() throws {
            switch action {
            case .register:
                UserDefaults.standard.set(true, forKey: LoginItemManager.wantedDefaultsKey)
                if !alreadyOn() { try backend.register() }
            case .unregister:
                UserDefaults.standard.set(false, forKey: LoginItemManager.wantedDefaultsKey)
                if alreadyOn() { try backend.unregister() }
            case .status:
                break
            }
        }

        var problem: String?
        if case .failure(let failure) = Result(catching: perform) {
            problem = failure.localizedDescription
        }

        var lines = ["\(backend.methodName):\(statusName(backend.status))"]
        if let problem { lines.append("error=\(problem)") }
        let report = lines.joined(separator: "\n")
        print(report)
        if let flag = arguments.firstIndex(of: "--login-item-output"), arguments.indices.contains(flag + 1) {
            try? report.write(toFile: arguments[flag + 1], atomically: true, encoding: .utf8)
        }
        return true
    }

    private static func statusName(_ status: SMAppService.Status) -> String {
        let names: [SMAppService.Status: String] = [
            .notFound: "notFound",
            .requiresApproval: "requiresApproval",
            .enabled: "enabled",
            .notRegistered: "notRegistered",
        ]
        return names[status] ?? "unknown(\(status.rawValue))"
    }
}
