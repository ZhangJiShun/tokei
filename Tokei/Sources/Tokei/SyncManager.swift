import Foundation

// 多设备同步对外的入口。行为规格见 docs/app-spec/sync.md。
// 具体的活分在几个文件里：
//   SyncModels.swift         配置、结果、对端设备等数据形状
//   SyncSettingsFile.swift   ~/.tokei/config.json 的读写（同步配置 + 各工具开关）
//   SyncPeerLoader.swift     读同步目录里其他设备的快照
//   SyncPeriods.swift        统计区间的日期边界与跨设备对齐
//   SyncUsageMerge.swift     把多台设备的用量合成「全部设备」
//   SyncGitTransaction.swift 在同步仓库里跑一次 Git 同步事务

final class SyncManager {
    /// 可选的同步间隔（分钟）和默认值。
    static let defaultSyncInterval = 30
    static let supportedSyncIntervals = [30, 60, 120]
    static let syncDir = TokeiPaths.syncDir.path
    static let configPath = TokeiPaths.configFile

    private let lock = NSLock()
    private var storedConfig: SyncConfig?
    private let peerLoader = SyncPeerLoader()

    /// 内存里的同步配置；saveConfig 成功后随之更新。
    var config: SyncConfig? {
        get { lock.lock(); defer { lock.unlock() }; return storedConfig }
        set { lock.lock(); storedConfig = newValue; lock.unlock() }
    }

    init() { storedConfig = Self.loadConfig() }

    // MARK: 配置

    static func normalizedSyncInterval(_ minutes: Int?) -> Int {
        minutes.flatMap { supportedSyncIntervals.contains($0) ? $0 : nil } ?? defaultSyncInterval
    }

    static func normalizedDeviceID(_ raw: String) -> String {
        SyncDeviceName.normalized(raw)
    }

    /// 同步仓库的实际路径：支持 `~`，空值用默认目录。
    static func resolvedSyncDir(_ config: SyncConfig) -> String {
        let trimmed = config.sync_dir.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? syncDir : NSString(string: trimmed).expandingTildeInPath
    }

    static func loadConfig() -> SyncConfig? {
        SyncSettingsFile.readSyncConfig()
    }

    /// 写同步配置。设备名不合法、或想改掉已经绑定的设备名时返回 false，磁盘不动。
    @discardableResult
    func saveConfig(_ candidate: SyncConfig) -> Bool {
        let bound = config.flatMap { SyncDeviceName.validated($0.device_id) }
        guard let written = SyncSettingsFile.writeSyncConfig(candidate, boundDeviceID: bound) else {
            return false
        }
        config = written
        return true
    }

    // MARK: 对端快照与合并

    func loadPeers() -> PeerLoadReport {
        guard let current = config else {
            let problem = PeerLoadIssue(file: Self.configPath.path, stage: .configuration,
                                        detail: L("同步配置缺失或无法解析"))
            return PeerLoadReport(peers: [], issues: [problem])
        }
        let own = Self.normalizedDeviceID(current.device_id)
        return peerLoader.load(directory: Self.resolvedSyncDir(current), ownDeviceID: own)
    }

    static func merge(local: UsageSnapshot, peers: [PeerDevice], now: Date = Date()) -> UsageSnapshot {
        SyncUsageMerge.combine(local: local, peers: peers, now: now)
    }

    static func currentRangeBounds(now: Date = Date()) -> [TimeSpan: RangeBoundary] {
        SyncPeriods.boundaries(at: now)
    }

    // MARK: Git 同步

    /// 在同步仓库里跑一次同步事务；completion 总在主线程回调。
    func synchronize(snapshotCommand: SyncCommand,
                     completion: @escaping (GitSyncResult) -> Void) {
        func refuse(_ reason: String) {
            completion(GitSyncResult(code: .invalidConfiguration, output: reason))
        }
        guard let current = config else { return refuse(L("同步配置不可用")) }
        guard let deviceID = SyncDeviceName.validated(current.device_id) else { return refuse(L("设备名不合法")) }
        let transaction = SyncGitTransaction(repository: Self.resolvedSyncDir(current),
                                             deviceID: deviceID,
                                             snapshot: snapshotCommand)
        transaction.start(completion: completion)
    }
}

// MARK: 各工具的开关（写进 ~/.tokei/config.json，采集器读同一份）

extension SyncManager {
    /// 写一个布尔开关；返回是否写成功。
    @discardableResult
    private static func writeFlag(_ key: String, _ on: Bool) -> Bool {
        SyncSettingsFile.setFlag(key, on)
    }

    @discardableResult
    static func setQoderIdeEnabled(_ enabled: Bool) -> Bool {
        writeFlag("qoder_ide_enabled", enabled)
    }

    /// Grok 实时额度，默认关闭。
    @discardableResult
    static func setGrokLiveQuotaEnabled(_ enabled: Bool) -> Bool {
        writeFlag("grok_live_quota_enabled", enabled)
    }

    /// 千问办公额度，默认关闭；开了也只让采集器查本机的 QwenWork 适配器。
    @discardableResult
    static func setQwenWorkQuotaEnabled(_ enabled: Bool) -> Bool {
        writeFlag("qwenwork_quota_enabled", enabled)
    }

    @discardableResult
    static func setDoubaoWorkQuotaEnabled(_ enabled: Bool) -> Bool {
        writeFlag("doubaowork_quota_enabled", enabled)
    }

    @discardableResult
    static func setProviderQuotaEnabled(_ provider: String, enabled: Bool) -> Bool {
        SyncSettingsFile.setProviderQuotaEnabled(provider, enabled)
    }

    @discardableResult
    static func setProviderSetting(_ value: String?, forKey key: String) -> Bool {
        SyncSettingsFile.setProviderText(value, key)
    }

    static func providerSetting(_ key: String) -> String? {
        SyncSettingsFile.providerText(key)
    }
}
