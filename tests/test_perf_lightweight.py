import re
import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


def _extract_swift_func(source: str, signature_prefix: str) -> str:
    """Extract a Swift function body by brace balance (independent of neighboring method order)."""
    start = source.index(signature_prefix)
    brace = source.index("{", start)
    depth = 0
    in_str = False
    escape = False
    for idx in range(brace, len(source)):
        ch = source[idx]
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
                return source[start : idx + 1]
    raise AssertionError(f"Unclosed Swift function for {signature_prefix}")


class PerfLightweightTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_swift_posix_dir_scan_and_icon_rasterization(self):
        result = run_swift_check(
            [
                SRC / "ActivityWatcher.swift",
                SRC / "ToolActivity.swift",
                SRC / "ToolIcons.swift",
                SWIFT_TESTS_DIR / "PerfLightweightCheck.swift",
            ],
            frameworks=("AppKit",),
        )
        self.assertIn("perf lightweight swift checks passed", result.stdout)

    def test_hover_card_defers_hidden_model_updates_until_show(self):
        text = (SRC / "StatusHoverCard.swift").read_text(encoding="utf-8")
        update_fn = _extract_swift_func(text, "func update(_ content: StatusHoverContent)")
        self.assertIn("if !window.isVisible", update_fn)
        self.assertLess(update_fn.index("if !window.isVisible"), update_fn.index("model.content = content"))

        hide_fn = _extract_swift_func(text, "func hide()")
        self.assertNotIn("model.content = pending", hide_fn)

        show_fn = _extract_swift_func(text, "private func show()")
        self.assertIn("model.content = pending", show_fn)
        self.assertLess(show_fn.index("model.content = pending"), show_fn.index("host.layoutSubtreeIfNeeded()"))

    def test_timers_set_tolerance_and_panel_is_lazy_on_launch(self):
        app = (SRC / "AppDelegate.swift").read_text(encoding="utf-8")
        self.assertIn("private func ensurePanelController()", app)
        launch = _extract_swift_func(app, "func applicationDidFinishLaunching(")
        self.assertNotIn("PanelController(content:", launch)
        self.assertIn("scheduleNextRefreshTimer()", launch)
        self.assertIn("scheduleRootCheckTimer()", launch)

        # Every scheduled timer constructor across modified timer owners must set .tolerance
        for name in ("AppDelegate.swift", "AppStore.swift", "SitReminder.swift", "KeepAwake.swift", "DoubaoWorkQuotaBridge.swift", "PanelWindow.swift"):
            src = (SRC / name).read_text(encoding="utf-8")
            timer_count = len(re.findall(r"\bTimer\s*\(", src)) + len(re.findall(r"\bTimer\.scheduledTimer\s*\(", src))
            tolerance_count = len(re.findall(r"\.tolerance\s*=", src))
            self.assertGreater(timer_count, 0, f"{name} expected Timer construction")
            self.assertGreaterEqual(tolerance_count, timer_count, f"{name} must set .tolerance on every Timer")

        watcher = (SRC / "ActivityWatcher.swift").read_text(encoding="utf-8")
        self.assertIn("opendir(path)", watcher)
        self.assertNotIn("contentsOfDirectory", watcher)

    def test_review_fixes_wired_cleanly(self):
        actions = (SRC / "PanelView+Actions.swift").read_text(encoding="utf-8")
        zed_auth = _extract_swift_func(actions, "func authorizeZedQuota()")
        self.assertIn("ProviderCredentialStore.invalidateOverridesCache()", zed_auth)

        cred = (SRC / "ProviderCredentialStore.swift").read_text(encoding="utf-8")
        self.assertIn("overridesCacheTTL", cred)
        set_token = _extract_swift_func(cred, "static func setToken(_ token: String, for secret: ProviderSecret) -> Bool")
        self.assertIn("defer { invalidateOverridesCache() }", set_token)

        store = (SRC / "AppStore.swift").read_text(encoding="utf-8")
        self.assertIn("isVisible: Bool = RenderMode.offscreen", store)

        loader = (SRC / "DataLoader.swift").read_text(encoding="utf-8")
        self.assertIn("claudeWatcherRescanInterval", loader)
        persist_fn = _extract_swift_func(loader, "private static func persistCachedUsage(_ data: Data)")
        self.assertIn(".modificationDate", persist_fn)

        app = (SRC / "AppDelegate.swift").read_text(encoding="utf-8")
        self.assertIn('"overviewDialTool"', app)
        self.assertIn("UsageFeedLoader.noteClaudeCacheWrite()", app)

    def test_idle_reclaim_and_on_demand_loading_guards(self):
        app = (SRC / "AppDelegate.swift").read_text(encoding="utf-8")
        trim_fn = _extract_swift_func(app, "private func scheduleIdleTrim()")
        self.assertIn("180", trim_fn)
        self.assertNotIn("panelPinned", trim_fn)

        store = (SRC / "AppStore.swift").read_text(encoding="utf-8")
        self.assertNotIn("dashboardPrewarmStarted", store)
        self.assertIn("prewarmQuotaDetailIfReady", store)

        panel = (SRC / "PanelView.swift").read_text(encoding="utf-8")
        self.assertNotIn("func schedulePrewarm(", panel)
        self.assertNotIn("DashboardRepository.shared.load(", panel)


if __name__ == "__main__":
    unittest.main()
