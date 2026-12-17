import Foundation
import TokeiUpdateSecurity

/// Claude CLI 适配器：实现通用 `WakeProvider` 协议。
/// - 独立目录：`~/.tokei/claude-acct<N>`（按已发现账号数动态扩展，不再写死 2 个）；
/// - 严守安全边界：绝不读取系统钥匙串、绝不直连私有接口，只调用本机官方 `claude` 命令行；
/// - 凭据探测：`claude auth status` 显式识别 `loggedIn: false` 与 `loginExpiresAt`；
/// - 唤醒参数：最小化 Haiku 请求（`--tools ""`、`--no-session-persistence`、禁用 `--bare`），剔除外部 API Key / Token 环境变量。
final class ClaudeWakeProvider: WakeProvider {
    let toolId = "claude"
    let displayName = "Claude"
    let supportsBackgroundQuota = true
    let missingBinaryMessage = L("没有找到 claude 命令行程序，请先安装 Claude Code。")

    /// 实测约 800 输入 token：去掉全部工具定义，极短系统提示，不读用户设置与 MCP，不写会话历史。
    /// 不能用 `--bare`（不读钥匙串会导致 CLI 自身凭据失效）。
    static let wakeArguments = [
        "-p", "Reply with the single word: ok",
        "--model", "haiku",
        "--setting-sources", "",
        "--strict-mcp-config",
        "--tools", "",
        "--system-prompt", "Reply briefly.",
        "--no-session-persistence",
        "--output-format", "stream-json", "--verbose",
    ]
    static let usageArguments = ["-p", "/usage"]
    static let authStatusArguments = ["auth", "status"]
    static let verifyDelay: TimeInterval = 75
    static let authProbeTimeout: TimeInterval = 15

    static let blockedEnvironment: Set<String> = [
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_AUTH_TOKEN",
        "CLAUDE_CODE_OAUTH_TOKEN",
        "ANTHROPIC_BASE_URL",
        "CLAUDE_CONFIG_DIR",
    ]

    typealias CommandRunner = (_ arguments: [String], _ configDir: String, _ timeout: TimeInterval) -> WakeProcessRunner.Output?

    private let root: URL
    private let workDirectory: URL
    private let activityProbe = WakeActivityProbe(tool: .claude)

    init(root: URL = TokeiPaths.autoWakeRoot()) {
        self.root = root
        self.workDirectory = root.appendingPathComponent("autowake-cwd", isDirectory: true)
    }

    func configDir(forSlot slot: Int) -> String {
        root.appendingPathComponent("claude-acct\(slot)", isDirectory: true).path
    }

    static func slotNumber(from target: WakeTargetID) -> Int? {
        guard target.tool == "claude", target.key.hasPrefix("acct") else { return nil }
        return Int(target.key.dropFirst(4))
    }

    // MARK: - WakeProvider

    func locateBinary() -> String? {
        let override = UserDefaults.standard.value(for: AppPreferences.autoWakeClaudePath)
        return WakeProcessRunner.locateClaude(override: override.isEmpty ? nil : override)
    }

    /// 动态发现 Claude 槽位：至少保留 1、2 号，并自动兼容 3+ 账号或已存在的 `claude-acctN` 目录。
    func discoverTargets() -> [WakeTargetDescriptor] {
        var slots: Set<Int> = [1, 2]
        let registry = ClaudeAccounts.load()
        for entry in registry.accounts.values where entry.number >= 1 {
            slots.insert(entry.number)
        }
        if let items = try? FileManager.default.contentsOfDirectory(atPath: root.path) {
            for name in items where name.hasPrefix("claude-acct") {
                if let n = Int(name.dropFirst("claude-acct".count)), n >= 1 {
                    slots.insert(n)
                }
            }
        }
        return slots.sorted().map { slot in
            WakeTargetDescriptor(
                id: .claude(slot: slot),
                displayOrder: slot,
                configDir: configDir(forSlot: slot),
                defaultLabel: L("账号 %@", "\(slot)")
            )
        }
    }

    func hasLocalLogin(target: WakeTargetDescriptor) -> Bool {
        guard let dir = target.configDir else { return false }
        return FileManager.default.fileExists(atPath: dir + "/.claude.json")
    }

