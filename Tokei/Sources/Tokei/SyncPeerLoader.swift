import Foundation

/// 读同步目录里其他设备的快照。每个文件独立判断，坏一个不影响别的；
/// 文件没变（修改时间、大小都一样）就直接用上一轮的解析结果——这一步在主线程随每轮刷新跑。
final class SyncPeerLoader {
    private struct Parsed {
        var peer: PeerDevice?
        var issues: [PeerLoadIssue]
    }

    private struct Fingerprint: Equatable {
        var modified: Date
        var size: Int
    }

    private let lock = NSLock()
    private var memo: [String: (fingerprint: Fingerprint, parsed: Parsed)] = [:]

    func load(directory: String, ownDeviceID: String) -> PeerLoadReport {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory) else {
            forgetAll()
            return PeerLoadReport(peers: [], issues: [
                PeerLoadIssue(file: directory, stage: .read, detail: L("同步目录不存在"))])
        }
        let names: [String]
        do {
            names = try fm.contentsOfDirectory(atPath: directory).sorted()
        } catch {
            forgetAll()
            return PeerLoadReport(peers: [], issues: [
                PeerLoadIssue(file: directory, stage: .read, detail: error.localizedDescription)])
        }

        lock.lock()
        let previous = memo
        lock.unlock()
        var kept: [String: (fingerprint: Fingerprint, parsed: Parsed)] = [:]
        var report = PeerLoadReport(peers: [], issues: [])

        for name in names where name.hasSuffix(".json") && !SyncDeviceName.isSnapshot(name, of: ownDeviceID) {
            let path = (directory as NSString).appendingPathComponent(name)
            let fingerprint = Self.fingerprint(of: path)
            let parsed: Parsed
            if let fingerprint, let hit = previous[path], hit.fingerprint == fingerprint {
                parsed = hit.parsed
            } else {
                parsed = Self.parse(fileName: name, path: path)
            }
            if let fingerprint { kept[path] = (fingerprint, parsed) }
            if let peer = parsed.peer { report.peers.append(peer) }
            report.issues += parsed.issues
        }

        lock.lock()
        memo = kept // 删掉的文件随之出缓存
        lock.unlock()
        return report
    }

    private func forgetAll() {
        lock.lock()
        memo = [:]
        lock.unlock()
    }

    private static func fingerprint(of path: String) -> Fingerprint? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let modified = attributes[.modificationDate] as? Date,
              let size = (attributes[.size] as? NSNumber)?.intValue else { return nil }
        return Fingerprint(modified: modified, size: size)
    }

    /// 解析一个快照文件。必需的部分（JSON 对象、整数 `_ts`、用量结构）失败就不计入这台设备；
    /// 附带的数据页、区间边界解不开只记问题，设备照样计入。
    private static func parse(fileName: String, path: String) -> Parsed {
        func failed(_ stage: PeerLoadStage, _ detail: String) -> Parsed {
            Parsed(peer: nil, issues: [PeerLoadIssue(file: fileName, stage: stage, detail: detail)])
        }

        let object: [String: Any]
        do {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            do {
                guard let top = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
                    return failed(.json, L("顶层不是对象"))
                }
                object = top
            } catch {
                return failed(.json, error.localizedDescription)
            }
        } catch {
            return failed(.read, error.localizedDescription)
        }

        guard let written = object["_ts"] as? Int else { return failed(.timestamp, L("缺少 _ts")) }
        let writtenAt = Date(timeIntervalSince1970: TimeInterval(written))

        let usage: UsageSnapshot
        do {
            // 以下划线开头的是快照元数据，不属于用量结构。
            let usageFields = object.filter { !$0.key.hasPrefix("_") }
            usage = try UsageSnapshot.decode(from: JSONSerialization.data(withJSONObject: usageFields))
        } catch {
            return failed(.usage, error.localizedDescription)
        }

        var issues: [PeerLoadIssue] = []
        func optional<T: Decodable>(_ key: String, as type: T.Type, stage: PeerLoadStage) -> T? {
            guard let raw = object[key] else { return nil }
            do {
                guard JSONSerialization.isValidJSONObject(raw) else {
                    throw CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: L("不是有效 JSON 对象")])
                }
                return try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: raw))
            } catch {
                issues.append(PeerLoadIssue(file: fileName, stage: stage, detail: error.localizedDescription))
                return nil
            }
        }
        let dashboard = optional("_dashboard", as: PeerDashboardSnapshot.self, stage: .dashboard)
        var bounds = optional("_range_bounds", as: [String: RangeBoundary].self, stage: .rangeBounds) ?? [:]
        if bounds.isEmpty {
            bounds = SyncPeriods.keyedByName(SyncPeriods.boundaries(at: writtenAt))
        }

        let peer = PeerDevice(
            deviceId: String(fileName.dropLast(".json".count)),
            lastSync: writtenAt,
            usage: usage,
            dashboard: dashboard,
            rangeBounds: bounds)
        return Parsed(peer: peer, issues: issues)
    }
}
