import Foundation
import TokeiUpdateSecurity

/// Codex CLI 适配器：实现通用 `WakeProvider` 协议。
/// - 额度由采集器被动推送（`supportsBackgroundQuota = false`），经 `CodexSnapshotTrust` 融合进通用状态机；
/// - 唤醒使用 `--ephemeral` + `--ignore-user-config` + `-s read-only`，不写会话日志、不进用量统计；
/// - 登录健康度同时检查 `auth.json`、采集器 401/403 标记与 `codex login status`。
final class CodexWakeProvider: WakeProvider {
    let toolId = "codex"
    let displayName = "Codex"
    let supportsBackgroundQuota = false
    let missingBinaryMessage = L("没有找到 codex 命令行程序，请先安装 Codex CLI。")

    static let wakeArguments = [
        "exec", "--ephemeral", "--ignore-user-config", "--skip-git-repo-check",
        "-s", "read-only", "--json", "Reply with the single word: ok",
    ]
    static let loginStatusArguments = ["login", "status"]
    static let blockedEnvironment: Set<String> = ["OPENAI_API_KEY", "OPENAI_BASE_URL", "CODEX_API_KEY"]

    private let root: URL
    private let workDirectory: URL
    private let activityProbe = WakeActivityProbe(tool: .codex)
    private let quotaLock = NSLock()
    private var latestQuota: WakeExternalQuota?

    init(root: URL = TokeiPaths.autoWakeRoot()) {
        self.root = root
        self.workDirectory = root.appendingPathComponent("autowake-cwd", isDirectory: true)
    }

    static var codexHome: String {
        if let home = ProcessInfo.processInfo.environment["CODEX_HOME"], !home.isEmpty {
            return (home as NSString).expandingTildeInPath
        }
        return TokeiPaths.homeDirectory().appendingPathComponent(".codex").path
    }

    // MARK: - WakeProvider

    func locateBinary() -> String? {
        WakeProcessRunner.locateCodex()
    }

    func discoverTargets() -> [WakeTargetDescriptor] {
        [
            WakeTargetDescriptor(
                id: .codexDefault,
                displayOrder: 1,
                configDir: Self.codexHome,
                defaultLabel: "Codex"
            ),
        ]
    }

    func hasLocalLogin(target: WakeTargetDescriptor) -> Bool {
        let dir = target.configDir ?? Self.codexHome
        return FileManager.default.fileExists(atPath: dir + "/auth.json")
    }

    func credentialFilePaths(for target: WakeTargetDescriptor) -> [String] {
        let dir = target.configDir ?? Self.codexHome
        return [dir + "/auth.json"]
    }

    func watchedAuthDirectories() -> [String] {
        let dir = Self.codexHome
        return FileManager.default.fileExists(atPath: dir) ? [dir] : []
    }

    func desktopCovers(target: WakeTargetDescriptor, state: WakeTargetState, now: Int) -> Bool {
        false
    }

    func hasRecentLocalActivity(after epoch: Int) -> Bool {
        activityProbe.hasActivity(after: epoch)
    }

    func knownWeekFullUntil(target: WakeTargetDescriptor, state: WakeTargetState, now: Int) -> Int? {
        quotaLock.lock()
        let q = latestQuota
        quotaLock.unlock()
        guard let used = q?.weekUsed, used >= 100, let reset = q?.weekReset, reset > now else { return nil }
        return reset
    }

    func probeAuth(target: WakeTargetDescriptor, binary: String) -> WakeAuthProbeResult {
        let hasFile = hasLocalLogin(target: target)
        guard hasFile else { return .unconfigured }
        let env = ProcessInfo.processInfo.environment.filter { !Self.blockedEnvironment.contains($0.key) }
        let output = WakeProcessRunner.run(
            executable: binary,
            arguments: Self.loginStatusArguments,
            environment: env,
            workingDirectory: workDirectory,
            timeout: 15
        )
        return CodexWakeOutput.parseLoginStatus(status: output?.status, text: output?.text ?? "", hasAuthFile: hasFile)
    }

