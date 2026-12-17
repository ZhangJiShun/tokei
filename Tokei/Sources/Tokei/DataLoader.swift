import Foundation
import CryptoKit
import Darwin
import CZstd
import TokeiUpdateSecurity

/// 采集器的 Swift 侧入口：找到采集器、拉起 Python 进程、取回并整理 JSON，
/// 另外在本机直接读 Claude 桌面版的缓存拿额度（见文件下半部分的扩展）。
final class UsageFeedLoader {
    /// 一次采集器运行的结果。
    struct ScriptResult {
        var stdout: String
        var stderr: String
        var exitCode: Int32
        var elapsed: TimeInterval
        var timedOut: Bool
    }

    /// 完整刷新可能要建索引（首次或缓存失效后），给足时间。
    static let fullScanTimeout: TimeInterval = 600
    /// 日常刷新实测 1~2 秒、缓存失效时十几秒；超过这个时间就放弃这一轮，免得菜单栏数字冻结 10 分钟。
    static let routineScanTimeout: TimeInterval = 180

    /// 采集器位置：安装包里 `collector` 目录优先；开发时没有安装包，就用用户目录里的 tokei-collector.pyz。
    static var scriptPath: String = {
        if let resources = Bundle.main.resourcePath {
            let packaged = (resources as NSString).appendingPathComponent("collector")
            let entry = (packaged as NSString).appendingPathComponent("__main__.py")
            if FileManager.default.fileExists(atPath: entry) {
                mirrorCollectorToUserDir(resources)
                // App 和采集逻辑必须来自同一个安装包。用户目录里的 .pyz 是给独立命令行和其他设备用的，
                // 可能是别的版本写的，不能拿它顶替当前 App 的采集逻辑。
                return packaged
            }
        }
        return TokeiPaths.collectorScriptFile.path
    }()

    private static let lastUsageURL = TokeiPaths.lastUsageFile

    private static func mirrorCollectorToUserDir(_ resourceDir: String) {
        let mirrorTarget = TokeiPaths.tokeiDir()
        let release = Updater.releaseTag
        CollectorScriptInstaller.sync(resourceDir: resourceDir, userDir: mirrorTarget, bundledRelease: release)
    }

    // MARK: - 读取与解析

    static func loadSync() -> UsageSnapshot? { runScript() }

    /// 后台跑一轮完整采集，完成后回主线程。
    static func load(timeout: TimeInterval = fullScanTimeout, forceQuotaRefresh: Bool = false,
                     _ completion: @escaping (UsageSnapshot?) -> Void) {
        let env = forceQuotaRefresh ? ["TOKEI_FORCE_QUOTA_REFRESH": "1"] : [:]
        DispatchQueue.global(qos: .utility).async {
            let usage = runScript(timeout: timeout, extraEnv: env)
            DispatchQueue.main.async { completion(usage) }
        }
    }

