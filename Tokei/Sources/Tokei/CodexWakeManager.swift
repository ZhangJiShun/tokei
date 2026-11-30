import AppKit
import Foundation
import UserNotifications

/// Codex 自动唤醒：5 小时窗口结束后等 2 分钟，本机没用过 Codex，就用本机的 codex 命令行发一句最短的话，
/// 把新窗口点着，循环往复。用的是你平时的 Codex 登录（`~/.codex`），不另建目录。
/// 唤醒用 `--ephemeral`（不写会话记录），所以不进用量统计，菜单栏也不会因此显示「正在用 Codex」。
final class CodexWakeManager: ObservableObject {
    static let shared = CodexWakeManager()
    static let enabledKey = "codexAutoWakeEnabled"

    /// 每次约 3 万输入 token（大半走缓存）、5 个输出 token：不读用户配置（不启动 MCP）、只读沙盒、不写会话记录。
    static let wakeArguments = [
        "exec", "--ephemeral", "--ignore-user-config", "--skip-git-repo-check",
        "-s", "read-only", "--json", "Reply with the single word: ok",
    ]
    /// 环境里的 API Key 会让 codex 走按量计费而不是订阅，唤醒不了订阅的窗口。
    static let blockedEnvironment: Set<String> = ["OPENAI_API_KEY", "OPENAI_BASE_URL", "CODEX_API_KEY"]

    @Published private(set) var busy = false
    @Published private(set) var codexFound = true
    /// 唤醒成功后请求外层尽快刷新一次本地用量，由应用启动接线注入。
    var onUsageRefreshNeeded: (() -> Void)?

    private let queue = DispatchQueue(label: "com.tokei.codexwake")
    private let worker = DispatchQueue(label: "com.tokei.codexwake.worker", qos: .utility)
    private let lock = NSLock()
    private var current = CodexWakeState()
    private var quota: CodexQuotaSnapshot?
    /// 启动后还没收到过采集器的读数时不唤醒（不知道窗口是不是正开着）。
    private var hasQuota = false
    private var running = false
    private var failureStreak = 0
    private var timer: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    /// 只在 `queue` 上读写；含义同 Claude 自动唤醒：暗唤醒期间不启动命令行。
    private var systemAwake = true
    private var started = false

    private let root: URL = TokeiPaths.autoWakeRoot()
    private var stateURL: URL { root.appendingPathComponent("codex_autowake_state.json") }
    private var workDirectory: URL { root.appendingPathComponent("autowake-cwd", isDirectory: true) }
    private var lastEnabledPreference: Bool?

    /// Codex 的配置目录：跟 codex 自己一样认 `CODEX_HOME`。
    static var codexHome: String {
        if let home = ProcessInfo.processInfo.environment["CODEX_HOME"], !home.isEmpty {
            return (home as NSString).expandingTildeInPath
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
    }

    private init() {
        UserDefaults.standard.register(defaults: [Self.enabledKey: true])
        loadState()
    }

    var enabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }

    /// 命令行登录过（有 auth.json）。没有就不去跑 codex。
    var isLoggedIn: Bool { FileManager.default.fileExists(atPath: Self.codexHome + "/auth.json") }

