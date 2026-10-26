import Foundation

/// Codex 5 小时窗口唤醒：窗口重置后发一句话，让新窗口马上开始计时。
/// 用该账号自己的登录跑 `codex exec`：当前登录的账号直接用真实的 `~/.codex`（刷新令牌是一次性的，
/// 拷贝一份去刷新会让 Codex 手里那份失效）；其他账号放进独立的 CODEX_HOME，跑完把可能更新过的令牌写回存档。
struct CodexWakeupRecord: Codable, Equatable, Identifiable {
    var id = UUID()
    var accountID: String
    var email: String
    var at: Date
    var ok: Bool
    var seconds: Double
    var note: String?
}

struct CodexWakeupConfig: Codable, Equatable {
    var enabled: [String: Bool] = [:]
    var lastRunAt: [String: Date] = [:]
    var history: [CodexWakeupRecord] = []
}

enum CodexWakeup {
    static let prompt = "hi"
    /// 同一账号两次唤醒至少隔这么久，防止读不到新额度时一分钟一发。
    static let minGap: TimeInterval = 30 * 60
    static let maxHistory = 50
    static let timeout: TimeInterval = 120

    /// 该不该唤醒：开了开关、5 小时窗口已经重置（或还没开始）、距上次够久、且上次唤醒早于这次重置。
    static func isDue(enabled: Bool, reading: CodexQuotaReading?, lastRun: Date?, now: Date) -> Bool {
        guard enabled else { return false }
        let reset = reading?.fiveResetAt
        if let reset, reset > now { return false }
        if let lastRun {
            if now.timeIntervalSince(lastRun) < minGap { return false }
            if let reset, lastRun >= reset { return false }
        }
        return true
    }

    /// 下次唤醒时间：窗口还没重置就是重置时间，否则马上。
    static func nextRun(reading: CodexQuotaReading?, lastRun: Date?, now: Date) -> Date {
        var next = now
        if let reset = reading?.fiveResetAt, reset > now { next = reset }
        if let lastRun { next = max(next, lastRun.addingTimeInterval(minGap)) }
        return next
    }

    static func arguments(workDir: URL) -> [String] {
        ["exec", "--skip-git-repo-check", "--color", "never", "-C", workDir.path,
         "-c", "model_reasoning_effort=\"low\"", prompt]
    }

    /// 找 codex 可执行文件，并给它一个能找到 node 的 PATH（菜单栏应用的环境里没有 shell 配置的 PATH）。
    static func locateCodex(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                            fileManager fm: FileManager = .default) -> (binary: URL, path: String)? {
        var dirs = [home.appendingPathComponent(".npm-global/bin").path, "/opt/homebrew/bin",
                    "/usr/local/bin", home.appendingPathComponent(".local/bin").path,
                    home.appendingPathComponent(".bun/bin").path]
        let nvm = home.appendingPathComponent(".nvm/versions/node")
        if let versions = try? fm.contentsOfDirectory(atPath: nvm.path) {
            dirs += versions.sorted().reversed().map { nvm.appendingPathComponent($0).appendingPathComponent("bin").path }
        }
        dirs += ["/usr/bin", "/bin"]
        for dir in dirs {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent("codex")
            if fm.isExecutableFile(atPath: candidate.path) {
                return (candidate, dirs.joined(separator: ":"))
            }
        }
        return nil
    }

    /// 跑一次 `codex exec`。返回是否成功、耗时和失败原因（不含令牌）。
    static func run(binary: URL, path: String, codexHome: URL, workDir: URL) -> (ok: Bool, seconds: Double, note: String?) {
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments(workDir: workDir)
        var env = ProcessInfo.processInfo.environment
        env["CODEX_HOME"] = codexHome.path
        env["PATH"] = path
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        let sink = Pipe()
        process.standardOutput = sink
        process.standardError = sink
        let started = Date()
        do { try process.run() } catch { return (false, 0, "无法启动 codex") } // l10n-ignore
        let deadline = started.addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        if process.isRunning {
            process.terminate()
            return (false, Date().timeIntervalSince(started), "超时") // l10n-ignore
        }
        let seconds = Date().timeIntervalSince(started)
        guard process.terminationStatus == 0 else {
            let tail = String(decoding: sink.fileHandleForReading.availableData.suffix(300), as: UTF8.self)
            return (false, seconds, "退出码 \(process.terminationStatus)" + (tail.isEmpty ? "" : "：" + tail.trimmingCharacters(in: .whitespacesAndNewlines))) // l10n-ignore
        }
        return (true, seconds, nil)
    }
}

extension CodexAccountStore {
    private var wakeURL: URL { storeRoot.appendingPathComponent("codex_wakeup.json") }
    private var wakeHomes: URL { storeRoot.appendingPathComponent("codex_wakeup_homes", isDirectory: true) }

    func loadWakeConfig() -> CodexWakeupConfig {
        guard let data = try? Data(contentsOf: wakeURL) else { return CodexWakeupConfig() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(CodexWakeupConfig.self, from: data)) ?? CodexWakeupConfig()
    }

