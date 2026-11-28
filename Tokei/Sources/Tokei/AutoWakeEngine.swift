import Foundation

/// 按账号的失败退避：连续第 n 次失败后至少等 5 分钟 × 2^(n-1)，封顶 2 小时；成功后调用方把计数清零。
enum AutoWakeBackoff {
    static let base = 5 * 60
    static let maxDelay = 2 * 3600

    static func delay(streak: Int) -> Int {
        guard streak > 0 else { return 0 }
        return min(base << min(streak - 1, 10), maxDelay)
    }
}

/// 自动唤醒的「执行一轮」：读额度 → 决定 → 必要时发唤醒 → 等一会儿回读确认。
/// 只依赖 Foundation，进程调用通过 `Runner` 注入，方便用假的 claude 测试。
enum AutoWakeEngine {
    struct Output {
        var status: Int32
        var text: String
    }

    /// 在指定的 Claude 配置目录下运行 claude；找不到程序或超时返回 nil。
    typealias Runner = (_ arguments: [String], _ configDir: String) -> Output?

    /// 实测约 800 输入 token、约 0.00016 美元：`--tools ""` 去掉全部工具定义，自定义极短系统提示，
    /// 不加载用户设置与 MCP，不写会话历史，用最小的 Haiku。不能用 `--bare`（它不读钥匙串，登录态失效）。
    static let wakeArguments = [
        "-p", "Reply with the single word: ok",
        "--model", "haiku",
        "--setting-sources", "",
        "--strict-mcp-config",
        "--tools", "",
        "--system-prompt", "Reply briefly.",
        "--no-session-persistence",
        // 返回流里带 rate_limit_event（新窗口的重置时间），用它确认，不用再去问被限流的额度接口。
        "--output-format", "stream-json", "--verbose",
    ]
    static let usageArguments = ["-p", "/usage"]
    static let authStatusArguments = ["auth", "status"]
    /// 唤醒后多久回读额度（实测新窗口约 70 秒后才出现在读数里）。
    static let verifyDelay: TimeInterval = 75

    struct StepResult {
        var state: AutoWakeAccountState
        var action: AutoWakeAction
        var woke: Bool
        /// 这一轮最后读到的额度，用来补到账号页。读不到时为 nil。
        var reading: AutoWakeUsageParser.Reading?
        /// 发消息这一步的过程记录（给日志用，不含邮箱）：命令退出码、是否拿到事件、没确认的原因。
        var diagnostic = ""
    }

    static func step(
        state old: AutoWakeAccountState,
        configDir: String,
        force: Bool = false,
        desktopCovers: Bool = false,
        weekFullHint: Int? = nil,
        now: () -> Int = { Int(Date().timeIntervalSince1970) },
        verifyDelay: TimeInterval = AutoWakeEngine.verifyDelay,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        runner: Runner
    ) -> StepResult {
        var state = old
        let started = now()

        if let identity = accountIdentity(runner(authStatusArguments, configDir)?.text) {
            state.email = identity.email
            if let org = identity.orgId { state.orgId = org }
        }
        // 账号页别处（客户端缓存、上次命令行读数）已知周额度用尽：先记下来。
        if let hint = weekFullHint, hint > started {
            state.weekFullUntil = max(state.weekFullUntil ?? 0, hint)
        }
        // 周额度用尽：重置前不读额度、不唤醒（「立即测试」照样试）。
        if !force, AutoWakePlanner.weekFull(state, now: started) {
            state.lastCheckAt = started
            return StepResult(state: AutoWakePlanner.holdForWeek(state, now: started), action: .none,
                              woke: false, reading: nil, diagnostic: "week full")
        }
        // 窗口结束超过宽限期：直接唤醒，不先读额度接口。
        if !force, AutoWakePlanner.wakeDue(state, now: started) {
            return wake(state: state, configDir: configDir, now: now, verifyDelay: verifyDelay, sleep: sleep, runner: runner)
        }

        guard let usage = runner(usageArguments, configDir) else {
            state.status = .error
            state.lastCheckAt = started
            state.nextCheck = started + AutoWakePlanner.unreadableRecheck
            return StepResult(state: state, action: .none, woke: false, reading: nil)
        }

        let reading = AutoWakeUsageParser.parse(usage.text, now: Date(timeIntervalSince1970: TimeInterval(started)))
        let decision = AutoWakePlanner.decide(
            state, reading: reading, now: started, force: force, desktopCovers: desktopCovers)
        guard decision.action == .wake else {
            return StepResult(state: decision.state, action: decision.action, woke: false, reading: reading)
        }
        return wake(state: decision.state, configDir: configDir, now: now, verifyDelay: verifyDelay,
                    sleep: sleep, runner: runner, fallbackReading: reading)
    }

