import Foundation
import CryptoKit
import Darwin

/// The collector uses flock too. Keep lock order: scan cache → ledger → history.
final class LedgerFileLock {
    private let descriptor: Int32
    init(_ url: URL, timeout: TimeInterval = 3) throws {
        descriptor = Darwin.open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw LedgerBackupError.unavailable }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK,
                  ProcessInfo.processInfo.systemUptime < deadline else {
                close(descriptor)
                throw LedgerBackupError.busy
            }
            usleep(10_000)
        }
    }
    deinit { flock(descriptor, LOCK_UN); close(descriptor) }
}

enum LedgerBackupError: Error { case unavailable, invalid, unsupported, busy, changed, unfinished }

struct LedgerBackupSummary: Codable, Equatable {
    var tools: Int
    var days: Int
    var first: String?
    var last: String?
    var historyPoints: Int
}

struct LedgerBackupManifest: Codable {
    struct File: Codable { var bytes: Int; var sha256: String }
    var version = 1
    var kind = "backup"
    var createdAt: Date
    var files: [String: File]
    var summary: LedgerBackupSummary?
}

struct LedgerRestorePreview {
    var directory: URL
    var backup: LedgerBackupSummary
    var current: LedgerBackupSummary?
    var currentHashes: [String: String]
    var backupHashes: [String: String]
}

