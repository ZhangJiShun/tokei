import Foundation

// 多设备同步层的数据形状：配置、快照命令、同步结果、对端设备与读取问题。
// 字段名对应 ~/.tokei/config.json 与同步快照里的键，改名会破坏已在用的设备。

/// `~/.tokei/config.json` 里同步相关的四个键；键名就是文件里的字段名，不能改。
struct SyncConfig: Codable {
    var device_id: String
    var sync_dir: String
    var auto_sync: Bool?
    /// 分钟
    var sync_interval: Int?
}

/// 生成本机快照的命令；有监督进程（Python）时由它加锁、限时、收尾整个进程组。
struct SyncCommand {
    var executable: String
    var arguments: [String]
    var supervisorExecutable: String? = nil
    var supervisorArguments: [String] = []
    var transactionTimeout: TimeInterval = 240
}

enum GitSyncCode: String {
    case success, busy, invalidConfiguration, invalidRepository, foreignOperation, detachedHead
    case dirtyRepository, snapshotFailed, fetchFailed, commitFailed, rebaseFailed, recoveryFailed
    case pushFailed, timedOut, unknown
}

struct GitSyncResult {
    var code: GitSyncCode
    var output: String
    var succeeded: Bool { code == .success }
}

/// 另一台设备的快照解析结果。
struct PeerDevice: Identifiable {
    var deviceId: String
    var lastSync: Date
    var usage: UsageSnapshot
    var dashboard: PeerDashboardSnapshot? = nil
    /// 键是 RangeKey.rawValue，值是那台设备写快照时各区间的日期边界。
    var rangeBounds: [String: RangeBoundary]

    var id: String { deviceId }
}

struct PeerDashboardSnapshot: Codable {
    var daily: [DailyCost] = []
    var wrapped: [String: WrappedData] = [:]
}

/// 一个统计区间的 [start, end) 日期（yyyy-MM-dd）；「全部」两端都为空。
struct RangeBoundary: Codable, Equatable {
    var start: String?
    var end: String?
}

/// 解析对端快照时出问题的环节；原始值是界面上显示的名字。
enum PeerLoadStage: String {
    case configuration = "配置" // l10n-ignore
    case read = "读取" // l10n-ignore
    case json = "JSON"
    case timestamp = "时间戳" // l10n-ignore
    case usage = "用量结构" // l10n-ignore
    case dashboard = "面板数据" // l10n-ignore
    case rangeBounds = "时间范围" // l10n-ignore
}

struct PeerLoadIssue: Identifiable {
    var file: String
    var stage: PeerLoadStage
    var detail: String

    var id: String { [file, stage.rawValue, detail].joined(separator: "|") }
    var summary: String { L("%@：%@失败，%@", file, L(stage.rawValue), detail) }
}

struct PeerLoadReport {
    var peers: [PeerDevice]
    var issues: [PeerLoadIssue]
}

/// 设备名规则：它同时是快照文件名，所以不能含路径分隔符和控制字符。
enum SyncDeviceName {
    static let maxLength = 128

    /// 去掉首尾空白（含换行）。
    static func normalized(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 合法就返回去掉首尾空白后的名字，否则 nil。
    static func validated(_ raw: String) -> String? {
        let name = normalized(raw)
        guard !name.isEmpty, name.count <= maxLength, name != ".", name != ".." else { return nil }
        let forbidden = name.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar == "/" || scalar == "\\"
        }
        return forbidden ? nil : name
    }

    /// 文件是不是这台设备的快照（macOS 默认文件系统不分大小写）。
    static func isSnapshot(_ fileName: String, of deviceID: String) -> Bool {
        fileName.caseInsensitiveCompare(deviceID + ".json") == .orderedSame
    }
}