    func credentialFilePaths(for target: WakeTargetDescriptor) -> [String] {
        guard let dir = target.configDir else { return [] }
        return [dir + "/.claude.json", dir + "/.credentials.json"]
    }

    /// 仅监听各账号独立的 `claude-acctN` 子目录，绝不监听 `~/.tokei/` 根目录（避免 `wake_state.json` / `wake.log` 自触发循环）。
    func watchedAuthDirectories() -> [String] {
        let dirs = discoverTargets().compactMap(\.configDir).filter {
            FileManager.default.fileExists(atPath: $0)
        }
        return Array(Set(dirs)).sorted()
    }

    /// 客户端缓存里这个账号的读数还新鲜（正在桌面端使用），窗口中途绝不额外打 `/usage`。
    func desktopCovers(target: WakeTargetDescriptor, state: WakeTargetState, now: Int) -> Bool {
        guard let org = state.accountId?.lowercased(),
              let entry = ClaudeAccounts.load().accounts[org] else { return false }
        let age = now - entry.updated
        return age >= -300 && age <= ClaudeAccounts.liveTTL
    }

    func hasRecentLocalActivity(after epoch: Int) -> Bool {
        activityProbe.hasActivity(after: epoch)
    }

    func knownWeekFullUntil(target: WakeTargetDescriptor, state: WakeTargetState, now: Int) -> Int? {
        guard let org = state.accountId?.lowercased(),
              let entry = ClaudeAccounts.load().accounts[org] else { return nil }
        let desktop = (used: entry.q7, reset: entry.q7Reset, at: entry.updated)
        let cli = (used: entry.cliQ7, reset: entry.cliQ7Reset, at: entry.cliUpdated ?? 0)
        let latest = cli.at > desktop.at && cli.used != nil ? cli : desktop
        guard let used = latest.used, used >= 100, let reset = latest.reset, reset > now else { return nil }
        return reset
    }

    func probeAuth(target: WakeTargetDescriptor, binary: String) -> WakeAuthProbeResult {
        guard let dir = target.configDir else { return .unconfigured }
        let runner = makeRunner(binary: binary)
        return Self.runAuthProbe(
            configDir: dir,
            hasLocalLogin: hasLocalLogin(target: target),
            runner: runner
        )
    }

    func probeQuota(target: WakeTargetDescriptor, binary: String, now: Int) -> WakeQuotaReading? {
        guard let dir = target.configDir else { return nil }
        let runner = makeRunner(binary: binary)
        guard let output = runner(Self.usageArguments, dir, WakeProcessRunner.defaultTimeout) else { return nil }
        return AutoWakeUsageParser.parse(output.text, now: Date(timeIntervalSince1970: TimeInterval(now))).asWakeQuotaReading
    }

    func executeWake(target: WakeTargetDescriptor, binary: String, now: Int) -> WakeExecutionOutcome {
        guard let dir = target.configDir else { return .authExpired(reason: "未配置登录目录") }
        let runner = makeRunner(binary: binary)
        return Self.runWake(
            configDir: dir,
            now: { Int(Date().timeIntervalSince1970) },
            verifyDelay: Self.verifyDelay,
            sleep: { Thread.sleep(forTimeInterval: $0) },
            runner: runner
        )
    }

    @discardableResult
    func applyExternalQuota(_ quota: WakeExternalQuota, into state: inout WakeTargetState, now: Int) -> WakeNotificationEvent? {
        // Claude 的桌面缓存通过 `desktopCovers` 与 `knownWeekFullUntil` 协同，不经外部推送。
        nil
    }

    /// CLI 拿到有效读数后：回写账号账本 + 自动补填缺失邮箱 + 失效 60 秒扫描复用缓存。
    func didObserveReading(
        target: WakeTargetDescriptor,
        state: WakeTargetState,
        reading: WakeQuotaReading,
        now: Int
    ) -> Bool {
        guard let org = state.accountId?.lowercased(), !org.isEmpty else { return false }
        if let email = state.email, !email.isEmpty {
            ClaudeAccounts.observeEmail(org: org, email: email)
        }
        guard reading.recognized, !reading.authExpired else { return false }
        ClaudeAccounts.observeCLI(
            org: org,
            q5: reading.sessionUsed, q5Reset: reading.sessionReset,
            q7: reading.weekUsed, q7Reset: reading.weekReset,
            qf: reading.modelWeekUsed, qfReset: reading.modelWeekReset,
            at: now
        )
        UsageFeedLoader.invalidateClaudeQuotaScanReuse()
        return true
    }