    /// 跑采集器并把输出解析成 `Usage`；失败时返回 nil（界面继续显示旧数据）。
    static func runScript(args: [String] = ["--json", "--no-sync-snapshot"],
                          timeout: TimeInterval = fullScanTimeout,
                          extraEnv: [String: String] = [:]) -> UsageSnapshot? {
        let run = runScriptRaw(args: args, timeout: timeout, extraEnv: extraEnv)
        if run.timedOut || run.exitCode != 0 {
            fputs("Tokei script failed: exit=\(run.exitCode) timeout=\(run.timedOut)\n\(run.stderr)\n", stderr)
            return nil
        }
        let payload = Data(run.stdout.utf8)
        do {
            return try autoreleasepool {
                guard var raw = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return nil }
                // 先把采集器自报的错误记进日志，再去掉所有带下划线的内部键。
                if let problems = raw["_errors"] as? [String: Any], !problems.isEmpty {
                    let listing = problems.keys.sorted().map { "\($0)=\(problems[$0] ?? "")" }.joined(separator: "; ")
                    TokeiLog.error("collector", "reported errors: \(listing)")
                }
                for key in raw.keys where key.hasPrefix("_") { raw.removeValue(forKey: key) }
                if let claude = raw["claude"] as? [String: Any] {
                    ClaudeQuotaSelection.apply(to: &raw, native: scanClaudeQuota())
                    var merged = raw["claude"] as? [String: Any] ?? claude
                    normalizeClaudeQuota(&merged)
                    raw["claude"] = merged
                    ClaudeAccounts.attach(to: &raw)
                }
                let cleaned = try JSONSerialization.data(withJSONObject: raw)
                let usage = try UsageSnapshot.decode(from: cleaned)
                persistCachedUsage(cleaned)
                return usage
            }
        } catch {
            fputs("Tokei decode error: \(error)\n", stderr)
            return nil
        }
    }

    /// 启动时先用上次落盘的结果（或同步目录里本机设备的快照）顶上，不用等第一轮采集。
    static func loadCachedUsage() -> UsageSnapshot? {
        var sources = [lastUsageURL]
        if let sync = syncSnapshotURLForThisDevice() { sources.append(sync) }
        for url in sources {
            guard let bytes = try? Data(contentsOf: url),
                  var root = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else { continue }
            root = root.filter { !$0.key.hasPrefix("_") }
            if var claude = root["claude"] as? [String: Any] {
                normalizeClaudeQuota(&claude)
                root["claude"] = claude
            }
            guard let cleaned = try? JSONSerialization.data(withJSONObject: root),
                  var usage = try? UsageSnapshot.decode(from: cleaned) else { continue }
            if url != lastUsageURL { usage.opencodeStat.quotaSnapshot = nil }
            return usage
        }
        return nil
    }

    /// 同步目录里本机设备的快照文件；设备号含路径分隔符、控制字符等不安全内容时不用。
    private static func syncSnapshotURLForThisDevice() -> URL? {
        guard let config = SyncManager.loadConfig() else { return nil }
        let device = SyncManager.normalizedDeviceID(config.device_id)
        let unsafe = device.isEmpty || device == "." || device == ".." || device.count > 128
            || device.unicodeScalars.contains { $0.value < 32 || $0.value == 47 || $0.value == 92 }
        if unsafe { return nil }
        return URL(fileURLWithPath: SyncManager.resolvedSyncDir(config), isDirectory: true)
            .appendingPathComponent(device)
            .appendingPathExtension("json")
    }

    private static let persistLock = NSLock()
    private static var lastPersistedUsage: Data?

    /// 把本轮解析好的 JSON 落盘，下次启动先用它。
    private static func persistCachedUsage(_ data: Data) {
        persistLock.lock()
        defer { persistLock.unlock() }
        let target = lastUsageURL
        let fm = FileManager.default
        // 内容与上次写的一样、文件也还在：不重写（每轮约 180KB 的原子写），
        // 只更新修改时间，让 --quota-detail 的 60 秒复用窗口继续有效。
        if lastPersistedUsage == data, fm.fileExists(atPath: target.path) {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
            return
        }
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            lastPersistedUsage = data
        } catch {
            fputs("Tokei usage cache write failed: \(error)\n", stderr)
        }
    }

    private static func doubleValue(_ any: Any?) -> Double? { (any as? NSNumber)?.doubleValue }

    private static func intValue(_ any: Any?) -> Int? { (any as? NSNumber)?.intValue }

    /// 重新判断 Claude 三个窗口各自是否过期：没有读数的去掉过期标记，有读数的按重置时刻和读数年龄算。
    private static func normalizeClaudeQuota(_ claude: inout [String: Any]) {
        let now = Int(Date().timeIntervalSince1970)
        let readAt = intValue(claude["q_updated"])
        let maxAge = QuotaPolicy.claudeMaxAge(
            q5: doubleValue(claude["q5"]), q5Reset: intValue(claude["q5_reset"]),
            q7: doubleValue(claude["q7"]), q7Reset: intValue(claude["q7_reset"]),
            now: now
        )
        for key in ["q5", "q7", "qf"] {
            if doubleValue(claude[key]) == nil {
                claude[key + "_stale"] = nil
                continue
            }
            let reset = intValue(claude[key + "_reset"])
            claude[key + "_stale"] = QuotaPolicy.isWindowStale(updated: readAt, reset: reset, now: now, maxAge: maxAge)
        }
    }

    /// 本机读到的 Claude 额度，序列化成稳定排序的 JSON 文本，交给采集器当环境变量。
    private static func nativeClaudeQuotaJSON() -> String? {
        guard let quota = scanClaudeQuota(), JSONSerialization.isValidJSONObject(quota),
              let bytes = try? JSONSerialization.data(withJSONObject: quota, options: [.sortedKeys]) else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    // MARK: - 启动采集器进程

    /// 第一个能用的 python3；都没有就交给 /usr/bin/env 去找。
    private static let pythonPath: String = {
        let candidates = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
        return candidates.first { FileManager.default.fileExists(atPath: $0) } ?? "/usr/bin/env"
    }()

    /// 以 `python3 -m collector` 的方式运行采集器（包目录或 .pyz 都行）。字节码缓存放到
    /// ~/.tokei/cache/pycache：这个目录在 App 包外面，不会把 __pycache__ 写进 Contents/Resources
    /// 破坏签名（codesign: a sealed resource is missing or invalid），所以环境里即使设了
    /// PYTHONDONTWRITEBYTECODE 也照写，每轮刷新不必重新编译。不支持 pycache_prefix 的老 Python 不写缓存。
    /// 第一个参数是采集器路径，其余原样交给采集器。
    /// 第一句先把当前目录（`-c` 会把它放在 sys.path 最前面）去掉：同步时当前目录是同步仓库，
    /// 别的设备推上来的 json.py、runpy.py 之类会盖掉标准库被执行。sys 是内建模块、os 在解释器启动时已载入，不受影响。
    static let scriptLauncherPython = """
    import sys
    sys.path[:] = [p for p in sys.path if p not in ("", ".")]
    import os
    import runpy

    target = sys.argv[1]
    root = target if target.endswith(".pyz") else os.path.dirname(target)
    sys.argv = ["tokei-collector"] + sys.argv[2:]
    if sys.version_info >= (3, 8):
        sys.pycache_prefix = os.path.join(os.path.expanduser("~"), ".tokei", "cache", "pycache")
        sys.dont_write_bytecode = False
    else:
        sys.dont_write_bytecode = True
    sys.path.insert(0, root)
    runpy.run_module("collector", run_name="__main__", alter_sys=True)
    """

    /// 同步快照用的前置代码：App 读到的 Claude 额度作为第二个参数传进来，由它放进环境变量
    /// TOKEI_CLAUDE_QUOTA_JSON（同步层运行命令时会清理环境，不能靠继承）。
    static let syncSnapshotPython = """
    import sys
    sys.path[:] = [p for p in sys.path if p not in ("", ".")]
    import os

    claude_quota = sys.argv.pop(2)
    if claude_quota:
        os.environ["TOKEI_CLAUDE_QUOTA_JSON"] = claude_quota
    """ + "\n" + scriptLauncherPython

    /// 写同步快照的命令（采集器的 `--write-sync`）；设备名和同步目录由 App 直接给，盖过 config.json。
    static func syncSnapshotCommand(deviceID: String, syncDir: String) -> SyncCommand {
        let quota = nativeClaudeQuotaJSON() ?? ""
        let arguments = ["-c", syncSnapshotPython, scriptPath, quota,
                         "--write-sync", "--device-id", deviceID, "--sync-dir", syncDir]
        guard pythonPath == "/usr/bin/env" else {
            return SyncCommand(executable: pythonPath, arguments: arguments, supervisorExecutable: pythonPath)
        }
        return SyncCommand(executable: "/usr/bin/env", arguments: ["python3"] + arguments,
                           supervisorExecutable: "/usr/bin/env", supervisorArguments: ["python3"])
    }

    /// 主刷新、数据页、额度页、项目页、同步快照都会拉起采集器。各自并发跑，只会在 Python 的文件锁上
    /// 互相干等，而干等的时间也算进各自的超时，于是偶发「30 秒超时」。
    /// 这里排成一队依次跑：超时只从真正开跑算起，DeepSeek 解压副本也不会被两边同时准备。
    /// 调用方都在后台线程，排队不会卡界面。
    private static let collectorQueueLock = NSLock()

    static func runScriptRaw(args: [String] = ["--json", "--no-sync-snapshot"],
                             timeout: TimeInterval = 8,
                             extraEnv: [String: String] = [:]) -> ScriptResult {
        // 离屏截图带了假数据（--usage）时不能触发后台采集、读本机凭据或请求服务商。
        if RenderMode.offscreen && CommandLine.arguments.contains("--usage") {
            return ScriptResult(stdout: "", stderr: "Offscreen fixture: collection disabled",
                                exitCode: -1, elapsed: 0, timedOut: false)
        }
        collectorQueueLock.lock()
        defer { collectorQueueLock.unlock() }
        let deepSeekSessions = prepareDeepSeekHarnessSessions()

        let proc = Process()
        let launcherArgs = ["-c", scriptLauncherPython, scriptPath] + args
        if pythonPath == "/usr/bin/env" {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = ["python3"] + launcherArgs
        } else {
            proc.executableURL = URL(fileURLWithPath: pythonPath)
            proc.arguments = launcherArgs
        }
        proc.environment = collectorEnvironment(args: args, extraEnv: extraEnv, deepSeekDir: deepSeekSessions)
        let stdoutPipe = Pipe(), stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        let startedAt = Date()
        func elapsed() -> TimeInterval { Date().timeIntervalSince(startedAt) }
        do {
            try proc.run()
        } catch {
            return ScriptResult(stdout: "", stderr: error.localizedDescription, exitCode: -1,
                                elapsed: elapsed(), timedOut: false)
        }

        // 超时分三层处理，保证排队用的锁最终一定会放开：
        // 1. 到点先 SIGTERM，让采集器有机会收尾；
        // 2. 2 秒后还活着就 SIGKILL；
        // 3. SIGKILL 之后读管道最多再等 5 秒：采集器的子进程（ps、lsof 等）可能继承了管道，让读一直不返回，
        //    这时放弃读取直接按超时返回，后面的刷新不会被永久卡住。
        let timeoutFlag = CollectorTimeoutFlag()
        let watchdog = DispatchWorkItem {
            guard proc.isRunning else { return }
            timeoutFlag.set()
            proc.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)

        // stdout 和 stderr 各用一条线程读：先读完 stdout 再读 stderr 的话，采集器往 stderr 写满管道缓冲
        // （约 64KB）就会卡住，两边互等直到超时。
        let collected = CollectorPipeOutput()
        let drained = DispatchGroup()
        for (pipe, isStdout) in [(stdoutPipe, true), (stderrPipe, false)] {
            drained.enter()
            DispatchQueue.global(qos: .utility).async {
                collected.store(pipe.fileHandleForReading.readDataToEndOfFile(), stdout: isStdout)
                drained.leave()
            }
        }
        func text(_ data: Data) -> String { String(data: data, encoding: .utf8) ?? "" }
        if drained.wait(timeout: .now() + timeout + 7) == .timedOut {
            watchdog.cancel()
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            let (partialOut, partialErr) = collected.snapshot()
            return ScriptResult(stdout: text(partialOut),
                                stderr: text(partialErr) + "\nCollector pipes did not close after timeout; gave up waiting.",
                                exitCode: -1, elapsed: elapsed(), timedOut: true)
        }
        proc.waitUntilExit()
        watchdog.cancel()
        let (finalOut, finalErr) = collected.snapshot()
        return ScriptResult(stdout: text(finalOut), stderr: text(finalErr),
                            exitCode: proc.terminationStatus, elapsed: elapsed(),
                            timedOut: timeoutFlag.value)
    }

    /// 给采集器进程准备环境变量：继承当前环境，再按设置开关和本次参数增删。
    private static func collectorEnvironment(args: [String], extraEnv: [String: String],
                                             deepSeekDir: URL) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["TOKEI_DSH_DECOMPRESSED_DIR"] = deepSeekDir.path

        let grokHelper = GrokBotHelperManager.resolvedHelperURL()?.path
        env["TOKEI_GROK_BOT_HELPER"] = grokHelper
        let grokBlocked = grokHelper == nil || GrokBotHelperManager.isBackgroundAccessBlocked
        env["TOKEI_GROK_BOT_HELPER_BLOCKED"] = grokBlocked ? "1" : "0"

        env["TOKEI_CLAUDE_QUOTA_JSON"] = nativeClaudeQuotaJSON()

        // 设置里三个联网开关：关着就写 "0" 告诉采集器别联网；开着就清掉变量，免得残留的旧值误伤。
        let networkSwitches: [(variable: String, enabled: Bool)] = [
            ("TOKEI_CODEX_SUBSCRIPTION_LOOKUP", UserDefaults.standard.value(for: AppPreferences.codexSubscriptionLookupEnabled)),
            ("TOKEI_CODEX_LIVE_QUOTA", UserDefaults.standard.value(for: AppPreferences.codexLiveQuotaEnabled)),
            ("TOKEI_AUTO_PRICING", UserDefaults.standard.value(for: AppPreferences.autoPricingEnabled)),
        ]
        for entry in networkSwitches { env[entry.variable] = entry.enabled ? nil : "0" }

        // OpenCode Go 的额度只在普通整轮刷新里查，其他命令一律关掉。
        let isPlainRefresh = args.contains("--json") && args.allSatisfy { $0 == "--json" || $0 == "--no-sync-snapshot" }
        for name in ["TOKEI_OPENCODE_GO_API_KEY", "TOKEI_OPENCODE_GO_QUOTA",
                     "TOKEI_OPENCODE_GO_REQUIRES_OVERRIDE", "TOKEI_PROVIDER_KEYS_STDIN"] {
            env[name] = nil
        }
        if !isPlainRefresh { env["TOKEI_OPENCODE_GO_QUOTA"] = "0" }

        if !args.contains("--local-only") {
            env.merge(ProviderCredentialStore.environmentOverrides()) { _, override in override }
        }
        return env.merging(extraEnv) { _, extra in extra }
    }
}

