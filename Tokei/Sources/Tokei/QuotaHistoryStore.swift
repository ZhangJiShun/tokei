import AppKit
import Combine
import Foundation

/// 某一分钟里，某个模型比上一分钟多用的 token。
struct QuotaModelActivity: Codable, Equatable {
    let model: String
    let tokenDelta: Int
}

extension QuotaModelActivity: Identifiable {
    var id: String { self.model }
}

/// 额度历史里的一个点：某一分钟各家额度的剩余百分比，加上这一分钟各模型的新增用量。
/// 落盘的键名保持不变（见 CodingKeys），属性名只在代码里用。
struct QuotaHistoryPoint: Equatable, Identifiable, Codable {
    /// 该分钟的起点（Unix 秒）。
    let stamp: Int
    // 剩余百分比；这一分钟没读到新数据的留空。
    var claudeFiveHourLeft: Double?
    var claudeWeekLeft: Double?
    var claudeFableLeft: Double?
    var codexWeekLeft: Double?
    /// Grok 当前额度周期的剩余百分比。旧版落盘的历史文件里没有这个键，照常能读。
    var grokLeft: Double?
    /// 以额度窗口 id 为键（id 不随界面语言变）；没有读数时为空。
    var antigravityLeft: [String: Double]?
    /// 上面几个 Claude 读数属于哪个账号（组织 ID）；只登录一个账号、或旧版落盘的点位没有。
    var claudeOrg: String?
    // 这一分钟各模型的新增 token。
    var claudeUse: [QuotaModelActivity] = []
    var codexUse: [QuotaModelActivity] = []

    var id: Int { stamp }

    private enum CodingKeys: String, CodingKey {
        case stamp = "timestamp"
        case claudeFiveHourLeft = "claudeFiveHourRemaining"
        case claudeWeekLeft = "claudeWeekRemaining"
        case claudeFableLeft = "claudeFableWeekRemaining"
        case codexWeekLeft = "codexWeekRemaining"
        case grokLeft = "grokRemaining"
        case antigravityLeft = "antigravityRemaining"
        case claudeOrg
        case claudeUse = "claudeActivity"
        case codexUse = "codexActivity"
    }

    /// 旧版落盘的点位没有两个「新增用量」键，缺了就当空。
    init(from decoder: Decoder) throws {
        let keyed = try decoder.container(keyedBy: CodingKeys.self)
        stamp = try keyed.decode(Int.self, forKey: .stamp)
        claudeFiveHourLeft = try keyed.decodeIfPresent(Double.self, forKey: .claudeFiveHourLeft)
        claudeWeekLeft = try keyed.decodeIfPresent(Double.self, forKey: .claudeWeekLeft)
        claudeFableLeft = try keyed.decodeIfPresent(Double.self, forKey: .claudeFableLeft)
        codexWeekLeft = try keyed.decodeIfPresent(Double.self, forKey: .codexWeekLeft)
        grokLeft = try keyed.decodeIfPresent(Double.self, forKey: .grokLeft)
        antigravityLeft = try keyed.decodeIfPresent([String: Double].self, forKey: .antigravityLeft)
        claudeOrg = try keyed.decodeIfPresent(String.self, forKey: .claudeOrg)
        claudeUse = try keyed.decodeIfPresent([QuotaModelActivity].self, forKey: .claudeUse) ?? []
        codexUse = try keyed.decodeIfPresent([QuotaModelActivity].self, forKey: .codexUse) ?? []
    }

    init(stamp: Int, claudeFiveHourLeft: Double? = nil, claudeWeekLeft: Double? = nil,
         claudeFableLeft: Double? = nil, codexWeekLeft: Double? = nil, grokLeft: Double? = nil,
         antigravityLeft: [String: Double]? = nil, claudeOrg: String? = nil,
         claudeUse: [QuotaModelActivity] = [], codexUse: [QuotaModelActivity] = []) {
        self.stamp = stamp
        self.claudeFiveHourLeft = claudeFiveHourLeft
        self.claudeWeekLeft = claudeWeekLeft
        self.claudeFableLeft = claudeFableLeft
        self.codexWeekLeft = codexWeekLeft
        self.grokLeft = grokLeft
        self.antigravityLeft = antigravityLeft
        self.claudeOrg = claudeOrg
        self.claudeUse = claudeUse
        self.codexUse = codexUse
    }
}