    /// 打开终端执行一键登录/重登：直接使用 `claude auth login --claudeai` 并预填目标邮箱，
    /// 无需手工敲 `/login` 和 `/exit`；授权完毕后 `FSEventWatcher` 会自动触发验证恢复。
    func openLoginTerminal(target: WakeTargetDescriptor, emailHint: String?) {
        guard let claude = locateBinary(), let dir = target.configDir else { return }
        // 预先建好独立账号目录，这样 FSEventWatcher 只需监听这个子目录而无需监听 ~/.tokei 根目录。
        try? FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let slot = Self.slotNumber(from: target.id) ?? target.displayOrder
        let quotedDir = ShellEscaping.singleQuoted(dir)
        let quotedClaude = ShellEscaping.singleQuoted(claude)
        let cleanEmail = emailHint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let emailArg: String
        let emailBanner: String
        if let cleanEmail, !cleanEmail.isEmpty {
            emailArg = " --email " + ShellEscaping.singleQuoted(cleanEmail)
            emailBanner = "echo \"目标账号邮箱：\(cleanEmail)\""
        } else {
            emailArg = ""
            emailBanner = "echo \"提示：请在浏览器里确认要登录的是「账号 \(slot)」对应的邮箱\""
        }
        let script = """
        #!/bin/zsh
        clear
        echo "账号 \(slot) 命令行登录（Tokei 独立目录，不影响桌面客户端和其他账号）"
        \(emailBanner)
        echo "如果浏览器默认登的是另一个号，请把授权链接复制到无痕窗口打开完成登录。"
        echo
        mkdir -p \(quotedDir)
        unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_BASE_URL
        export CLAUDE_CONFIG_DIR=\(quotedDir)
        \(quotedClaude) auth login --claudeai\(emailArg)
        status=$?
        echo
        if [ $status -eq 0 ]; then
          echo "登录已完成！现在可以关闭这个窗口，Tokei 会自动刷新状态和额度。"
        else
          echo "登录未完成（退出码 $status）。如需重试，可重新运行或回到 Tokei 点击「重新登录」。"
        fi
        """
        WakeRuntimeSupport.openLoginCommand(named: "login-account-\(slot).command", in: root, script: script)
    }