/// 采集器超时标记：超时线程写、调用线程读，加锁避免数据竞争。
private final class CollectorTimeoutFlag {
    private let lock = NSLock()
    private var fired = false

    func set() {
        lock.lock()
        fired = true
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fired
    }
}

/// 两条读管道线程的结果；放弃等待时也能安全取到已读到的部分。
private final class CollectorPipeOutput {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()

    func store(_ data: Data, stdout: Bool) {
        lock.lock()
        if stdout { out = data } else { err = data }
        lock.unlock()
    }

    func snapshot() -> (Data, Data) {
        lock.lock()
        defer { lock.unlock() }
        return (out, err)
    }
}

// MARK: - Claude 桌面版缓存里的额度读数
//
// 桌面版每次请求「组织/…/usage」，响应会以 zstd 压缩的形式留在它的网络缓存里。
// 这里直接读缓存拿到最新读数。首次全量找一遍，之后只看有变化的文件，并复用最近一次有效的那份。

extension UsageFeedLoader {
    /// 缓存目录里的一个文件（只记扫描要用的信息）。
    fileprivate struct CacheFile {
        let location: String
        let mtime: TimeInterval
        let byteCount: Int

        var url: URL { URL(fileURLWithPath: location) }

        /// 路径 + 修改时间 + 大小：同一秒内的多个文件靠它区分是否已见过。
        var fingerprint: String { "\(location)|\(mtime.bitPattern)|\(byteCount)" }
    }

    /// 上一次选中的那份读数来自哪个缓存文件。
    fileprivate struct ScanPick: Codable, Equatable {
        var location: String
        var mtime: TimeInterval
        var byteCount: Int

        private enum CodingKeys: String, CodingKey {
            case location = "path", mtime = "modified", byteCount = "size"
        }
    }