/// 一次采样：App 把当前读到的各家额度和模型累计 token 交给历史存储，由它决定记不记、记多少。
struct QuotaCapture {
    // 剩余百分比
    var claudeFiveHourRemaining: Double? = nil
    var claudeWeekRemaining: Double? = nil
    var claudeFableWeekRemaining: Double? = nil
    var codexWeekRemaining: Double? = nil
    var grokRemaining: Double? = nil
    var claudeOrg: String? = nil
    // 各模型当天的累计 token，相邻两次相减得到这一分钟的新增
    var claudeModelTotals: [String: Int] = [:]
    var codexModelTotals: [String: Int] = [:]
    var antigravityRemaining: [String: Double] = [:]
    // 各家读数自带的「更新时间」，用来识别还是旧数据
    var antigravityUpdated: Int? = nil
    var claudeUpdated: Int? = nil
    var codexUpdated: Int? = nil
    var grokUpdated: Int? = nil
}

/// 落盘的整体状态：历史点位，加上算「新增用量」和识别重复读数所需的上一次记录。
fileprivate struct QuotaHistoryState: Codable {
    var version: Int = 1
    var points = [QuotaHistoryPoint]()
    var lastClaudeModelTotals = [String: Int]()
    var lastCodexModelTotals = [String: Int]()
    var hasClaudeBaseline: Bool = false
    var hasCodexBaseline: Bool = false
    /// 基线对应的日期（当天零点的 Unix 秒）；换了一天就从头算。
    var claudeBaselineDay: Int? = nil
    var codexBaselineDay: Int? = nil
    var lastClaudeUpdated: Int? = nil
    var lastClaudeOrg: String? = nil
    var lastCodexUpdated: Int? = nil
    var lastGrokUpdated: Int? = nil
    var lastAntigravityUpdated: Int? = nil
}

/// 滚动基线的结果：这一分钟的新增用量，以及更新后的基线。
private struct BaselineStep {
    var activity: [QuotaModelActivity]
    var totals: [String: Int]
    var seeded: Bool
    var day: Int?
    /// 基线有没有变，没变就不必为它写盘。
    var changed: Bool
}

/// 一分钟额度历史的内存缓存 + 磁盘文件：去重、合并同一分钟、节流写盘、保留期裁剪。
final class QuotaHistoryStore: ObservableObject {
    static let shared: QuotaHistoryStore = QuotaHistoryStore()

    @Published private(set) var points: [QuotaHistoryPoint] {
        didSet { revision &+= 1 }
    }
    /// 点位每变一次加一（含同一分钟的读数合并进最后一个点），给界面做缓存判断用。
    private(set) var revision = 0

    private let storageURL: URL
    private let retentionWindow: Int
    private let writeInterval: TimeInterval
    private var state = QuotaHistoryState()
    /// 上次读/写磁盘时文件的指纹；变了说明别的进程改过。
    private var diskSignature: String?

    // 写盘：内存里照常追加，编码 + 落盘（含 fsync）放到串行后台队列，合并节流。
    private let writeQueue = DispatchQueue(label: "com.tokei.quotahistory.write", qos: .utility)
    private let pendingLock = NSLock()
    private var pendingState: QuotaHistoryState?
    private var pendingGeneration = 0
    private var flushScheduled = false
    private var isFlushing = false
    private var lastWriteAt: Date?
    private var terminateObserver: NSObjectProtocol?

    /// 环境变量 TOKEI_QUOTA_HISTORY_FILE 可改指到别的文件（离屏截图用假数据，不碰真数据）。
    private static var defaultFileURL: URL { TokeiPaths.quotaHistoryFile() }

