import Combine
import Darwin
import Foundation
import ServiceManagement

// 开机自启（规格 docs/app-spec/login-item.md）。
// 首选系统的「登录项」（SMAppService）；系统不认这个 App 时（临时签名、没放进「应用程序」等），
// 改在 ~/Library/LaunchAgents 里自己写一个启动项，开机时用 `open` 打开 App。
// 用户想不想自启另存一份（launchAtLoginRequested），登记丢了可以据此补回来。

/// 一种登记开机自启的办法。状态沿用系统的四种：未登记 / 已生效 / 等用户在系统设置里批准 / 找不到 App。
protocol LoginItemServicing: AnyObject {
    var status: SMAppService.Status { get }
    /// 命令行诊断输出里用的名字。
    var diagnosticName: String { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemServicing {
    var diagnosticName: String { "serviceManagement" }
}

/// 自己写 LaunchAgent 来实现开机自启。
final class LaunchAgentLoginItemService: LoginItemServicing {
    typealias CommandResult = (status: Int32, output: String)
    typealias CommandRunner = ([String]) -> CommandResult

    static let label = "com.tokei.app.login"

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

    let diagnosticName = "launchAgent"
    let applicationURL: URL
    let plistURL: URL

    private let runLaunchctl: CommandRunner
    private let files: FileManager

    /// 当前用户的图形会话域，以及这个启动项在其中的完整名字。
    private var domain: String { "gui/\(getuid())" }
    private var target: String { "\(domain)/\(Self.label)" }

    init(applicationURL: URL = Bundle.main.bundleURL,
         plistURL: URL? = nil,
         fileManager: FileManager = .default,
         commandRunner: @escaping CommandRunner = LaunchAgentLoginItemService.defaultRunner) {
        self.applicationURL = applicationURL.standardizedFileURL
        self.plistURL = plistURL ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(Self.label).plist")
        self.files = fileManager
        self.runLaunchctl = commandRunner
    }

    /// 启动项里只放一条命令：用 open 打开这个 App。
    private var openCommand: [String] { ["/usr/bin/open", applicationURL.path] }

    var hasConfiguration: Bool { files.fileExists(atPath: plistURL.path) }

    /// 启动项文件不是为当前这个 App 写的 → 未登记；是的话，系统里已加载 → 已生效，没加载 → 等批准。
    var status: SMAppService.Status {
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
        let definition: [String: Any] = [
            "Label": Self.label,
            "ProgramArguments": openCommand,
            "RunAtLoad": true,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
        ]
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

enum LoginItemServiceFactory {
    /// 已经在用启动项的继续用；否则用系统登录项，系统找不到这个 App 时退回启动项。
    static func make() -> LoginItemServicing {
        let agent = LaunchAgentLoginItemService()
        if agent.hasConfiguration { return agent }
        let system = SMAppService.mainApp
        return system.status == .notFound ? agent : system
    }
}

/// 设置页「开机自启」开关背后的状态。
@MainActor
final class LoginItemManager: ObservableObject {
    static let shared = LoginItemManager()
    /// 用户想不想开机自启（和系统里实际登记的状态分开记）。
    nonisolated static let requestedDefaultsKey = "launchAtLoginRequested"

    /// 离屏截图用：永远「未登记」，既不碰系统，也不碰真实的偏好设置。
    private final class OfflineLoginItemService: LoginItemServicing {
        var status: SMAppService.Status { .notRegistered }
        var diagnosticName: String { "offline-shot" }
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

    /// 开关显示为开（已生效、等批准都算）。
    @Published private(set) var enabled = false
    /// 已登记，但还要用户到系统设置里批准。
    @Published private(set) var requiresApproval = false
    @Published private(set) var errorMessage: String?

    private let service: LoginItemServicing
    private let defaults: UserDefaults

    private convenience init() {
        self.init(service: LoginItemServiceFactory.make(), defaults: .standard)
    }

    init(service: LoginItemServicing, defaults: UserDefaults) {
        self.service = service
        self.defaults = defaults
        refresh()
        repairRegistrationIfNeeded()
    }

    private var wanted: Bool {
        get { defaults.bool(forKey: Self.requestedDefaultsKey) }
        set { defaults.set(newValue, forKey: Self.requestedDefaultsKey) }
    }

    /// 按系统里的实际状态刷新开关。看到已登记就记下「想要」；想要却找不到 App 时提示。
    /// 只有真正生效了才清掉之前的错误提示。
    func refresh() {
        let current = service.status
        requiresApproval = current == .requiresApproval
        enabled = current == .enabled || requiresApproval
        if enabled {
            wanted = true
            if current == .enabled { errorMessage = nil }
        } else if current == .notFound && wanted {
            errorMessage = Self.appMissingMessage
        }
    }

    /// 用户拨开关：先记下意愿，再按当前状态登记或撤销，最后刷新（半秒后再确认一次，系统状态有延迟）。
    func setEnabled(_ shouldEnable: Bool) {
        errorMessage = nil
        wanted = shouldEnable
        let current = service.status
        do {
            switch (shouldEnable, current) {
            case (true, .notRegistered):
                try service.register()
            case (true, .notFound):
                errorMessage = Self.appMissingMessage
            case (false, .enabled), (false, .requiresApproval):
                try service.unregister()
            default:
                break
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        refresh()
        confirmShortlyAfter()
    }

    /// 用户想要自启、登记却没了（升级换了路径、被系统清掉）：重新登记。返回补登后是否生效。
    @discardableResult
    func repairRegistrationIfNeeded() -> Bool {
        guard wanted, service.status == .notRegistered else {
            refresh()
            return false
        }
        do {
            try service.register()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        refresh()
        confirmShortlyAfter()
        return enabled
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private func confirmShortlyAfter() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.refresh()
        }
    }
}

/// 诊断和脚本用的命令行：`--login-item-status / --login-item-register / --login-item-unregister`，
/// 可加 `--login-item-output <文件>` 把结果另存一份。输出「方式:状态」，出错时再加一行「error=原因」。
enum LoginItemCommandLine {
    private enum Action: String, CaseIterable {
        case status = "--login-item-status"
        case register = "--login-item-register"
        case unregister = "--login-item-unregister"
    }

    static func runIfRequested(arguments: [String] = CommandLine.arguments) -> Bool {
        guard let action = Action.allCases.first(where: { arguments.contains($0.rawValue) }) else { return false }
        let service = LoginItemServiceFactory.make()
        let isActive = { service.status == .enabled || service.status == .requiresApproval }

        var failure: String?
        do {
            switch action {
            case .register:
                UserDefaults.standard.set(true, forKey: LoginItemManager.requestedDefaultsKey)
                if !isActive() { try service.register() }
            case .unregister:
                UserDefaults.standard.set(false, forKey: LoginItemManager.requestedDefaultsKey)
                if isActive() { try service.unregister() }
            case .status:
                break
            }
        } catch {
            failure = error.localizedDescription
        }

        var report = "\(service.diagnosticName):\(statusName(service.status))"
        if let failure { report += "\nerror=\(failure)" }
        print(report)
        if let flag = arguments.firstIndex(of: "--login-item-output"), flag + 1 < arguments.count {
            try? report.write(toFile: arguments[flag + 1], atomically: true, encoding: .utf8)
        }
        return true
    }

    private static func statusName(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: return "notRegistered"
        case .enabled: return "enabled"
        case .requiresApproval: return "requiresApproval"
        case .notFound: return "notFound"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }
}
