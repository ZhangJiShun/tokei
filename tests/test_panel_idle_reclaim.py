"""收起后内存回收、取消无必要预热与按需加载/重试守卫。

覆盖以下核心行为（含对旧 Plan 4 跨页预搭与 Store Dashboard 预取约定的新行为覆盖）：
1. 固定面板手动收起后仍须在 180 秒触发空闲内存与图层回收；
2. 180 秒空闲回收清理隐藏页、当前重型统计/项目数据、DerivedCache 与背景图层，重开恢复原页与功能；
3. 取消无必要的跨页面预搭（schedulePrewarm）与 Dashboard 预取（AppStore/PanelView/KeepAliveSwitch），
   同时保留总览 CycleSpendRow 所需的 QuotaDetail 磁盘回填与刷新预热；
4. DashboardRepository 与 ProjectTrailPage 的失败重试必须感知面板/页面可见性，隐藏期间不后台重试，
   重新进入时能立即重新加载并恢复自动重试能力。
"""
import json
import re
import tempfile
import unittest
from pathlib import Path

from _swift_harness import CORE_SRC, SRC, run_swift_check, skip_unless_macos_swift


def _read(name: str) -> str:
    return (SRC / name).read_text(encoding="utf-8")


def _extract_block(text: str, prefix: str) -> str:
    start = text.index(prefix)
    brace = start + prefix.rindex("{") if "{" in prefix else text.index("{", start)
    depth = 0
    in_str = False
    escape = False
    for idx in range(brace, len(text)):
        ch = text[idx]
        if in_str:
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == '"':
                in_str = False
            continue
        if ch == '"':
            in_str = True
        elif ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return text[start : idx + 1]
    raise AssertionError(f"Unclosed block for {prefix}")