    /// 发一条唤醒消息并确认：优先用返回流里的 rate_limit_event；没有才等一会儿再回读额度接口。
    private static func wake(
        state: AutoWakeAccountState,
        configDir: String,
        now: () -> Int,
        verifyDelay: TimeInterval,
        sleep: (TimeInterval) -> Void,
        runner: Runner,
        fallbackReading: AutoWakeUsageParser.Reading? = nil
    ) -> StepResult {
        let sent = runner(wakeArguments, configDir)
        let woke = sent?.status == 0
        var after: AutoWakeUsageParser.Reading?
        var how = "none"
        if woke {
            if let text = sent?.text, let event = AutoWakeUsageParser.parseRateLimitEvent(text) {
                after = event
                how = "event"
            } else {
                sleep(verifyDelay)
                if let again = runner(usageArguments, configDir) {
                    after = AutoWakeUsageParser.parse(again.text, now: Date(timeIntervalSince1970: TimeInterval(now())))
                    how = "usage"
                }
            }
            // 命令成功回了话、却读不到窗口（额度接口限流、返回流里没有事件）：这条消息已经被计入，
            // 空闲的窗口会因此开始，按「从现在起 5 小时」估算，下一次真读到额度时会被校正。
            // 额度接口读到了、明确没有进行中的窗口时不估算，仍按没确认处理。
            let unreadable = after == nil || after?.recognized != true || after?.unavailable == true
            if unreadable, replySucceeded(sent?.text) {
                var estimate = AutoWakeUsageParser.Reading()
                estimate.session = AutoWakeUsageParser.Window(usedPercent: nil, resetEpoch: now() + windowLength)
                estimate.recognized = true
                after = estimate
                how = "estimated"
            }
        }
        // 消息被周额度挡回（报错里写着周额度重置时刻）：记成周额度用尽，afterWake 会暂停到重置、不记失败。
        if (after?.session?.resetEpoch ?? 0) <= now(),
           let reset = AutoWakeUsageParser.weeklyLimitReset(sent?.text ?? "", now: Date(timeIntervalSince1970: TimeInterval(now()))) {
            var marked = after ?? AutoWakeUsageParser.Reading()
            marked.week = AutoWakeUsageParser.Window(usedPercent: 100, resetEpoch: reset)
            after = marked
            how = "week-limit"
        }
        let outcome = AutoWakePlanner.afterWake(state, commandSucceeded: woke, reading: after, now: now())
        let diagnostic = "exit=\(sent.map { "\($0.status)" } ?? "none") confirm=\(how)"
            + (outcome.state.lastWakeOK == true ? "" : " reason=" + failureHint(sent))
        return StepResult(state: outcome.state, action: outcome.action, woke: true,
                          reading: how == "estimated" ? fallbackReading : (after ?? fallbackReading), diagnostic: diagnostic)
    }

    static let windowLength = 5 * 3600

    /// 返回流里的 result 行是成功（`is_error` 为 false）。
    static func replySucceeded(_ text: String?) -> Bool {
        guard let text else { return false }
        for raw in text.split(whereSeparator: \.isNewline) where raw.contains("\"result\"") {
            guard let data = raw.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["type"] as? String == "result" else { continue }
            return object["is_error"] as? Bool == false
        }
        return false
    }

