import AppKit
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
    /// Provider window IDs stay stable across display-language changes.
    var antigravityRemaining: [String: Double]?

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
    var antigravityRemaining: [String: Double]
    var antigravityUpdated: Int?
    var claudeUpdated: Int?
    var codexUpdated: Int?
    var grokUpdated: Int?

    init(
        claudeFiveHourRemaining: Double? = nil,
        claudeWeekRemaining: Double? = nil,
        claudeFableWeekRemaining: Double? = nil,
        codexWeekRemaining: Double? = nil,
        grokRemaining: Double? = nil,
        claudeOrg: String? = nil,
        claudeModelTotals: [String: Int] = [:],
        codexModelTotals: [String: Int] = [:],
        antigravityRemaining: [String: Double] = [:],
        antigravityUpdated: Int? = nil,
        claudeUpdated: Int? = nil,
        codexUpdated: Int? = nil,
        grokUpdated: Int? = nil
    ) {
        self.claudeFiveHourRemaining = claudeFiveHourRemaining
        self.claudeWeekRemaining = claudeWeekRemaining
        self.claudeFableWeekRemaining = claudeFableWeekRemaining
        self.codexWeekRemaining = codexWeekRemaining
        self.grokRemaining = grokRemaining
        self.claudeOrg = claudeOrg
        self.claudeModelTotals = claudeModelTotals
        self.codexModelTotals = codexModelTotals
        self.antigravityRemaining = antigravityRemaining
        self.antigravityUpdated = antigravityUpdated
        self.claudeUpdated = claudeUpdated
        self.codexUpdated = codexUpdated
        self.grokUpdated = grokUpdated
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
    var lastAntigravityUpdated: Int?
    var lastClaudeUpdated: Int?
    var lastClaudeOrg: String?
    var lastCodexUpdated: Int?
    var lastGrokUpdated: Int?
}

final class QuotaHistoryStore: ObservableObject {
    static let shared = QuotaHistoryStore()

    @Published private(set) var points: [QuotaHistoryPoint] {
        didSet { revision &+= 1 }
    }
    /// 点位每变一次加一（含同一分钟的读数合并进最后一个点），给界面做缓存判断用。
    private(set) var revision = 0

    private let fileURL: URL
    private let retentionSeconds: Int
    private var state: QuotaHistoryState
    private var diskSignature: String?

    // 写盘：内存里照常追加，编码 + 落盘（含 fsync）放到串行后台队列，并合并节流。
    private let writeQueue = DispatchQueue(label: "com.tokei.quotahistory.write", qos: .utility)
    private let pendingLock = NSLock()
    private var pendingState: QuotaHistoryState?
    private var pendingGeneration = 0
    private var flushScheduled = false
    private var isFlushing = false
    private var lastWriteAt: Date?
    private let writeInterval: TimeInterval
    private var terminateObserver: NSObjectProtocol?

