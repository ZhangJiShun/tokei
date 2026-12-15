import Foundation
import Darwin

/// `~/.tokei/config.json` 的读写。这个文件还被采集器读、被各工具开关写，
/// 所以每次只改自己的键，其余键原样保留；写入都在 `config.lock` 的排它锁里做。
enum SyncSettingsFile {
    private static var file: URL { TokeiPaths.configFile }
    private static var lockFile: URL { TokeiPaths.configLockFile }

    /// 允许单独开关额度查询的工具（键名为 `<工具>_quota_enabled`）。
    static let quotaProviders: Set<String> = [
        "cursor", "grok_bot", "zed", "sub2api", "zai", "antigravity", "devin", "minimax", "opencode_go",
    ]
    /// 允许写的文字设置。
    static let textKeys: Set<String> = [
        "sub2api_base_url", "zai_region", "zai_usage_scope", "zai_organization", "zai_project",
    ]

    private enum Refusal: Error { case unreadable, deviceAlreadyBound }

    // MARK: 同步配置

    static func readSyncConfig() -> SyncConfig? {
        guard let bytes = try? Data(contentsOf: file),
              var decoded = try? JSONDecoder().decode(SyncConfig.self, from: bytes) else { return nil }
        decoded.device_id = SyncDeviceName.normalized(decoded.device_id)
        return decoded
    }

    /// 写入同步配置的四个键。`boundDeviceID` 是调用方内存里已加载的合法设备名；
    /// 磁盘上或内存里已经绑定了设备名时，不允许换成别的名字。成功返回实际写入的配置。
    static func writeSyncConfig(_ candidate: SyncConfig, boundDeviceID: String?) -> SyncConfig? {
        guard let deviceID = SyncDeviceName.validated(candidate.device_id) else { return nil }
        var accepted = candidate
        accepted.device_id = deviceID
        return withExclusiveLock {
            // 锁里重读磁盘：别的 Tokei 进程可能刚绑定了设备名。
            var fields = (try? readFields(strict: false)) ?? [:]
            let onDisk = (fields["device_id"] as? String).flatMap(SyncDeviceName.validated)
            if let existing = onDisk ?? boundDeviceID, existing != deviceID {
                throw Refusal.deviceAlreadyBound
            }
            fields["device_id"] = accepted.device_id
            fields["sync_dir"] = accepted.sync_dir
            // 可缺省的两个键：为空就删掉。
            fields["auto_sync"] = accepted.auto_sync.map { $0 as Any }
            fields["sync_interval"] = accepted.sync_interval.map { $0 as Any }
            try writeFields(fields)
            return accepted
        }
    }

    // MARK: 工具开关与设置

    static func setFlag(_ key: String, _ enabled: Bool) -> Bool {
        update(key, to: enabled)
    }

    static func setProviderQuotaEnabled(_ provider: String, _ enabled: Bool) -> Bool {
        quotaProviders.contains(provider) && update("\(provider)_quota_enabled", to: enabled)
    }

    static func providerText(_ key: String) -> String? {
        guard textKeys.contains(key),
              let fields = try? readFields(strict: true),
              let text = (fields[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    /// 空白或 nil 会删掉这个键。
    static func setProviderText(_ value: String?, _ key: String) -> Bool {
        guard textKeys.contains(key) else { return false }
        let text = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return update(key, to: text.isEmpty ? nil : text)
    }

    // MARK: 文件读写

    /// 只改一个键；文件存在却不是 JSON 对象时失败，不覆盖原文件。
    private static func update(_ key: String, to value: Any?) -> Bool {
        withExclusiveLock {
            var fields = try readFields(strict: true)
            fields[key] = value
            try writeFields(fields)
            return true
        } ?? false
    }

    /// 文件不存在时返回空字典。strict 为 false 时，读不出或不是对象也当作空字典。
    private static func readFields(strict: Bool) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        do {
            let bytes = try Data(contentsOf: file)
            guard let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
                throw Refusal.unreadable
            }
            return object
        } catch {
            if strict { throw error }
            return [:]
        }
    }

    /// 缩进、键排序后原子写入（先写临时文件再替换，权限 0600）。
    private static func writeFields(_ fields: [String: Any]) throws {
        let bytes = try JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys])
        try AtomicFileStore.writePrivate(bytes, to: file, syncDirectory: false)
    }

    /// 在 `config.lock` 上加排它锁执行 body；建不了目录、打不开锁或 body 抛错都返回 nil。
    private static func withExclusiveLock<T>(_ body: () throws -> T) -> T? {
        let directory = file.deletingLastPathComponent()
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil
        else { return nil }
        let fd = Darwin.open(lockFile.path, O_CREAT | O_RDWR, mode_t(0o600))
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        _ = Darwin.fchmod(fd, mode_t(0o600))
        guard Darwin.lockf(fd, F_LOCK, 0) == 0 else { return nil }
        defer { _ = Darwin.lockf(fd, F_ULOCK, 0) }
        return try? body()
    }
}
