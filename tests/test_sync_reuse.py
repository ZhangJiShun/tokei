import json
import subprocess
import tempfile
import unittest
from datetime import date
from pathlib import Path

from _swift_harness import (
    ROOT, SRC, SYNC_SOURCES, run_swift_check, skip_unless_macos_swift, swift_compile_env, swiftc_path,
    sync_source_text,
)

import codex_support  # noqa: F401  先把 tests/collector 放进导入路径
from collector import sync


class SyncReuseTests(unittest.TestCase):
    def setUp(self):
        self.app_store = (SRC / "AppStore.swift").read_text(encoding="utf-8")
        self.sync_manager = sync_source_text()
        self.data_loader = (SRC / "DataLoader.swift").read_text(encoding="utf-8")

    def test_do_sync_reuses_fresh_local_usage_instead_of_unconditional_refresh(self):
        do_sync_start = self.app_store.index("func doSync()")
        do_sync_end = self.app_store.index("func startAutoSync", do_sync_start)
        do_sync_body = self.app_store[do_sync_start:do_sync_end]

        self.assertIn("UsageFeedLoader.syncSnapshotCommand(deviceID: deviceID, syncDir: syncDir)", do_sync_body)
        self.assertIn("self.syncManager.synchronize(snapshotCommand: snapshotCommand)", do_sync_body)
        self.assertNotIn("self.refresh()", do_sync_body, "同步成功后不得无条件再跑一轮完整本地扫描")
        self.assertIn("self.refreshAfterSuccessfulSync()", do_sync_body)

        # 失败与 busy 分支不能触发结果复用或刷新伪成功
        busy_idx = do_sync_body.index("result.code == .busy")
        self.assertLess(do_sync_body.index("self.refreshAfterSuccessfulSync()"), busy_idx)

    def test_reuse_guard_checks_freshness_failure_and_nil_local_usage(self):
        self.assertIn("static let syncLocalReuseTTL: TimeInterval", self.app_store)
        self.assertIn("static func shouldReuseLocalUsageAfterSync(", self.app_store)
        fn_start = self.app_store.index("static func shouldReuseLocalUsageAfterSync(")
        fn_end = self.app_store.index("private func refreshAfterSuccessfulSync()", fn_start)
        guard_body = self.app_store[fn_start:fn_end]

        self.assertIn("!lastRefreshFailed", guard_body)
        self.assertIn("localUsage != nil", guard_body)
        self.assertIn("guard let lastLocalSuccessAt", guard_body)
        self.assertIn("age >= 0 && age <= maxAge", guard_body)

        after_end = self.app_store.index("func startAutoSync", fn_end)
        after_body = self.app_store[fn_end:after_end]
        self.assertIn("mergePeersAndPublish(local: local, isFullRefresh: false)", after_body)
        self.assertIn("refreshInFlight", after_body)
        self.assertLess(
            after_body.index("refreshInFlight"),
            after_body.index("shouldReuseLocalUsageAfterSync"),
            "refreshAfterSuccessfulSync 必须先判断 refreshInFlight 再决定是否复用本机结果",
        )
        self.assertIn("refresh()", after_body)

    def test_sync_protocol_and_ledger_backup_stay_intact(self):
        # App 让采集器自己写快照，设备名和同步目录直接给
        self.assertIn('"--write-sync", "--device-id", deviceID, "--sync-dir", syncDir', self.data_loader)
        # 事务脚本里跑采集器写快照，然后只暂存本机快照
        self.assertIn("\\#(snapshotLine) || die 24", self.sync_manager)
        self.assertIn('g add -- "$own_file"', self.sync_manager)

        today = date.today().isoformat()
        with tempfile.TemporaryDirectory() as tmp:
            ledger = {"tools": {"codex": {today: {"in": 100, "out": 20, "cost": 0.5}}}}

            class Sources(sync.Sources):
                """账本、统计页、周期锚点换成固定值，只让快照拼装与落盘是真的。"""

                def ledger(self):
                    return ledger

                def anchors(self):
                    return None

                def dashboard(self):
                    return None

            sync.override_config("mac-a", tmp)
            self.addCleanup(sync.override_config)
            self.assertEqual(sync.write_sync({}, Sources()), 0)
            snap = json.loads((Path(tmp) / "mac-a.json").read_text(encoding="utf-8"))
            self.assertEqual(snap["_ledger"], ledger)

    @skip_unless_macos_swift()
    def test_peer_reload_updates_all_devices_without_local_rescan(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            sync_dir = tmp_path / "sync"
            sync_dir.mkdir()
            peer_file = sync_dir / "peer-b.json"

            driver = tmp_path / "PeerReloadCheck.swift"
            driver.write_text(
                f"""import Foundation
@main
enum PeerReloadCheck {{
    static func main() throws {{
        let empty: [String: Any] = ["hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0,
            "cached": 0, "thoughts": 0, "reason": 0, "cost": 0, "sessions": 0,
            "models": [], "tasks": 0, "completed": 0, "failed": 0]
        let allRanges = Dictionary(uniqueKeysWithValues: TimeSpan.allCases.map {{ ($0.rawValue, empty) }})
        func makeUsagePayload(claudeTodayIn: Int) -> [String: Any] {{
            var payload: [String: Any] = [:]
            for tool in ["claude", "codex", "gemini", "grok", "hermes", "openclaw", "opencode"] {{
                payload[tool] = ["ranges": allRanges, "session_name": "fixture", "session_total": 0]
            }}
            var claudeRanges = allRanges
            var todayRange = empty
            todayRange["in"] = claudeTodayIn
            claudeRanges["today"] = todayRange
            payload["claude"] = ["ranges": claudeRanges, "session_name": "fixture", "session_total": 0]
            return payload
        }}

        let mgr = SyncManager()
        mgr.config = SyncConfig(device_id: "local-a", sync_dir: "{sync_dir.as_posix()}", auto_sync: true, sync_interval: 30)
        let local = try UsageSnapshot.decode(from: JSONSerialization.data(withJSONObject: makeUsagePayload(claudeTodayIn: 100)))

        let now = Int(Date().timeIntervalSince1970)
        let bounds = SyncManager.currentRangeBounds().reduce(into: [String: [String: String?]]()) {{ out, item in
            out[item.key.rawValue] = ["start": item.value.start, "end": item.value.end]
        }}
        func writePeer(input: Int, ts: Int) throws {{
            var payload = makeUsagePayload(claudeTodayIn: input)
            payload["_device"] = "peer-b"
            payload["_ts"] = ts
            payload["_range_bounds"] = bounds
            let data = try JSONSerialization.data(withJSONObject: payload)
            try data.write(to: URL(fileURLWithPath: "{peer_file.as_posix()}"))
        }}

        try writePeer(input: 50, ts: now)
        let r1 = mgr.loadPeers()
        precondition(r1.peers.count == 1 && r1.issues.isEmpty, "loadPeers r1 failed: \\(r1.issues)")
        let m1 = SyncManager.merge(local: local, peers: r1.peers)
        precondition(m1.claudeStat.periods.today.inputTokens == 150, "merge m1 failed: \\(m1.claudeStat.periods.today.inputTokens)")

        try writePeer(input: 250, ts: now + 10)
        let r2 = mgr.loadPeers()
        precondition(r2.peers.count == 1 && r2.issues.isEmpty, "loadPeers r2 failed: \\(r2.issues)")
        let m2 = SyncManager.merge(local: local, peers: r2.peers)
        precondition(m2.claudeStat.periods.today.inputTokens == 350, "merge m2 failed: \\(m2.claudeStat.periods.today.inputTokens)")
        print("peer-reload-ok")
    }}
}}
""",
                encoding="utf-8",
            )
            res = run_swift_check(
                [
                    SRC / "Model.swift",
                    SRC / "DashboardModels.swift",
                    SRC / "L10n.swift",
                    *SYNC_SOURCES,
                    driver,
                ],
                module_name="PeerReloadCheck",
            )
            self.assertIn("peer-reload-ok", res.stdout)

    @skip_unless_macos_swift()
    def test_store_sync_and_refresh_timing_behavior(self):
        """编译真实 AppStore.swift，验证同步复用、串行发布、失败/force跟进、外部刷新与额度历史时序行为。"""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            bridge_src = tmp_path / "GrokBotBridge.swift"
            bridge_src.write_text("public enum _GrokBotBridgeStub {}\n", encoding="utf-8")
            subprocess.run(
                [
                    swiftc_path(),
                    "-emit-module",
                    "-module-name",
                    "GrokBotBridge",
                    str(bridge_src),
                    "-emit-module-path",
                    str(tmp_path / "GrokBotBridge.swiftmodule"),
                ],
                env=swift_compile_env(),
                check=True,
                capture_output=True,
                text=True,
            )

            stubs = tmp_path / "StoreTestStubs.swift"
            stubs.write_text(
                """import Foundation
import Combine
import SwiftUI

enum RenderMode { static var offscreen = true }
final class PanelTrimModel: ObservableObject {
    @Published var token: Int = 0
    @Published var isTrimmed: Bool = false
}
final class StoreGate { init(source: ObservableObjectPublisher) {} }
enum PanelSkin: Equatable { case standard }
enum SkinChoice {
    static var stored: String { "auto" }
    static func resolve(_ s: String, date: Date) -> PanelSkin { .standard }
}
enum SkinRuntime { static var current: PanelSkin = .standard }
final class AwakeHold { var onStateChange: (() -> Void)? }
final class KeyboardLock { var hidePanel: (() -> Void)?; var isBlocked: (() -> Bool)?; var locked = false }
final class WipeScreen { var hidePanel: (() -> Void)?; var isBlocked: (() -> Bool)?; var active = false }
final class SeatBreakReminder {}
struct QuotaAlertSample {
    var used: Double? = nil
    var updated: Int? = nil
    var stale: Bool? = nil
    var reset: Int? = nil
    var toolName: String = ""
    var windowName: String = ""
    var identity: String? = nil
}
extension UsageSnapshot {
    func quotasForPresentation(at now: Int = Int(Date().timeIntervalSince1970)) -> UsageSnapshot { self }
    var alertSamples: [QuotaAlertSample] { [] }
}
final class QuotaAlertCoordinator: ObservableObject {
    struct Settings { var enabled = false }
    var settings = Settings()
    func observe(_ usage: UsageSnapshot, activeTools: Set<String>) {}
}
enum PresentationFreshness {
    case unknown
    case stale(Int?)
    case current(Int)
    static func resolve(updated: Int?, stale: Bool?, hasValue: Bool, reset: Int?, now: Int) -> PresentationFreshness { .unknown }
}
enum ResetSource {
    case codex, claude
    var slug: String { self == .codex ? "codex" : "claude" }
}
final class ResetLocalEvidence {
    struct Sample { init(key: String, used: Double, reset: Int, at: Int) {} }
    static let shared = ResetLocalEvidence()
    func observe(_ source: String, _ sample: Sample) {}
}
enum ResetMonitor { static func refreshAll() {} }
final class WakeOrchestrator {
    static let shared = WakeOrchestrator()
    func observeCodex(_ codex: Any) {}
}
enum SubscriptionReminderNotifier { static func observe(_ usage: UsageSnapshot) {} }
final class DashboardRepository {
    enum Scope { case all }
    static let shared = DashboardRepository()
    func load(_ scope: Scope, force: Bool) {}
    func clearMemoryCache() {}
}
final class QuotaDetailSource {
    static let shared = QuotaDetailSource()
    func load(force: Bool) {}
    func clearMemoryCache() {}
}
enum BackgroundPausePolicy {
    static func delay(lastRun: Date?, interval: TimeInterval, now: Date) -> TimeInterval { interval }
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
}

final class QuotaTrailStore: ObservableObject {
    static let shared = QuotaTrailStore(fileURL: URL(fileURLWithPath: "/dev/null"))
    private let lock = NSLock()
    private(set) var recordedCaptures: [QuotaCapture] = []
    init(fileURL: URL) {}
    func record(_ capture: QuotaCapture, at date: Date = Date()) {
        lock.lock()
        recordedCaptures.append(capture)
        lock.unlock()
    }
    func resetCount() {
        lock.lock()
        recordedCaptures.removeAll()
        lock.unlock()
    }
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedCaptures.count
    }
}

struct SyncConfig: Codable {
    var device_id: String
    var sync_dir: String
    var auto_sync: Bool?
    var sync_interval: Int?
}
struct SyncCommand {
    var executable: String
    var arguments: [String]
}
enum GitSyncCode: String { case success, busy, unknown }
struct GitSyncResult {
    var code: GitSyncCode
    var output: String
    var succeeded: Bool { code == .success }
}
struct RangeBoundary: Codable, Equatable {
    var start: String?
    var end: String?
}
struct PeerDashboardSnapshot: Codable {
    var daily: [DailyCost] = []
    var wrapped: [String: WrappedData] = [:]
}
struct PeerDevice: Identifiable {
    var id: String { deviceId }
    var deviceId: String
    var lastSync: Date
    var usage: UsageSnapshot
    var dashboard: PeerDashboardSnapshot?
    var rangeBounds: [String: RangeBoundary]
}
struct PeerLoadIssue: Identifiable {
    var id: String { detail }
    var detail: String
}
struct PeerLoadReport {
    var peers: [PeerDevice]
    var issues: [PeerLoadIssue]
}

final class SyncManager {
    var config: SyncConfig?
    private let lock = NSLock()
    private var activeLoadPeers = 0
    private(set) var maxConcurrentLoadPeers = 0
    private(set) var loadPeersCalls = 0
    var onLoadPeers: (() -> PeerLoadReport)?
    var onSynchronize: ((SyncCommand, @escaping (GitSyncResult) -> Void) -> Void)?

    static func normalizedDeviceID(_ raw: String) -> String { raw }
    static func resolvedSyncDir(_ cfg: SyncConfig) -> String { cfg.sync_dir }
    static func merge(local: UsageSnapshot, peers: [PeerDevice]) -> UsageSnapshot {
        var merged = local
        let peerIn = peers.reduce(0) { $0 + $1.usage.claudeStat.periods.today.inputTokens }
        merged.claudeStat.periods.today.inputTokens += peerIn
        return merged
    }

    func loadPeers() -> PeerLoadReport {
        lock.lock()
        loadPeersCalls += 1
        activeLoadPeers += 1
        if activeLoadPeers > maxConcurrentLoadPeers {
            maxConcurrentLoadPeers = activeLoadPeers
        }
        lock.unlock()
        defer {
            lock.lock()
            activeLoadPeers -= 1
            lock.unlock()
        }
        return onLoadPeers?() ?? PeerLoadReport(peers: [], issues: [])
    }

    func synchronize(snapshotCommand: SyncCommand, completion: @escaping (GitSyncResult) -> Void) {
        if let onSynchronize {
            onSynchronize(snapshotCommand, completion)
        } else {
            completion(GitSyncResult(code: .success, output: "ok"))
        }
    }
}

enum UsageFeedLoader {
    static let fullScanTimeout: TimeInterval = 600
    static let routineScanTimeout: TimeInterval = 180
    static var onLoad: ((TimeInterval, Bool, @escaping (UsageSnapshot?) -> Void) -> Void)?
    static func loadCachedUsage() -> UsageSnapshot? { nil }
    static func load(timeout: TimeInterval = fullScanTimeout, forceQuotaRefresh: Bool = false, _ completion: @escaping (UsageSnapshot?) -> Void) {
        onLoad?(timeout, forceQuotaRefresh, completion)
    }
    static func syncSnapshotCommand(deviceID: String, syncDir: String) -> SyncCommand {
        SyncCommand(executable: "/usr/bin/true", arguments: [])
    }
}
""",
                encoding="utf-8",
            )

            driver = tmp_path / "StoreTimingBehaviorCheck.swift"
            driver.write_text(
                """import Foundation

@main
enum StoreTimingBehaviorCheck {
    static func makeUsage(claudeTodayIn: Int) throws -> UsageSnapshot {
        let empty: [String: Any] = [
            "hit": 0, "in": 0, "out": 0, "cr": 0, "cw": 0,
            "cached": 0, "thoughts": 0, "reason": 0, "cost": 0, "sessions": 0,
            "models": [], "tasks": 0, "completed": 0, "failed": 0
        ]
        var allRanges: [String: Any] = [:]
        for key in TimeSpan.allCases { allRanges[key.rawValue] = empty }
        var payload: [String: Any] = [:]
        for tool in ["claude", "codex", "gemini", "grok", "hermes", "openclaw", "opencode"] {
            payload[tool] = ["ranges": allRanges, "session_name": "fixture", "session_total": 0]
        }
        var claudeRanges = allRanges
        var todayRange = empty
        todayRange["in"] = claudeTodayIn
        claudeRanges["today"] = todayRange
        payload["claude"] = ["ranges": claudeRanges, "session_name": "fixture", "session_total": 0]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try UsageSnapshot.decode(from: data)
    }

    static func makePeer(id: String = "peer-b", claudeTodayIn: Int, ts: Date = Date()) throws -> PeerDevice {
        PeerDevice(
            deviceId: id,
            lastSync: ts,
            usage: try makeUsage(claudeTodayIn: claudeTodayIn),
            dashboard: nil,
            rangeBounds: [:]
        )
    }

    static func pumpMainUntil(timeout: TimeInterval = 5.0, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        precondition(condition(), "Timed out waiting for condition on main runloop")
    }

    static func pumpMain(for duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    static func makeStore() -> Store {
        let store = Store(offline: false)
        store.syncEnabled = true
        store.showAllDevices = true
        store.syncManager.config = SyncConfig(device_id: "mac-a", sync_dir: "/tmp/tokei-test-sync", auto_sync: true, sync_interval: 30)
        return store
    }

    static func main() throws {
        // Case 1: 完整刷新进行中完成同步，refreshAfterSuccessfulSync 必须优先判断 refreshInFlight，
        // 不得复用旧 localUsage 并发重读 peers 或用旧结果覆盖新结果。
        do {
            let store = makeStore()
            QuotaTrailStore.shared.resetCount()
            var peerVal = 10
            store.syncManager.onLoadPeers = {
                PeerLoadReport(peers: [try! makePeer(claudeTodayIn: peerVal)], issues: [])
            }
            UsageFeedLoader.onLoad = { _, _, cb in
                DispatchQueue.main.async { cb(try! makeUsage(claudeTodayIn: 100)) }
            }
            store.refresh()
            pumpMainUntil { !store.isRefreshRunning && store.usage?.claudeStat.periods.today.inputTokens == 110 }
            precondition(QuotaTrailStore.shared.count == 1, "Initial full refresh should record 1 history point")

            var pendingLoadCallback: ((UsageSnapshot?) -> Void)?
            UsageFeedLoader.onLoad = { _, _, cb in pendingLoadCallback = cb }
            let callsBeforeSecondRefresh = store.syncManager.loadPeersCalls

            store.refresh()
            pumpMainUntil { pendingLoadCallback != nil }
            precondition(store.isRefreshRunning)

            var syncCompletion: ((GitSyncResult) -> Void)?
            store.syncManager.onSynchronize = { _, cb in syncCompletion = cb }
            store.doSync()
            pumpMainUntil { syncCompletion != nil }

            peerVal = 50
            syncCompletion?(GitSyncResult(code: .success, output: "ok"))
            pumpMain(for: 0.08)

            // 完整刷新仍在等待 UsageFeedLoader，绝对不能在此期间用旧 local 触发 loadPeers
            precondition(
                store.syncManager.loadPeersCalls == callsBeforeSecondRefresh,
                "refreshAfterSuccessfulSync must check refreshInFlight first instead of launching peer-only merge with stale local (calls: \\(store.syncManager.loadPeersCalls) vs \\(callsBeforeSecondRefresh))"
            )

            // 现在让完整刷新返回新值 200，最终应为 200 + 50 = 250，且仅记录 2 次历史
            pendingLoadCallback?(try makeUsage(claudeTodayIn: 200))
            pumpMainUntil { !store.isRefreshRunning && store.usage?.claudeStat.periods.today.inputTokens == 250 }
            pumpMain(for: 0.08)
            precondition(store.localUsage?.claudeStat.periods.today.inputTokens == 200)
            precondition(store.usage?.claudeStat.periods.today.inputTokens == 250)
            precondition(QuotaTrailStore.shared.count == 2, "Expected 2 history captures, got \\(QuotaTrailStore.shared.count)")
            print("case1-ok")
        }

        // Case 2: 仅重读 peers 进行中，外部触发完整刷新不得被忽略，两次 merge 严格串行，
        // lastLocalSuccessAt 不得早于 merge 发布，且旧 local 不得覆盖新结果。
        do {
            let store = makeStore()
            QuotaTrailStore.shared.resetCount()
            var peerVal = 10
            store.syncManager.onLoadPeers = {
                PeerLoadReport(peers: [try! makePeer(claudeTodayIn: peerVal)], issues: [])
            }
            UsageFeedLoader.onLoad = { _, _, cb in
                DispatchQueue.main.async { cb(try! makeUsage(claudeTodayIn: 100)) }
            }
            store.refresh()
            pumpMainUntil { !store.isRefreshRunning && store.usage?.claudeStat.periods.today.inputTokens == 110 }
            let initialSuccessAt = store.lastLocalSuccessAt

            // 阻塞 peer-only reload 的 loadPeers
            var peerEnteredFlag = false
            let releasePeer = DispatchSemaphore(value: 0)
            var blockFirstPeerLoad = true
            store.syncManager.onLoadPeers = {
                if blockFirstPeerLoad {
                    blockFirstPeerLoad = false
                    DispatchQueue.main.async { peerEnteredFlag = true }
                    releasePeer.wait()
                    return PeerLoadReport(peers: [try! makePeer(claudeTodayIn: 40)], issues: [])
                }
                return PeerLoadReport(peers: [try! makePeer(claudeTodayIn: 60)], issues: [])
            }
            store.syncManager.onSynchronize = { _, cb in
                DispatchQueue.main.async { cb(GitSyncResult(code: .success, output: "ok")) }
            }
            store.doSync()
            pumpMainUntil { peerEnteredFlag }

            // 仅重读 peers 期间来了一个外部刷新：不得忽略，UsageFeedLoader 必须立刻开跑并先完成返回 300
            var fullLoadStarted = false
            UsageFeedLoader.onLoad = { _, _, cb in
                fullLoadStarted = true
                cb(try! makeUsage(claudeTodayIn: 300))
            }
            store.refreshForExternalChange()
            pumpMainUntil { fullLoadStarted }

            // 此时 peer-only merge 仍在阻塞，因此完整刷新返回的 300 必须排队等待串行发布；
            // lastLocalSuccessAt 在新结果发布前绝对不能提前更新！
            pumpMain(for: 0.08)
            precondition(
                store.localUsage?.claudeStat.periods.today.inputTokens == 100,
                "While peer-only merge holds the stage, localUsage should still be 100"
            )
            precondition(
                store.lastLocalSuccessAt == initialSuccessAt,
                "lastLocalSuccessAt must not advance before merge publishes localUsage"
            )
            precondition(
                store.syncManager.maxConcurrentLoadPeers == 1,
                "loadPeers must never run concurrently (maxConcurrent=\\(store.syncManager.maxConcurrentLoadPeers))"
            )

            // 放行第一次 peer-only merge，随后排队的完整刷新 300 应串行执行并成为最终结果
            releasePeer.signal()
            pumpMainUntil { !store.isRefreshRunning && store.localUsage?.claudeStat.periods.today.inputTokens == 300 }
            pumpMain(for: 0.08)
            precondition(store.syncManager.maxConcurrentLoadPeers == 1, "Merges must remain strictly serialized")
            precondition(store.localUsage?.claudeStat.periods.today.inputTokens == 300, "New local 300 must not be overwritten by old 100")
            precondition(store.usage?.claudeStat.periods.today.inputTokens == 360, "Expected 300 + 60 = 360, got \\(store.usage?.claudeStat.periods.today.inputTokens ?? -1)")
            precondition(store.lastLocalSuccessAt != initialSuccessAt, "lastLocalSuccessAt should advance once 300 publishes")
            precondition(QuotaTrailStore.shared.count == 2, "Peer-only reload must not record extra history; expected 2, got \\(QuotaTrailStore.shared.count)")
            print("case2-ok")
        }

        // Case 3: 同步中已有完整刷新失败（含 force 跟进也失败）时，不得丢失 peers 更新，也不得重报历史。
        do {
            let store = makeStore()
            QuotaTrailStore.shared.resetCount()
            var peerVal = 10
            store.syncManager.onLoadPeers = {
                PeerLoadReport(peers: [try! makePeer(claudeTodayIn: peerVal)], issues: [])
            }
            UsageFeedLoader.onLoad = { _, _, cb in
                DispatchQueue.main.async { cb(try! makeUsage(claudeTodayIn: 100)) }
            }
            store.refresh()
            pumpMainUntil { !store.isRefreshRunning && store.usage?.claudeStat.periods.today.inputTokens == 110 }
            let historyAfterInitial = QuotaTrailStore.shared.count

            var loadAttempt = 0
            var forceFlags: [Bool] = []
            var firstCb: ((UsageSnapshot?) -> Void)?
            UsageFeedLoader.onLoad = { _, force, cb in
                loadAttempt += 1
                forceFlags.append(force)
                if loadAttempt == 1 {
                    firstCb = cb
                } else {
                    DispatchQueue.main.async { cb(nil) } // force 跟进也失败
                }
            }

            store.refresh()
            pumpMainUntil { firstCb != nil }

            // 进行中：来了 force 跟进刷新 + 一次成功同步带来 peerVal=90
            store.refresh(forceQuotaRefresh: true)
            var syncCb: ((GitSyncResult) -> Void)?
            store.syncManager.onSynchronize = { _, cb in syncCb = cb }
            store.doSync()
            pumpMainUntil { syncCb != nil }
            peerVal = 90
            syncCb?(GitSyncResult(code: .success, output: "ok"))

            // 第一轮失败 -> 触发 force 跟进 -> 第二轮也失败
            firstCb?(nil)
            pumpMainUntil { loadAttempt == 2 && !store.isRefreshRunning && store.usage?.claudeStat.periods.today.inputTokens == 190 }
            pumpMain(for: 0.08)

            precondition(forceFlags == [false, true], "Expected follow-up refresh to pass forceQuotaRefresh=true, got \\(forceFlags)")
            precondition(store.lastRefreshFailed == true)
            precondition(store.usage?.claudeStat.periods.today.inputTokens == 190, "Peer update 90 lost after failed refresh + force follow-up! Got \\(store.usage?.claudeStat.periods.today.inputTokens ?? -1)")
            precondition(QuotaTrailStore.shared.count == historyAfterInitial, "Failed refresh + peer reload must not re-record stale history")
            print("case3-ok")
        }

        // Case 4: 连续仅重读 peers 时不重复上报过时额度历史，且只读到最新 peers。
        do {
            let store = makeStore()
            QuotaTrailStore.shared.resetCount()
            var peerVal = 15
            store.syncManager.onLoadPeers = {
                PeerLoadReport(peers: [try! makePeer(claudeTodayIn: peerVal)], issues: [])
            }
            UsageFeedLoader.onLoad = { _, _, cb in
                DispatchQueue.main.async { cb(try! makeUsage(claudeTodayIn: 100)) }
            }
            store.refresh()
            pumpMainUntil { !store.isRefreshRunning && store.usage?.claudeStat.periods.today.inputTokens == 115 }
            let baseSuccessAt = store.lastLocalSuccessAt
            precondition(QuotaTrailStore.shared.count == 1)

            store.syncManager.onSynchronize = { _, cb in
                DispatchQueue.main.async { cb(GitSyncResult(code: .success, output: "ok")) }
            }
            peerVal = 45
            store.doSync()
            pumpMainUntil { store.usage?.claudeStat.periods.today.inputTokens == 145 }

            peerVal = 75
            store.doSync()
            pumpMainUntil { store.usage?.claudeStat.periods.today.inputTokens == 175 }
            pumpMain(for: 0.05)

            precondition(store.lastLocalSuccessAt == baseSuccessAt, "Peer-only reload must not modify lastLocalSuccessAt")
            precondition(QuotaTrailStore.shared.count == 1, "Peer-only reload must not re-report stale quota history (count=\\(QuotaTrailStore.shared.count))")
            print("case4-ok")
        }

        // Case 5: 收起空闲回收置位 isTrimmed / token，面板打开时不误回收，重开 restoreFromIdleTrim 复位 isTrimmed。
        do {
            let store = makeStore()
            precondition(store.panelTrimModel.isTrimmed == false && store.panelTrimModel.token == 0,
                         "Initial PanelTrimModel should not be trimmed")

            store.popoverVisible = true
            store.trimIdleMemoryCaches()
            precondition(store.panelTrimModel.isTrimmed == false && store.panelTrimModel.token == 0,
                         "trimIdleMemoryCaches must not trim while popoverVisible is true")

            store.popoverVisible = false
            store.trimIdleMemoryCaches()
            precondition(store.panelTrimModel.isTrimmed == true && store.panelTrimModel.token == 1,
                         "trimIdleMemoryCaches must set isTrimmed=true and increment token when panel is hidden")

            store.restoreFromIdleTrim()
            precondition(store.panelTrimModel.isTrimmed == false && store.panelTrimModel.token == 1,
                         "restoreFromIdleTrim must reset isTrimmed=false without reverting token")

            store.restoreFromIdleTrim()
            precondition(store.panelTrimModel.isTrimmed == false && store.panelTrimModel.token == 1,
                         "restoreFromIdleTrim when not trimmed must remain a no-op")
            print("case5-ok")
        }

        print("store-timing-all-ok")
    }
}
""",
                encoding="utf-8",
            )

            res = run_swift_check(
                [
                    SRC / "Model.swift",
                    SRC / "DashboardModels.swift",
                    SRC / "L10n.swift",
                    stubs,
                    SRC / "AppStore.swift",
                    driver,
                ],
                extra_flags=("-I", tmp_path.as_posix()),
                module_name="StoreTimingBehaviorCheck",
                run_timeout=20,
            )
            self.assertIn("store-timing-all-ok", res.stdout)


if __name__ == "__main__":
    unittest.main()
