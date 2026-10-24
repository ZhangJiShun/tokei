import Combine
import Foundation

struct QuotaModelActivity: Codable, Equatable, Identifiable {
    var model: String
    var tokenDelta: Int

    var id: String { model }
}

struct QuotaHistoryPoint: Codable, Equatable, Identifiable {
    var timestamp: Int
    var claudeFiveHourRemaining: Double?
    var claudeWeekRemaining: Double?
    var claudeFableWeekRemaining: Double?
    var codexWeekRemaining: Double?
    var claudeActivity: [QuotaModelActivity] = []
    var codexActivity: [QuotaModelActivity] = []
    /// Grok 当前额度周期的剩余百分比。可选字段：旧版落盘的历史文件里没有它，照常能读。
    var grokRemaining: Double?
    /// 上面三个 Claude 额度是哪个账号（组织 ID）的读数；桌面版只登录了一个账号、或旧版落盘的点位没有。
    var claudeOrg: String?

    var id: Int { timestamp }
}

struct QuotaCapture {
    var claudeFiveHourRemaining: Double?
    var claudeWeekRemaining: Double?
    var claudeFableWeekRemaining: Double?
    var codexWeekRemaining: Double?
    var grokRemaining: Double?
    var claudeOrg: String?
    var claudeModelTotals: [String: Int]
    var codexModelTotals: [String: Int]

    init(
        claudeFiveHourRemaining: Double? = nil,
        claudeWeekRemaining: Double? = nil,
        claudeFableWeekRemaining: Double? = nil,
        codexWeekRemaining: Double? = nil,
        grokRemaining: Double? = nil,
        claudeOrg: String? = nil,
        claudeModelTotals: [String: Int] = [:],
        codexModelTotals: [String: Int] = [:]
    ) {
        self.claudeFiveHourRemaining = claudeFiveHourRemaining
        self.claudeWeekRemaining = claudeWeekRemaining
        self.claudeFableWeekRemaining = claudeFableWeekRemaining
        self.codexWeekRemaining = codexWeekRemaining
        self.grokRemaining = grokRemaining
        self.claudeOrg = claudeOrg
        self.claudeModelTotals = claudeModelTotals
        self.codexModelTotals = codexModelTotals
    }
}

private struct QuotaHistoryState: Codable {
    var version = 1
    var points: [QuotaHistoryPoint] = []
    var lastClaudeModelTotals: [String: Int] = [:]
    var lastCodexModelTotals: [String: Int] = [:]
    var hasClaudeBaseline = false
    var hasCodexBaseline = false
    var claudeBaselineDay: Int?
    var codexBaselineDay: Int?
}

final class QuotaHistoryStore: ObservableObject {
    static let shared = QuotaHistoryStore()

    @Published private(set) var points: [QuotaHistoryPoint]

    private let fileURL: URL
    private let retentionSeconds: Int
    private var state: QuotaHistoryState
    private var diskSignature: String?

    private func signature() -> String? {
        guard let values = try? FileManager.default.attributesOfItem(atPath: fileURL.path) else { return nil }
        let modified = (values[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(values[.systemFileNumber] ?? 0):\(values[.size] ?? 0):\(modified)"
    }

    /// 环境变量 TOKEI_QUOTA_HISTORY_FILE 可改指到别的文件（离屏截图用假数据验证，不碰真数据）。
    private static var defaultFileURL: URL {
        if let path = ProcessInfo.processInfo.environment["TOKEI_QUOTA_HISTORY_FILE"], !path.isEmpty {
            return URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tokei/quota_history.json")
    }

    init(
        fileURL: URL = QuotaHistoryStore.defaultFileURL,
        retentionHours: Int = 24 * 7
    ) {
        self.fileURL = fileURL
        retentionSeconds = max(24, retentionHours) * 60 * 60
        let loaded = try? Self.loadState(from: fileURL)
        state = loaded ?? QuotaHistoryState()
        points = state.points.sorted { $0.timestamp < $1.timestamp }
        // A failed initial read must still be retried/protected by record().
        if loaded != nil { diskSignature = signature() }
    }

    func record(_ capture: QuotaCapture, at date: Date = Date()) {
        let directory = fileURL.deletingLastPathComponent()
        guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent("restore-pending.json").path) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let held = try LedgerFileLock(URL(fileURLWithPath: fileURL.path + ".lock"), timeout: 0)
            defer { withExtendedLifetime(held) {} }
            guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent("restore-pending.json").path) else { return }
            let incomingSignature = signature()
            if incomingSignature != diskSignature || incomingSignature == nil {
                state = try Self.loadState(from: fileURL)
                points = state.points.sorted { $0.timestamp < $1.timestamp }
                diskSignature = incomingSignature
            }
            recordUnlocked(capture, at: date)
        } catch {
            // Keep existing bytes, including damaged/unsupported history. Never
            // turn a failed read or a restore lock into an empty writable state.
            fputs("Tokei quota history preserved: read or lock unavailable\n", stderr)
        }
    }

