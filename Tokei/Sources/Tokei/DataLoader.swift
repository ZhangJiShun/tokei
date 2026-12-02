import Foundation
import CryptoKit
import Darwin
import CZstd
import TokeiUpdateSecurity

final class DataLoader {
    struct ScriptResult {
        var stdout: String
        var stderr: String
        var exitCode: Int32
        var elapsed: TimeInterval
        var timedOut: Bool
    }

    static var scriptPath: String = {
        let userScript = TokeiPaths.collectorScriptFile.path
        if let bundled = Bundle.main.resourcePath {
            let bundledScript = (bundled as NSString).appendingPathComponent("usage.30s.py")
            if FileManager.default.fileExists(atPath: bundledScript) {
                syncToUserDir(from: bundled)
                // App 与采集逻辑随同一个安装包运行。用户目录的脚本供独立 CLI 使用，
                // 可能由其他版本安装包写入，不能用它替换当前 App 的采集逻辑。
                return bundledScript
            }
        }
        return userScript
    }()

    private static let lastUsageURL = TokeiPaths.lastUsageFile

    private static func syncToUserDir(from resourceDir: String) {
        let dest = TokeiPaths.tokeiDir()
        CollectorScriptInstaller.sync(
            resourceDir: resourceDir,
            userDir: dest,
            bundledRelease: Updater.releaseTag
        )
    }

    // 首次全量定位 /usage，之后只检查变化项并复用最近一次有效候选。
    private struct ClaudeCacheRecord {
        let path: String
        let modified: TimeInterval
        let size: Int

        var url: URL { URL(fileURLWithPath: path) }

        var signature: String {
            "\(path)|\(modified.bitPattern)|\(size)"
        }
    }

    private struct ClaudeQuotaCandidate: Codable, Equatable {
        var path: String
        var modified: TimeInterval
        var size: Int
    }

    private struct ClaudeQuotaSnapshot: Codable, Equatable {
        var q5: Double?
        var q5Reset: Int?
        var q7: Double?
        var q7Reset: Int?
        var qf: Double?
        var qfReset: Int?
        var updated: Int
        /// 这条读数属于哪个账号（缓存里请求地址带的组织 ID）；旧状态文件里没有。
        var org: String?
    }

    private struct ClaudeQuotaState: Codable, Equatable {
        var version = 3
        var candidate: ClaudeQuotaCandidate?
        var snapshot: ClaudeQuotaSnapshot?
        var scanModified: TimeInterval = -1
        var scanBoundary: [String] = []
        var lastFullScan = 0
    }

    private static let claudeQuotaStaleTTL = 30 * 60
    private static let claudeExhaustedQuotaStaleTTL = 2 * 60 * 60
    private static let claudeQuotaFullScanInterval = 6 * 60 * 60
    private static let claudeQuotaRetryScanInterval = 5 * 60
    private static let claudeCacheFileLimit = 16 * 1024 * 1024
    /// 修改时间晚于「现在 + 5 分钟」的缓存文件不可信（实机见过 2037 年的残留）：
    /// 记成水位线后真正的新文件永远比它旧，增量扫描就此失效。这类文件当作还不存在，
    /// 不解析也不参与水位线；与采集器的 _CLAUDE_QUOTA_FUTURE_SKEW 同一口径。
    private static let claudeQuotaFutureSkew: TimeInterval = 5 * 60
    private static let claudeQuotaScanLock = NSLock()
    private static let zstdMagic = Data([0x28, 0xb5, 0x2f, 0xfd])
    private static let deepSeekPreparationLock = NSLock()
    private static let deepSeekMaxDecompressedSize = 2 * 1024 * 1024 * 1024

    private struct DeepSeekSourceSignature: Codable, Equatable {
        var modified: TimeInterval
        var size: Int
    }

    private static var claudeQuotaStateURL: URL {
        TokeiPaths.claudeQuotaSwiftCacheFile
    }