    private func signature() -> String? {
        guard let values = try? FileManager.default.attributesOfItem(atPath: fileURL.path) else { return nil }
        let modified = (values[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(values[.systemFileNumber] ?? 0):\(values[.size] ?? 0):\(modified)"
    }

    /// 环境变量 TOKEI_QUOTA_HISTORY_FILE 可改指到别的文件（离屏截图用假数据验证，不碰真数据）。
    private static var defaultFileURL: URL {
        TokeiPaths.quotaHistoryFile()
    }

    init(
        fileURL: URL = QuotaHistoryStore.defaultFileURL,
        retentionHours: Int = 24 * 7,
        writeInterval: TimeInterval = 300
    ) {
        self.fileURL = fileURL
        self.writeInterval = writeInterval
        retentionSeconds = max(24, retentionHours) * 60 * 60
        let loaded = try? Self.loadState(from: fileURL)
        state = loaded ?? QuotaHistoryState()
        points = state.points.sorted { $0.timestamp < $1.timestamp }
        // A failed initial read must still be retried/protected by record().
        if loaded != nil { diskSignature = signature() }
        // 退出时同步刷一次没写的数据，保证不丢。
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.flushNow() }
    }

    deinit {
        if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver) }
    }

    /// 立刻把没写的数据同步写盘（退出时、测试用）。
    func flushNow() {
        writeQueue.sync { self.performFlush() }
    }

    private var hasPendingWrite: Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return pendingState != nil
    }

    private func performFlush() {
        pendingLock.lock()
        flushScheduled = false
        guard let snapshot = pendingState else { pendingLock.unlock(); return }
        let generation = pendingGeneration
        isFlushing = true
        pendingLock.unlock()
        defer { pendingLock.lock(); isFlushing = false; pendingLock.unlock() }

        let directory = fileURL.deletingLastPathComponent()
        // 正在还原备份：丢掉待写数据，别盖掉还原结果。
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent("restore-pending.json").path) {
            clearPending(generation)
            return
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let held = try LedgerFileLock(URL(fileURLWithPath: fileURL.path + ".lock"), timeout: 0)
            defer { withExtendedLifetime(held) {} }
            pendingLock.lock()
            let stillCurrent = pendingGeneration == generation
            pendingLock.unlock()
            guard stillCurrent else { return }
            let data = try JSONEncoder().encode(snapshot)
            try LedgerBackupService.write(data, to: fileURL)
            pendingLock.lock()
            if pendingGeneration == generation {
                diskSignature = signature()
                lastWriteAt = Date()
                pendingState = nil
            }
            pendingLock.unlock()
        } catch {
            TokeiLog.error("quota history", "write failed: \(error)")
            scheduleFlush(after: min(writeInterval, 60))
        }
    }

    private func clearPending(_ generation: Int) {
        pendingLock.lock()
        if pendingGeneration == generation { pendingState = nil }
        pendingLock.unlock()
    }

    private func scheduleFlush(after delay: TimeInterval) {
        pendingLock.lock()
        guard pendingState != nil, !flushScheduled else { pendingLock.unlock(); return }
        flushScheduled = true
        pendingLock.unlock()
        writeQueue.asyncAfter(deadline: .now() + max(0, delay)) { [weak self] in self?.performFlush() }
    }

    func record(_ capture: QuotaCapture, at date: Date = Date()) {
        let directory = fileURL.deletingLastPathComponent()
        guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent("restore-pending.json").path) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let held: LedgerFileLock
            do {
                held = try LedgerFileLock(URL(fileURLWithPath: fileURL.path + ".lock"), timeout: 0)
            } catch {
                // 本进程的后台写盘正拿着锁：这里只改内存，照常记录，不丢这一分钟。
                pendingLock.lock()
                let busy = isFlushing
                pendingLock.unlock()
                guard busy else { throw error }
                recordUnlocked(capture, at: date)
                return
            }
            defer { withExtendedLifetime(held) {} }
            guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent("restore-pending.json").path) else { return }
            let incomingSignature = signature()
            // 有没写盘的内存数据时，内存比磁盘新，不要用磁盘上的旧内容覆盖它。
            pendingLock.lock()
            let known = diskSignature
            pendingLock.unlock()
            if !hasPendingWrite, incomingSignature != known || incomingSignature == nil {
                state = try Self.loadState(from: fileURL)
                points = state.points.sorted { $0.timestamp < $1.timestamp }
                pendingLock.lock()
                diskSignature = incomingSignature
                pendingLock.unlock()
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
        pendingLock.lock()
        pendingGeneration += 1
        diskSignature = signature()
        pendingState = nil
        pendingLock.unlock()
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

        let claude5h: Double?
        let claudeWeek: Double?
        let claudeFable: Double?
        if let claudeUpdated = capture.claudeUpdated,
           claudeUpdated == state.lastClaudeUpdated,
           capture.claudeOrg == state.lastClaudeOrg {
            claude5h = nil
            claudeWeek = nil
            claudeFable = nil
        } else {
            claude5h = normalized(capture.claudeFiveHourRemaining)
            claudeWeek = normalized(capture.claudeWeekRemaining)
            claudeFable = normalized(capture.claudeFableWeekRemaining)
            if (claude5h != nil || claudeWeek != nil || claudeFable != nil),
               let claudeUpdated = capture.claudeUpdated {
                state.lastClaudeUpdated = claudeUpdated
                state.lastClaudeOrg = capture.claudeOrg
                changed = true
            }
        }

        let codexWeek: Double?
        if let codexUpdated = capture.codexUpdated, codexUpdated == state.lastCodexUpdated {
            codexWeek = nil
        } else {
            codexWeek = normalized(capture.codexWeekRemaining)
            if codexWeek != nil, let codexUpdated = capture.codexUpdated {
                state.lastCodexUpdated = codexUpdated
                changed = true
            }
        }

        let grokRem: Double?
        if let grokUpdated = capture.grokUpdated, grokUpdated == state.lastGrokUpdated {
            grokRem = nil
        } else {
            grokRem = normalized(capture.grokRemaining)
            if grokRem != nil, let grokUpdated = capture.grokUpdated {
                state.lastGrokUpdated = grokUpdated
                changed = true
            }
        }

        let agyRemaining: [String: Double]?
        if let agyUpdated = capture.antigravityUpdated, agyUpdated == state.lastAntigravityUpdated {
            agyRemaining = nil
        } else {
            agyRemaining = normalizedWindows(capture.antigravityRemaining)
            if agyRemaining != nil, let agyUpdated = capture.antigravityUpdated {
                state.lastAntigravityUpdated = agyUpdated
                changed = true
            }
        }

        let incoming = QuotaHistoryPoint(
            timestamp: minute,
            claudeFiveHourRemaining: claude5h,
            claudeWeekRemaining: claudeWeek,
            claudeFableWeekRemaining: claudeFable,
            codexWeekRemaining: codexWeek,
            claudeActivity: claudeActivity,
            codexActivity: codexActivity,
            grokRemaining: grokRem,
            claudeOrg: capture.claudeOrg,
            antigravityRemaining: agyRemaining
        )

        let hasUsefulData = incoming.claudeFiveHourRemaining != nil ||
            incoming.claudeWeekRemaining != nil ||
            incoming.claudeFableWeekRemaining != nil ||
            incoming.codexWeekRemaining != nil ||
            incoming.grokRemaining != nil ||
            incoming.antigravityRemaining != nil ||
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

    /// 只登记「待写」快照（值拷贝）；真正的编码和落盘在后台队列，最多每 writeInterval 秒一次。
    private func saveState() {
        pendingLock.lock()
        pendingState = state
        pendingGeneration += 1
        let wait = lastWriteAt.map { max(0, writeInterval - Date().timeIntervalSince($0)) } ?? 0
        pendingLock.unlock()
        scheduleFlush(after: wait)
    }

    private func normalized(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(100, max(0, value))
    }

    private func normalizedWindows(_ windows: [String: Double]) -> [String: Double]? {
        let valid = windows.filter { !$0.key.isEmpty && $0.value.isFinite && (0...100).contains($0.value) }
        return valid.isEmpty ? nil : valid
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
        let sameClaudeAccount = existing.claudeOrg == nil || incoming.claudeOrg == nil || existing.claudeOrg == incoming.claudeOrg
        if sameClaudeAccount {
            merged.claudeFiveHourRemaining =
                incoming.claudeFiveHourRemaining ?? existing.claudeFiveHourRemaining
            merged.claudeWeekRemaining =
                incoming.claudeWeekRemaining ?? existing.claudeWeekRemaining
            merged.claudeFableWeekRemaining =
                incoming.claudeFableWeekRemaining ?? existing.claudeFableWeekRemaining
            merged.claudeOrg = incoming.claudeOrg ?? existing.claudeOrg
        }
        merged.codexWeekRemaining =
            incoming.codexWeekRemaining ?? existing.codexWeekRemaining
        merged.grokRemaining =
            incoming.grokRemaining ?? existing.grokRemaining
        if let windows = incoming.antigravityRemaining {
            merged.antigravityRemaining = (existing.antigravityRemaining ?? [:])
                .merging(windows) { _, latest in latest }
        }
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