    func probeQuota(target: WakeTargetDescriptor, binary: String, now: Int) -> WakeQuotaReading? {
        nil
    }

    func executeWake(target: WakeTargetDescriptor, binary: String, now: Int) -> WakeExecutionOutcome {
        let env = ProcessInfo.processInfo.environment.filter { !Self.blockedEnvironment.contains($0.key) }
        let output = WakeProcessRunner.run(
            executable: binary,
            arguments: Self.wakeArguments,
            environment: env,
            workingDirectory: workDirectory,
            timeout: WakeProcessRunner.defaultTimeout
        )
        quotaLock.lock()
        let weekReset = latestQuota?.weekReset
        quotaLock.unlock()
        return CodexWakeOutput.parse(status: output?.status, text: output?.text ?? "", weekReset: weekReset)
    }

    @discardableResult
    func applyExternalQuota(_ quota: WakeExternalQuota, into state: inout WakeTargetState, now: Int) -> WakeNotificationEvent? {
        quotaLock.lock()
        latestQuota = quota
        quotaLock.unlock()
        let near = quota.readAt.map { activityProbe.hasActivity(after: $0 - 300) } ?? false
        return CodexSnapshotTrust.observe(&state, quota: quota, activityNearRead: near, now: now)
    }

    func didObserveReading(
        target: WakeTargetDescriptor,
        state: WakeTargetState,
        reading: WakeQuotaReading,
        now: Int
    ) -> Bool {
        false
    }

    func openLoginTerminal(target: WakeTargetDescriptor, emailHint: String?) {
        guard let codex = locateBinary() else { return }
        let quotedDir = ShellEscaping.singleQuoted((codex as NSString).deletingLastPathComponent)
        let quotedCodex = ShellEscaping.singleQuoted(codex)
        let script = """
        #!/bin/zsh
        clear
        echo "Codex 命令行登录（Tokei 自动唤醒与实时额度共用此登录）"
        echo "浏览器里完成授权后回到这里，看到登录成功就可以关掉这个窗口，Tokei 会自动恢复。"
        echo
        export PATH=\(quotedDir):/usr/local/bin:/opt/homebrew/bin:$PATH
        \(quotedCodex) login
        status=$?
        echo
        if [ $status -eq 0 ]; then
          echo "登录已完成！现在可以关闭这个窗口。"
        else
          echo "登录未完成（退出码 $status）。"
        fi
        """
        WakeRuntimeSupport.openLoginCommand(named: "login-codex.command", in: root, script: script)
    }

    /// 一次性迁移旧版 `~/.tokei/codex_autowake_state.json`。
    func loadLegacyStates() -> [WakeTargetID: WakeTargetState] {
        struct LegacyState: Decodable {
            var status: String?
            var nextCheck: Int?
            var lastKnownReset: Int?
            var idleSince: Int?
            var lastWakeAt: Int?
            var lastWakeOK: Bool?
            var failCount: Int?
            var failureNotified: Bool?
            var weekFullUntil: Int?
        }

        let url = TokeiPaths.legacyCodexWakeStateFile()
        guard let data = try? Data(contentsOf: url),
              let old = try? JSONDecoder().decode(LegacyState.self, from: data) else {
            return [:]
        }
        var state = WakeTargetState()
        state.nextCheck = old.nextCheck ?? 0
        state.lastKnownReset = old.lastKnownReset
        state.idleSince = old.idleSince
        state.lastWakeAt = old.lastWakeAt
        state.lastWakeOK = old.lastWakeOK
        state.failCount = old.failCount ?? 0
        state.failureNotified = old.failureNotified ?? false
        state.weekFullUntil = old.weekFullUntil
        switch old.status {
        case "active": state.phase = .active
        case "waiting": state.phase = .waitingGrace
        case "idle": state.phase = .idle
        case "weekFull": state.phase = .weekFull
        case "needsLogin": state.phase = .needsLogin
        case "error": state.phase = .error
        default: state.phase = .unknown
        }
        return [.codexDefault: state]
    }
}