    /// 解析出的一份额度读数：5 小时、7 天、Fable 周三个窗口，加读取时间和所属账号。
    fileprivate struct UsageReading: Codable, Equatable {
        var fiveHour: Double?
        var fiveHourReset: Int?
        var sevenDay: Double?
        var sevenDayReset: Int?
        var fable: Double?
        var fableReset: Int?
        var readAt: Int
        /// 这条读数属于哪个账号（请求地址里的组织 ID）；旧状态文件里没有。
        var org: String?

        private enum CodingKeys: String, CodingKey {
            case fiveHour = "q5", fiveHourReset = "q5Reset", sevenDay = "q7", sevenDayReset = "q7Reset"
            case fable = "qf", fableReset = "qfReset", readAt = "updated", org
        }
    }

    /// 扫描的持久化状态。版本不一致就整个丢掉从头来过。
    fileprivate struct ScanState: Codable, Equatable {
        var version: Int = 3
        var pick: ScanPick?
        var reading: UsageReading?
        /// 上次扫到的最新修改时间；比它新的文件才需要重新看。
        var watermark: TimeInterval = -1
        /// 与水位线同一时刻的文件指纹，避免同一秒内新写的文件被漏掉。
        var boundary: [String] = []
        var lastFullScan: Int = 0

        private enum CodingKeys: String, CodingKey {
            case version, pick = "candidate", reading = "snapshot"
            case watermark = "scanModified", boundary = "scanBoundary", lastFullScan
        }
    }

    // 读数过期、全量重扫的时间口径（秒）
    private static let claudeQuotaStaleTTL = 1_800
    private static let claudeQuotaFullScanInterval = 21_600
    private static let claudeQuotaRetryScanInterval = 300
    private static let claudeCacheFileLimit = 16_777_216
    /// 缓存文件的修改时间超过「现在加 5 分钟」就视为时钟错乱（真机上出现过落在 2037 年的文件）。
    /// 若把它记成水位线，之后真正的新文件都比它旧，增量扫描就再也看不到新内容了。
    /// 所以这类文件按不存在处理，既不解析也不影响水位线；口径与采集器的 _CLAUDE_QUOTA_FUTURE_SKEW 一致。
    private static let claudeQuotaFutureSkew = TimeInterval(300)
    private static let claudeQuotaScanLock: NSLock = NSLock()
    private static let zstdMagic = Data([UInt8]([0x28, 0xb5, 0x2f, 0xfd]))

    private static var claudeQuotaStateURL: URL { TokeiPaths.claudeQuotaSwiftCacheFile }