    /// 一次性迁移旧版 `~/.tokei/autowake_state.json`。
    func loadLegacyStates() -> [WakeTargetID: WakeTargetState] {
        struct LegacyState: Decodable {
            var status: String?
            var email: String?
            var orgId: String?
            var nextCheck: Int?
            var idleSince: Int?
            var lastKnownReset: Int?
            var lastCheckAt: Int?
            var lastWakeAt: Int?
            var lastWakeOK: Bool?
            var lastWakeReset: Int?
            var failCount: Int?
            var failureNotified: Bool?
            var limitedStreak: Int?
            var weekFullUntil: Int?
        }

        let url = TokeiPaths.legacyClaudeWakeStateFile()
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: LegacyState].self, from: data) else {
            return [:]
        }
        var out: [WakeTargetID: WakeTargetState] = [:]
        for (key, old) in decoded {
            guard let slot = Int(key) else { continue }
            var state = WakeTargetState()
            state.email = old.email
            state.accountId = old.orgId?.lowercased()
            state.idleSince = old.idleSince
            state.lastKnownReset = old.lastKnownReset
            state.lastCheckAt = old.lastCheckAt
            state.lastWakeAt = old.lastWakeAt
            state.lastWakeOK = old.lastWakeOK
            state.lastWakeReset = old.lastWakeReset
            state.failCount = old.failCount ?? 0
            state.failureNotified = old.failureNotified ?? false
            state.limitedStreak = old.limitedStreak ?? 0
            state.weekFullUntil = old.weekFullUntil

            let hadRepeatedFailure = state.failCount > 0 && state.lastWakeOK == false
            switch old.status {
            case "active": state.phase = hadRepeatedFailure ? .error : .active
            case "idle": state.phase = .idle
            case "needsLogin": state.phase = .needsLogin
            case "limited": state.phase = .rateLimited
            case "weekFull": state.phase = .weekFull
            case "error": state.phase = .error
            default: state.phase = .unknown
            }
            // 旧记录若是连续失败状态，迁移后立即重探一次 `auth status` 以确认是否因过期导致。
            state.nextCheck = hadRepeatedFailure ? 0 : (old.nextCheck ?? 0)
            out[.claude(slot: slot)] = state
        }
        return out
    }

    // MARK: - 可注入纯执行逻辑（便于单测用假 claude 验证全链路）

    private func makeRunner(binary: String) -> CommandRunner {
        let cwd = workDirectory
        return { arguments, configDir, timeout in
            var environment = ProcessInfo.processInfo.environment.filter { !Self.blockedEnvironment.contains($0.key) }
            environment["CLAUDE_CONFIG_DIR"] = configDir
            return WakeProcessRunner.run(
                executable: binary,
                arguments: arguments,
                environment: environment,
                workingDirectory: cwd,
                timeout: timeout
            )
        }
    }

    static func runAuthProbe(
        configDir: String,
        hasLocalLogin: Bool,
        runner: CommandRunner
    ) -> WakeAuthProbeResult {
        guard let output = runner(authStatusArguments, configDir, authProbeTimeout) else {
            return .transientError("claude auth status 超时或未找到程序")
        }
        return AutoWakeUsageParser.parseAuthStatus(output.text, hasLocalLoginFile: hasLocalLogin)
    }

    static func runWake(
        configDir: String,
        now: () -> Int,
        verifyDelay: TimeInterval,
        sleep: (TimeInterval) -> Void,
        runner: CommandRunner
    ) -> WakeExecutionOutcome {
        let sent = runner(wakeArguments, configDir, WakeProcessRunner.defaultTimeout)
        if let text = sent?.text, WakeAuthTextClassifier.isAuthFailure(text) {
            return .authExpired(reason: AutoWakeUsageParser.failureReason(status: sent?.status, text: text))
        }
        let woke = sent?.status == 0
        if woke, let text = sent?.text {
            if let event = AutoWakeUsageParser.parseRateLimitEvent(text) {
                let reading = event.asWakeQuotaReading
                if (reading.sessionReset ?? 0) <= now(),
                   let weekUsed = reading.weekUsed, weekUsed >= 100,
                   let weekReset = reading.weekReset, weekReset > now() {
                    return .weekLimit(resetAt: weekReset)
                }
                if (reading.sessionReset ?? 0) > now() {
                    return .ok(reading: reading, estimatedReset: reading.sessionReset, confirmMethod: "event")
                }
            }
            sleep(verifyDelay)
            if let again = runner(usageArguments, configDir, WakeProcessRunner.defaultTimeout) {
                let parsed = AutoWakeUsageParser.parse(again.text, now: Date(timeIntervalSince1970: TimeInterval(now())))
                if parsed.notLoggedIn {
                    return .authExpired(reason: "命令行登录已到期，请重新登录")
                }
                let reading = parsed.asWakeQuotaReading
                if let reset = reading.sessionReset, reset > now() {
                    return .ok(reading: reading, estimatedReset: reset, confirmMethod: "usage")
                }
                if let weekUsed = reading.weekUsed, weekUsed >= 100,
                   let weekReset = reading.weekReset, weekReset > now() {
                    return .weekLimit(resetAt: weekReset)
                }
                let unreadable = !reading.recognized || reading.unavailable
                if unreadable, AutoWakeUsageParser.replySucceeded(text) {
                    return .ok(reading: nil, estimatedReset: now() + WakePolicy.windowLength, confirmMethod: "estimated")
                }
                return .failed(reason: "唤醒后未读到新窗口")
            }
            if AutoWakeUsageParser.replySucceeded(text) {
                return .ok(reading: nil, estimatedReset: now() + WakePolicy.windowLength, confirmMethod: "estimated")
            }
            return .failed(reason: "唤醒回读超时")
        }

        if let text = sent?.text,
           let weekReset = AutoWakeUsageParser.weeklyLimitReset(text, now: Date(timeIntervalSince1970: TimeInterval(now()))) {
            return .weekLimit(resetAt: weekReset)
        }
        return .failed(reason: AutoWakeUsageParser.failureReason(status: sent?.status, text: sent?.text))
    }
}