    var state: CodexWakeState {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    // MARK: 生命周期

    func start() {
        guard !started else { return }
        started = true
        log("启动") // l10n-ignore
        refreshCodexPath()
        queue.async { [weak self] in
            guard let self else { return }
            self.lastEnabledPreference = self.enabled
            self.rearm()
        }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.queue.async {
                guard let self else { return }
                let nowEnabled = self.enabled
                guard self.lastEnabledPreference != nowEnabled else { return }
                self.lastEnabledPreference = nowEnabled
                self.rearm()
            }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) {
            [weak self] _ in self?.systemDidWake()
        })
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) {
            [weak self] _ in self?.queue.async { self?.systemAwake = false }
        })
        observers.append(center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: nil) {
            [weak self] _ in
            self?.queue.async {
                guard let self, !self.systemAwake else { return }
                self.systemDidWake()
            }
        })
    }

    func refreshCodexPath() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = AutoWakeProcessRunner.locateCodex() != nil
            DispatchQueue.main.async {
                guard let self, self.codexFound != found else { return }
                self.codexFound = found
            }
        }
    }

    /// 采集器每轮读到的 Codex 额度（主线程调用）。只记下来并更新状态，唤醒仍由定时器到点触发。
    func observe(_ codex: CodexStat) {
        let snapshot = CodexQuotaSnapshot(
            reset5h: codex.p5_stale == true ? nil : codex.r5,
            weekUsed: codex.pw_stale == true ? nil : codex.pw,
            weekReset: codex.rw,
            readAt: codex.q_updated)
        queue.async { [weak self] in
            guard let self else { return }
            let now = Self.now()
            let near = snapshot.readAt.map { self.codexActivity(after: $0 - 300) } ?? false
            self.lock.lock()
            let first = !self.hasQuota
            self.hasQuota = true
            self.quota = snapshot
            var state = self.current
            CodexWakePlanner.observe(&state, quota: snapshot, activityNearRead: near, now: now)
            let changed = state != self.current
            self.current = state
            self.lock.unlock()
            if changed { self.publish(); self.saveState() }
            if first || changed { self.rearm() }
        }
    }

    /// 不轮询：只在下一次检查时刻醒来一次；最长 10 分钟也醒一次，防止漏掉设置变化。
    private func rearm() {
        timer?.cancel()
        let now = Self.now()
        lock.lock()
        let due = (enabled && !running && hasQuota) ? max(current.nextCheck, now) : now + 600
        lock.unlock()
        let delay = systemAwake ? max(2, min(due - now, 600)) : 600
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(wallDeadline: .now() + .seconds(delay), leeway: .seconds(1))
        source.setEventHandler { [weak self] in
            self?.tick(force: false)
            self?.rearm()
        }
        source.resume()
        timer = source
    }

    /// 睡眠醒来：到点或快到点的检查推迟到醒来后 2 分钟，给你留出自己开会话的时间；清掉失败退避。
    private func systemDidWake() {
        queue.async { [weak self] in
            guard let self else { return }
            self.systemAwake = true
            let now = Self.now()
            self.lock.lock()
            self.failureStreak = 0
            if self.current.nextCheck <= now + CodexWakePlanner.grace || self.current.status == .error {
                self.current.nextCheck = now + CodexWakePlanner.grace
            }
            self.lock.unlock()
            self.saveState()
            self.rearm()
        }
    }

    /// 账号页的「立即测试」：直接发一次。
    func testNow() {
        queue.async { [weak self] in self?.tick(force: true) }
    }

    /// 只在 `queue` 上调用。
    private func tick(force: Bool) {
        guard force || (enabled && systemAwake) else { return }
        let now = Self.now()
        lock.lock()
        let ready = hasQuota || force
        let due = current.nextCheck <= now
        let busyNow = running
        var state = current
        lock.unlock()
        guard ready, !busyNow, force || due else { return }

        guard isLoggedIn else {
            state.status = .needsLogin
            state.nextCheck = now + CodexWakePlanner.needsLoginRecheck
            commit(state)
            return
        }
        let end = state.idleSince ?? state.lastKnownReset ?? now
        let windowOver = (state.lastKnownReset ?? 0) <= now
        let active = windowOver && codexActivity(after: end)
        let decision = CodexWakePlanner.plan(state, now: now, userActiveSinceEnd: active, force: force)
        commit(decision.state)
        guard decision.wake else { return }

        lock.lock()
        running = true
        lock.unlock()
        DispatchQueue.main.async { self.busy = true }
        worker.async { [weak self] in self?.wake(force: force) }
    }

    private func wake(force: Bool) {
        defer {
            lock.lock()
            running = false
            lock.unlock()
            DispatchQueue.main.async { self.busy = false }
            queue.async { [weak self] in self?.rearm() }
        }
        guard let codex = AutoWakeProcessRunner.locateCodex() else {
            DispatchQueue.main.async { self.codexFound = false }
            var state = self.state
            state.status = .error
            state.nextCheck = Self.now() + 30 * 60
            commit(state)
            log("没找到 codex 命令行") // l10n-ignore
            return
        }
        DispatchQueue.main.async { self.codexFound = true }
        let environment = ProcessInfo.processInfo.environment.filter { !Self.blockedEnvironment.contains($0.key) }
        let output = AutoWakeProcessRunner.run(executable: codex, arguments: Self.wakeArguments,
                                               environment: environment, workingDirectory: workDirectory)
        let outcome = CodexWakeOutput.parse(status: output?.status, text: output?.text ?? "")
        let now = Self.now()
        lock.lock()
        let weekReset = quota?.weekReset
        lock.unlock()
        var result = CodexWakePlanner.afterWake(self.state, outcome: outcome, weekReset: weekReset, now: now)
        if case .failed = outcome, !force {
            lock.lock()
            failureStreak += 1
            let streak = failureStreak
            lock.unlock()
            result.state.nextCheck = max(result.state.nextCheck, now + AutoWakeBackoff.delay(streak: streak))
        } else if outcome == .ok {
            lock.lock()
            failureStreak = 0
            lock.unlock()
        }
        commit(result.state)
        log("\(force ? "（手动）" : "")唤醒 结果=\(outcome) 状态=\(result.state.status) " // l10n-ignore
            + "重置≈\(Self.stamp(result.state.lastKnownReset)) 下次=\(Self.stamp(result.state.nextCheck))") // l10n-ignore
        if result.notify { notifyFailure(result.state.failCount) }
        if outcome == .ok {
            // 让采集器尽快读到新窗口的真实重置时刻。
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                self?.onUsageRefreshNeeded?()
            }
        }
    }

    // MARK: 本机 Codex 动静

    private let scanLock = NSLock()
    private var scanCache: (at: Date, latest: Int)?

    /// `after` 之后本机 Codex 会话日志有没有写入。优先用活动监听；没覆盖到才扫目录（结果缓存 5 分钟）。
    private func codexActivity(after: Int) -> Bool {
        if let live = ActivityClock.shared.activity(of: .codex, after: Date(timeIntervalSince1970: Double(after))) {
            return live
        }
        scanLock.lock()
        defer { scanLock.unlock() }
        let now = Date()
        if let cache = scanCache, cache.latest > after || now.timeIntervalSince(cache.at) < 300 {
            return cache.latest > after
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let roots = ActivityLogLocations.roots(home: home).filter { $0.tool.id == "codex" }
        let latest = ActivityLogLocations.latestModifications(roots: roots)[ActivityTool.codex]
            .map { Int($0.timeIntervalSince1970) } ?? 0
        scanCache = (now, latest)
        return latest > after
    }

    // MARK: 状态存取

    private func commit(_ state: CodexWakeState) {
        lock.lock()
        let changed = state != current
        current = state
        lock.unlock()
        if changed { publish(); saveState() }
    }

    private func publish() {
        DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() }
    }

    private func loadState() {
        guard let data = try? Data(contentsOf: stateURL),
              let decoded = try? JSONDecoder().decode(CodexWakeState.self, from: data) else { return }
        lock.lock()
        current = decoded
        lock.unlock()
    }

    private let saveLock = NSLock()
    private func saveState() {
        let snapshot = state
        saveLock.lock()
        defer { saveLock.unlock() }
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? data.write(to: stateURL, options: .atomic)
    }

    // MARK: 通知与登录

    private func notifyFailure(_ count: Int) {
        let content = UNMutableNotificationContent()
        content.title = L("自动唤醒失败")
        content.body = L("Codex 连续 %@ 次自动唤醒失败，可以在「账号」页看详情。", "\(count)")
        let request = UNNotificationRequest(identifier: "tokei-autowake-codex", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    /// 写一个 .command 脚本并打开：Terminal 跑 `codex login`，登录的就是你平时的 Codex。
    func openLoginTerminal() {
        guard let codex = AutoWakeProcessRunner.locateCodex() else { return }
        let script = """
        #!/bin/zsh
        clear
        echo "Codex 命令行登录（Tokei 自动唤醒用的就是这个登录）"
        echo "浏览器里完成授权后回到这里，看到登录成功就可以关掉这个窗口。"
        echo
        export PATH='\((codex as NSString).deletingLastPathComponent)':/usr/local/bin:/opt/homebrew/bin:$PATH
        exec '\(codex)' login
        """
        let url = root.appendingPathComponent("login-codex.command")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard (try? script.write(to: url, atomically: true, encoding: .utf8)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        NSWorkspace.shared.open(url)
    }

    // MARK: 日志

    private static func stamp(_ epoch: Int?) -> String {
        guard let epoch, epoch > 0 else { return "-" }
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(epoch)))
    }

    /// 只追加的决策日志（`~/.tokei/codex_autowake.log`）：只写时间、动作和状态，不含邮箱和令牌；超过 200 KB 只留最后 400 行。
    private let logLock = NSLock()
    private func log(_ message: String) {
        logLock.lock()
        defer { logLock.unlock() }
        let url = root.appendingPathComponent("codex_autowake.log")
        let line = "\(Self.stamp(Self.now())) \(message)\n"
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            let size = handle.offsetInFile
            try? handle.close()
            if size > 200_000, let text = try? String(contentsOf: url, encoding: .utf8) {
                let kept = text.split(separator: "\n", omittingEmptySubsequences: true).suffix(400).joined(separator: "\n") + "\n"
                try? kept.write(to: url, atomically: true, encoding: .utf8)
            }
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private static func now() -> Int { Int(Date().timeIntervalSince1970) }
}
