import AppKit
import Foundation
import UserNotifications

/// 自动唤醒：每个账号一个独立的 Claude 配置目录（`~/.tokei/claude-acct1`、`claude-acct2`），
/// 和客户端、默认命令行互不影响。窗口结束后等 2 分钟没有新会话，就发一条最短的消息把新窗口点着，循环往复。
final class AutoWakeManager: ObservableObject {
    static let shared = AutoWakeManager()
    static let slots = [1, 2]
    static let enabledKey = "autoWakeEnabled"
    static let claudePathKey = "autoWakeClaudePath"
    static func accountEnabledKey(_ slot: Int) -> String { "autoWakeAccount\(slot)Enabled" }

    @Published private(set) var busy: Set<Int> = []
    @Published private(set) var claudeFound = true
    @Published private(set) var claudePath: String?
    private var lastCheckedClaudeOverride: String?

    /// 一轮检查要跑好几分钟（等新窗口出现），所以定时器和干活用不同的队列；状态读写统一过锁。
    private let queue = DispatchQueue(label: "com.tokei.autowake")
    /// 一次只跑一个账号的检查（同一时刻不并发打额度接口）。
    private let worker = DispatchQueue(label: "com.tokei.autowake.worker", qos: .utility)
    private let lock = NSLock()
    private var states: [Int: AutoWakeAccountState] = [:]
    private var timer: DispatchSourceTimer?
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var screensObserver: NSObjectProtocol?
    /// 系统是否处于完整唤醒（屏幕亮着、用户能用）。合盖时系统会「暗唤醒」几秒处理后台任务，
    /// 这时 App 收不到 didWake，闹钟却会响；在这几秒里启动 claude 必然被睡眠打断、记成失败，所以跳过。
    /// 只在 `queue` 上读写。
    private var systemAwake = true
    private var defaultsObserver: NSObjectProtocol?
    private var running: Set<Int> = []
    /// 每个账号连续失败的轮数（只在内存里，重启后从头算）；成功一轮清零。
    private var failureStreak: [Int: Int] = [:]
    private let saveLock = NSLock()

    private let root: URL = TokeiPaths.autoWakeRoot()
    private var stateURL: URL { root.appendingPathComponent("autowake_state.json") }
    private var workDirectory: URL { root.appendingPathComponent("autowake-cwd", isDirectory: true) }
    private var started = false
    private var lastPreferenceDigest: (Bool, Bool, Bool, String?)?

    func configDir(_ slot: Int) -> String {
        root.appendingPathComponent("claude-acct\(slot)", isDirectory: true).path
    }

    private init() {
        UserDefaults.standard.register(defaults: [
            Self.enabledKey: true,
            Self.accountEnabledKey(1): true,
            Self.accountEnabledKey(2): true,
        ])
    }