    private static func claudeCacheRecords() -> [ClaudeCacheRecord] {
        let cacheDir: URL
        if let configured = ProcessInfo.processInfo.environment["TOKEI_CLAUDE_CACHE_DIR"],
           !configured.isEmpty {
            cacheDir = URL(fileURLWithPath: NSString(string: configured).expandingTildeInPath)
        } else {
            cacheDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Claude/Cache/Cache_Data")
        }
        // 缓存目录里有两万多个文件，每次刷新都要列一遍。逐个建 URL、读资源属性、解析软链接要
        // 好几百毫秒，是 App 空闲时 CPU 的大头；这里目录只解析一次，文件用 lstat 读修改时间和大小。
        // 时间按 Foundation 的换算方式（先减到 2001 年参考时间再加纳秒）算，和以前读出的值逐位
        // 一致，已存的额度状态签名照样对得上。
        // opendir/readdir 直接取名字，只对 _0 结尾的条目 fstatat（不建 NSURL）。目录 mtime 只反映
        // 增删、不反映文件被原地改写，而下游要靠文件 mtime/大小判断新旧，所以不能按目录 mtime 复用结果。
        guard let dir = opendir(cacheDir.path) else { return [] }
        defer { closedir(dir) }
        let dirFD = dirfd(dir)
        let directory = cacheDir.resolvingSymlinksInPath().path
        var records: [ClaudeCacheRecord] = []
        while let entry = readdir(dir) {
            let nameLength = Int(entry.pointee.d_namlen)
            let isCandidate: Bool = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: UInt8.self, capacity: nameLength + 1) { p in
                    nameLength >= 2 && p[0] != 0x2E && p[nameLength - 2] == 0x5F && p[nameLength - 1] == 0x30
                }
            }
            guard isCandidate else { continue }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: nameLength + 1) { String(cString: $0) }
            }
            var path = directory + "/" + name
            var info = stat()
            guard fstatat(dirFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            if (info.st_mode & S_IFMT) == S_IFLNK {
                path = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                guard stat(path, &info) == 0 else { continue }
            }
            guard (info.st_mode & S_IFMT) == S_IFREG else { continue }
            let modified = Date(timeIntervalSinceReferenceDate: Double(info.st_mtimespec.tv_sec)
                                - 978_307_200 + Double(info.st_mtimespec.tv_nsec) * 1.0e-9)
            records.append(ClaudeCacheRecord(path: path, modified: modified.timeIntervalSince1970,
                                             size: Int(info.st_size)))
        }
        return records.sorted {
            if $0.modified == $1.modified { return $0.path > $1.path }
            return $0.modified > $1.modified
        }
    }

    private static func loadClaudeQuotaState() -> ClaudeQuotaState {
        guard let data = try? Data(contentsOf: claudeQuotaStateURL),
              let state = try? JSONDecoder().decode(ClaudeQuotaState.self, from: data),
              state.version == 3 else { return ClaudeQuotaState() }
        return state
    }

    private static func saveClaudeQuotaState(_ state: ClaudeQuotaState) {
        let directory = claudeQuotaStateURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(state)
            try data.write(to: claudeQuotaStateURL, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: claudeQuotaStateURL.path
            )
        } catch {
            fputs("Tokei Claude quota cache write failed: \(error)\n", stderr)
        }
    }

    private static func parseClaudeQuota(_ record: ClaudeCacheRecord) -> ClaudeQuotaSnapshot? {
        guard record.size > 0, record.size <= claudeCacheFileLimit,
              let data = try? Data(contentsOf: record.url, options: .mappedIfSafe) else { return nil }
        let organization = Data("organizations/".utf8)
        let usage = Data("/usage".utf8)
        guard data.range(of: organization) != nil,
              data.range(of: usage) != nil,
              let magicRange = data.range(of: zstdMagic) else { return nil }
        let compressed = Data(data[magicRange.lowerBound...])
        guard let decompressed = zstdDecompress(compressed),
              let json = try? JSONSerialization.jsonObject(with: decompressed) as? [String: Any]
        else { return nil }
        let fiveHour = json["five_hour"] as? [String: Any] ?? [:]
        let sevenDay = json["seven_day"] as? [String: Any] ?? [:]
        let fableLimit = (json["limits"] as? [[String: Any]])?.first { limit in
            guard limit["kind"] as? String == "weekly_scoped",
                  let scope = limit["scope"] as? [String: Any],
                  let model = scope["model"] as? [String: Any],
                  let displayName = model["display_name"] as? String
            else { return false }
            return displayName.caseInsensitiveCompare("Fable") == .orderedSame
        } ?? [:]
        let q5 = (fiveHour["utilization"] as? NSNumber)?.doubleValue
        let q7 = (sevenDay["utilization"] as? NSNumber)?.doubleValue
        let qf = (fableLimit["percent"] as? NSNumber)?.doubleValue
        guard q5 != nil || q7 != nil || qf != nil else { return nil }
        return ClaudeQuotaSnapshot(
            q5: q5,
            q5Reset: isoToEpoch(fiveHour["resets_at"] as? String),
            q7: q7,
            q7Reset: isoToEpoch(sevenDay["resets_at"] as? String),
            qf: qf,
            qfReset: isoToEpoch(fableLimit["resets_at"] as? String),
            updated: Int(record.modified),
            org: ClaudeAccounts.organizationID(in: data)
        )
    }

    private static func accountObservation(_ snapshot: ClaudeQuotaSnapshot) -> ClaudeAccountObservation? {
        guard let org = snapshot.org else { return nil }
        return ClaudeAccountObservation(
            org: org, q5: snapshot.q5, q5Reset: snapshot.q5Reset, q7: snapshot.q7, q7Reset: snapshot.q7Reset,
            qf: snapshot.qf, qfReset: snapshot.qfReset, updated: snapshot.updated)
    }

    private static func parseClaudeSubscription(_ record: ClaudeCacheRecord) -> (org: String, details: ClaudeSubscriptionDetails, updated: Int)? {
        guard record.size > 0, record.size <= claudeCacheFileLimit,
              let data = try? Data(contentsOf: record.url, options: .mappedIfSafe) else { return nil }
        guard let org = ClaudeAccounts.subscriptionOrganizationID(in: data),
              let magicRange = data.range(of: zstdMagic),
              let decompressed = zstdDecompress(Data(data[magicRange.lowerBound...])),
              let details = ClaudeSubscriptionLogic.parseDetailsJSON(decompressed) else { return nil }
        return (org, details, Int(record.modified))
    }

    private static func noteClaudeSubscriptions(in records: [ClaudeCacheRecord]) {
        var newest: [String: (details: ClaudeSubscriptionDetails, updated: Int)] = [:]
        for record in records {
            guard let found = parseClaudeSubscription(record) else { continue }
            if let existing = newest[found.org], existing.updated >= found.updated { continue }
            newest[found.org] = (found.details, found.updated)
        }
        for (org, value) in newest {
            ClaudeAccounts.observeSubscription(org: org, details: value.details, updated: value.updated)
        }
    }

    /// 一轮最多看多少个新缓存文件来找「桌面版正在用哪个账号」。
    private static let claudeActiveScanLimit = 300

    /// 从比上次记下的请求更新的缓存文件里（从新到旧）找桌面版最近一次请求用的账号；
    /// 再往旧看，同一账号连续的请求里最早那条就是它这次开始用的时间（换号时间线用）。
    /// 不按额度扫描的「新文件」边界走：升级后第一次运行时，那条边界已经越过了刚换号的那批请求。
    private static func noteClaudeActiveAccount(records: [ClaudeCacheRecord]) {
        let seen = ClaudeAccounts.load().activeSeen
        var found: (org: String, at: Int, since: Int)?
        for record in records.prefix(while: { Int($0.modified) > seen }).prefix(claudeActiveScanLimit) {
            guard record.size > 0, record.size <= claudeCacheFileLimit,
                  let handle = try? FileHandle(forReadingFrom: record.url) else { continue }
            let head = (try? handle.read(upToCount: 4096)) ?? nil
            try? handle.close()
            guard let head, let org = ClaudeAccounts.requestOrganizationID(in: head) else { continue }
            let time = Int(record.modified)
            if let current = found {
                guard current.org == org else { break }
                found?.since = time
            } else {
                found = (org, time, time)
            }
        }
        if let found { ClaudeAccounts.observeActive(org: found.org, at: found.at, since: found.since) }
    }

    /// 升级后首次扫描时若已有账号缺订阅元数据，补扫一次（本进程内只触发一次，避免长期缺某项时每分钟反复全扫缓存）。
    private static var didInitialSubscriptionScan = false

    /// 去缓存里找「别的账号」的读数与订阅详情：从新到旧看一批文件，每个账号只留最新的一条。
    /// 平时只靠当前读数记账，账号换走后就看不到它了；这里隔几小时补一次，启动后第一次有账号缺订阅信息时也会补扫一次。
    private static func discoverClaudeAccounts(records: [ClaudeCacheRecord], now: Int) {
        let registry = ClaudeAccounts.load()
        let missingSub = !didInitialSubscriptionScan &&
            registry.accounts.values.contains { $0.subscriptionUpdated == nil || $0.billingType == nil }
        guard missingSub || now - registry.lastDiscovery >= ClaudeAccounts.discoveryInterval else { return }
        didInitialSubscriptionScan = true
        var newest: [String: ClaudeAccountObservation] = [:]
        var newestSubs: [String: (details: ClaudeSubscriptionDetails, updated: Int)] = [:]
        for record in records.prefix(ClaudeAccounts.discoveryFileLimit) {
            if let snapshot = parseClaudeQuota(record), let item = accountObservation(snapshot) {
                if let known = newest[item.org], known.updated >= item.updated {} else {
                    newest[item.org] = item
                }
            } else if let sub = parseClaudeSubscription(record) {
                if let known = newestSubs[sub.org], known.updated >= sub.updated {} else {
                    newestSubs[sub.org] = (sub.details, sub.updated)
                }
            }
        }
        ClaudeAccounts.observe(Array(newest.values), discoveredAt: now)
        for (org, sub) in newestSubs {
            ClaudeAccounts.observeSubscription(org: org, details: sub.details, updated: sub.updated)
        }
        ClaudeAccounts.syncLocalCLIBillingMetadata()
    }

    private static func claudeQuotaDictionary(
        _ snapshot: ClaudeQuotaSnapshot,
        now: Int
    ) -> [String: Any] {
        var result: [String: Any] = ["q_updated": snapshot.updated]
        if let org = snapshot.org, !org.isEmpty {
            result["_identity"] = SHA256.hash(data: Data(org.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        if let q5 = snapshot.q5 { result["q5"] = q5 }
        if let reset = snapshot.q5Reset { result["q5_reset"] = reset }
        if let q7 = snapshot.q7 { result["q7"] = q7 }
        if let reset = snapshot.q7Reset { result["q7_reset"] = reset }
        if let qf = snapshot.qf { result["qf"] = qf }
        if let reset = snapshot.qfReset { result["qf_reset"] = reset }
        let age = now - snapshot.updated
        let sourceStale = age > claudeQuotaStaleTTL || age < -300
        result["q5_stale"] = snapshot.q5 != nil &&
            (sourceStale || (snapshot.q5Reset.map { $0 <= now } ?? false))
        result["q7_stale"] = snapshot.q7 != nil &&
            (sourceStale || (snapshot.q7Reset.map { $0 <= now } ?? false))
        result["qf_stale"] = snapshot.qf != nil &&
            (sourceStale || (snapshot.qfReset.map { $0 <= now } ?? false))
        return result
    }

    /// 缓存目录里两万多个文件，扫一遍要几百毫秒；一次刷新要用两遍，面板开着时 10 秒刷新一次。
    /// 而这份额度要等 Claude 桌面版自己去刷新才会变（几分钟一次），所以 60 秒内直接复用上次的结果；
    /// 当 FSEvents 监听运行中且没有收到任何 `*_0` 写入事件时，进一步跳过目录遍历，只重算时间敏感的 stale 与 CLI 兜底。
    private static let claudeQuotaScanReuse: TimeInterval = 60
    private static let claudeWatcherRescanInterval = 600
    private static var lastClaudeQuotaScan: (at: Date, result: [String: Any]?)?
    /// 单独一把小锁：作废复用的一方（主线程）不能去等正在进行的扫描（那把锁要拿几百毫秒）。
    private static let claudeQuotaReuseLock = NSLock()
    private static var claudeQuotaReuseInvalidated = false
    private static var claudeCacheWatcherActive = false
    private static var claudeCacheWriteGeneration: UInt64 = 0
    private static var scannedClaudeCacheGeneration: UInt64 = 0
    private static var lastClaudeSnapshotMeta: (snapshot: ClaudeQuotaSnapshot?, discoveryAt: Int)?

    /// 看到 Claude 换号时调用：下一轮扫描不复用 60 秒内的结果。
    static func invalidateClaudeQuotaScanReuse() {
        claudeQuotaReuseLock.lock()
        claudeQuotaReuseInvalidated = true
        claudeCacheWriteGeneration &+= 1
        claudeQuotaReuseLock.unlock()
    }

    static func noteClaudeCacheWrite() {
        claudeQuotaReuseLock.lock()
        claudeCacheWriteGeneration &+= 1
        claudeQuotaReuseLock.unlock()
    }

    static func setClaudeCacheWatcherActive(_ active: Bool) {
        claudeQuotaReuseLock.lock()
        if !claudeCacheWatcherActive && active {
            // 监听刚接上时先强制完整核对一次，确立基线。
            claudeCacheWriteGeneration &+= 1
        }
        claudeCacheWatcherActive = active
        claudeQuotaReuseLock.unlock()
    }

    static func scanClaudeQuota(now: Date = Date()) -> [String: Any]? {
        claudeQuotaScanLock.lock()
        defer { claudeQuotaScanLock.unlock() }
        claudeQuotaReuseLock.lock()
        let invalidated = claudeQuotaReuseInvalidated
        claudeQuotaReuseInvalidated = false
        let watcherActive = claudeCacheWatcherActive
        let currentGen = claudeCacheWriteGeneration
        claudeQuotaReuseLock.unlock()
        if !invalidated, let last = lastClaudeQuotaScan {
            let age = now.timeIntervalSince(last.at)
            if age >= 0 && age < claudeQuotaScanReuse { return last.result }
        }
        let hasCustomDir = !(ProcessInfo.processInfo.environment["TOKEI_CLAUDE_CACHE_DIR"] ?? "").isEmpty
        let nowEpoch = Int(now.timeIntervalSince1970)
        if !invalidated && watcherActive && !hasCustomDir &&
            currentGen == scannedClaudeCacheGeneration,
            let meta = lastClaudeSnapshotMeta,
            nowEpoch - meta.discoveryAt < min(ClaudeAccounts.discoveryInterval, claudeWatcherRescanInterval) {
            let desktopQuota = meta.snapshot.map { claudeQuotaDictionary($0, now: nowEpoch) }
            let merged = combineClaudeQuotaWithCLI(desktopQuota: desktopQuota, nowEpoch: nowEpoch)
            lastClaudeQuotaScan = (now, merged)
            return merged
        }
        let result = scanClaudeQuotaNow(now: now, capturedWriteGen: currentGen)
        lastClaudeQuotaScan = (now, result)
        return result
    }

    private static func scanClaudeQuotaNow(now: Date, capturedWriteGen: UInt64) -> [String: Any]? {
        autoreleasepool {
            let nowEpoch = Int(now.timeIntervalSince1970)
            let horizon = now.timeIntervalSince1970 + claudeQuotaFutureSkew
            let records = claudeCacheRecords().filter { $0.modified <= horizon }
            var recordsByPath: [String: ClaudeCacheRecord] = [:]
            for record in records { recordsByPath[record.path] = record }
            let original = loadClaudeQuotaState()
            var state = original
            let initialScan = state.scanModified < 0
            let boundary = Set(state.scanBoundary)
            let changed = records.filter {
                $0.modified > state.scanModified ||
                    ($0.modified == state.scanModified && !boundary.contains($0.signature))
            }
            noteClaudeActiveAccount(records: records)
            if !changed.isEmpty {
                noteClaudeSubscriptions(in: Array(changed.prefix(200)))
            }
            var inspected = Set<String>()
            var selected: (ClaudeCacheRecord, ClaudeQuotaSnapshot)?

            func inspect(_ record: ClaudeCacheRecord) -> (ClaudeCacheRecord, ClaudeQuotaSnapshot)? {
                inspected.insert(record.path)
                guard let snapshot = parseClaudeQuota(record) else { return nil }
                return (record, snapshot)
            }

            for record in changed {
                if let value = inspect(record) {
                    selected = value
                    break
                }
            }

            var candidateInvalid = false
            let candidateRecord = state.candidate.flatMap { recordsByPath[$0.path] }
            if selected == nil, let candidate = state.candidate {
                if let record = candidateRecord {
                    let changedCandidate = record.modified != candidate.modified || record.size != candidate.size
                    if changedCandidate {
                        if !inspected.contains(record.path) {
                            selected = inspect(record)
                        }
                        candidateInvalid = selected == nil
                    }
                } else {
                    candidateInvalid = true
                }
            }

            let desktopQuota = finishClaudeQuotaScan(
                records: records,
                original: original,
                state: &state,
                selected: &selected,
                inspected: &inspected,
                candidateInvalid: candidateInvalid,
                initialScan: initialScan,
                nowEpoch: nowEpoch
            )
            scannedClaudeCacheGeneration = capturedWriteGen
            lastClaudeSnapshotMeta = (state.snapshot, nowEpoch)
            return combineClaudeQuotaWithCLI(desktopQuota: desktopQuota, nowEpoch: nowEpoch)
        }
    }

    private static func combineClaudeQuotaWithCLI(desktopQuota: [String: Any]?, nowEpoch: Int) -> [String: Any]? {
        // 客户端缓存没有新读数时，用自动唤醒读取器写进账号记录的命令行读数（本函数自己不联网）。
        guard !hasFreshClaudeCoreQuota(desktopQuota),
              let cliQuota = ClaudeAccounts.freshestCLISnapshot(from: ClaudeAccounts.load(), now: nowEpoch) else {
            return desktopQuota
        }
        guard let desktopQuota else { return cliQuota }
        let desktopUpdated = intValue(desktopQuota["q_updated"]) ?? 0
        let cliUpdated = intValue(cliQuota["q_updated"]) ?? 0
        return cliUpdated >= desktopUpdated ? cliQuota : desktopQuota
    }

    private static func hasFreshClaudeCoreQuota(_ quota: [String: Any]?) -> Bool {
        guard let quota else { return false }
        return numberValue(quota["q5"]) != nil && quota["q5_stale"] as? Bool != true &&
            numberValue(quota["q7"]) != nil && quota["q7_stale"] as? Bool != true
    }

    private static func finishClaudeQuotaScan(
        records: [ClaudeCacheRecord],
        original: ClaudeQuotaState,
        state: inout ClaudeQuotaState,
        selected: inout (ClaudeCacheRecord, ClaudeQuotaSnapshot)?,
        inspected: inout Set<String>,
        candidateInvalid: Bool,
        initialScan: Bool,
        nowEpoch: Int
    ) -> [String: Any]? {
        if initialScan { state.lastFullScan = nowEpoch }
        let retryInterval = state.snapshot == nil
            ? claudeQuotaRetryScanInterval
            : claudeQuotaFullScanInterval
        let needsFullScan = candidateInvalid || nowEpoch - state.lastFullScan >= retryInterval
        if selected == nil && needsFullScan {
            for record in records where !inspected.contains(record.path) {
                inspected.insert(record.path)
                if let snapshot = parseClaudeQuota(record) {
                    selected = (record, snapshot)
                    break
                }
            }
            state.lastFullScan = nowEpoch
        }

        if let (record, snapshot) = selected {
            state.candidate = ClaudeQuotaCandidate(
                path: record.path,
                modified: record.modified,
                size: record.size
            )
            state.snapshot = snapshot
        } else if candidateInvalid {
            state.candidate = nil
        }

        if let newest = records.first {
            state.scanModified = newest.modified
            state.scanBoundary = records.prefix { $0.modified == newest.modified }.map(\.signature)
        } else {
            state.scanModified = 0
            state.scanBoundary = []
        }
        if state != original { saveClaudeQuotaState(state) }
        guard let snapshot = state.snapshot else { return nil }
        if let item = accountObservation(snapshot) { ClaudeAccounts.observe([item]) }
        discoverClaudeAccounts(records: records, now: nowEpoch)
        return claudeQuotaDictionary(snapshot, now: nowEpoch)
    }

    private static func zstdDecompress(_ src: Data) -> Data? {
        let bufSize = src.count
        let frameSize = src.withUnsafeBytes { ptr -> Int in
            ZSTD_findFrameCompressedSize(ptr.baseAddress, bufSize)
        }
        guard ZSTD_isError(frameSize) == 0 else { return nil }
        let bound = src.withUnsafeBytes { ptr -> UInt64 in
            ZSTD_getFrameContentSize(ptr.baseAddress, frameSize)
        }
        let maxSize = 16 * 1024 * 1024
        if bound != ZSTD_CONTENTSIZE_ERROR && bound != ZSTD_CONTENTSIZE_UNKNOWN && bound > UInt64(maxSize) {
            return nil
        }
        let dstSize = (bound == ZSTD_CONTENTSIZE_ERROR || bound == ZSTD_CONTENTSIZE_UNKNOWN)
            ? min(max(frameSize * 20, 4096), maxSize)
            : Int(bound)
        guard dstSize > 0, dstSize <= maxSize else { return nil }
        var dst = [UInt8](repeating: 0, count: dstSize)
        let ret = src.withUnsafeBytes { srcPtr -> Int in
            ZSTD_decompress(&dst, dstSize, srcPtr.baseAddress, frameSize)
        }
        guard ZSTD_isError(ret) == 0 else { return nil }
        return Data(dst.prefix(ret))
    }

    private static func zstdDecompressFrames(_ src: Data) -> Data? {
        guard !src.isEmpty else { return Data() }
        var output = Data()
        var offset = 0
        let succeeded = src.withUnsafeBytes { srcPtr -> Bool in
            guard let base = srcPtr.baseAddress else { return false }
            while offset < src.count {
                let frame = base.advanced(by: offset)
                let remaining = src.count - offset
                let frameSize = ZSTD_findFrameCompressedSize(frame, remaining)
                guard ZSTD_isError(frameSize) == 0, frameSize > 0, frameSize <= remaining else {
                    return false
                }
                let contentSize = ZSTD_getFrameContentSize(frame, frameSize)
                let destinationSize: Int
                if contentSize == ZSTD_CONTENTSIZE_ERROR {
                    return false
                } else if contentSize == ZSTD_CONTENTSIZE_UNKNOWN {
                    destinationSize = min(max(frameSize * 64, 64 * 1024), 64 * 1024 * 1024)
                } else {
                    guard contentSize <= UInt64(deepSeekMaxDecompressedSize) else { return false }
                    destinationSize = max(Int(contentSize), 1)
                }
                guard output.count <= deepSeekMaxDecompressedSize - destinationSize else { return false }
                var destination = [UInt8](repeating: 0, count: destinationSize)
                let written = ZSTD_decompress(&destination, destinationSize, frame, frameSize)
                guard ZSTD_isError(written) == 0 else { return false }
                output.append(contentsOf: destination.prefix(written))
                offset += frameSize
            }
            return offset == src.count
        }
        return succeeded ? output : nil
    }

    private static var deepSeekCacheURL: URL {
        TokeiPaths.dshDecompressedDir
    }

    private static var lastDeepSeekCheck: (path: String, checkedAt: Date, rootMtime: Date?)?

    @discardableResult
    private static func prepareDeepSeekHarnessSessions() -> URL {
        deepSeekPreparationLock.lock()
        defer { deepSeekPreparationLock.unlock() }

        let fm = FileManager.default
        let sourceRoot: URL
        if let configured = ProcessInfo.processInfo.environment["TOKEI_DSH_DIR"],
           !configured.isEmpty {
            sourceRoot = URL(fileURLWithPath: NSString(string: configured).expandingTildeInPath,
                             isDirectory: true).standardizedFileURL
        } else {
            sourceRoot = fm.homeDirectoryForCurrentUser
                .appendingPathComponent(".dsh/sessions", isDirectory: true).standardizedFileURL
        }
        let outputRoot = deepSeekCacheURL
        // 没装 DeepSeek Harness（或目录暂时不在，比如外置盘没挂载）：什么都不做，
        // 不建空缓存目录，也不动已有副本；采集器自己会判断目录是否存在。
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: sourceRoot.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return outputRoot
        }
        let now = Date()
        let rootMtime = (try? fm.attributesOfItem(atPath: sourceRoot.path))?[.modificationDate] as? Date
        if let cached = lastDeepSeekCheck,
           cached.path == sourceRoot.path,
           cached.rootMtime == rootMtime,
           now.timeIntervalSince(cached.checkedAt) < 10 {
            return outputRoot
        }
        lastDeepSeekCheck = (sourceRoot.path, now, rootMtime)
        try? fm.createDirectory(at: outputRoot, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        let manifestURL = outputRoot.appendingPathComponent("manifest.json")
        let decoder = JSONDecoder()
        let oldManifest = (try? Data(contentsOf: manifestURL)).flatMap {
            try? decoder.decode([String: DeepSeekSourceSignature].self, from: $0)
        } ?? [:]

        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        guard let enumerator = fm.enumerator(at: sourceRoot, includingPropertiesForKeys: Array(keys),
                                             options: [.skipsHiddenFiles]) else {
            return outputRoot
        }
        var manifest: [String: DeepSeekSourceSignature] = [:]
        let sourcePrefix = sourceRoot.path.hasSuffix("/") ? sourceRoot.path : sourceRoot.path + "/"
        for case let source as URL in enumerator {
            guard source.path.hasSuffix(".jsonl.zstd"),
                  source.standardizedFileURL.path.hasPrefix(sourcePrefix),
                  let values = try? source.resourceValues(forKeys: keys),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  let size = values.fileSize else { continue }
            let relative = String(source.standardizedFileURL.path.dropFirst(sourcePrefix.count))
            let outputRelative = String(relative.dropLast(".zstd".count))
            let output = outputRoot.appendingPathComponent(outputRelative).standardizedFileURL
            guard output.path.hasPrefix(outputRoot.path + "/") else { continue }
            let signature = DeepSeekSourceSignature(modified: modified.timeIntervalSince1970, size: size)
            if oldManifest[relative] == signature, fm.fileExists(atPath: output.path) {
                manifest[relative] = signature
                continue
            }
            guard let compressed = try? Data(contentsOf: source, options: .mappedIfSafe),
                  let decompressed = zstdDecompressFrames(compressed) else {
                continue
            }
            do {
                try fm.createDirectory(at: output.deletingLastPathComponent(),
                                       withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
                try decompressed.write(to: output, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
                manifest[relative] = signature
            } catch {
                continue
            }
        }

        for relative in oldManifest.keys where manifest[relative] == nil {
            let outputRelative = String(relative.dropLast(".zstd".count))
            let output = outputRoot.appendingPathComponent(outputRelative).standardizedFileURL
            if output.path.hasPrefix(outputRoot.path + "/") {
                try? fm.removeItem(at: output)
            }
        }
        if manifest != oldManifest, let data = try? JSONEncoder().encode(manifest) {
            try? data.write(to: manifestURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestURL.path)
        }
        return outputRoot
    }

    private static func isoToEpoch(_ s: String?) -> Int? {
        guard let s = s else { return nil }
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fmt.date(from: s) { return Int(d.timeIntervalSince1970) }
        fmt.formatOptions = [.withInternetDateTime]
        if let d = fmt.date(from: s) { return Int(d.timeIntervalSince1970) }
        return nil
    }

    static func loadSync() -> Usage? { runScript() }

    static func loadCachedUsage() -> Usage? {
        var candidates = [lastUsageURL]
        if let config = SyncManager.loadConfig() {
            let deviceID = SyncManager.normalizedDeviceID(config.device_id)
            let isSafeDeviceID = !deviceID.isEmpty && deviceID != "." && deviceID != ".." &&
                deviceID.count <= 128 && !deviceID.unicodeScalars.contains {
                    $0.value < 32 || $0.value == 47 || $0.value == 92 || $0.value == 0
                }
            if isSafeDeviceID {
                candidates.append(
                    URL(fileURLWithPath: SyncManager.resolvedSyncDir(config), isDirectory: true)
                        .appendingPathComponent(deviceID)
                        .appendingPathExtension("json")
                )
            }
        }

        for url in candidates {
            guard let data = try? Data(contentsOf: url),
                  var raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            for key in raw.keys where key.hasPrefix("_") { raw.removeValue(forKey: key) }
            if var claude = raw["claude"] as? [String: Any] {
                normalizeClaudeQuota(&claude)
                raw["claude"] = claude
            }
            guard let cleaned = try? JSONSerialization.data(withJSONObject: raw),
                  var usage = try? Usage.decode(from: cleaned)
            else { continue }
            if url != lastUsageURL { usage.opencode.quota = nil }
            return usage
        }
        return nil
    }

    /// 首次建索引（或扫描缓存失效后重建）可能要几分钟，给足时间。
    static let fullScanTimeout: TimeInterval = 600
    /// 日常刷新实测 1~2 秒、缓存失效时十几秒；卡住超过它就放弃这一轮，别让菜单栏数字冻结 10 分钟。
    static let routineScanTimeout: TimeInterval = 180

    static func load(timeout: TimeInterval = fullScanTimeout, forceQuotaRefresh: Bool = false, _ completion: @escaping (Usage?) -> Void) {
        let extraEnv = forceQuotaRefresh ? ["TOKEI_FORCE_QUOTA_REFRESH": "1"] : [:]
        DispatchQueue.global(qos: .utility).async {
            let usage = runScript(timeout: timeout, extraEnv: extraEnv)
            DispatchQueue.main.async { completion(usage) }
        }
    }

    static func runScript(args: [String] = ["--json", "--no-sync-snapshot"],
                          timeout: TimeInterval = fullScanTimeout,
                          extraEnv: [String: String] = [:]) -> Usage? {
        // Large first-time indexes may need several minutes; cached UI remains available.
        let result = runScriptRaw(args: args, timeout: timeout, extraEnv: extraEnv)
        guard !result.timedOut, result.exitCode == 0 else {
            fputs("Tokei script failed: exit=\(result.exitCode) timeout=\(result.timedOut)\n\(result.stderr)\n", stderr)
            return nil
        }
        let data = Data(result.stdout.utf8)
        do {
            return try autoreleasepool {
                guard var raw = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                if let collectorErrors = raw["_errors"] as? [String: Any], !collectorErrors.isEmpty {
                    let summary = collectorErrors.keys.sorted()
                        .map { "\($0)=\(collectorErrors[$0] ?? "")" }
                        .joined(separator: "; ")
                    TokeiLog.error("collector", "reported errors: \(summary)")
                }
                for key in raw.keys where key.hasPrefix("_") { raw.removeValue(forKey: key) }
                if var claude = raw["claude"] as? [String: Any] {
                    ClaudeQuotaSelection.apply(to: &raw, native: scanClaudeQuota())
                    claude = raw["claude"] as? [String: Any] ?? claude
                    normalizeClaudeQuota(&claude)
                    raw["claude"] = claude
                    ClaudeAccounts.attach(to: &raw)
                }
                let cleaned = try JSONSerialization.data(withJSONObject: raw)
                let usage = try Usage.decode(from: cleaned)
                persistCachedUsage(cleaned)
                return usage
            }
        } catch {
            fputs("Tokei decode error: \(error)\n", stderr)
            return nil
        }
    }

    private static let persistLock = NSLock()
    private static var lastPersistedUsage: Data?

    private static func persistCachedUsage(_ data: Data) {
        persistLock.lock()
        defer { persistLock.unlock() }
        // 内容和上次写入的完全相同、文件还在，就不重写（每轮 ~180KB 的原子写）；
        // 只刷新 mtime，让 --quota-detail 的 60 秒 last_usage.json 复用窗口保持有效。
        if lastPersistedUsage == data, FileManager.default.fileExists(atPath: lastUsageURL.path) {
            try? FileManager.default.setAttributes(
                [.modificationDate: Date()],
                ofItemAtPath: lastUsageURL.path
            )
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: lastUsageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: lastUsageURL, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: lastUsageURL.path
            )
            lastPersistedUsage = data
        } catch {
            fputs("Tokei usage cache write failed: \(error)\n", stderr)
        }
    }

    private static func numberValue(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }

    private static func intValue(_ value: Any?) -> Int? {
        (value as? NSNumber)?.intValue
    }

    private static func normalizeClaudeQuota(_ claude: inout [String: Any]) {
        let now = Int(Date().timeIntervalSince1970)
        let updated = intValue(claude["q_updated"])
        let staleAfter = QuotaPolicy.claudeMaxAge(
            q5: numberValue(claude["q5"]), q5Reset: intValue(claude["q5_reset"]),
            q7: numberValue(claude["q7"]), q7Reset: intValue(claude["q7_reset"]),
            now: now
        )
        for (valueKey, resetKey, staleKey) in [
            ("q5", "q5_reset", "q5_stale"),
            ("q7", "q7_reset", "q7_stale"),
            ("qf", "qf_reset", "qf_stale"),
        ] {
            guard numberValue(claude[valueKey]) != nil else {
                claude.removeValue(forKey: staleKey)
                continue
            }
            claude[staleKey] = QuotaPolicy.isWindowStale(
                updated: updated,
                reset: intValue(claude[resetKey]),
                now: now,
                maxAge: staleAfter
            )
        }
    }

    private static func nativeClaudeQuotaJSON() -> String? {
        guard let quota = scanClaudeQuota(),
              JSONSerialization.isValidJSONObject(quota),
              let data = try? JSONSerialization.data(
                  withJSONObject: quota,
                  options: [.sortedKeys]
              )
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func writeSyncSnapshot(_ completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let result = runScriptRaw(args: ["--write-sync"], timeout: 120)
            let ok = !result.timedOut && result.exitCode == 0
            if !ok {
                fputs("Tokei sync snapshot failed: exit=\(result.exitCode) timeout=\(result.timedOut)\n\(result.stderr)\n", stderr)
            }
            DispatchQueue.main.async { completion(ok) }
        }
    }

    private static let pythonPath: String = {
        for p in ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"] {
            if FileManager.default.fileExists(atPath: p) { return p }
        }
        return "/usr/bin/env"
    }()

    /// 以 __main__ 身份导入采集器，字节码缓存放到 ~/.tokei/cache/pycache。直接运行
    /// `python3 usage.30s.py` 时 Python 不缓存主脚本，每轮刷新都要把七十多万字节的脚本重新编译一遍。
    /// 缓存目录在 App 包外面，不会写进 Contents/Resources 破坏签名，所以环境里即使设了
    /// PYTHONDONTWRITEBYTECODE 也照样写；不支持 pycache_prefix 的老 Python（3.8 以前）干脆不写缓存。
    private static let scriptLauncherPython = """
    import importlib.util
    import os
    import sys

    script_path = sys.argv[1]
    sys.argv = sys.argv[1:]
    if sys.version_info >= (3, 8):
        sys.pycache_prefix = os.path.join(os.path.expanduser("~"), ".tokei", "cache", "pycache")
        sys.dont_write_bytecode = False
    else:
        sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("__main__", script_path)
    if spec is None or spec.loader is None:
        raise SystemExit(1)
    module = importlib.util.module_from_spec(spec)
    sys.modules["__main__"] = module
    spec.loader.exec_module(module)
    """

    /// 这段脚本以模块方式导入 App 包里的采集器。不关掉字节码缓存的话，Python 会把
    /// __pycache__ 写进 Contents/Resources，App 签名随即失效
    /// （codesign: a sealed resource is missing or invalid）。
    private static let syncSnapshotPython = """
    import importlib.util
    import os
    import sys

    sys.dont_write_bytecode = True
    script_path, device_id, sync_dir, claude_quota = sys.argv[1:5]
    if claude_quota:
        os.environ["TOKEI_CLAUDE_QUOTA_JSON"] = claude_quota
    spec = importlib.util.spec_from_file_location("tokei_usage_sync", script_path)
    if spec is None or spec.loader is None:
        raise SystemExit(1)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    orig_load = module._load_tokei_config
    def _patched_config():
        cfg = orig_load()
        if not isinstance(cfg, dict):
            cfg = {}
        cfg["device_id"] = device_id
        cfg["sync_dir"] = sync_dir
        return cfg
    module._load_tokei_config = _patched_config
    raise SystemExit(module.write_sync_snapshot())
    """

    static func syncSnapshotCommand(deviceID: String, syncDir: String) -> SyncCommand {
        let claudeQuota = nativeClaudeQuotaJSON() ?? ""
        if pythonPath == "/usr/bin/env" {
            return SyncCommand(
                executable: "/usr/bin/env",
                arguments: [
                    "python3", "-c", syncSnapshotPython,
                    scriptPath, deviceID, syncDir, claudeQuota,
                ],
                supervisorExecutable: "/usr/bin/env",
                supervisorArguments: ["python3"]
            )
        }
        return SyncCommand(
            executable: pythonPath,
            arguments: [
                "-c", syncSnapshotPython,
                scriptPath, deviceID, syncDir, claudeQuota,
            ],
            supervisorExecutable: pythonPath
        )
    }

    /// 主刷新、数据页、额度页、项目页、同步快照都会拉起采集器。各自并发跑时只会在 Python 的
    /// 文件锁上互相干等，而干等的时间也算进各自的超时，于是偶发「30 秒超时」。
    /// 这里排成一队依次跑：超时只从真正开跑算起，DeepSeek 解压副本的准备也不会两边同时做。
    /// 所有调用方都在后台线程，排队不会卡界面。
    private static let collectorQueueLock = NSLock()

    static func runScriptRaw(args: [String] = ["--json", "--no-sync-snapshot"], timeout: TimeInterval = 8, extraEnv: [String: String] = [:]) -> ScriptResult {
        // ImageRenderer may run onAppear. A supplied fixture must not trigger
        // background collection, native credential reads or provider requests.
        if RenderMode.offscreen && CommandLine.arguments.contains("--usage") {
            return ScriptResult(stdout: "", stderr: "Offscreen fixture: collection disabled",
                                exitCode: -1, elapsed: 0, timedOut: false)
        }
        collectorQueueLock.lock()
        defer { collectorQueueLock.unlock() }
        let deepSeekSessions = prepareDeepSeekHarnessSessions()
        let proc = Process()
        if pythonPath == "/usr/bin/env" {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = ["python3", "-c", scriptLauncherPython, scriptPath] + args
        } else {
            proc.executableURL = URL(fileURLWithPath: pythonPath)
            proc.arguments = ["-c", scriptLauncherPython, scriptPath] + args
        }
        var environment = ProcessInfo.processInfo.environment
        environment["TOKEI_DSH_DECOMPRESSED_DIR"] = deepSeekSessions.path
        let grokBotHelper = GrokBotHelperManager.resolvedHelperURL()?.path
        environment["TOKEI_GROK_BOT_HELPER"] = grokBotHelper
        environment["TOKEI_GROK_BOT_HELPER_BLOCKED"] =
            grokBotHelper == nil || GrokBotHelperManager.isBackgroundAccessBlocked ? "1" : "0"
        if let json = nativeClaudeQuotaJSON() {
            environment["TOKEI_CLAUDE_QUOTA_JSON"] = json
        } else {
            environment.removeValue(forKey: "TOKEI_CLAUDE_QUOTA_JSON")
        }
        // 设置「Codex 订阅到期日查询」：关掉后采集器不再联网核实到期日，只用令牌里的旧快照。
        if !UserDefaults.standard.value(for: AppPreferences.codexSubscriptionLookupEnabled) {
            environment["TOKEI_CODEX_SUBSCRIPTION_LOOKUP"] = "0"
        } else {
            environment.removeValue(forKey: "TOKEI_CODEX_SUBSCRIPTION_LOOKUP")
        }
        // 设置「Codex 实时额度查询」：关掉后不再向 chatgpt.com 查 Codex 额度和重置卡，只显示本地日志里的用量。
        if !UserDefaults.standard.value(for: AppPreferences.codexLiveQuotaEnabled) {
            environment["TOKEI_CODEX_LIVE_QUOTA"] = "0"
        } else {
            environment.removeValue(forKey: "TOKEI_CODEX_LIVE_QUOTA")
        }
        // 设置「模型价格自动核对」：关掉后遇到价目表里没有的新模型也不联网核价，只用内置价格表。
        if !UserDefaults.standard.value(for: AppPreferences.autoPricingEnabled) {
            environment["TOKEI_AUTO_PRICING"] = "0"
        } else {
            environment.removeValue(forKey: "TOKEI_AUTO_PRICING")
        }
        let localOnly = args.contains("--local-only")
        let openCodeGoLookup = args.contains("--json") &&
            args.allSatisfy { $0 == "--json" || $0 == "--no-sync-snapshot" }
        environment.removeValue(forKey: "TOKEI_OPENCODE_GO_API_KEY")
        environment.removeValue(forKey: "TOKEI_OPENCODE_GO_QUOTA")
        environment.removeValue(forKey: "TOKEI_OPENCODE_GO_REQUIRES_OVERRIDE")
        environment.removeValue(forKey: "TOKEI_PROVIDER_KEYS_STDIN")
        if !openCodeGoLookup {
            environment["TOKEI_OPENCODE_GO_QUOTA"] = "0"
        }
        if !localOnly {
            for (key, value) in ProviderCredentialStore.environmentOverrides() {
                environment[key] = value
            }
        }
        for (key, value) in extraEnv {
            environment[key] = value
        }
        proc.environment = environment
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        let started = Date()
        do {
            try proc.run()
        } catch {
            return ScriptResult(stdout: "", stderr: error.localizedDescription, exitCode: -1,
                                elapsed: Date().timeIntervalSince(started), timedOut: false)
        }

        // 超时处理分三层，任何一层都保证这条队列（collectorQueueLock）最终会放开：
        // 1. 到点先 SIGTERM，让采集器有机会收尾；
        // 2. 2 秒后还活着就 SIGKILL；
        // 3. SIGKILL 之后读管道最多再等 5 秒：采集器的子进程（ps、lsof 等）可能继承了管道、让读一直不返回，
        //    这时放弃读取直接返回超时，后面的刷新不会被永久卡住。
        let timedOut = CollectorTimeoutFlag()
        let killer = DispatchWorkItem {
            guard proc.isRunning else { return }
            timedOut.set()
            proc.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: killer)

        // stdout、stderr 各在一条线程上读：先读完 stdout 再读 stderr 的话，采集器往 stderr
        // 写满管道缓冲（约 64KB）就会卡住，双方互等到超时。
        let output = CollectorPipeOutput()
        let readsDone = DispatchGroup()
        for (pipe, isStdout) in [(outPipe, true), (errPipe, false)] {
            readsDone.enter()
            DispatchQueue.global(qos: .utility).async {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                output.store(data, stdout: isStdout)
                readsDone.leave()
            }
        }
        if readsDone.wait(timeout: .now() + timeout + 7) == .timedOut {
            killer.cancel()
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            let (outData, errData) = output.snapshot()
            return ScriptResult(stdout: String(data: outData, encoding: .utf8) ?? "",
                                stderr: (String(data: errData, encoding: .utf8) ?? "")
                                    + "\nCollector pipes did not close after timeout; gave up waiting.",
                                exitCode: -1,
                                elapsed: Date().timeIntervalSince(started),
                                timedOut: true)
        }
        proc.waitUntilExit()
        killer.cancel()
        let (outData, errData) = output.snapshot()

        return ScriptResult(stdout: String(data: outData, encoding: .utf8) ?? "",
                            stderr: String(data: errData, encoding: .utf8) ?? "",
                            exitCode: proc.terminationStatus,
                            elapsed: Date().timeIntervalSince(started),
                            timedOut: timedOut.value)
    }
}

/// 采集器超时标记：超时线程写、调用线程读，加锁避免数据竞争。
private final class CollectorTimeoutFlag {
    private let lock = NSLock()
    private var fired = false
    func set() { lock.lock(); fired = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return fired }
}

/// 两条读管道线程的结果；放弃等待时也能安全拿到已读到的部分。
private final class CollectorPipeOutput {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()
    func store(_ data: Data, stdout: Bool) {
        lock.lock(); if stdout { out = data } else { err = data }; lock.unlock()
    }
    func snapshot() -> (Data, Data) { lock.lock(); defer { lock.unlock() }; return (out, err) }
}
