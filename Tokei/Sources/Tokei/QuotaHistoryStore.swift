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

    /// 历史文件的「指纹」（文件编号:大小:修改时间），用来判断磁盘上的内容有没有被别处改过。
    private func signature() -> String? {
        guard let info = try? FileManager.default.attributesOfItem(atPath: fileURL.path) else { return nil }
        let touched = (info[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(info[.systemFileNumber] ?? 0):\(info[.size] ?? 0):\(touched)"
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

    /// 把某个工具「上一次的模型累计」往前滚一步：返回这一分钟各模型新增的 token，以及新的基线。
    /// 跨天就从零开始；某个扫描器偶尔返回空时，保留同一天里非空的基线，免得恢复后把一整天算在一分钟里。
    private func rollBaseline(
        current: [String: Int], last: [String: Int], seeded: Bool, since: Int?, today: Int
    ) -> (activity: [QuotaModelActivity], totals: [String: Int], seeded: Bool, since: Int?, touched: Bool) {
        let crossedDay = since != nil && since != today
        let base = crossedDay ? [:] : last
        let hasBase = crossedDay ? false : seeded
        let delta = activity(current: current, previous: base, hasBaseline: hasBase)
        let mustReplace = crossedDay || !hasBase || !current.isEmpty || base.isEmpty
        guard mustReplace else { return (delta, base, hasBase, since, false) }
        let touched = base != current || !hasBase || since != today
        return (delta, current, true, today, touched)
    }

    private func recordUnlocked(_ capture: QuotaCapture, at date: Date) {
        let minute = Int(date.timeIntervalSince1970 / 60) * 60
        let today = Int(Calendar.current.startOfDay(for: date).timeIntervalSince1970)
        var dirty = false

        // 先丢掉超出保留期的老点位
        let alive = points.filter { $0.timestamp >= minute - retentionSeconds }
        if alive != points {
            points = alive
            dirty = true
        }

        let claudeRoll = rollBaseline(current: capture.claudeModelTotals, last: state.lastClaudeModelTotals,
                                      seeded: state.hasClaudeBaseline, since: state.claudeBaselineDay, today: today)
        (state.lastClaudeModelTotals, state.hasClaudeBaseline, state.claudeBaselineDay) =
            (claudeRoll.totals, claudeRoll.seeded, claudeRoll.since)
        let codexRoll = rollBaseline(current: capture.codexModelTotals, last: state.lastCodexModelTotals,
                                     seeded: state.hasCodexBaseline, since: state.codexBaselineDay, today: today)
        (state.lastCodexModelTotals, state.hasCodexBaseline, state.codexBaselineDay) =
            (codexRoll.totals, codexRoll.seeded, codexRoll.since)

        // 额度读数自带「更新时间」。和上次记下的一样，说明还是那份旧数据：这一分钟不记，免得画出一段假的平线。
        // 读到了新数据，就把它的更新时间记下来。
        func isRepeat(_ stamp: Int?, _ last: Int?) -> Bool { stamp != nil && stamp == last }

        var claudeNew: (five: Double?, week: Double?, fable: Double?) = (nil, nil, nil)
        if !(isRepeat(capture.claudeUpdated, state.lastClaudeUpdated) && capture.claudeOrg == state.lastClaudeOrg) {
            claudeNew = (normalized(capture.claudeFiveHourRemaining), normalized(capture.claudeWeekRemaining),
                         normalized(capture.claudeFableWeekRemaining))
            if let stamp = capture.claudeUpdated, claudeNew.five != nil || claudeNew.week != nil || claudeNew.fable != nil {
                state.lastClaudeUpdated = stamp
                state.lastClaudeOrg = capture.claudeOrg
                dirty = true
            }
        }

        var codexNew: Double?
        if !isRepeat(capture.codexUpdated, state.lastCodexUpdated) {
            codexNew = normalized(capture.codexWeekRemaining)
            if let stamp = capture.codexUpdated, codexNew != nil {
                state.lastCodexUpdated = stamp
                dirty = true
            }
        }

        var grokNew: Double?
        if !isRepeat(capture.grokUpdated, state.lastGrokUpdated) {
            grokNew = normalized(capture.grokRemaining)
            if let stamp = capture.grokUpdated, grokNew != nil {
                state.lastGrokUpdated = stamp
                dirty = true
            }
        }

        var agyNew: [String: Double]?
        if !isRepeat(capture.antigravityUpdated, state.lastAntigravityUpdated) {
            agyNew = normalizedWindows(capture.antigravityRemaining)
            if let stamp = capture.antigravityUpdated, agyNew != nil {
                state.lastAntigravityUpdated = stamp
                dirty = true
            }
        }

        let fresh = QuotaHistoryPoint(
            timestamp: minute,
            claudeFiveHourRemaining: claudeNew.five,
            claudeWeekRemaining: claudeNew.week,
            claudeFableWeekRemaining: claudeNew.fable,
            codexWeekRemaining: codexNew,
            claudeActivity: claudeRoll.activity,
            codexActivity: codexRoll.activity,
            grokRemaining: grokNew,
            claudeOrg: capture.claudeOrg,
            antigravityRemaining: agyNew
        )
        let hasReading = [claudeNew.five, claudeNew.week, claudeNew.fable, codexNew, grokNew].contains { $0 != nil }
        let hasActivity = !fresh.claudeActivity.isEmpty || !fresh.codexActivity.isEmpty
        if hasReading || agyNew != nil || hasActivity {
            if let last = points.indices.last, points[last].timestamp == minute {
                let combined = merge(points[last], with: fresh)
                if combined != points[last] {
                    points[last] = combined
                    dirty = true
                }
            } else {
                points.append(fresh)
                dirty = true
            }
        }

        if dirty || claudeRoll.touched || codexRoll.touched {
            state.points = points
            saveState()
        }
    }

    func points(since date: Date) -> [QuotaHistoryPoint] {
        let cutoff = Int(date.timeIntervalSince1970)
        return points.filter { $0.timestamp >= cutoff }
    }

    private static func loadState(from fileURL: URL) throws -> QuotaHistoryState {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return QuotaHistoryState() }
        let bytes = try LedgerBackupService.read(fileURL)
        let decoded = try JSONDecoder().decode(QuotaHistoryState.self, from: bytes)
        guard decoded.version == 1 else { throw LedgerBackupError.unsupported }
        // 和备份服务的校验口径保持一致：整包过一遍，坏的不收
        _ = try LedgerBackupService.validate(["ledger.json": Data("{\"v\":1,\"tools\":{}}".utf8),
                                              "quota_history.json": bytes])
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

    /// 剩余百分比夹在 0...100 之间；不是有限数就当没有读到。
    private func normalized(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(max(value, 0), 100)
    }

    /// 按窗口 ID 记的剩余百分比：名字为空、数值越界的丢掉，一个都不剩就当没有。
    private func normalizedWindows(_ windows: [String: Double]) -> [String: Double]? {
        let kept = windows.filter { !$0.key.isEmpty && (0.0...100.0).contains($0.value) }
        return kept.isEmpty ? nil : kept
    }

    /// 这一分钟比上一次多用了多少 token：逐模型相减，只留增加的，用得多的排前面。
    private func activity(current: [String: Int], previous: [String: Int],
                          hasBaseline: Bool) -> [QuotaModelActivity] {
        guard hasBaseline else { return [] }
        let grown = current.compactMap { model, total -> QuotaModelActivity? in
            let added = total - previous[model, default: 0]
            return added > 0 ? QuotaModelActivity(model: model, tokenDelta: added) : nil
        }
        return Self.heaviestFirst(grown)
    }

    private static func heaviestFirst(_ items: [QuotaModelActivity]) -> [QuotaModelActivity] {
        items.sorted { lhs, rhs in
            lhs.tokenDelta != rhs.tokenDelta ? lhs.tokenDelta > rhs.tokenDelta : lhs.model < rhs.model
        }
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

    private func mergeActivity(_ existing: [QuotaModelActivity],
                               _ incoming: [QuotaModelActivity]) -> [QuotaModelActivity] {
        var sums: [String: Int] = [:]
        for item in existing + incoming { sums[item.model, default: 0] += item.tokenDelta }
        return Self.heaviestFirst(sums.map { QuotaModelActivity(model: $0.key, tokenDelta: $0.value) })
    }
}
