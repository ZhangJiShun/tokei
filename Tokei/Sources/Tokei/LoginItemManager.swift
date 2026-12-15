import Combine
import Darwin
import Foundation
import ServiceManagement

// 开机自启（规格 docs/app-spec/login-item.md）。
// 优先用系统的「登录项」（SMAppService）；系统不认这个 App（临时签名、不在「应用程序」里等）时，
// 改为自己在 ~/Library/LaunchAgents 写一个启动项，开机时 `open` 这个 App。
// 用户的意愿另存一份（launchAtLoginRequested），登记丢了能自动补回来。

/// 一种登记开机自启的方式。状态沿用系统的四种：未登记 / 已生效 / 待用户在系统设置里批准 / 找不到 App。
protocol LoginItemServicing: AnyObject {
    var status: SMAppService.Status { get }
    /// 命令行诊断输出里的名字。
    var diagnosticName: String { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemServicing {
    var diagnosticName: String { "serviceManagement" }
}

/// 自己写 LaunchAgent 的开机自启。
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

    private let launchctl: CommandRunner
    private let fileManager: FileManager

    /// 当前用户的图形会话，以及其中这一项的完整名字。
    private var session: String { "gui/\(getuid())" }
    private var job: String { session + "/" + Self.label }

    init(applicationURL: URL = Bundle.main.bundleURL,
         plistURL: URL? = nil,
         fileManager: FileManager = .default,
         commandRunner: @escaping CommandRunner = LaunchAgentLoginItemService.runLaunchctl) {
        self.applicationURL = applicationURL.standardizedFileURL
        self.plistURL = plistURL ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(Self.label).plist")
        self.fileManager = fileManager
        self.launchctl = commandRunner
    }

    /// 打开 App 的命令：启动项里只放这个。
    private var openCommand: [String] { ["/usr/bin/open", applicationURL.path] }

    var hasConfiguration: Bool { fileManager.fileExists(atPath: plistURL.path) }

    /// 启动项文件不是为当前这个 App 写的 → 未登记；是的话，系统里加载着 → 已生效，没加载 → 待批准。
    var status: SMAppService.Status {
        guard pointsAtThisApp else { return .notRegistered }
        return launchctl(["print", job]).status == 0 ? .enabled : .requiresApproval
    }

    private var pointsAtThisApp: Bool {
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                as? [String: Any] else { return false }
        return plist["Label"] as? String == Self.label && plist["ProgramArguments"] as? [String] == openCommand
    }

    func register() throws {
        guard applicationURL.pathExtension == "app", fileManager.fileExists(atPath: applicationURL.path) else {
            throw Failure.notAnApp
        }
        let job: [String: Any] = [
            "Label": Self.label,
            "ProgramArguments": openCommand,
            "RunAtLoad": true,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
        try fileManager.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try plist.write(to: plistURL, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plistURL.path)

        // 先卸掉可能残留的旧项、解除禁用，再按新文件加载
        _ = launchctl(["bootout", self.job])
        _ = launchctl(["enable", self.job])
        let loaded = launchctl(["bootstrap", session, plistURL.path])
        if loaded.status != 0 { throw Failure.launchctl(loaded.output) }
    }

    func unregister() throws {
        _ = launchctl(["bootout", job])
        if fileManager.fileExists(atPath: plistURL.path) {
            try fileManager.removeItem(at: plistURL)
        }
    }

    private static func runLaunchctl(arguments: [String]) -> CommandResult {
        runCommand(executableURL: URL(fileURLWithPath: "/bin/launchctl"), arguments: arguments)
    }

    /// 跑一个命令（最多 5 秒，标准错误并进输出）。起不来时返回 -1 和原因。
    static func runCommand(executableURL: URL, arguments: [String]) -> CommandResult {
        let run = SubprocessRunner.run(executableURL: executableURL, arguments: arguments,
                                       timeout: 5, mergeStderr: true)
        if let failure = run.launchError { return (-1, failure) }
        return (run.exitCode, run.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

enum LoginItemServiceFactory {
    /// 已经用过启动项的继续用它；否则用系统登录项，系统找不到这个 App 时退回启动项。
    static func make() -> LoginItemServicing {
        let launchAgent = LaunchAgentLoginItemService()
        if launchAgent.hasConfiguration { return launchAgent }
        let system = SMAppService.mainApp
        return system.status == .notFound ? launchAgent : system
    }
}

/// 设置页「开机自启」开关背后的状态。
@MainActor
final class LoginItemManager: ObservableObject {
    static let shared = LoginItemManager()
    /// 用户想不想开机自启（与系统里实际登记的状态分开记）。
    nonisolated static let requestedDefaultsKey = "launchAtLoginRequested"

    /// 离屏截图用：永远「未登记」，不碰系统，也不碰真实偏好设置。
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

    /// 开关显示为开（已生效或待批准都算）。
    @Published private(set) var enabled = false
    /// 已登记但还要用户去系统设置里批准。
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
    /// 只有真正生效才清掉之前的错误提示。
    func refresh() {
        let status = service.status
        requiresApproval = status == .requiresApproval
        enabled = status == .enabled || requiresApproval
        if enabled {
            wanted = true
            if status == .enabled { errorMessage = nil }
        } else if status == .notFound, wanted {
            errorMessage = Self.appMissingMessage
        }
    }

    /// 用户拨开关：先记意愿，再按当前状态登记或撤销，最后刷新（半秒后再确认一次，系统状态有延迟）。
    func setEnabled(_ shouldEnable: Bool) {
        errorMessage = nil
        wanted = shouldEnable
        let status = service.status
        do {
            if shouldEnable, status == .notRegistered {
                try service.register()
            } else if shouldEnable, status == .notFound {
                errorMessage = Self.appMissingMessage
            } else if !shouldEnable, status == .enabled || status == .requiresApproval {
                try service.unregister()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        refresh()
        refreshShortlyAfter()
    }

    /// 想要自启但登记没了（升级换了路径、被系统清掉）：重新登记。返回补登后是否生效。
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
        refreshShortlyAfter()
        return enabled
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private func refreshShortlyAfter() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.refresh()
        }
    }
}

/// 诊断与脚本用的命令行：`--login-item-status / --login-item-register / --login-item-unregister`，
/// 可加 `--login-item-output <文件>` 把结果另写一份。输出「方式:状态」，出错再加一行「error=原因」。
enum LoginItemCommandLine {
    static func runIfRequested(arguments: [String] = CommandLine.arguments) -> Bool {
        let commands = ["--login-item-status", "--login-item-register", "--login-item-unregister"]
        guard let command = commands.first(where: arguments.contains) else { return false }
        let service = LoginItemServiceFactory.make()
        let active = { service.status == .enabled || service.status == .requiresApproval }

        var failure: String?
        do {
            switch command {
            case "--login-item-register":
                UserDefaults.standard.set(true, forKey: LoginItemManager.requestedDefaultsKey)
                if !active() { try service.register() }
            case "--login-item-unregister":
                UserDefaults.standard.set(false, forKey: LoginItemManager.requestedDefaultsKey)
                if active() { try service.unregister() }
            default:
                break
            }
        } catch {
            failure = error.localizedDescription
        }

        var report = "\(service.diagnosticName):\(name(of: service.status))"
        if let failure { report += "\nerror=\(failure)" }
        print(report)
        if let index = arguments.firstIndex(of: "--login-item-output"), index + 1 < arguments.count {
            try? report.write(toFile: arguments[index + 1], atomically: true, encoding: .utf8)
        }
        return true
    }

    private static func name(of status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: return "notRegistered"
        case .enabled: return "enabled"
        case .requiresApproval: return "requiresApproval"
        case .notFound: return "notFound"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }
}