    var enabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }

    func accountEnabled(_ slot: Int) -> Bool {
        UserDefaults.standard.bool(forKey: Self.accountEnabledKey(slot))
    }

    /// 这个目录里有没有登录过。没有就不去跑 claude（免得空目录被自动建出来、还一直报「没登录」）。
    func isLoggedInDir(_ slot: Int) -> Bool {
        FileManager.default.fileExists(atPath: configDir(slot) + "/.claude.json")
    }

    // MARK: 生命周期

    func start() {
        guard !started else { return }
        started = true
        loadStates()
        log("启动") // l10n-ignore
        refreshClaudePath()
        queue.async { [weak self] in
            guard let self else { return }
            self.lastPreferenceDigest = (self.enabled, self.accountEnabled(1), self.accountEnabled(2),
                                         UserDefaults.standard.string(forKey: Self.claudePathKey))
            self.rearm()
        }
        // 只在自动唤醒相关的设置真的变了时才重排闹钟，避免改别的设置无故拆重建定时器。
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                let override = UserDefaults.standard.string(forKey: Self.claudePathKey)
                let digest = (self.enabled, self.accountEnabled(1), self.accountEnabled(2), override)
                if let prev = self.lastPreferenceDigest, prev == digest { return }
                let prevOverride = self.lastPreferenceDigest?.3
                self.lastPreferenceDigest = digest
                self.rearm()
                if override != prevOverride {
                    self.refreshClaudePath()
                }
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.systemDidWake() }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.queue.async { self?.systemAwake = false } }
        // 保险：睡眠中途取消时可能没有 didWake，屏幕亮起（暗唤醒不会亮屏）也算醒着。
        screensObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.queue.async {
                guard let self, !self.systemAwake else { return }
                self.systemDidWake()
            }
        }
    }

    func refreshClaudePath() {
        let override = UserDefaults.standard.string(forKey: Self.claudePathKey)
        lastCheckedClaudeOverride = override
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = AutoWakeProcessRunner.locateClaude(override: override)
            DispatchQueue.main.async {
                guard let self else { return }
                if self.claudePath != found { self.claudePath = found }
                let isFound = found != nil
                if self.claudeFound != isFound { self.claudeFound = isFound }
            }
        }
    }

    /// 不轮询：算出最早到点的那个账号，只在那一刻醒来一次。用墙上时间，睡眠期间到点的闹钟醒来后立刻响。
    /// 正在跑的账号不算（它跑完会自己重新定）；最长 10 分钟也醒一次，防止漏掉设置变化。
    private func rearm() {
        timer?.cancel()
        let now = Self.now()
        lock.lock()
        let busySlots = running
        lock.unlock()
        var due = now + 600
        if enabled {
            for slot in Self.slots where accountEnabled(slot) && !busySlots.contains(slot) && isLoggedInDir(slot) {
                let s = state(slot)
                due = min(due, s.status == .needsLogin ? now : s.nextCheck)
            }
        }
        // 睡着（含暗唤醒）时不按到点时刻反复响，醒来由 systemDidWake 重新定。
        let delay = systemAwake ? max(2, min(due - now, 600)) : 600
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(wallDeadline: .now() + .seconds(delay), leeway: .seconds(1))
        source.setEventHandler { [weak self] in
            self?.tick()
            self?.rearm()
        }
        source.resume()
        timer = source
    }

    /// 睡眠醒来：已到点或快到点的检查，推迟到醒来后 2 分钟，给你留出自己开会话的时间。
    /// 睡着时的失败多半是被睡眠打断的，醒来后清掉退避，上次失败的账号也在 2 分钟后重新检查，不再干等几小时。
    private func systemDidWake() {
        queue.async { [weak self] in
            guard let self else { return }
            self.systemAwake = true
            self.lock.lock()
            self.failureStreak.removeAll()
            self.lock.unlock()
            let now = Self.now()
            var changed = false
            for slot in Self.slots {
                var state = self.state(slot)
                let lastFailed = state.status == .error || state.lastWakeOK == false
                if state.nextCheck <= now + AutoWakePlanner.grace || lastFailed {
                    state.nextCheck = now + AutoWakePlanner.grace
                    self.setState(slot, state)
                    changed = true
                }
            }
            if changed { self.saveStates() }
            self.rearm()
        }
    }

    // MARK: 一轮检查

    private func tick() {
        guard enabled, systemAwake else { return }
        let now = Self.now()
        for slot in Self.slots where accountEnabled(slot) && isLoggedInDir(slot) {
            let s = state(slot)
            guard s.status == .needsLogin || s.nextCheck <= now else { continue }
            launchStep(slot, force: false)
        }
    }

    /// 设置页的「立即测试」：只对窗口空闲的账号发，不等宽限期。
    func testNow(_ slot: Int) {
        launchStep(slot, force: true)
    }

    private func launchStep(_ slot: Int, force: Bool) {
        lock.lock()
        let already = running.contains(slot)
        if !already { running.insert(slot) }
        lock.unlock()
        guard !already else { return }
        DispatchQueue.main.async { self.busy.insert(slot) }
        worker.async { [weak self] in self?.runStep(slot, force: force) }
    }

    private func runStep(_ slot: Int, force: Bool) {
        defer {
            lock.lock()
            running.remove(slot)
            lock.unlock()
            DispatchQueue.main.async { self.busy.remove(slot) }
            queue.async { [weak self] in self?.rearm() }
        }

        var state = self.state(slot)
        // 额度接口按令牌限流：到了检查时刻先看值不值得真去问，不值得就只顺延下一次本地检查。
        let covers = desktopCovers(state)
        if !force, isLoggedInDir(slot) {
            let active = claudeActivity(after: state.lastCheckAt ?? 0)
            if !AutoWakePlanner.shouldRead(state, now: Self.now(), desktopCovers: covers, activitySinceLastRead: active) {
                state.nextCheck = AutoWakePlanner.activeNextCheck(
                    reset: state.lastKnownReset ?? Self.now(), now: Self.now(), desktopCovers: covers)
                setState(slot, state)
                saveStates()
                log("账号\(slot) 本轮不读：窗口进行中，下次 \(Self.stamp(state.nextCheck))") // l10n-ignore
                return
            }
        }
        guard isLoggedInDir(slot) else {
            if state.status != .needsLogin {
                state.status = .needsLogin
                setState(slot, state)
            }
            return
        }
        let override = UserDefaults.standard.string(forKey: Self.claudePathKey)
        guard let claude = AutoWakeProcessRunner.locateClaude(override: override) else {
            DispatchQueue.main.async { self.claudeFound = false }
            state.status = .error
            state.nextCheck = Self.now() + AutoWakePlanner.unreadableRecheck
            if !force { state.nextCheck = backedOff(slot, state, failed: true) }
            setState(slot, state)
            return
        }
        DispatchQueue.main.async { self.claudeFound = true }

        let runner = AutoWakeProcessRunner.makeRunner(claudePath: claude, workingDirectory: workDirectory)
        let result = AutoWakeEngine.step(
            state: state, configDir: configDir(slot), force: force,
            desktopCovers: covers, weekFullHint: knownWeekFull(state), runner: runner)
        var newState = result.state
        if !force {
            let failed = newState.status == .error || (result.woke && newState.lastWakeOK == false)
            newState.nextCheck = backedOff(slot, newState, failed: failed)
        }
        setState(slot, newState)
        saveStates()
        log("账号\(slot)\(force ? "（手动）" : "") 动作=\(result.action) 发了消息=\(result.woke) 状态=\(result.state.status) " // l10n-ignore
            + "重置=\(Self.stamp(result.state.lastKnownReset)) 唤醒确认=\(result.state.lastWakeOK.map { "\($0)" } ?? "-") " // l10n-ignore
            + "下次=\(Self.stamp(newState.nextCheck))" // l10n-ignore
            + (result.diagnostic.isEmpty ? "" : " | " + result.diagnostic)) // l10n-ignore
        if let org = result.state.orgId, let reading = result.reading, reading.recognized,
           !reading.notLoggedIn {
            // 窗口空闲时读数里没有 5h 的重置时间：记成 0% 且无重置，账号页显示「空闲」。
            ClaudeAccounts.observeCLI(
                org: org,
                q5: reading.session?.usedPercent, q5Reset: reading.session?.resetEpoch,
                q7: reading.week?.usedPercent, q7Reset: reading.week?.resetEpoch,
                qf: reading.modelWeek?.usedPercent, qfReset: reading.modelWeek?.resetEpoch,
                at: Int(Date().timeIntervalSince1970))
        }
        if result.action == .notifyFailure { notifyFailure(slot, state: result.state) }
    }

    /// 失败时按账号指数退避（5 分钟起、翻倍、封顶 2 小时），成功清零；返回应使用的下次检查时刻。
    private func backedOff(_ slot: Int, _ state: AutoWakeAccountState, failed: Bool) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard failed else {
            failureStreak[slot] = 0
            return state.nextCheck
        }
        let streak = (failureStreak[slot] ?? 0) + 1
        failureStreak[slot] = streak
        return max(state.nextCheck, Self.now() + AutoWakeBackoff.delay(streak: streak))
    }

    private let scanCacheLock = NSLock()
    private var claudeScanCache: (at: Date, latest: Int)?
    private static let claudeScanReuse: TimeInterval = 300

    /// 本机的 Claude Code 会话日志在 `after` 之后有没有写入（只看文件修改时间，不联网）。
    /// 优先用活动监听器（ActivityClock）已有的记录；监听没覆盖到 `after` 时才扫目录，且扫描结果缓存 5 分钟
    /// （缓存里已经有 > after 的写入就一定为真，所以只可能把「刚发生的写入」晚一轮才发现）。
    private func claudeActivity(after: Int) -> Bool {
        if let live = ActivityClock.shared.activity(of: .claude, after: Date(timeIntervalSince1970: Double(after))) {
            return live
        }
        scanCacheLock.lock()
        defer { scanCacheLock.unlock() }
        let now = Date()
        if let cache = claudeScanCache, cache.latest > after || now.timeIntervalSince(cache.at) < Self.claudeScanReuse {
            return cache.latest > after
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let roots = ActivityLogLocations.roots(home: home).filter { $0.tool.id == "claude" }
        let latest = ActivityLogLocations.latestModifications(roots: roots)[ActivityTool.claude]
            .map { Int($0.timeIntervalSince1970) } ?? 0
        claudeScanCache = (now, latest)
        return latest > after
    }

    /// 账号记录里这个账号最新的周额度读数（客户端缓存或命令行读的，取更新的那份）已经用尽时，返回重置时刻。
    /// 读数旧了也照样算：周额度用尽后在重置前不会自己恢复。
    private func knownWeekFull(_ state: AutoWakeAccountState) -> Int? {
        guard let org = state.orgId, let entry = ClaudeAccounts.load().accounts[org] else { return nil }
        let desktop = (used: entry.q7, reset: entry.q7Reset, at: entry.updated)
        let cli = (used: entry.cliQ7, reset: entry.cliQ7Reset, at: entry.cliUpdated ?? 0)
        let latest = cli.at > desktop.at && cli.used != nil ? cli : desktop
        guard let used = latest.used, used >= 100, let reset = latest.reset, reset > Self.now() else { return nil }
        return reset
    }

    /// 客户端缓存里这个账号的读数还新鲜（正在客户端里用），窗口中途就不用再去问接口。
    private func desktopCovers(_ state: AutoWakeAccountState) -> Bool {
        guard let org = state.orgId, let entry = ClaudeAccounts.load().accounts[org] else { return false }
        let age = Self.now() - entry.updated
        return age >= -300 && age <= ClaudeAccounts.liveTTL
    }

    // MARK: 状态存取

    private func setState(_ slot: Int, _ state: AutoWakeAccountState) {
        lock.lock()
        states[slot] = state
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() }
    }

    private func loadStates() {
        guard let data = try? Data(contentsOf: stateURL),
              let decoded = try? JSONDecoder().decode([String: AutoWakeAccountState].self, from: data) else { return }
        var loaded: [Int: AutoWakeAccountState] = [:]
        for (key, value) in decoded { if let slot = Int(key) { loaded[slot] = value } }
        lock.lock()
        states = loaded
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() }
    }

    private func saveStates() {
        lock.lock()
        let encoded = Dictionary(uniqueKeysWithValues: states.map { (String($0.key), $0.value) })
        lock.unlock()
        saveLock.lock()
        defer { saveLock.unlock() }
        guard let data = try? JSONEncoder().encode(encoded) else { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? data.write(to: stateURL, options: .atomic)
    }

    func state(_ slot: Int) -> AutoWakeAccountState {
        lock.lock()
        defer { lock.unlock() }
        return states[slot] ?? AutoWakeAccountState()
    }

    // MARK: 通知与登录

    private func notifyFailure(_ slot: Int, state: AutoWakeAccountState) {
        let content = UNMutableNotificationContent()
        content.title = L("自动唤醒失败")
        content.body = L("账号 %@ 连续 %@ 次自动唤醒失败，可以在「账号」页看详情或重新登录。",
                         "\(slot)", "\(state.failCount)")
        let request = UNNotificationRequest(
            identifier: "tokei-autowake-\(slot)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    /// 写一个 .command 脚本并打开：Terminal 会跑它，不需要任何自动化授权。
    func openLoginTerminal(_ slot: Int) {
        let override = UserDefaults.standard.string(forKey: Self.claudePathKey)
        guard let claude = AutoWakeProcessRunner.locateClaude(override: override) else { return }
        let dir = configDir(slot)
        let script = """
        #!/bin/zsh
        clear
        echo "账号 \(slot) 登录（Tokei 自动唤醒专用目录，不影响客户端和其它账号）"
        echo "1. 进入后输入 /login，选 Claude 账号"
        echo "2. 把给出的链接贴到「已登录目标账号」的无痕窗口里打开，确认邮箱后再授权"
        echo "3. 把授权码贴回这里，看到 Login successful 后输入 /exit"
        echo
        unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN
        export CLAUDE_CONFIG_DIR='\(dir)'
        exec '\(claude)'
        """
        let url = root.appendingPathComponent("login-account-\(slot).command")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard (try? script.write(to: url, atomically: true, encoding: .utf8)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        NSWorkspace.shared.open(url)
    }

    private static func stamp(_ epoch: Int?) -> String {
        guard let epoch, epoch > 0 else { return "-" }
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(epoch)))
    }

    /// 只追加的决策日志（`~/.tokei/autowake.log`）：每轮检查做了什么、为什么，事后好查。
    /// 只写时间、账号编号、动作和状态，不含邮箱和令牌；超过 200 KB 只保留最后 400 行。
    private let logLock = NSLock()
    private func log(_ message: String) {
        logLock.lock()
        defer { logLock.unlock() }
        let url = root.appendingPathComponent("autowake.log")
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