    func reloadFromDisk() {
        guard let reloaded = try? Self.loadState(from: fileURL) else { return }
        state = reloaded
        points = state.points.sorted { $0.timestamp < $1.timestamp }
        diskSignature = signature()
    }

    private func recordUnlocked(_ capture: QuotaCapture, at date: Date) {
        let minute = Int(date.timeIntervalSince1970 / 60) * 60
        let day = Int(Calendar.current.startOfDay(for: date).timeIntervalSince1970)
        let cutoff = minute - retentionSeconds
        var changed = false

        let retained = points.filter { $0.timestamp >= cutoff }
        if retained != points {
            points = retained
            changed = true
        }

        let claudeBaseline = prepareBaseline(
            previous: state.lastClaudeModelTotals,
            hasBaseline: state.hasClaudeBaseline,
            baselineDay: state.claudeBaselineDay,
            currentDay: day
        )
        let codexBaseline = prepareBaseline(
            previous: state.lastCodexModelTotals,
            hasBaseline: state.hasCodexBaseline,
            baselineDay: state.codexBaselineDay,
            currentDay: day
        )
        let claudeActivity = activity(
            current: capture.claudeModelTotals,
            previous: claudeBaseline.previous,
            hasBaseline: claudeBaseline.hasBaseline
        )
        let codexActivity = activity(
            current: capture.codexModelTotals,
            previous: codexBaseline.previous,
            hasBaseline: codexBaseline.hasBaseline
        )

        let nextClaudeBaseline = updatedBaseline(
            current: capture.claudeModelTotals,
            prepared: claudeBaseline,
            existingDay: state.claudeBaselineDay,
            currentDay: day
        )
        state.lastClaudeModelTotals = nextClaudeBaseline.totals
        state.hasClaudeBaseline = nextClaudeBaseline.hasBaseline
        state.claudeBaselineDay = nextClaudeBaseline.day

        let nextCodexBaseline = updatedBaseline(
            current: capture.codexModelTotals,
            prepared: codexBaseline,
            existingDay: state.codexBaselineDay,
            currentDay: day
        )
        state.lastCodexModelTotals = nextCodexBaseline.totals
        state.hasCodexBaseline = nextCodexBaseline.hasBaseline
        state.codexBaselineDay = nextCodexBaseline.day

        let incoming = QuotaHistoryPoint(
            timestamp: minute,
            claudeFiveHourRemaining: normalized(capture.claudeFiveHourRemaining),
            claudeWeekRemaining: normalized(capture.claudeWeekRemaining),
            claudeFableWeekRemaining: normalized(capture.claudeFableWeekRemaining),
            codexWeekRemaining: normalized(capture.codexWeekRemaining),
            claudeActivity: claudeActivity,
            codexActivity: codexActivity,
            grokRemaining: normalized(capture.grokRemaining),
            claudeOrg: capture.claudeOrg
        )

        let hasUsefulData = incoming.claudeFiveHourRemaining != nil ||
            incoming.claudeWeekRemaining != nil ||
            incoming.claudeFableWeekRemaining != nil ||
            incoming.codexWeekRemaining != nil ||
            incoming.grokRemaining != nil ||
            !incoming.claudeActivity.isEmpty ||
            !incoming.codexActivity.isEmpty

        if hasUsefulData {
            if let lastIndex = points.indices.last, points[lastIndex].timestamp == minute {
                let merged = merge(points[lastIndex], with: incoming)
                if merged != points[lastIndex] {
                    points[lastIndex] = merged
                    changed = true
                }
            } else {
                points.append(incoming)
                changed = true
            }
        }

        if changed || nextClaudeBaseline.changed || nextCodexBaseline.changed {
            state.points = points
            saveState()
        }
    }

    func points(since date: Date) -> [QuotaHistoryPoint] {
        let cutoff = Int(date.timeIntervalSince1970)
        return points.filter { $0.timestamp >= cutoff }
    }