    /// 没确认时的原因：只取最后几行里的错误文字，截短并去掉邮箱。
    private static func failureHint(_ sent: Output?) -> String {
        guard let sent else { return "no output (timeout or program not found)" }
        let lines = sent.text.split(whereSeparator: \.isNewline).map { String($0) }
        var hint = lines.last { !$0.hasPrefix("{") } ?? ""
        if hint.isEmpty, let result = lines.last(where: { $0.contains("\"type\":\"result\"") }),
           let data = result.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let text = object["result"] as? String { hint = text }
        if hint.isEmpty { hint = "no recognizable window info in output" }
        let scrubbed = hint.replacingOccurrences(of: #"[\w.+-]+@[\w.-]+"#, with: "…", options: .regularExpression)
        return String(scrubbed.prefix(140))
    }

    /// `claude auth status` 的 JSON 里取邮箱和组织 ID。已退出登录时都没有。
    static func accountIdentity(_ text: String?) -> (email: String, orgId: String?)? {
        guard let text, let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["loggedIn"] as? Bool != false,
              let email = object["email"] as? String, !email.isEmpty else { return nil }
        let org = (object["orgId"] as? String).flatMap {
            $0.range(of: #"^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$"#, options: .regularExpression) != nil
                ? $0.lowercased() : nil
        }
        return (email, org)
    }
}

/// 真实的进程调用。
enum AutoWakeProcessRunner {
    static let timeout: TimeInterval = 150
    static let blockedEnvironment: Set<String> = [
        "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN",
        "ANTHROPIC_BASE_URL", "CLAUDE_CONFIG_DIR",
    ]

    static func makeRunner(claudePath: String, workingDirectory: URL,
                           timeout: TimeInterval = AutoWakeProcessRunner.timeout) -> AutoWakeEngine.Runner {
        { arguments, configDir in
            var environment = ProcessInfo.processInfo.environment.filter { !blockedEnvironment.contains($0.key) }
            environment["CLAUDE_CONFIG_DIR"] = configDir
            return run(executable: claudePath, arguments: arguments, environment: environment,
                       workingDirectory: workingDirectory, timeout: timeout)
        }
    }

    /// 跑一个命令行程序并收集输出（stdout 与 stderr 合并）；超时或启动失败返回 nil。
    /// PATH 换成「程序所在目录 + 常见位置」：菜单栏 App 的环境变量很少，node 写的命令行要能找到 node。
    static func run(executable: String, arguments: [String], environment base: [String: String],
                    workingDirectory: URL, timeout: TimeInterval = AutoWakeProcessRunner.timeout) -> AutoWakeEngine.Output? {
        try? FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        var environment = base
        let programDir = (executable as NSString).deletingLastPathComponent
        environment["PATH"] = [programDir, "/usr/local/bin", "/opt/homebrew/bin", "/usr/bin", "/bin"]
            .joined(separator: ":")
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }

        var collected = Data()
        let reader = DispatchGroup()
        reader.enter()
        DispatchQueue.global().async {
            collected = pipe.fileHandleForReading.readDataToEndOfFile()
            reader.leave()
        }
        // 超时按「醒着的时间」算（systemUptime 在睡眠时不走）：合盖时系统只醒几秒又睡回去，
        // 按墙上时间算会把睡着的几十分钟也算进去，命令还没跑完就被当成超时杀掉。
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.2)
        }
        if process.isRunning {
            process.terminate()
            let killDeadline = ProcessInfo.processInfo.systemUptime + 2
            while process.isRunning, ProcessInfo.processInfo.systemUptime < killDeadline {
                Thread.sleep(forTimeInterval: 0.1)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            _ = reader.wait(timeout: .now() + 5)
            return nil
        }
        if reader.wait(timeout: .now() + 5) == .timedOut {
            return nil
        }
        return AutoWakeEngine.Output(
            status: process.terminationStatus,
            text: String(decoding: collected, as: UTF8.self))
    }

    /// 菜单栏 App 的环境变量很少，按常见安装位置找；设置里可手动指定。
    static func locateClaude(override: String?) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return locate("claude", override: override, extra: ["\(home)/.claude/local/claude"])
    }

    static func locateCodex(override: String? = nil) -> String? {
        locate("codex", override: override, extra: [])
    }

    private static func locate(_ name: String, override: String?, extra: [String]) -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let override, !override.isEmpty { candidates.append((override as NSString).expandingTildeInPath) }
        let home = fm.homeDirectoryForCurrentUser.path
        candidates += [
            "\(home)/.npm-global/bin/\(name)", "\(home)/.local/bin/\(name)",
        ] + extra + [
            "\(home)/.bun/bin/\(name)", "\(home)/.volta/bin/\(name)",
            "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)",
        ]
        if let found = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) { return found }
        return loginShellLookup(name)
    }

    private static func loginShellLookup(_ name: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "command -v \(name)"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }

        var data = Data()
        let reader = DispatchGroup()
        reader.enter()
        DispatchQueue.global().async {
            data = pipe.fileHandleForReading.readDataToEndOfFile()
            reader.leave()
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        if process.isRunning {
            process.terminate()
            let killDeadline = ProcessInfo.processInfo.systemUptime + 1
            while process.isRunning, ProcessInfo.processInfo.systemUptime < killDeadline {
                Thread.sleep(forTimeInterval: 0.1)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            _ = reader.wait(timeout: .now() + 2)
            return nil
        }
        if reader.wait(timeout: .now() + 2) == .timedOut {
            return nil
        }
        let path = String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline).last.map(String.init)?.trimmingCharacters(in: .whitespaces)
        guard let path, path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }
}