    /// 列出缓存目录里候选文件（名字以 `_0` 结尾的普通文件），新的在前；同一时刻按路径倒序。
    ///
    /// 缓存目录有两万多个文件，每次刷新都要列一遍。逐个建 URL、读资源属性、解析软链接要几百毫秒，
    /// 曾是 App 空闲时 CPU 的大头，所以这里只解析一次目录，文件用 lstat 读修改时间和大小。
    /// 时间按 Foundation 的换算方式（先减到 2001 年参考时间再加纳秒）算，和以前读出的值逐位一致，
    /// 已存的额度状态里的指纹照样对得上。
    /// 用 opendir/readdir 直接拿名字，只对 `_0` 结尾的条目调 fstatat（不建 NSURL）。目录的修改时间只反映
    /// 增删、不反映文件被原地改写，而下游靠文件修改时间和大小判断新旧，所以不能按目录修改时间复用结果。
    private static func claudeCacheRecords() -> [CacheFile] {
        let desktopCacheSubpath = "Library/Application Support/Claude/Cache/Cache_Data"
        let customDir = ProcessInfo.processInfo.environment["TOKEI_CLAUDE_CACHE_DIR"] ?? ""
        let root = customDir.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(desktopCacheSubpath)
            : URL(fileURLWithPath: NSString(string: customDir).expandingTildeInPath)
        guard let handle = opendir(root.path) else { return [] }
        defer { closedir(handle) }
        let handleFD = dirfd(handle)
        let resolvedRoot = root.resolvingSymlinksInPath().path
        var found: [CacheFile] = []
        while let entry = readdir(handle) {
            let length = Int(entry.pointee.d_namlen)
            // 名字以 "_0" 结尾、且不是隐藏文件
            let matches: Bool = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: UInt8.self, capacity: length + 1) { bytes in
                    length >= 2 && bytes[0] != 0x2E && bytes[length - 2] == 0x5F && bytes[length - 1] == 0x30
                }
            }
            if !matches { continue }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: length + 1) { String(cString: $0) }
            }
            var fullPath = resolvedRoot + "/" + name
            var attrs = stat()
            guard fstatat(handleFD, name, &attrs, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            if attrs.st_mode & S_IFMT == S_IFLNK {
                fullPath = URL(fileURLWithPath: fullPath).resolvingSymlinksInPath().path
                guard stat(fullPath, &attrs) == 0 else { continue }
            }
            guard attrs.st_mode & S_IFMT == S_IFREG else { continue }
            let seconds = Double(attrs.st_mtimespec.tv_sec) - 978_307_200 + Double(attrs.st_mtimespec.tv_nsec) * 1.0e-9
            let stamp = Date(timeIntervalSinceReferenceDate: seconds).timeIntervalSince1970
            found.append(CacheFile(location: fullPath, mtime: stamp, byteCount: Int(attrs.st_size)))
        }
        return found.sorted { lhs, rhs in
            lhs.mtime == rhs.mtime ? lhs.location > rhs.location : lhs.mtime > rhs.mtime
        }
    }

    private static func loadClaudeQuotaState() -> ScanState {
        // 版本号跟采集器的状态文件格式走；不一致就从头来过
        guard let bytes = try? Data(contentsOf: claudeQuotaStateURL),
              let stored = try? JSONDecoder().decode(ScanState.self, from: bytes),
              stored.version == 3 else { return ScanState() }
        return stored
    }

    private static func saveClaudeQuotaState(_ state: ScanState) {
        let target = claudeQuotaStateURL
        let outcome = Result<Void, Error> {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(state).write(to: target, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        }
        if case .failure(let problem) = outcome {
            fputs("Tokei Claude quota cache write failed: \(problem)\n", stderr)
        }
    }

    /// 读缓存文件，找出其中 zstd 压缩的部分并解开；文件过大、为空或不是压缩内容时返回 nil。
    /// `raw`（压缩段之前还有请求头，里面能找到组织 ID 等线索）也一并交给调用方。
    /// `accepting` 先看一眼未解压的原文，不合格就不去解压（缓存目录里绝大多数文件都不相关）。
    private static func readCompressedBody(_ file: CacheFile,
                                           accepting: (Data) -> Bool = { _ in true }) -> (raw: Data, body: Data)? {
        guard file.byteCount > 0, file.byteCount <= claudeCacheFileLimit,
              let raw = try? Data(contentsOf: file.url, options: .mappedIfSafe),
              accepting(raw),
              let frameStart = raw.range(of: zstdMagic)?.lowerBound,
              let body = zstdDecompress(Data(raw[frameStart...])) else { return nil }
        return (raw, body)
    }

    /// 只有「组织/…/usage」这个请求的缓存才是额度读数；解析出三个窗口，一个都没有就当不是。
    private static func parseClaudeQuota(_ file: CacheFile) -> UsageReading? {
        guard let (raw, body) = readCompressedBody(file, accepting: {
            $0.range(of: Data("organizations/".utf8)) != nil && $0.range(of: Data("/usage".utf8)) != nil
        }), let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }

        func section(_ name: String) -> [String: Any] { json[name] as? [String: Any] ?? [:] }
        // Fable 的周额度放在 limits 数组里：类型是 weekly_scoped，且作用范围的模型显示名是 Fable
        let limitEntries = json["limits"] as? [[String: Any]] ?? []
        let fableEntry = limitEntries.first(where: { entry in
            guard entry["kind"] as? String == "weekly_scoped",
                  let model = (entry["scope"] as? [String: Any])?["model"] as? [String: Any],
                  let label = model["display_name"] as? String else { return false }
            return label.caseInsensitiveCompare("Fable") == .orderedSame
        }) ?? [:]
        let fiveHour = section("five_hour"), sevenDay = section("seven_day")

        let fiveValue = doubleValue(fiveHour["utilization"])
        let sevenValue = doubleValue(sevenDay["utilization"])
        let fableValue = doubleValue(fableEntry["percent"])
        if fiveValue == nil && sevenValue == nil && fableValue == nil { return nil }
        return UsageReading(
            fiveHour: fiveValue, fiveHourReset: isoToEpoch(fiveHour["resets_at"] as? String),
            sevenDay: sevenValue, sevenDayReset: isoToEpoch(sevenDay["resets_at"] as? String),
            fable: fableValue, fableReset: isoToEpoch(fableEntry["resets_at"] as? String),
            readAt: Int(file.mtime),
            org: ClaudeAccounts.organizationID(in: raw)
        )
    }

    private static func accountObservation(_ reading: UsageReading) -> ClaudeAccountObservation? {
        guard let org = reading.org else { return nil }
        return ClaudeAccountObservation(
            org: org, q5: reading.fiveHour, q5Reset: reading.fiveHourReset,
            q7: reading.sevenDay, q7Reset: reading.sevenDayReset,
            qf: reading.fable, qfReset: reading.fableReset, updated: reading.readAt)
    }

    private static func parseClaudeSubscription(_ file: CacheFile)
        -> (org: String, details: ClaudeSubscriptionDetails, updated: Int)? {
        guard let (raw, body) = readCompressedBody(file, accepting: { ClaudeAccounts.subscriptionOrganizationID(in: $0) != nil }),
              let org = ClaudeAccounts.subscriptionOrganizationID(in: raw),
              let details = ClaudeSubscriptionLogic.parseDetailsJSON(body) else { return nil }
        return (org, details, Int(file.mtime))
    }

    /// 每个账号只留修改时间最新的那条订阅详情，并登记到账号记录里。
    private static func noteClaudeSubscriptions(in files: [CacheFile]) {
        var latest: [String: (details: ClaudeSubscriptionDetails, updated: Int)] = [:]
        for file in files {
            guard let found = parseClaudeSubscription(file) else { continue }
            if let existing = latest[found.org], existing.updated >= found.updated { continue }
            latest[found.org] = (found.details, found.updated)
        }
        for (org, entry) in latest {
            ClaudeAccounts.observeSubscription(org: org, details: entry.details, updated: entry.updated)
        }
    }

    /// 一轮最多看多少个新缓存文件来找「桌面版正在用哪个账号」。
    private static let claudeActiveScanLimit = 300

    /// 从比上次记下的请求更新的缓存文件里（从新到旧）找桌面版最近一次请求用的账号；
    /// 再往旧看，同一账号连续请求里最早的那条，就是它这次开始使用的时间（换号时间线用）。
    /// 不沿用额度扫描的「新文件」边界：升级后第一次运行时，那条边界已经越过了刚换号的那批请求。
    private static func noteClaudeActiveAccount(files: [CacheFile]) {
        let alreadySeen = ClaudeAccounts.load().activeSeen
        var run: (org: String, latest: Int, earliest: Int)?
        let fresh = files.prefix(while: { Int($0.mtime) > alreadySeen }).prefix(claudeActiveScanLimit)
        for file in fresh {
            guard file.byteCount > 0, file.byteCount <= claudeCacheFileLimit,
                  let reader = try? FileHandle(forReadingFrom: file.url) else { continue }
            let head = (try? reader.read(upToCount: 4096)) ?? nil
            try? reader.close()
            guard let head, let org = ClaudeAccounts.requestOrganizationID(in: head) else { continue }
            let stamp = Int(file.mtime)
            guard run != nil else {
                run = (org, stamp, stamp)
                continue
            }
            if run?.org != org { break }
            run?.earliest = stamp
        }
        if let run { ClaudeAccounts.observeActive(org: run.org, at: run.latest, since: run.earliest) }
    }

    /// 升级后首次扫描时若已有账号缺订阅元数据，补扫一次（本进程内只触发一次，免得长期缺某项时每分钟全扫缓存）。
    private static var didInitialSubscriptionScan = false

    /// 去缓存里找「别的账号」的读数和订阅详情：从新到旧看一批文件，每个账号只留最新一条。
    /// 平时只靠当前读数记账，账号换走后就看不到它了；这里隔几小时补一次，启动后第一次发现有账号缺订阅信息时也补扫。
    private static func discoverClaudeAccounts(files: [CacheFile], now: Int) {
        let registry = ClaudeAccounts.load()
        let lacksSubscription = !didInitialSubscriptionScan
            && registry.accounts.values.contains { $0.subscriptionUpdated == nil || $0.billingType == nil }
        guard lacksSubscription || now - registry.lastDiscovery >= ClaudeAccounts.discoveryInterval else { return }
        didInitialSubscriptionScan = true
        var readings: [String: ClaudeAccountObservation] = [:]
        var subscriptions: [String: (details: ClaudeSubscriptionDetails, updated: Int)] = [:]
        for file in files.prefix(ClaudeAccounts.discoveryFileLimit) {
            if let reading = parseClaudeQuota(file), let observation = accountObservation(reading) {
                if (readings[observation.org]?.updated ?? Int.min) < observation.updated {
                    readings[observation.org] = observation
                }
            } else if let sub = parseClaudeSubscription(file) {
                if (subscriptions[sub.org]?.updated ?? Int.min) < sub.updated {
                    subscriptions[sub.org] = (sub.details, sub.updated)
                }
            }
        }
        ClaudeAccounts.observe(Array(readings.values), discoveredAt: now)
        for (org, sub) in subscriptions {
            ClaudeAccounts.observeSubscription(org: org, details: sub.details, updated: sub.updated)
        }
        ClaudeAccounts.syncLocalCLIBillingMetadata()
    }

    /// 把一份读数转成界面和同步层用的字典（q5/q7/qf、各自的重置时刻和过期标记）。
    private static func claudeQuotaDictionary(_ reading: UsageReading, now: Int) -> [String: Any] {
        var result: [String: Any] = ["q_updated": reading.readAt]
        if let org = reading.org, !org.isEmpty {
            result["_identity"] = SHA256.hash(data: Data(org.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        // 读数来源太旧（或时钟跑到未来）时，三个窗口一起算过期；各自的窗口过了重置时刻也算过期
        let age = now - reading.readAt
        let sourceIsStale = age > claudeQuotaStaleTTL || age < -300
        let windows: [(key: String, value: Double?, reset: Int?)] = [
            ("q5", reading.fiveHour, reading.fiveHourReset),
            ("q7", reading.sevenDay, reading.sevenDayReset),
            ("qf", reading.fable, reading.fableReset),
        ]
        for window in windows {
            if let value = window.value { result[window.key] = value }
            if let reset = window.reset { result[window.key + "_reset"] = reset }
            let resetPassed = (window.reset ?? Int.max) <= now
            result[window.key + "_stale"] = window.value != nil && (sourceIsStale || resetPassed)
        }
        return result
    }

    // 缓存目录两万多个文件，扫一遍要几百毫秒；一次刷新要用两遍，面板开着时 10 秒刷新一次。
    // 而这份额度要等 Claude 桌面版自己刷新才会变（几分钟一次），所以 60 秒内直接复用上次的结果；
    // 当 FSEvents 监听在运行、且没收到任何 `*_0` 写入事件时，进一步跳过目录遍历，只重算随时间变化的过期标记和命令行兜底。
    private static let claudeQuotaScanReuse = TimeInterval(60)
    private static let claudeWatcherRescanInterval = 600
    private static var lastClaudeQuotaScan: (when: Date, result: [String: Any]?)?
    /// 单独一把小锁：要作废复用的一方（主线程）不能去等正在进行的扫描（那把锁一拿就是几百毫秒）。
    private static let claudeQuotaReuseLock = NSLock()
    private static var claudeQuotaReuseInvalidated = false
    private static var claudeCacheWatcherActive = false
    private static var claudeCacheWriteGeneration: UInt64 = 0
    private static var scannedClaudeCacheGeneration: UInt64 = 0
    private static var lastClaudeSnapshotMeta: (reading: UsageReading?, discoveryAt: Int)?

    /// 看到 Claude 换号时调用：下一轮扫描不复用 60 秒内的结果。
    static func invalidateClaudeQuotaScanReuse() {
        claudeQuotaReuseLock.lock()
        claudeQuotaReuseInvalidated = true
        claudeCacheWriteGeneration &+= 1
        claudeQuotaReuseLock.unlock()
    }

    /// 监听到缓存目录有新的写入。
    static func noteClaudeCacheWrite() {
        claudeQuotaReuseLock.lock()
        claudeCacheWriteGeneration &+= 1
        claudeQuotaReuseLock.unlock()
    }

    static func setClaudeCacheWatcherActive(_ active: Bool) {
        claudeQuotaReuseLock.lock()
        // 监听刚接上时先强制完整核对一次，确立基线。
        if active && !claudeCacheWatcherActive { claudeCacheWriteGeneration &+= 1 }
        claudeCacheWatcherActive = active
        claudeQuotaReuseLock.unlock()
    }

    /// 取当前 Claude 额度读数：能复用就复用，否则扫一遍缓存。结果里已合并命令行读数。
    static func scanClaudeQuota(now: Date = Date()) -> [String: Any]? {
        claudeQuotaScanLock.withLock { scanClaudeQuotaSerialized(now: now) }
    }

    private static func scanClaudeQuotaSerialized(now: Date) -> [String: Any]? {
        claudeQuotaReuseLock.lock()
        let invalidated = claudeQuotaReuseInvalidated
        claudeQuotaReuseInvalidated = false
        let watcherActive = claudeCacheWatcherActive
        let writeGeneration = claudeCacheWriteGeneration
        claudeQuotaReuseLock.unlock()
        if !invalidated, let last = lastClaudeQuotaScan {
            let age = now.timeIntervalSince(last.when)
            if (0..<claudeQuotaScanReuse).contains(age) { return last.result }
        }
        let usesCustomDir = !(ProcessInfo.processInfo.environment["TOKEI_CLAUDE_CACHE_DIR"] ?? "").isEmpty
        let nowEpoch = Int(now.timeIntervalSince1970)
        // 监听在跑、缓存目录没有新写入、上次完整核对不久：只重算过期标记，不遍历目录。
        if !invalidated, watcherActive, !usesCustomDir,
           writeGeneration == scannedClaudeCacheGeneration,
           let meta = lastClaudeSnapshotMeta,
           nowEpoch - meta.discoveryAt < min(ClaudeAccounts.discoveryInterval, claudeWatcherRescanInterval) {
            let desktop = meta.reading.map { claudeQuotaDictionary($0, now: nowEpoch) }
            let merged = combineClaudeQuotaWithCLI(desktopQuota: desktop, nowEpoch: nowEpoch)
            lastClaudeQuotaScan = (now, merged)
            return merged
        }
        let scanned = scanClaudeQuotaNow(now: now, capturedWriteGen: writeGeneration)
        lastClaudeQuotaScan = (now, scanned)
        return scanned
    }

    /// 真正扫一遍：先试变化过的文件；没有再试上次选中的文件；仍没有、且到了时间或选中的文件失效，才全量找。
    private static func scanClaudeQuotaNow(now: Date, capturedWriteGen: UInt64) -> [String: Any]? {
        autoreleasepool {
            let nowEpoch = Int(now.timeIntervalSince1970)
            let horizon = now.timeIntervalSince1970 + claudeQuotaFutureSkew
            let records = claudeCacheRecords().filter { $0.mtime <= horizon }
            var byPath: [String: CacheFile] = [:]
            for file in records { byPath[file.location] = file }
            let original = loadClaudeQuotaState()
            var state = original
            let firstEverScan = state.watermark < 0
            let sameInstantSeen = Set(state.boundary)
            let changed = records.filter {
                $0.mtime > state.watermark
                    || ($0.mtime == state.watermark && !sameInstantSeen.contains($0.fingerprint))
            }
            noteClaudeActiveAccount(files: records)
            if !changed.isEmpty { noteClaudeSubscriptions(in: Array(changed.prefix(200))) }

            var inspected = Set<String>()
            var selected: (CacheFile, UsageReading)?
            func inspect(_ file: CacheFile) -> (CacheFile, UsageReading)? {
                inspected.insert(file.location)
                guard let reading = parseClaudeQuota(file) else { return nil }
                return (file, reading)
            }

            for file in changed {
                if let hit = inspect(file) {
                    selected = hit
                    break
                }
            }

            // 没从新文件里读到：看上次选中的文件还在不在、有没有被改过。
            var pickInvalid = false
            if selected == nil, let pick = state.pick {
                if let file = byPath[pick.location] {
                    if file.mtime != pick.mtime || file.byteCount != pick.byteCount {
                        if !inspected.contains(file.location) { selected = inspect(file) }
                        pickInvalid = selected == nil
                    }
                } else {
                    pickInvalid = true
                }
            }

            let desktop = finishClaudeQuotaScan(
                files: records, original: original, state: &state, selected: &selected,
                inspected: &inspected, pickInvalid: pickInvalid, firstEverScan: firstEverScan,
                nowEpoch: nowEpoch)
            scannedClaudeCacheGeneration = capturedWriteGen
            lastClaudeSnapshotMeta = (state.reading, nowEpoch)
            return combineClaudeQuotaWithCLI(desktopQuota: desktop, nowEpoch: nowEpoch)
        }
    }

    /// 客户端缓存里没有新读数时，改用自动唤醒读取器写进账号记录的命令行读数（本函数自己不联网）；
    /// 两边都有就取更新的那份。
    private static func combineClaudeQuotaWithCLI(desktopQuota: [String: Any]?, nowEpoch: Int) -> [String: Any]? {
        let desktopIsFresh = hasFreshClaudeCoreQuota(desktopQuota)
        let cliSnapshot = desktopIsFresh ? nil : ClaudeAccounts.freshestCLISnapshot(from: ClaudeAccounts.load(), now: nowEpoch)
        guard let cli = cliSnapshot else { return desktopQuota }
        guard let desktopQuota else { return cli }
        let desktopTime = intValue(desktopQuota["q_updated"]) ?? 0
        let cliTime = intValue(cli["q_updated"]) ?? 0
        return cliTime >= desktopTime ? cli : desktopQuota
    }

    /// 5 小时和 7 天两个核心窗口都有读数、且都没过期，才算新鲜。
    private static func hasFreshClaudeCoreQuota(_ quota: QuotaDictionary?) -> Bool {
        guard let current = quota else { return false }
        return ["q5", "q7"].allSatisfy { key in
            doubleValue(current[key]) != nil && current[key + "_stale"] as? Bool != true
        }
    }

    /// 扫描收尾：必要时全量找一遍，更新并保存状态，登记账号，产出字典。
    private typealias QuotaDictionary = [String: Any]

    private static func finishClaudeQuotaScan(
        files: [CacheFile],
        original: ScanState,
        state: inout ScanState,
        selected: inout (CacheFile, UsageReading)?,
        inspected tried: inout Set<String>,
        pickInvalid: Bool,
        firstEverScan: Bool,
        nowEpoch epoch: Int
    ) -> QuotaDictionary? {
        if firstEverScan { state.lastFullScan = epoch }
        let rescanEvery = state.reading == nil ? claudeQuotaRetryScanInterval : claudeQuotaFullScanInterval
        let dueForFullScan = pickInvalid || epoch - state.lastFullScan >= rescanEvery
        if selected == nil && dueForFullScan {
            for file in files where !tried.contains(file.location) {
                tried.insert(file.location)
                if let reading = parseClaudeQuota(file) {
                    selected = (file, reading)
                    break
                }
            }
            state.lastFullScan = epoch
        }

        if let (file, reading) = selected {
            state.pick = ScanPick(location: file.location, mtime: file.mtime, byteCount: file.byteCount)
            state.reading = reading
        } else if pickInvalid {
            state.pick = nil
        }

        if let newest = files.first {
            state.watermark = newest.mtime
            state.boundary = files.prefix { $0.mtime == newest.mtime }.map(\.fingerprint)
        } else {
            state.watermark = 0
            state.boundary = []
        }
        if !(state == original) { saveClaudeQuotaState(state) }
        guard let reading = state.reading else { return nil }
        if let observation = accountObservation(reading) { ClaudeAccounts.observe([observation]) }
        discoverClaudeAccounts(files: files, now: epoch)
        return claudeQuotaDictionary(reading, now: epoch)
    }

    /// 解析 ISO 8601 时间（先试带毫秒的写法，再试不带毫秒的）。
    private static func isoToEpoch(_ text: String?) -> Int? {
        guard let text else { return nil }
        let parser = ISO8601DateFormatter()
        let variants: [ISO8601DateFormatter.Options] = [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]]
        for options in variants {
            parser.formatOptions = options
            if let date = parser.date(from: text) { return Int(date.timeIntervalSince1970) }
        }
        return nil
    }
}

// MARK: - zstd 解压与 DeepSeek Harness 会话副本

extension UsageFeedLoader {
    private static let deepSeekPreparationLock = NSLock()
    private static let deepSeekMaxDecompressedSize = 2 * 1024 * 1024 * 1024

    /// 某个 `.jsonl.zstd` 源文件的指纹：改过就重新解压。
    fileprivate struct DeepSeekSourceSignature: Codable, Equatable {
        var modified: TimeInterval
        var size: Int
    }

    /// 解开单个 zstd 帧（Claude 缓存文件里只有一帧）。解出来超过 16 MB 的一律不要。
    fileprivate static func zstdDecompress(_ src: Data) -> Data? {
        let ceiling = 16 * 1024 * 1024
        return src.withUnsafeBytes { buffer -> Data? in
            let compressedSize = ZSTD_findFrameCompressedSize(buffer.baseAddress, src.count)
            guard ZSTD_isError(compressedSize) == 0 else { return nil }
            let declared = ZSTD_getFrameContentSize(buffer.baseAddress, compressedSize)
            let isDeclared = declared != ZSTD_CONTENTSIZE_ERROR && declared != ZSTD_CONTENTSIZE_UNKNOWN
            if isDeclared && declared > UInt64(ceiling) { return nil }
            // 帧头没写原始大小时，按压缩后的 20 倍估一个缓冲区
            let room = isDeclared ? Int(declared) : min(max(compressedSize * 20, 4096), ceiling)
            guard room > 0, room <= ceiling else { return nil }
            var decoded = [UInt8](repeating: 0, count: room)
            let produced = ZSTD_decompress(&decoded, room, buffer.baseAddress, compressedSize)
            guard ZSTD_isError(produced) == 0 else { return nil }
            return Data(decoded.prefix(produced))
        }
    }

    /// 解开由多个 zstd 帧首尾相接组成的数据；任何一帧有问题、或总大小超过上限就返回 nil。
    private static func zstdDecompressFrames(_ blob: Data) -> Data? {
        if blob.isEmpty { return Data() }
        var joined = Data()
        var cursor = 0
        let ok = blob.withUnsafeBytes { bytes -> Bool in
            guard let base = bytes.baseAddress else { return false }
            while cursor < blob.count {
                let frame = base.advanced(by: cursor)
                let left = blob.count - cursor
                let frameLength = ZSTD_findFrameCompressedSize(frame, left)
                guard ZSTD_isError(frameLength) == 0, frameLength > 0, frameLength <= left else { return false }
                let declared = ZSTD_getFrameContentSize(frame, frameLength)
                let room: Int
                switch declared {
                case ZSTD_CONTENTSIZE_ERROR:
                    return false
                case ZSTD_CONTENTSIZE_UNKNOWN:
                    room = min(max(frameLength * 64, 64 * 1024), 64 * 1024 * 1024)
                default:
                    guard declared <= UInt64(deepSeekMaxDecompressedSize) else { return false }
                    room = max(Int(declared), 1)
                }
                guard joined.count <= deepSeekMaxDecompressedSize - room else { return false }
                var decoded = [UInt8](repeating: 0, count: room)
                let produced = ZSTD_decompress(&decoded, room, frame, frameLength)
                guard ZSTD_isError(produced) == 0 else { return false }
                joined.append(contentsOf: decoded.prefix(produced))
                cursor += frameLength
            }
            return cursor == blob.count
        }
        return ok ? joined : nil
    }

    private static var deepSeekCacheURL: URL { TokeiPaths.dshDecompressedDir }

    private static var lastDeepSeekCheck: (path: String, checkedAt: Date, rootMtime: Date?)?
    private static var lastDeepSeekSweep: Date?

    /// DeepSeek Harness 把会话存成 `.jsonl.zstd`，采集器读不了压缩文件，所以这里把新增或改过的解压到
    /// 私有缓存目录，再清掉源文件已不存在的副本。返回缓存目录（没装 Harness 时也返回，但什么都不做）。
    @discardableResult private static func prepareDeepSeekHarnessSessions() -> URL {
        deepSeekPreparationLock.withLock { prepareDeepSeekWhileLocked() }
    }

    private static func prepareDeepSeekWhileLocked() -> URL {
        let disk = FileManager.default
        let customRoot = ProcessInfo.processInfo.environment["TOKEI_DSH_DIR"] ?? ""
        let sourceRoot = (customRoot.isEmpty
            ? disk.homeDirectoryForCurrentUser.appendingPathComponent(".dsh/sessions", isDirectory: true)
            : URL(fileURLWithPath: NSString(string: customRoot).expandingTildeInPath, isDirectory: true)
        ).standardizedFileURL
        let outputRoot = deepSeekCacheURL
        // 没装 DeepSeek Harness（或目录暂时不在，比如外置盘没挂载）：什么都不做，
        // 不建空缓存目录，也不动已有副本；采集器自己会判断目录是否存在。
        var isFolder: ObjCBool = false
        guard disk.fileExists(atPath: sourceRoot.path, isDirectory: &isFolder), isFolder.boolValue else {
            return outputRoot
        }
        let now = Date()
        let rootMtime = (try? disk.attributesOfItem(atPath: sourceRoot.path))?[.modificationDate] as? Date
        // 同一目录 10 秒内且根目录没变，就不重新核对。
        if let last = lastDeepSeekCheck, last.path == sourceRoot.path, last.rootMtime == rootMtime,
           now.timeIntervalSince(last.checkedAt) < 10 {
            return outputRoot
        }
        lastDeepSeekCheck = (sourceRoot.path, now, rootMtime)
        let ownerOnlyDir: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try? disk.createDirectory(at: outputRoot, withIntermediateDirectories: true, attributes: ownerOnlyDir)
        let manifestURL = outputRoot.appendingPathComponent("manifest.json", isDirectory: false)
        var previous: [String: DeepSeekSourceSignature] = [:]
        if let saved = try? Data(contentsOf: manifestURL),
           let known = try? JSONDecoder().decode([String: DeepSeekSourceSignature].self, from: saved) {
            previous = known
        }

        let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        guard let walker = disk.enumerator(at: sourceRoot, includingPropertiesForKeys: Array(resourceKeys),
                                         options: [.skipsHiddenFiles]) else { return outputRoot }
        /// 把源文件的相对路径变成缓存里副本的位置（去掉 `.zstd`），不在缓存目录内就不要。
        func copyLocation(for relative: String) -> URL? {
            let target = outputRoot.appendingPathComponent(String(relative.dropLast(".zstd".count))).standardizedFileURL
            return target.path.hasPrefix(outputRoot.path + "/") ? target : nil
        }
        let rootPath = sourceRoot.path
        let sourcePrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        var current: [String: DeepSeekSourceSignature] = [:]
        for case let file as URL in walker {
            guard file.path.hasSuffix(".jsonl.zstd"),
                  file.standardizedFileURL.path.hasPrefix(sourcePrefix),
                  let values = try? file.resourceValues(forKeys: resourceKeys),
                  values.isRegularFile ?? false,
                  let changedAt = values.contentModificationDate,
                  let bytes = values.fileSize else { continue }
            let relative = String(file.standardizedFileURL.path.dropFirst(sourcePrefix.count))
            guard let copy = copyLocation(for: relative) else { continue }
            let signature = DeepSeekSourceSignature(modified: changedAt.timeIntervalSince1970, size: bytes)
            if previous[relative] == signature, disk.fileExists(atPath: copy.path) {
                current[relative] = signature
                continue
            }
            guard let packed = try? Data(contentsOf: file, options: .mappedIfSafe),
                  let unpacked = zstdDecompressFrames(packed) else { continue }
            let written = Result<Void, Error> {
                try disk.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true,
                                         attributes: ownerOnlyDir)
                try unpacked.write(to: copy, options: .atomic)
                try disk.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            }
            if case .success = written { current[relative] = signature }
        }

        // 源文件没了的，副本也删掉。
        for relative in previous.keys where current[relative] == nil {
            if let copy = copyLocation(for: relative) { try? disk.removeItem(at: copy) }
        }
        if current != previous, let encoded = try? JSONEncoder().encode(current) {
            try? encoded.write(to: manifestURL, options: .atomic)
            try? disk.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestURL.path)
        }
        // 每天最多整理一次缓存目录里的多余文件。
        if lastDeepSeekSweep.map({ now.timeIntervalSince($0) >= 24 * 3600 }) ?? true {
            lastDeepSeekSweep = now
            let kept = Set(current.keys.map { String($0.dropLast(".zstd".count)) })
            DeepSeekCacheSweep.run(root: outputRoot, keep: kept, now: now)
        }
        return deepSeekCacheURL
    }
}