    init(fileURL: URL = QuotaHistoryStore.defaultFileURL, retentionHours: Int = 24 * 7,
         writeInterval: TimeInterval = 300) {
        self.storageURL = fileURL
        self.writeInterval = writeInterval
        retentionWindow = max(24, retentionHours) * 3600
        let loaded = try? Self.loadState(from: storageURL)
        state = loaded ?? QuotaHistoryState()
        points = state.points.sorted { $0.stamp < $1.stamp }
        // 首次读失败时不记指纹，让 record() 之后继续重试并保护原文件。
        if loaded != nil { diskSignature = fileSignature() }
        // 退出时同步刷一次没写的数据，保证不丢。
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.flushNow() }
    }

    deinit {
        if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver) }
    }

    // MARK: - 磁盘位置与保护

    private var directory: URL { storageURL.deletingLastPathComponent() }
    private var lockURL: URL { URL(fileURLWithPath: storageURL.path + ".lock") }

    /// 正在还原备份：这时不能再写，免得盖掉还原结果。
    private var restoreInProgress: Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("restore-pending.json").path)
    }

    /// 历史文件的「指纹」（文件编号:大小:修改时间），用来判断磁盘内容有没有被别处改过。
    private func fileSignature() -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: storageURL.path) else { return nil }
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(attrs[.systemFileNumber] ?? 0):\(attrs[.size] ?? 0):\(modified)"
    }

    private static func loadState(from fileURL: URL) throws -> QuotaHistoryState {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return QuotaHistoryState() }
        let bytes = try LedgerBackupService.read(fileURL)
        let decoded = try JSONDecoder().decode(QuotaHistoryState.self, from: bytes)
        guard decoded.version == 1 else { throw LedgerBackupError.unsupported }
        // 与备份服务的校验口径一致：整包过一遍，坏的不收。
        let bundle = ["ledger.json": Data("{\"v\":1,\"tools\":{}}".utf8), "quota_history.json": bytes]
        _ = try LedgerBackupService.validate(bundle)
        return decoded
    }

    // MARK: - 写盘（节流 + 后台）

    /// 立刻把没写的数据同步写盘（退出时、测试用）。
    func flushNow() {
        writeQueue.sync { self.performFlush() }
    }

    private var hasPendingWrite: Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return pendingState != nil
    }

    /// 登记「待写」快照（值拷贝）；真正的编码和落盘在后台队列，最多每 writeInterval 秒一次。
    private func queueSave() {
        pendingLock.lock()
        pendingState = state
        pendingGeneration += 1
        let sinceLast = lastWriteAt.map { Date().timeIntervalSince($0) }
        pendingLock.unlock()
        scheduleFlush(after: sinceLast.map { max(0, writeInterval - $0) } ?? 0)
    }

    private func scheduleFlush(after delay: TimeInterval) {
        pendingLock.lock()
        let alreadyQueued = flushScheduled
        let hasWork = pendingState != nil
        if hasWork && !alreadyQueued { flushScheduled = true }
        pendingLock.unlock()
        guard hasWork, !alreadyQueued else { return }
        writeQueue.asyncAfter(deadline: .now() + max(0, delay)) { [weak self] in self?.performFlush() }
    }

    private func dropPending(generation: Int) {
        pendingLock.lock()
        if pendingGeneration == generation { pendingState = nil }
        pendingLock.unlock()
    }

    private func performFlush() {
        pendingLock.lock()
        flushScheduled = false
        guard let snapshot = pendingState else { pendingLock.unlock(); return }
        let generation = pendingGeneration
        isFlushing = true
        pendingLock.unlock()
        defer { pendingLock.lock(); isFlushing = false; pendingLock.unlock() }

        if restoreInProgress {
            dropPending(generation: generation)
            return
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let held = try LedgerFileLock(lockURL, timeout: 0)
            defer { withExtendedLifetime(held) {} }
            pendingLock.lock()
            let superseded = pendingGeneration != generation
            pendingLock.unlock()
            if superseded { return }
            try LedgerBackupService.write(try JSONEncoder().encode(snapshot), to: storageURL)
            pendingLock.lock()
            if pendingGeneration == generation {
                diskSignature = fileSignature()
                lastWriteAt = Date()
                pendingState = nil
            }
            pendingLock.unlock()
        } catch {
            TokeiLog.error("quota history", "write failed: \(error)")
            scheduleFlush(after: min(writeInterval, 60))
        }
    }

    // MARK: - 记录

    func record(_ capture: QuotaCapture, at moment: Date = Date()) {
        if restoreInProgress { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let held: LedgerFileLock
            do {
                held = try LedgerFileLock(lockURL, timeout: 0)
            } catch {
                // 锁被本进程的后台写盘占着：只改内存，照常记录，不丢这一分钟。
                pendingLock.lock()
                let flushingNow = isFlushing
                pendingLock.unlock()
                if !flushingNow { throw error }
                recordUnlocked(capture, at: moment)
                return
            }
            defer { withExtendedLifetime(held) {} }
            if restoreInProgress { return }
            let onDisk = fileSignature()
            pendingLock.lock()
            let remembered = diskSignature
            pendingLock.unlock()
            // 有没写盘的内存数据时内存比磁盘新，不能用磁盘上的旧内容覆盖。
            if !hasPendingWrite, onDisk == nil || onDisk != remembered {
                state = try Self.loadState(from: storageURL)
                points = state.points.sorted { $0.stamp < $1.stamp }
                pendingLock.lock()
                diskSignature = onDisk
                pendingLock.unlock()
            }
            recordUnlocked(capture, at: moment)
        } catch {
            // 读失败或锁不可用时保留原文件（包括损坏或不认识的版本），绝不退化成空状态再去写。
            fputs("Tokei quota history preserved: read or lock unavailable\n", stderr)
        }
    }

    /// 别处改了历史文件（如还原备份）后，丢掉内存状态重新读。
    func reloadFromDisk() {
        guard let reloaded = try? Self.loadState(from: storageURL) else { return }
        state = reloaded
        points = state.points.sorted { $0.stamp < $1.stamp }
        pendingLock.lock()
        pendingGeneration += 1
        pendingState = nil
        diskSignature = fileSignature()
        pendingLock.unlock()
    }

    func points(since date: Date) -> [QuotaHistoryPoint] {
        let floor = Int(date.timeIntervalSince1970)
        return points.filter { $0.stamp >= floor }
    }

    /// 把某工具「上一次的模型累计」往前滚一步，得到这一分钟各模型新增的 token 和新基线。
    /// 跨天从零开始；扫描器偶尔返回空时保留同一天里非空的基线，免得恢复后把一整天算进一分钟。
    private func advanceBaseline(now current: [String: Int], previous: [String: Int],
                                 seeded: Bool, day: Int?, today: Int) -> BaselineStep {
        let newDay = day != nil && day != today
        let base = newDay ? [:] : previous
        let usable = newDay ? false : seeded
        let delta = newTokens(now: current, before: base, trusted: usable)
        let keepOld = !newDay && usable && current.isEmpty && !base.isEmpty
        if keepOld { return BaselineStep(activity: delta, totals: base, seeded: usable, day: day, changed: false) }
        let changed = base != current || !usable || day != today
        return BaselineStep(activity: delta, totals: current, seeded: true, day: today, changed: changed)
    }

    /// 额度读数自带「更新时间」，和上次一样说明还是旧数据，这一分钟不记，免得画出一段假的平线。
    private func isStale(_ stamp: Int?, last: Int?) -> Bool { stamp != nil && stamp == last }

    private func recordUnlocked(_ capture: QuotaCapture, at moment: Date) {
        let minute = Int(moment.timeIntervalSince1970 / 60) * 60
        let today = Int(Calendar.current.startOfDay(for: moment).timeIntervalSince1970)
        var dirty = false

        // 先丢掉超出保留期的老点位
        let retained = points.filter { $0.stamp >= minute - retentionWindow }
        if retained != points {
            points = retained
            dirty = true
        }

        let claudeStep = advanceBaseline(now: capture.claudeModelTotals, previous: state.lastClaudeModelTotals,
                                         seeded: state.hasClaudeBaseline, day: state.claudeBaselineDay, today: today)
        state.lastClaudeModelTotals = claudeStep.totals
        state.hasClaudeBaseline = claudeStep.seeded
        state.claudeBaselineDay = claudeStep.day
        let codexStep = advanceBaseline(now: capture.codexModelTotals, previous: state.lastCodexModelTotals,
                                        seeded: state.hasCodexBaseline, day: state.codexBaselineDay, today: today)
        state.lastCodexModelTotals = codexStep.totals
        state.hasCodexBaseline = codexStep.seeded
        state.codexBaselineDay = codexStep.day

        // 读到了新数据就记下它的更新时间，下次同一份读数就不再重复记。
        var claudeFive: Double?, claudeWeek: Double?, claudeFable: Double?
        let sameClaudeReading = isStale(capture.claudeUpdated, last: state.lastClaudeUpdated)
            && capture.claudeOrg == state.lastClaudeOrg
        if !sameClaudeReading {
            claudeFive = clampPercent(capture.claudeFiveHourRemaining)
            claudeWeek = clampPercent(capture.claudeWeekRemaining)
            claudeFable = clampPercent(capture.claudeFableWeekRemaining)
            if let stamp = capture.claudeUpdated, [claudeFive, claudeWeek, claudeFable].contains(where: { $0 != nil }) {
                state.lastClaudeUpdated = stamp
                state.lastClaudeOrg = capture.claudeOrg
                dirty = true
            }
        }

        var codexWeek: Double?
        if !isStale(capture.codexUpdated, last: state.lastCodexUpdated) {
            codexWeek = clampPercent(capture.codexWeekRemaining)
            if let stamp = capture.codexUpdated, codexWeek != nil {
                state.lastCodexUpdated = stamp
                dirty = true
            }
        }

        var grok: Double?
        if !isStale(capture.grokUpdated, last: state.lastGrokUpdated) {
            grok = clampPercent(capture.grokRemaining)
            if let stamp = capture.grokUpdated, grok != nil {
                state.lastGrokUpdated = stamp
                dirty = true
            }
        }

        var antigravity: [String: Double]?
        if !isStale(capture.antigravityUpdated, last: state.lastAntigravityUpdated) {
            antigravity = validWindows(capture.antigravityRemaining)
            if let stamp = capture.antigravityUpdated, antigravity != nil {
                state.lastAntigravityUpdated = stamp
                dirty = true
            }
        }

        let incoming = QuotaHistoryPoint(
            stamp: minute, claudeFiveHourLeft: claudeFive, claudeWeekLeft: claudeWeek,
            claudeFableLeft: claudeFable, codexWeekLeft: codexWeek, grokLeft: grok,
            antigravityLeft: antigravity, claudeOrg: capture.claudeOrg,
            claudeUse: claudeStep.activity, codexUse: codexStep.activity)
        let gotReading = [claudeFive, claudeWeek, claudeFable, codexWeek, grok].contains { $0 != nil }
        let gotUse = !incoming.claudeUse.isEmpty || !incoming.codexUse.isEmpty
        if gotReading || antigravity != nil || gotUse {
            if let lastIndex = points.indices.last, points[lastIndex].stamp == minute {
                let combined = fold(incoming, into: points[lastIndex])
                if combined != points[lastIndex] {
                    points[lastIndex] = combined
                    dirty = true
                }
            } else {
                points.append(incoming)
                dirty = true
            }
        }

        if dirty || claudeStep.changed || codexStep.changed {
            state.points = self.points
            queueSave()
        }
    }

    // MARK: - 数值整理

    /// 剩余百分比夹在 0...100；不是有限数就当没读到。
    private func clampPercent(_ value: Double?) -> Double? {
        guard let value else { return nil }
        guard value.isFinite else { return nil }
        return min(max(value, 0), 100)
    }

    /// 按窗口 id 记的剩余百分比：id 为空、数值越界的丢掉，一个不剩就当没有。
    private func validWindows(_ windows: [String: Double]) -> [String: Double]? {
        let valid = windows.filter { !$0.key.isEmpty && (0.0...100.0).contains($0.value) }
        return valid.isEmpty ? nil : valid
    }

    /// 比上一次多用了多少 token：逐模型相减，只留增长的。
    private func newTokens(now current: [String: Int], before previous: [String: Int],
                           trusted: Bool) -> [QuotaModelActivity] {
        guard trusted else { return [] }
        var grown: [QuotaModelActivity] = []
        for (model, total) in current {
            let gain = total - (previous[model] ?? 0)
            if gain > 0 { grown.append(QuotaModelActivity(model: model, tokenDelta: gain)) }
        }
        return Self.sortedByUse(grown)
    }

    /// 用得多的在前；一样多按模型名排，保证顺序稳定。
    private static func sortedByUse(_ items: [QuotaModelActivity]) -> [QuotaModelActivity] {
        items.sorted { a, b in
            a.tokenDelta == b.tokenDelta ? a.model < b.model : a.tokenDelta > b.tokenDelta
        }
    }

    /// 同一分钟又来了新读数：新的覆盖旧的（新的没有就保留旧的），用量相加。
    private func fold(_ incoming: QuotaHistoryPoint, into existing: QuotaHistoryPoint) -> QuotaHistoryPoint {
        var result = existing
        let sameAccount = existing.claudeOrg == nil || incoming.claudeOrg == nil
            || existing.claudeOrg == incoming.claudeOrg
        if sameAccount {
            result.claudeFiveHourLeft = incoming.claudeFiveHourLeft ?? existing.claudeFiveHourLeft
            result.claudeWeekLeft = incoming.claudeWeekLeft ?? existing.claudeWeekLeft
            result.claudeFableLeft = incoming.claudeFableLeft ?? existing.claudeFableLeft
            result.claudeOrg = incoming.claudeOrg ?? existing.claudeOrg
        }
        result.codexWeekLeft = incoming.codexWeekLeft ?? existing.codexWeekLeft
        result.grokLeft = incoming.grokLeft ?? existing.grokLeft
        if let windows = incoming.antigravityLeft {
            result.antigravityLeft = (existing.antigravityLeft ?? [:]).merging(windows) { _, newer in newer }
        }
        result.claudeUse = addUp(existing.claudeUse, incoming.claudeUse)
        result.codexUse = addUp(existing.codexUse, incoming.codexUse)
        return result
    }

    private func addUp(_ first: [QuotaModelActivity], _ second: [QuotaModelActivity]) -> [QuotaModelActivity] {
        var perModel: [String: Int] = [:]
        for entry in first + second { perModel[entry.model, default: 0] += entry.tokenDelta }
        return Self.sortedByUse(perModel.map { QuotaModelActivity(model: $0.key, tokenDelta: $0.value) })
    }
}