/// Standalone local data operations: never invoke collection, credentials or sync.
struct LedgerBackupService {
    let home: URL
    var installFile: (Data, URL) throws -> Void = LedgerBackupService.write
    private var directory: URL { home.appendingPathComponent(".tokei") }
    private var pending: URL { directory.appendingPathComponent("restore-pending.json") }
    private let names = ["ledger.json", "quota_history.json"]
    static let maximumBytes = 64 * 1024 * 1024

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func read(_ url: URL) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw LedgerBackupError.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= maximumBytes else { throw LedgerBackupError.invalid }
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else { throw LedgerBackupError.invalid }
        return data
    }

    static func write(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".tokei-" + UUID().uuidString)
        let fd = Darwin.open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw LedgerBackupError.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: data)
        guard fsync(fd) == 0 else { throw LedgerBackupError.unavailable }
        guard rename(temporary.path, url.path) == 0 else { throw LedgerBackupError.unavailable }
        let folder = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY)
        if folder >= 0 { defer { close(folder) }; guard fsync(folder) == 0 else { throw LedgerBackupError.unavailable } }
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    private func locks(includeScan: Bool = false) throws -> [LedgerFileLock] {
        try prepareDirectory()
        var result: [LedgerFileLock] = []
        if includeScan {
            let cache = ProcessInfo.processInfo.environment["TOKEI_CACHE_DIR"].map { URL(fileURLWithPath: $0) }
                ?? directory.appendingPathComponent("cache")
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            result.append(try LedgerFileLock(cache.appendingPathComponent("scan_cache.json.lock")))
        }
        for name in names { result.append(try LedgerFileLock(directory.appendingPathComponent(name + ".lock"))) }
        return result
    }

    private func currentFiles() throws -> [String: Data] {
        var files: [String: Data] = [:]
        for name in names where FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) {
            files[name] = try Self.read(directory.appendingPathComponent(name))
        }
        return files
    }

    private static func strictJSONObject(_ data: Data) throws -> Any {
        do {
            return try JSONIntegrity.object(data)
        } catch is JSONIntegrityError {
            throw LedgerBackupError.invalid
        }
    }

    static func validate(_ files: [String: Data]) throws -> LedgerBackupSummary {
        guard let data = files["ledger.json"],
              let ledger = try strictJSONObject(data) as? [String: Any],
              let version = ledger["v"] as? Int, version == 1 else { throw LedgerBackupError.unsupported }
        guard let schema = ledger["v"] as? NSNumber, CFGetTypeID(schema) != CFBooleanGetTypeID() else { throw LedgerBackupError.invalid }
        guard let tools = ledger["tools"] as? [String: [String: Any]] else { throw LedgerBackupError.invalid }
        var dates: [String] = []
        let formatter = DateFormatter(); formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"; formatter.isLenient = false
        let counters: Set<String> = ["in", "out", "cr", "cw", "reason", "cached", "thoughts", "tokens", "est", "calls", "tools", "turns", "messages", "usage_calls", "duration", "sub_agents"]
        func integer(_ value: Any?) throws -> Int {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let value = value as? Int, value >= 0 else { throw LedgerBackupError.invalid }
            return value
        }
        func hours(_ value: Any) throws {
            guard let values = value as? [Any], values.count == 24 else { throw LedgerBackupError.invalid }
            for value in values { _ = try integer(value) }
        }
        for (key, value) in ledger where key.hasSuffix("_schema") { _ = try integer(value) }
        if let generation = ledger["_restore_generation"], !(generation is String) { throw LedgerBackupError.invalid }
        func record(_ value: Any) throws {
            guard let value = value as? [String: Any] else { throw LedgerBackupError.invalid }
            for (key, item) in value {
                if key.hasSuffix("_version") { _ = try integer(item) }
                if counters.contains(key) || ["cost", "cost_cny", "credits"].contains(key) {
                    guard let number = item as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                          number.doubleValue.isFinite, number.doubleValue >= 0,
                          !counters.contains(key) || key == "duration" || number.doubleValue.rounded() == number.doubleValue else {
                        throw LedgerBackupError.invalid
                    }
                }
                if let number = item as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                    guard number.doubleValue.isFinite, number.doubleValue >= 0 else { throw LedgerBackupError.invalid }
                }
                if key == "models" || key == "_sources" {
                    guard let children = item as? [String: Any] else { throw LedgerBackupError.invalid }
                    for child in children.values { try record(child) }
                }
                if key == "hours" { try hours(item) }
                if key == "model_hours" {
                    guard let models = item as? [String: Any] else { throw LedgerBackupError.invalid }
                    for value in models.values { try hours(value) }
                }
                if key == "projects" || key == "sessions" || key == "usage_sessions" {
                    if key != "projects", item is NSNumber { _ = try integer(item) }
                    else if !(item is [String]) { throw LedgerBackupError.invalid }
                }
            }
        }
        for days in tools.values {
            for (date, value) in days {
                guard let parsed = formatter.date(from: date), formatter.string(from: parsed) == date else {
                    throw LedgerBackupError.invalid
                }
                try record(value); dates.append(date)
            }
        }
        var points = 0
        if let history = files["quota_history.json"] {
            guard let object = try strictJSONObject(history) as? [String: Any],
                  let entries = object["points"] as? [[String: Any]] else { throw LedgerBackupError.invalid }
            guard try integer(object["version"]) == 1 else { throw LedgerBackupError.unsupported }
            for name in ["hasClaudeBaseline", "hasCodexBaseline"] {
                guard let value = object[name] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { throw LedgerBackupError.invalid }
            }
            for name in ["lastClaudeModelTotals", "lastCodexModelTotals"] {
                guard let totals = object[name] as? [String: Any] else { throw LedgerBackupError.invalid }
                for value in totals.values { _ = try integer(value) }
            }
            for name in ["claudeBaselineDay", "codexBaselineDay"] {
                if let value = object[name], !(value is NSNull) { _ = try integer(value) }
            }
            var timestamps: Set<Int> = []
            for entry in entries {
                guard timestamps.insert(try integer(entry["timestamp"])).inserted else { throw LedgerBackupError.invalid }
                for name in ["claudeFiveHourRemaining", "claudeWeekRemaining", "claudeFableWeekRemaining", "codexWeekRemaining", "grokRemaining"] {
                    if let value = entry[name], !(value is NSNull) {
                        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite,
                              (0...100).contains(number.doubleValue) else { throw LedgerBackupError.invalid }
                    }
                }
                for name in ["claudeActivity", "codexActivity"] {
                    guard let activities = entry[name] as? [[String: Any]] else { throw LedgerBackupError.invalid }
                    var models: Set<String> = []
                    for activity in activities {
                        guard let model = activity["model"] as? String, models.insert(model).inserted else { throw LedgerBackupError.invalid }
                        _ = try integer(activity["tokenDelta"])
                    }
                }
            }
            points = entries.count
        }
        return .init(tools: tools.count, days: dates.count, first: dates.min(), last: dates.max(), historyPoints: points)
    }

    private func save(_ files: [String: Data], parent: URL, kind: String = "backup") throws -> URL {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let target = parent.appendingPathComponent("Tokei-" + kind + "-" + stamp + "-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var entries: [String: LedgerBackupManifest.File] = [:]
        for (name, data) in files {
            try Self.write(data, to: target.appendingPathComponent(name))
            entries[name] = .init(bytes: data.count, sha256: Self.digest(data))
        }
        let manifest = LedgerBackupManifest(kind: kind, createdAt: Date(), files: entries,
                                            summary: kind == "backup" ? try Self.validate(files) : nil)
        try Self.write(JSONEncoder().encode(manifest), to: target.appendingPathComponent("manifest.json"))
        for (name, data) in files {
            guard try Self.read(target.appendingPathComponent(name)) == data else { throw LedgerBackupError.invalid }
        }
        return target
    }

    func check() throws -> LedgerBackupSummary {
        let held = try locks(); defer { withExtendedLifetime(held) {} }
        guard !FileManager.default.fileExists(atPath: pending.path) else { throw LedgerBackupError.unfinished }
        return try Self.validate(currentFiles())
    }

    func backup(to parent: URL) throws -> URL {
        let held = try locks(); defer { withExtendedLifetime(held) {} }
        guard !FileManager.default.fileExists(atPath: pending.path) else { throw LedgerBackupError.unfinished }
        let files = try currentFiles(); _ = try Self.validate(files)
        let target = try save(files, parent: parent)
        _ = try verifiedBackup(target)
        return target
    }

    private func verifiedBackup(_ source: URL) throws -> [String: Data] {
        guard try source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw LedgerBackupError.invalid }
        let manifestData = try Self.read(source.appendingPathComponent("manifest.json"))
        _ = try Self.strictJSONObject(manifestData)
        let manifest = try JSONDecoder().decode(LedgerBackupManifest.self, from: manifestData)
        guard manifest.version == 1 else { throw LedgerBackupError.unsupported }
        guard Set(manifest.files.keys).isSubset(of: Set(names)), manifest.files["ledger.json"] != nil else { throw LedgerBackupError.invalid }
        let children = try FileManager.default.contentsOfDirectory(atPath: source.path)
        guard Set(children).isSubset(of: Set(manifest.files.keys).union(["manifest.json"])) else { throw LedgerBackupError.invalid }
        var files: [String: Data] = [:]
        for (name, entry) in manifest.files {
            let data = try Self.read(source.appendingPathComponent(name))
            guard data.count == entry.bytes, Self.digest(data) == entry.sha256 else { throw LedgerBackupError.invalid }
            files[name] = data
        }
        _ = try Self.validate(files)
        return files
    }

    func preview(_ source: URL) throws -> LedgerRestorePreview {
        let backup = try verifiedBackup(source)
        let held = try locks(); defer { withExtendedLifetime(held) {} }
        let current = try currentFiles()
        return .init(directory: source, backup: try Self.validate(backup), current: try? Self.validate(current),
                     currentHashes: current.mapValues(Self.digest), backupHashes: backup.mapValues(Self.digest))
    }

    /// The caller must show the preview and obtain explicit confirmation first.
    func restore(_ preview: LedgerRestorePreview) throws -> URL {
        let held = try locks(includeScan: true); defer { withExtendedLifetime(held) {} }
        var incoming = try verifiedBackup(preview.directory)
        let current = try currentFiles()
        guard current.mapValues(Self.digest) == preview.currentHashes,
              incoming.mapValues(Self.digest) == preview.backupHashes else { throw LedgerBackupError.changed }
        let safetyRoot = directory.appendingPathComponent("backups")
        try FileManager.default.createDirectory(at: safetyRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let safety = try save(current, parent: safetyRoot, kind: "safety")
        // 前面的校验应该已经保证它存在且是对象；万一备份在校验后被换掉，报「无效」而不是让 App 崩溃。
        guard let ledgerData = incoming["ledger.json"],
              var ledger = try JSONSerialization.jsonObject(with: ledgerData) as? [String: Any]
        else { throw LedgerBackupError.invalid }
        ledger["_restore_generation"] = UUID().uuidString
        incoming["ledger.json"] = try JSONSerialization.data(withJSONObject: ledger, options: [.sortedKeys])
        try Self.write(JSONEncoder().encode(["safety": safety.lastPathComponent]), to: pending)
        // On interruption or any write failure leave the marker and exact safety
        // copies. Both writers refuse new data until an explicit restore succeeds.
        for name in names {
            if let data = incoming[name] { try installFile(data, directory.appendingPathComponent(name)) }
        }
        for (name, data) in incoming {
            guard try Self.read(directory.appendingPathComponent(name)) == data else { throw LedgerBackupError.invalid }
        }
        try FileManager.default.removeItem(at: pending)
        return safety
    }
}