class PanelIdleReclaimSourceTests(unittest.TestCase):
    def test_pinned_manual_collapse_still_schedules_180s_reclaim(self):
        app = _read("AppDelegate.swift")
        trim_fn = _extract_block(app, "private func scheduleIdleTrim()")
        self.assertIn("deadline: .now() + 180", trim_fn)
        self.assertNotIn("panelPinned", trim_fn, "固定面板手动收起后仍须按 180 秒回收，不能因 panelPinned 跳过")
        self.assertIn("self.store.trimIdleMemoryCaches()", trim_fn)
        self.assertIn("trimOffscreenLayers()", trim_fn)
        self.assertIn("SkinTexture.purgeCache()", trim_fn)

        launch = _extract_block(app, "func applicationDidFinishLaunching(")
        pinned_sink_start = launch.index("store.$panelPinned.sink")
        pinned_sink_end = launch.index(".store(in: &backdropSubscriptions)", pinned_sink_start)
        pinned_sink = launch[pinned_sink_start:pinned_sink_end]
        self.assertNotIn("cancelIdleTrim()", pinned_sink, "固定状态切换不得取消收起后的空闲回收")

        ensure_fn = _extract_block(app, "private func ensurePanelController()")
        self.assertIn("self.store.restoreFromIdleTrim()", ensure_fn)
        self.assertLess(
            ensure_fn.index("self.store.restoreFromIdleTrim()"),
            ensure_fn.index("self.store.gate.setOpen(true)"),
        )

    def test_idle_reclaim_clears_current_and_hidden_pages_and_caches(self):
        motion = _read("Motion.swift")
        trim_model = _extract_block(motion, "final class PanelTrimModel:")
        self.assertIn("@Published var isTrimmed: Bool = false", trim_model)

        keep_alive = _extract_block(motion, "struct KeepAliveSwitch<")
        self.assertIn("trimModel.isTrimmed", keep_alive, "KeepAliveSwitch 在空闲裁剪时应卸载当前及隐藏子页")

        store = _read("AppStore.swift")
        trim_fn = _extract_block(store, "func trimIdleMemoryCaches()")
        self.assertIn("panelTrimModel.isTrimmed = true", trim_fn)
        self.assertIn("panelTrimModel.token &+= 1", trim_fn)
        self.assertIn("DashboardRepository.shared.clearMemoryCache()", trim_fn)
        self.assertIn("QuotaDetailSource.shared.clearMemoryCache()", trim_fn)
        restore_fn = _extract_block(store, "func restoreFromIdleTrim()")
        self.assertIn("panelTrimModel.isTrimmed = false", restore_fn)

        panel = _read("PanelView.swift")
        self.assertIn("@ObservedObject var trimModel: PanelTrimModel", panel)
        slots_fn = _extract_block(panel, "var pageSlots: [PanelMode]")
        self.assertIn("trimModel.isTrimmed && !RenderMode.offscreen", slots_fn,
                      "空闲回收时卸载隐藏页及当前页面视图树，同时保留 mode 以便重开恢复原页")
        tint_fn = _extract_block(panel, "var backdropTint: Color")
        self.assertIn("trimModel.isTrimmed && !RenderMode.offscreen", tint_fn,
                      "空闲回收期间不得在 body 中重算 cachedToolCards")
        trim_kept = _extract_block(panel, "func trimKeptPages(token: Int)")
        for needle in ("trailProjects = nil", "statsBuilt = []", "newsBuilt = []", "derivedCache.reset()"):
            self.assertIn(needle, trim_kept)

    def test_unnecessary_cross_page_prewarm_and_stats_prefetch_removed_while_keeping_quota_detail(self):
        store = _read("AppStore.swift")
        self.assertNotIn("dashboardPrewarmStarted", store, "取消打开面板即预取 Dashboard 的旧行为")
        self.assertNotIn("DashboardRepository.shared.load(", store)
        self.assertIn("private func prewarmQuotaDetailIfReady()", store, "保留总览所需的额度明细预热")
        self.assertIn("QuotaDetailSource.shared.load(force: false)", store)

        app = _read("AppDelegate.swift")
        show_fn = _extract_block(app, "private func showPanel(")
        self.assertIn("QuotaDetailSource.shared.rehydrateIfNeeded()", show_fn)
        self.assertIn("store.refresh(prewarmQuotaDetail: true)", show_fn)

        panel = _read("PanelView.swift")
        self.assertNotIn("func schedulePrewarm(", panel, "取消跨页面后台预搭")
        self.assertNotIn("schedulePrewarm(", panel)
        self.assertNotIn("DashboardRepository.shared.load(", panel, "取消进额度页时预取用量统计")
        stats_switch = _extract_block(panel, "KeepAliveSwitch(selection: m")
        self.assertNotIn("prewarm: true", stats_switch, "取消统计页内后台预搭另一半")
        motion = _read("Motion.swift")
        keep_alive = _extract_block(motion, "struct KeepAliveSwitch<")
        self.assertNotIn("var prewarm", keep_alive, "KeepAliveSwitch 应移除死参数 prewarm")
        self.assertNotIn("schedulePrewarm", keep_alive, "KeepAliveSwitch 应移除死逻辑 schedulePrewarm")
        self.assertNotIn("prewarmSerial", keep_alive)
        # 仍保持用户主动切页时的已访问页保留与两步切换顺序
        go_fn = _extract_block(panel, "func go(to next: PanelMode, prepare: () -> Void = {}) {")
        self.assertIn("keep(mode.pageKey)", go_fn)

    def test_idle_reclaim_preserves_lightweight_view_selections_and_mode(self):
        panel = _read("PanelView.swift")
        for needle in (
            "@State var dashboardSelection = DashboardSelectionState()",
            "@State var quotaSelection = QuotaHistorySelectionState()",
            "@State var projectSelection = ProjectTrailSelectionState()",
            "DashboardView(store: store, selection: dashboardSelection)",
            "selection: quotaSelection",
        ):
            self.assertIn(needle, panel)
        self.assertEqual(panel.count("selection: projectSelection"), 2)

        trim_kept = _extract_block(panel, "func trimKeptPages(token: Int)")
        for kept_state in ("mode =", "lastStatsMode =", "dashboardSelection", "quotaSelection", "projectSelection"):
            self.assertNotIn(kept_state, trim_kept, "静置回收不得重置当前页或轻量筛选/跨度选择")

        dash = _read("DashboardView.swift")
        self.assertIn("final class DashboardSelectionState: ObservableObject", dash)
        self.assertIn("@Published var wrappedPeriod: WrappedPeriod = .all", dash)
        self.assertIn("@Published var heatRange: Int = 2", dash)
        dash_init = _extract_block(dash, "init(store: Store, selection: DashboardSelectionState")
        self.assertIn("let period = selection.wrappedPeriod", dash_init)
        self.assertIn("DashboardRepository.shared.payload(for: period)", dash_init)
        self.assertNotIn("DashboardRepository.shared.payload(for: .all)", dash_init)
        clear_local = _extract_block(dash, "private func clearLocalCache()")
        self.assertNotIn("wrappedPeriod", clear_local)
        self.assertNotIn("heatRange", clear_local)

        quota = _read("QuotaHistoryView.swift")
        self.assertIn("final class QuotaHistorySelectionState: ObservableObject", quota)
        for prop in (
            "@Published var tool: QuotaHistoryTool = .claude",
            "@Published var account: String?",
            "@Published var span: QuotaHistorySpan = .day",
            "@Published var cycleTool: String?",
            "@Published var expandedCycleHistory: Set<String> = []",
        ):
            self.assertIn(prop, quota)
        self.assertIn("@State private var loadRequestedAt = Date.distantPast", quota)
        self.assertIn("@State private var frameCache = FrameCache()", quota)

        proj = _read("ProjectTrailView.swift")
        self.assertIn("final class ProjectTrailSelectionState: ObservableObject", proj)
        for prop in (
            "@Published var query = \"\"",
            "@Published var showTemporary = false",
            "@Published var sortByUsage = false",
        ):
            self.assertIn(prop, proj)

    def test_project_trail_and_dashboard_repository_guard_against_stale_inflight_after_unmount_or_trim(self):
        panel = _read("PanelView.swift")
        self.assertEqual(panel.count("trimModel: store.panelTrimModel"), 3,
                         "KeepAliveSwitch 与两处 ProjectTrailPage 都必须传入 panelTrimModel")

        proj = _read("ProjectTrailView.swift")
        coord = _extract_block(proj, "private final class LoadCoordinator")
        self.assertIn("var isMounted = false", coord)
        self.assertIn("var generation = 0", coord)
        disappear = _extract_block(proj, ".onDisappear {")
        self.assertIn("coordinator.isMounted = false", disappear)
        self.assertIn("coordinator.generation &+= 1", disappear)
        trim_change = _extract_block(proj, ".onChange(of: trimModel.token) {")
        self.assertIn("coordinator.generation &+= 1", trim_change)
        proj_load = _extract_block(proj, "func loadData(")
        for guard_expr in (
            "coordinator.isMounted",
            "coordinator.generation == generation",
            "trimModel.token == trimToken",
            "!(trimModel.isTrimmed && !RenderMode.offscreen)",
        ):
            self.assertIn(guard_expr, proj_load)

        repo = _read("DashboardRepository.swift")
        self.assertIn("private var inFlight: [String: Int] = [:]", repo)
        clear_fn = _extract_block(repo, "func clearMemoryCache()")
        self.assertIn("inFlight.removeAll()", clear_fn)
        load_fn = _extract_block(repo, "func load(_ period: WrappedPeriod")
        self.assertIn("if self.inFlight[key] == generation", load_fn)

    def test_dashboard_and_projects_retries_gate_on_visibility_and_reload_on_reentry(self):
        repo = _read("DashboardRepository.swift")
        self.assertIn("func setVisible(_ visible: Bool)", repo)
        self.assertIn("cancelPendingRetries()", repo)
        self.assertIn("memoryGeneration", repo)
        retry_fn = _extract_block(repo, "private func scheduleRetry(_ period: WrappedPeriod)")
        self.assertIn("guard isVisible", retry_fn)
        self.assertIn("self.isVisible", retry_fn)
        load_fn = _extract_block(repo, "func load(_ period: WrappedPeriod")
        self.assertIn("!failedPeriods.contains(key)", load_fn, "上次失败后重新进入即使仍在 freshness 窗口内也必须重试")

        dash = _read("DashboardView.swift")
        self.assertIn("dashboardRepository.setVisible(", dash)
        self.assertIn(".onDisappear", dash)
        self.assertIn("store.panelTrimModel.$token", dash)

        proj = _read("ProjectTrailView.swift")
        self.assertIn("@Environment(\\.tokeiPanelVisible)", proj)
        self.assertIn("@Environment(\\.tokeiPageActive)", proj)
        self.assertIn("cancelRetry()", proj)
        proj_retry = _extract_block(proj, "private func scheduleRetry()")
        self.assertIn("guard coordinator.isVisible", proj_retry)
        proj_load = _extract_block(proj, "func loadData(")
        self.assertIn("if coordinator.isVisible", proj_load)

    def test_quota_detail_repository_guards_memory_generation_against_stale_inflight(self):
        qd = _read("QuotaDetail.swift")
        self.assertIn("memoryGeneration", qd)
        clear_fn = _extract_block(qd, "func clearMemoryCache()")
        self.assertIn("memoryGeneration &+= 1", clear_fn)
        self.assertIn("forcedReloadPending = false", clear_fn)
        load_fn = _extract_block(qd, "private func fetch(generation: Int)")
        self.assertIn("self.memoryGeneration == generation", load_fn)
        self.assertNotIn(
            "guard self.memoryGeneration == generation else { return }",
            load_fn,
            "generation guard 不得在消费 forcedReloadPending 前直接 return，否则裁剪后重开的追刷会丢失",
        )


class PanelIdleReclaimRuntimeTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_keep_alive_switch_trim_and_restore_runtime(self):
        swift_check = """
import AppKit
import SwiftUI

@MainActor
private final class HostModel: ObservableObject {
    @Published var tab: Int = 0
    let trim = PanelTrimModel()
    var lastBuilt: Set<Int> = []
}

private struct HostView: View {
    @ObservedObject var model: HostModel

    var body: some View {
        KeepAliveSwitch(selection: model.tab, ids: [0, 1], trimModel: model.trim) { id in
            Text("tab-\\(id)")
                .frame(width: 120, height: 60)
        } onBuilt: { built in
            model.lastBuilt = built
        }
        .frame(width: 200, height: 120)
    }
}

private extension KeepAliveSwitch {
    init(selection: ID, ids: [ID], trimModel: PanelTrimModel, @ViewBuilder content: @escaping (ID) -> Content, onBuilt: @escaping (Set<ID>) -> Void) {
        self.init(selection: selection, ids: ids, trimModel: trimModel, fillsSpace: false, onBuilt: onBuilt, content: content)
    }
}

@main
struct TrimCheck {
    @MainActor
    static func waitUntil(_ label: String, timeout: TimeInterval = 5, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        preconditionFailure("timed out waiting for \\(label)")
    }

    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        RenderMode.offscreen = false

        let model = HostModel()
        let window = NSPanel(
            contentRect: NSRect(x: 40, y: 40, width: 200, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.alphaValue = 0.01
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: HostView(model: model))
        host.frame = NSRect(x: 0, y: 0, width: 200, height: 120)
        window.contentView = host
        window.orderFrontRegardless()
        waitUntil("initial built [0]") { model.lastBuilt == [0] }

        model.tab = 1
        waitUntil("after switch built [0, 1]") { model.lastBuilt == [0, 1] }

        window.orderOut(nil)
        model.trim.isTrimmed = true
        model.trim.token &+= 1
        waitUntil("after idle trim built empty") { model.lastBuilt.isEmpty }

        model.trim.isTrimmed = false
        window.orderFrontRegardless()
        waitUntil("after reopen built [1]") { model.lastBuilt == [1] }

        window.orderOut(nil)
        print("keep_alive_trim_ok")
    }
}
"""
        with tempfile.TemporaryDirectory() as tmp:
            check_path = Path(tmp) / "KeepAliveTrimCheck.swift"
            check_path.write_text(swift_check, encoding="utf-8")
            res = run_swift_check(
                [
                    SRC / "L10n.swift",
                    SRC / "PanelTypography.swift",
                    SRC / "Skin.swift",
                    SRC / "Theme.swift",
                    SRC / "Motion.swift",
                    check_path,
                ],
                frameworks=("AppKit", "SwiftUI"),
                module_name="KeepAliveTrimCheck",
                run_timeout=30,
            )
            self.assertIn("keep_alive_trim_ok", res.stdout)

    @skip_unless_macos_swift()
    def test_dashboard_and_quota_repositories_reclaim_and_visibility_retry_runtime(self):
        swift_check = """
import Foundation

enum RenderMode { static var offscreen = false }
enum Fmt { static func compactCount(_ n: Int) -> String { "\\(n)" } }

enum UsageFeedLoader {
    struct ScriptResult {
        var stdout: String
        var stderr: String
        var exitCode: Int32
        var elapsed: TimeInterval
        var timedOut: Bool
    }
    struct Stub {
        var json: String?
        var started: DispatchSemaphore?
        var release: DispatchSemaphore?
        var finished: DispatchSemaphore?
    }

    private static let lock = NSLock()
    private static var _calls: [[String]] = []
    private static var dashboardQueue: [Stub] = []
    private static var quotaQueue: [Stub] = []
    private static var defaultDashboardJSON: String? = nil
    private static var defaultQuotaJSON: String? = nil

    static func setDefaultDashboardJSON(_ json: String?) {
        lock.lock()
        defaultDashboardJSON = json
        lock.unlock()
    }

    static func enqueueDashboard(
        json: String?,
        started: DispatchSemaphore? = nil,
        release: DispatchSemaphore? = nil,
        finished: DispatchSemaphore? = nil
    ) {
        lock.lock()
        dashboardQueue.append(Stub(json: json, started: started, release: release, finished: finished))
        lock.unlock()
    }

    static func enqueueQuota(
        json: String?,
        started: DispatchSemaphore? = nil,
        release: DispatchSemaphore? = nil,
        finished: DispatchSemaphore? = nil
    ) {
        lock.lock()
        quotaQueue.append(Stub(json: json, started: started, release: release, finished: finished))
        lock.unlock()
    }

    static func quotaCallCount() -> Int {
        lock.lock()
        let count = _calls.filter { $0.contains("--quota-detail") }.count
        lock.unlock()
        return count
    }

    static func dashboardCallCount() -> Int {
        lock.lock()
        let count = _calls.filter { $0.contains("--dashboard") }.count
        lock.unlock()
        return count
    }

    static func runScriptRaw(args: [String], timeout: TimeInterval) -> ScriptResult {
        lock.lock()
        _calls.append(args)
        let stub: Stub
        if args.contains("--dashboard") {
            stub = dashboardQueue.isEmpty
                ? Stub(json: defaultDashboardJSON, started: nil, release: nil, finished: nil)
                : dashboardQueue.removeFirst()
        } else if args.contains("--quota-detail") {
            stub = quotaQueue.isEmpty
                ? Stub(json: defaultQuotaJSON, started: nil, release: nil, finished: nil)
                : quotaQueue.removeFirst()
        } else {
            lock.unlock()
            return ScriptResult(stdout: "", stderr: "", exitCode: 1, elapsed: 0, timedOut: false)
        }
        lock.unlock()

        // Capture stub input before waiting so later mutations cannot race or leak into in-flight calls.
        let capturedJSON = stub.json
        stub.started?.signal()
        if let release = stub.release {
            let waited = release.wait(timeout: .now() + 5)
            precondition(waited == .success, "timed out waiting for stub release")
        }
        defer { stub.finished?.signal() }
        if let json = capturedJSON {
            return ScriptResult(stdout: json, stderr: "", exitCode: 0, elapsed: 0.01, timedOut: false)
        }
        return ScriptResult(stdout: "", stderr: "fail", exitCode: 1, elapsed: 0.01, timedOut: false)
    }
}

@main
struct RepoCheck {
    static func waitSemaphore(_ sem: DispatchSemaphore, label: String, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if sem.wait(timeout: .now()) == .success { return }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        preconditionFailure("timed out waiting for \\(label)")
    }

    static func waitUntil(_ label: String, timeout: TimeInterval = 5, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        preconditionFailure("timed out waiting for \\(label)")
    }

    static func drainMainQueue(delay: TimeInterval = 0.02) {
        var drained = false
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { drained = true }
        waitUntil("main queue drain") { drained }
    }

    static func main() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tokei-repo-check-\\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 1. DashboardRepository visibility-gated failure + re-entry reload + idle trim
        let dash = DashboardRepository.shared
        dash.clearMemoryCache()
        dash.setVisible(true)
        UsageFeedLoader.enqueueDashboard(json: nil)
        dash.load(.all, force: false)
        waitUntil("dashboard failure state") { dash.failedPeriods.contains("all") }

        // Hiding cancels retry and suppresses stale retryCount on re-entry
        dash.setVisible(false)
        dash.setVisible(true)

        let validDash = #"{"daily":[],"models":[],"wrapped":{"total_tokens":42,"total_cost":1.0,"active_days":1,"streak_max":1,"streak_cur":1,"busiest":{"date":"","tokens":0},"top_model":{"name":"-","tokens":0},"hours":[],"weekday":[],"projects":[],"max_projs_day":0,"night_share":0,"first_day":"","achievements":[],"period":"all"}}"#
        UsageFeedLoader.setDefaultDashboardJSON(validDash)
        dash.load(.all, force: false)
        waitUntil("dashboard re-entry reload") {
            dash.payload(for: .all)?.wrapped.total_tokens == 42 && !dash.failedPeriods.contains("all")
        }

        // Idle trim clears memory payload
        dash.clearMemoryCache()
        precondition(dash.payload(for: .all) == nil, "clearMemoryCache must drop dashboard payload")

        // Pre-trim in-flight request must not block or pollute reopened load (true overlapping late stale response)
        let staleWeek = #"{"daily":[],"models":[],"wrapped":{"total_tokens":11,"total_cost":1.0,"active_days":1,"streak_max":1,"streak_cur":1,"busiest":{"date":"","tokens":0},"top_model":{"name":"-","tokens":0},"hours":[],"weekday":[],"projects":[],"max_projs_day":0,"night_share":0,"first_day":"","achievements":[],"period":"week"}}"#
        let freshWeek = #"{"daily":[],"models":[],"wrapped":{"total_tokens":99,"total_cost":2.0,"active_days":1,"streak_max":1,"streak_cur":1,"busiest":{"date":"","tokens":0},"top_model":{"name":"-","tokens":0},"hours":[],"weekday":[],"projects":[],"max_projs_day":0,"night_share":0,"first_day":"","achievements":[],"period":"week"}}"#
        let staleDashStarted = DispatchSemaphore(value: 0)
        let staleDashRelease = DispatchSemaphore(value: 0)
        let staleDashFinished = DispatchSemaphore(value: 0)
        let freshDashStarted = DispatchSemaphore(value: 0)
        let freshDashRelease = DispatchSemaphore(value: 0)

        UsageFeedLoader.enqueueDashboard(
            json: staleWeek,
            started: staleDashStarted,
            release: staleDashRelease,
            finished: staleDashFinished
        )
        UsageFeedLoader.enqueueDashboard(
            json: freshWeek,
            started: freshDashStarted,
            release: freshDashRelease
        )
        dash.setVisible(true)
        dash.load(.week, force: false)
        waitSemaphore(staleDashStarted, label: "stale dashboard started")

        dash.clearMemoryCache()
        dash.setVisible(true)
        dash.load(.week, force: false)
        waitSemaphore(freshDashStarted, label: "fresh dashboard started")

        // Let fresh finish first, then release stale late response and verify it cannot overwrite fresh.
        freshDashRelease.signal()
        waitUntil("fresh dashboard payload") { dash.payload(for: .week)?.wrapped.total_tokens == 99 }
        staleDashRelease.signal()
        waitSemaphore(staleDashFinished, label: "stale dashboard finished")
        drainMainQueue()
        precondition(dash.payload(for: .week)?.wrapped.total_tokens == 99,
                     "late stale pre-trim response must not overwrite reopened dashboard payload")
        dash.clearMemoryCache()

        // 2. QuotaDetailSource clearMemoryCache + rehydrateIfNeeded (nobody reopens while in-flight)
        let qdURL = tmp.appendingPathComponent("quota_detail.json")
        let validQD = #"{"daily":[],"cycles":[],"devices":["mac"],"missing":[],"now":1000}"#
        try! validQD.write(to: qdURL, atomically: true, encoding: .utf8)
        let qd = QuotaDetailSource(fileURL: qdURL)
        qd.rehydrateIfNeeded()
        precondition(qd.payload?.devices == ["mac"], "rehydrateIfNeeded must restore disk cache")

        let q1Started = DispatchSemaphore(value: 0)
        let q1Release = DispatchSemaphore(value: 0)
        UsageFeedLoader.enqueueQuota(
            json: #"{"daily":[],"cycles":[],"devices":["fresh"],"missing":[],"now":1001}"#,
            started: q1Started,
            release: q1Release
        )
        qd.load(force: true)
        waitSemaphore(q1Started, label: "qd initial load started")
        qd.clearMemoryCache()
        precondition(qd.payload == nil, "clearMemoryCache must clear payload")
        q1Release.signal()
        waitUntil("qd initial in-flight finishes") { !qd.refreshing }
        precondition(qd.payload == nil, "stale in-flight response started before trim must not repopulate memory cache")

        qd.rehydrateIfNeeded()
        precondition(qd.payload?.devices == ["fresh"], "rehydrateIfNeeded after reopen reads fresh disk cache")

        // 3. QuotaDetailSource trim + reopen with load(force: false) while pre-trim task is still in-flight
        let q2Started = DispatchSemaphore(value: 0)
        let q2Release = DispatchSemaphore(value: 0)
        let q2FollowupStarted = DispatchSemaphore(value: 0)
        let q2FollowupRelease = DispatchSemaphore(value: 0)
        UsageFeedLoader.enqueueQuota(
            json: #"{"daily":[],"cycles":[],"devices":["stale-pre-trim"],"missing":[],"now":1002}"#,
            started: q2Started,
            release: q2Release
        )
        UsageFeedLoader.enqueueQuota(
            json: #"{"daily":[],"cycles":[],"devices":["reopened-false"],"missing":[],"now":1003}"#,
            started: q2FollowupStarted,
            release: q2FollowupRelease
        )
        let callsBeforeFalse = UsageFeedLoader.quotaCallCount()
        qd.load(force: true)
        waitSemaphore(q2Started, label: "pre-trim load started before load(false) reopen")
        qd.clearMemoryCache()
        precondition(qd.payload == nil, "clearMemoryCache must drop payload before reopen")

        // Reopen while pre-trim task is still in-flight: must preserve single-flight and schedule follow-up
        qd.rehydrateIfNeeded()
        qd.load(force: false)
        precondition(UsageFeedLoader.quotaCallCount() == callsBeforeFalse + 1,
                     "single-flight must not start a concurrent quota detail task while pre-trim task is in-flight")

        q2Release.signal()
        waitSemaphore(q2FollowupStarted, label: "reopened load(force: false) follow-up request started")
        precondition(qd.payload?.devices != ["stale-pre-trim"],
                     "stale pre-trim response must not populate memory after reopen")
        q2FollowupRelease.signal()
        waitUntil("reopened load(force: false) completes") {
            !qd.refreshing && qd.payload?.devices == ["reopened-false"]
        }
        let diskAfterFalse = QuotaDetailSource(fileURL: qdURL)
        diskAfterFalse.rehydrateIfNeeded()
        precondition(diskAfterFalse.payload?.devices == ["reopened-false"],
                     "reopened load(force: false) follow-up must persist fresh disk cache")

        // 4. QuotaDetailSource trim + reopen with load(force: true) while pre-trim task is still in-flight
        let q3Started = DispatchSemaphore(value: 0)
        let q3Release = DispatchSemaphore(value: 0)
        let q3FollowupStarted = DispatchSemaphore(value: 0)
        let q3FollowupRelease = DispatchSemaphore(value: 0)
        UsageFeedLoader.enqueueQuota(
            json: #"{"daily":[],"cycles":[],"devices":["stale-pre-trim-force"],"missing":[],"now":1004}"#,
            started: q3Started,
            release: q3Release
        )
        UsageFeedLoader.enqueueQuota(
            json: #"{"daily":[],"cycles":[],"devices":["reopened-true"],"missing":[],"now":1005}"#,
            started: q3FollowupStarted,
            release: q3FollowupRelease
        )
        let callsBeforeTrue = UsageFeedLoader.quotaCallCount()
        qd.load(force: true)
        waitSemaphore(q3Started, label: "pre-trim load started before load(true) reopen")
        qd.clearMemoryCache()
        qd.load(force: true)
        precondition(UsageFeedLoader.quotaCallCount() == callsBeforeTrue + 1,
                     "single-flight must not start a concurrent quota detail task on load(true) while pre-trim task is in-flight")

        q3Release.signal()
        waitSemaphore(q3FollowupStarted, label: "reopened load(force: true) follow-up request started")
        precondition(qd.payload?.devices != ["stale-pre-trim-force"],
                     "stale pre-trim response must not populate memory after load(true) reopen")
        q3FollowupRelease.signal()
        waitUntil("reopened load(force: true) completes") {
            !qd.refreshing && qd.payload?.devices == ["reopened-true"]
        }

        // 5. Original freshness and same-generation single-flight semantics remain intact
        let callsAfterTrue = UsageFeedLoader.quotaCallCount()
        qd.load(force: false)
        precondition(UsageFeedLoader.quotaCallCount() == callsAfterTrue && !qd.refreshing,
                     "freshness window must skip redundant non-forced load")

        let sfStarted = DispatchSemaphore(value: 0)
        let sfRelease = DispatchSemaphore(value: 0)
        UsageFeedLoader.enqueueQuota(
            json: #"{"daily":[],"cycles":[],"devices":["same-gen"],"missing":[],"now":1006}"#,
            started: sfStarted,
            release: sfRelease
        )
        qd.load(force: true)
        waitSemaphore(sfStarted, label: "same-gen load started")
        qd.load(force: false)
        sfRelease.signal()
        waitUntil("same-gen load completes") { !qd.refreshing && qd.payload?.devices == ["same-gen"] }
        drainMainQueue()
        precondition(UsageFeedLoader.quotaCallCount() == callsAfterTrue + 1 && !qd.refreshing,
                     "non-forced load in same generation must not trigger duplicate follow-up request")

        // 6. DashboardRepository: forced refresh while in-flight, hidden before completion,
        //    must not launch while hidden and must catch up once on reopen within 30s freshness.
        dash.clearMemoryCache()
        let dashBaseCalls = UsageFeedLoader.dashboardCallCount()
        let d1Started = DispatchSemaphore(value: 0)
        let d1Release = DispatchSemaphore(value: 0)
        let d1Finished = DispatchSemaphore(value: 0)
        let d2Started = DispatchSemaphore(value: 0)
        let d2Release = DispatchSemaphore(value: 0)
        let d2Finished = DispatchSemaphore(value: 0)
        let dash101 = #"{"daily":[],"models":[],"wrapped":{"total_tokens":101,"total_cost":1.0,"active_days":1,"streak_max":1,"streak_cur":1,"busiest":{"date":"","tokens":0},"top_model":{"name":"-","tokens":0},"hours":[],"weekday":[],"projects":[],"max_projs_day":0,"night_share":0,"first_day":"","achievements":[],"period":"all"}}"#
        let dash202 = #"{"daily":[],"models":[],"wrapped":{"total_tokens":202,"total_cost":2.0,"active_days":1,"streak_max":1,"streak_cur":1,"busiest":{"date":"","tokens":0},"top_model":{"name":"-","tokens":0},"hours":[],"weekday":[],"projects":[],"max_projs_day":0,"night_share":0,"first_day":"","achievements":[],"period":"all"}}"#
        UsageFeedLoader.enqueueDashboard(json: dash101, started: d1Started, release: d1Release, finished: d1Finished)
        UsageFeedLoader.enqueueDashboard(json: dash202, started: d2Started, release: d2Release, finished: d2Finished)

        dash.setVisible(true)
        dash.load(.all, force: false)
        waitSemaphore(d1Started, label: "dashboard initial in-flight started")

        // Trigger forced reload while in-flight, then hide before response lands.
        dash.load(.all, force: true)
        dash.setVisible(false)
        d1Release.signal()
        waitSemaphore(d1Finished, label: "dashboard initial in-flight finished")
        drainMainQueue(delay: 0.05)

        precondition(dash.payload(for: .all)?.wrapped.total_tokens == 101,
                     "in-flight payload should still update cache")
        precondition(UsageFeedLoader.dashboardCallCount() == dashBaseCalls + 1,
                     "forced reload must not start while hidden")

        // Reopen within 30s freshness window: must run deferred forced reload exactly once.
        dash.setVisible(true)
        dash.load(.all, force: false)
        waitSemaphore(d2Started, label: "dashboard deferred forced reload started on reopen")
        d2Release.signal()
        waitSemaphore(d2Finished, label: "dashboard deferred forced reload finished")
        waitUntil("dashboard deferred forced payload applied") {
            dash.payload(for: .all)?.wrapped.total_tokens == 202
        }
        precondition(UsageFeedLoader.dashboardCallCount() == dashBaseCalls + 2,
                     "reopening within freshness must perform deferred forced reload once")

        // Subsequent non-forced load within 30s (e.g. onPageShown after onChange) must stay skipped.
        dash.load(.all, force: false)
        drainMainQueue()
        precondition(UsageFeedLoader.dashboardCallCount() == dashBaseCalls + 2,
                     "follow-up load must not fire a duplicate request within freshness")

        // Also if reopened BEFORE in-flight completes, completion still runs deferred reload once.
        dash.clearMemoryCache()
        let d3Started = DispatchSemaphore(value: 0)
        let d3Release = DispatchSemaphore(value: 0)
        let d4Started = DispatchSemaphore(value: 0)
        let d4Release = DispatchSemaphore(value: 0)
        let dash303 = #"{"daily":[],"models":[],"wrapped":{"total_tokens":303,"total_cost":3.0,"active_days":1,"streak_max":1,"streak_cur":1,"busiest":{"date":"","tokens":0},"top_model":{"name":"-","tokens":0},"hours":[],"weekday":[],"projects":[],"max_projs_day":0,"night_share":0,"first_day":"","achievements":[],"period":"all"}}"#
        let dash404 = #"{"daily":[],"models":[],"wrapped":{"total_tokens":404,"total_cost":4.0,"active_days":1,"streak_max":1,"streak_cur":1,"busiest":{"date":"","tokens":0},"top_model":{"name":"-","tokens":0},"hours":[],"weekday":[],"projects":[],"max_projs_day":0,"night_share":0,"first_day":"","achievements":[],"period":"all"}}"#
        UsageFeedLoader.enqueueDashboard(json: dash303, started: d3Started, release: d3Release)
        UsageFeedLoader.enqueueDashboard(json: dash404, started: d4Started, release: d4Release)

        let callsBeforeInFlightReopen = UsageFeedLoader.dashboardCallCount()
        dash.setVisible(true)
        dash.load(.all, force: false)
        waitSemaphore(d3Started, label: "dashboard d3 started")
        dash.load(.all, force: true)
        dash.setVisible(false)
        dash.setVisible(true)
        dash.load(.all, force: false)
        precondition(UsageFeedLoader.dashboardCallCount() == callsBeforeInFlightReopen + 1,
                     "reopen while in-flight must preserve single-flight")
        d3Release.signal()
        waitSemaphore(d4Started, label: "dashboard d4 started after d3 completion")
        d4Release.signal()
        waitUntil("dashboard d4 payload applied") {
            dash.payload(for: .all)?.wrapped.total_tokens == 404
        }
        drainMainQueue()
        precondition(UsageFeedLoader.dashboardCallCount() == callsBeforeInFlightReopen + 2,
                     "reopen while in-flight must trigger deferred forced reload only once")

        print("repo_reclaim_ok")
    }
}
"""
        with tempfile.TemporaryDirectory() as tmp:
            check_path = Path(tmp) / "RepoReclaimCheck.swift"
            check_path.write_text(swift_check, encoding="utf-8")
            res = run_swift_check(
                [
                    SRC / "L10n.swift",
                    SRC / "DashboardModels.swift",
                    CORE_SRC / "TokeiPaths.swift",
                    CORE_SRC / "ToolRegistry.swift",
                    SRC / "ToolActivity.swift",
                    SRC / "DashboardRepository.swift",
                    SRC / "QuotaDetail.swift",
                    check_path,
                ],
                module_name="RepoReclaimCheck",
                run_timeout=30,
            )
            self.assertIn("repo_reclaim_ok", res.stdout)


if __name__ == "__main__":
    unittest.main()