    private static func loadState(from fileURL: URL) throws -> QuotaHistoryState {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return QuotaHistoryState()
        }
            let data = try LedgerBackupService.read(fileURL)
            let decoded = try JSONDecoder().decode(QuotaHistoryState.self, from: data)
            guard decoded.version == 1 else {
                throw LedgerBackupError.unsupported
            }
            _ = try LedgerBackupService.validate(["ledger.json": Data("{\"v\":1,\"tools\":{}}".utf8),
                                                  "quota_history.json": data])
            return decoded
    }

    private func saveState() {
        let directory = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(state)
            try LedgerBackupService.write(data, to: fileURL)
            diskSignature = signature()
        } catch {
            fputs("Tokei quota history write failed: \(error)\n", stderr)
        }
    }

    private func normalized(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(100, max(0, value))
    }

    private func activity(
        current: [String: Int],
        previous: [String: Int],
        hasBaseline: Bool
    ) -> [QuotaModelActivity] {
        guard hasBaseline else { return [] }
        return current.compactMap { model, total in
            let delta = total - (previous[model] ?? 0)
            guard delta > 0 else { return nil }
            return QuotaModelActivity(model: model, tokenDelta: delta)
        }.sorted {
            if $0.tokenDelta == $1.tokenDelta { return $0.model < $1.model }
            return $0.tokenDelta > $1.tokenDelta
        }
    }

    private func prepareBaseline(
        previous: [String: Int],
        hasBaseline: Bool,
        baselineDay: Int?,
        currentDay: Int
    ) -> (previous: [String: Int], hasBaseline: Bool, dayChanged: Bool) {
        let dayChanged = baselineDay != nil && baselineDay != currentDay
        if dayChanged {
            return ([:], false, true)
        }
        return (previous, hasBaseline, false)
    }

    private func updatedBaseline(
        current: [String: Int],
        prepared: (previous: [String: Int], hasBaseline: Bool, dayChanged: Bool),
        existingDay: Int?,
        currentDay: Int
    ) -> (totals: [String: Int], hasBaseline: Bool, day: Int?, changed: Bool) {
        // A successful top-level refresh can still contain an empty tool range when one
        // scanner fails. Preserve a non-empty same-day baseline so recovery does not
        // attribute the whole day to one minute.
        let shouldReplace = prepared.dayChanged || !prepared.hasBaseline ||
            !current.isEmpty || prepared.previous.isEmpty
        guard shouldReplace else {
            return (prepared.previous, prepared.hasBaseline, existingDay, false)
        }
        let changed = prepared.previous != current ||
            !prepared.hasBaseline || existingDay != currentDay
        return (current, true, currentDay, changed)
    }

    private func merge(
        _ existing: QuotaHistoryPoint,
        with incoming: QuotaHistoryPoint
    ) -> QuotaHistoryPoint {
        var merged = existing
        merged.claudeFiveHourRemaining =
            incoming.claudeFiveHourRemaining ?? existing.claudeFiveHourRemaining
        merged.claudeWeekRemaining =
            incoming.claudeWeekRemaining ?? existing.claudeWeekRemaining
        merged.claudeFableWeekRemaining =
            incoming.claudeFableWeekRemaining ?? existing.claudeFableWeekRemaining
        merged.codexWeekRemaining =
            incoming.codexWeekRemaining ?? existing.codexWeekRemaining
        merged.grokRemaining =
            incoming.grokRemaining ?? existing.grokRemaining
        merged.claudeOrg = incoming.claudeOrg ?? existing.claudeOrg
        merged.claudeActivity = mergeActivity(existing.claudeActivity, incoming.claudeActivity)
        merged.codexActivity = mergeActivity(existing.codexActivity, incoming.codexActivity)
        return merged
    }

    private func mergeActivity(
        _ existing: [QuotaModelActivity],
        _ incoming: [QuotaModelActivity]
    ) -> [QuotaModelActivity] {
        var totals = Dictionary(uniqueKeysWithValues: existing.map { ($0.model, $0.tokenDelta) })
        for activity in incoming {
            totals[activity.model, default: 0] += activity.tokenDelta
        }
        return totals.map { QuotaModelActivity(model: $0.key, tokenDelta: $0.value) }
            .sorted {
                if $0.tokenDelta == $1.tokenDelta { return $0.model < $1.model }
                return $0.tokenDelta > $1.tokenDelta
            }
    }
}