    func saveWakeConfig(_ config: CodexWakeupConfig) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(config) else { return }
        try? FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? data.write(to: wakeURL, options: .atomic)
    }

    func setWake(_ id: String, enabled: Bool) {
        var config = loadWakeConfig()
        config.enabled[id] = enabled
        saveWakeConfig(config)
    }

    /// 唤醒一个账号并记录结果。`binary` 为 nil 时自动查找。同步阻塞，请在后台线程调用。
    @discardableResult
    func wake(_ id: String, now: Date = Date(),
              runner: (URL, URL, URL) -> (ok: Bool, seconds: Double, note: String?) = { b, h, w in
                  CodexWakeup.run(binary: b, path: CodexWakeup.locateCodex()?.path ?? "/usr/bin:/bin", codexHome: h, workDir: w)
              },
              binary: URL? = nil) -> CodexWakeupRecord {
        let email = list().first(where: { $0.id == id })?.email ?? id
        func finish(_ ok: Bool, _ seconds: Double, _ note: String?) -> CodexWakeupRecord {
            let record = CodexWakeupRecord(accountID: id, email: email, at: now, ok: ok, seconds: seconds, note: note)
            var config = loadWakeConfig()
            config.lastRunAt[id] = now
            config.history = Array(([record] + config.history).prefix(CodexWakeup.maxHistory))
            saveWakeConfig(config)
            return record
        }
        guard let binary = binary ?? CodexWakeup.locateCodex()?.binary else {
            return finish(false, 0, "没找到 codex 命令行") // l10n-ignore
        }
        let work = wakeHomes.appendingPathComponent("workspace", isDirectory: true)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        // 当前登录的账号：直接用真实的 codex 目录。
        if liveIdentity()?.id == id {
            let result = runner(binary, codexHome, work)
            return finish(result.ok, result.seconds, result.note)
        }
        // 其他账号：独立目录，跑完把可能更新过的令牌写回存档。
        guard let stored = authForQuota(id) else { return finish(false, 0, "找不到该账号的存档") } // l10n-ignore
        let home = wakeHomes.appendingPathComponent(id, isDirectory: true)
        let authFile = home.appendingPathComponent("auth.json")
        do {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try stored.write(to: authFile, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authFile.path)
        } catch { return finish(false, 0, "准备独立目录失败") } // l10n-ignore
        let result = runner(binary, home, work)
        if let after = try? Data(contentsOf: authFile), after != stored,
           CodexAccountStore.identity(fromAuth: after)?.id == id {
            try? writeStoredAuth(after, for: id)
        }
        try? FileManager.default.removeItem(at: authFile)
        return finish(result.ok, result.seconds, result.note)
    }
}

extension CodexWakeup {
    /// 浏览器授权要在本机 1455 端口收回调；被别的程序（比如另一个账号管理工具）占着就走不通。
    static func isLoginPortFree(_ port: UInt16 = 1455) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }

    /// 从 `codex login --device-auth` 的输出里取网址和一次性代码。
    static func parseDevicePrompt(_ output: String) -> (url: String, code: String)? {
        let clean = output.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
        guard let urlRange = clean.range(of: "https://[^\\s]+", options: .regularExpression),
              let codeRange = clean.range(of: "\\b[A-Z0-9]{4}-[A-Z0-9]{4,6}\\b", options: .regularExpression)
        else { return nil }
        return (String(clean[urlRange]), String(clean[codeRange]))
    }
}

extension CodexAccountStore {
    /// 添加账号：在独立目录里跑 `codex login`，授权完成后把登录存成账号。
    /// 浏览器授权（默认）会打开浏览器；1455 端口被占用时改用设备码授权，`onPrompt` 收到网址和一次性代码。
    /// 不碰 `~/.codex`，所以不会影响正在用的 Codex。同步阻塞，请在后台线程调用；`cancel` 返回 true 时中止。
    func addViaLogin(binary: URL? = nil, path: String? = nil, timeout: TimeInterval = 300,
                     deviceCode: Bool? = nil, onPrompt: ((String, String) -> Void)? = nil,
                     cancel: () -> Bool = { false }) throws -> CodexAccountRecord {
        let located = CodexWakeup.locateCodex()
        guard let bin = binary ?? located?.binary else { throw CodexAccountError.writeFailed }
        let home = storeRoot.appendingPathComponent("codex_wakeup_homes/login-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let useDevice = deviceCode ?? !CodexWakeup.isLoginPortFree()
        let process = Process()
        process.executableURL = bin
        process.arguments = useDevice ? ["login", "--device-auth"] : ["login"]
        var env = ProcessInfo.processInfo.environment
        env["CODEX_HOME"] = home.path
        env["PATH"] = path ?? located?.path ?? "/usr/bin:/bin"
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let lock = NSLock()
        var captured = "", prompted = false
        if useDevice {
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = String(decoding: handle.availableData, as: UTF8.self)
                lock.lock(); captured += chunk
                let found = prompted ? nil : CodexWakeup.parseDevicePrompt(captured)
                if found != nil { prompted = true }
                lock.unlock()
                if let found { onPrompt?(found.url, found.code) }
            }
        } else {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        try process.run()
        defer { pipe.fileHandleForReading.readabilityHandler = nil }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline && !cancel() { Thread.sleep(forTimeInterval: 0.3) }
        if process.isRunning { process.terminate(); throw CodexAccountError.noLiveLogin }
        guard process.terminationStatus == 0,
              let data = try? Data(contentsOf: home.appendingPathComponent("auth.json"))
        else { throw CodexAccountError.noLiveLogin }
        return try saveAuth(data)
    }
}
