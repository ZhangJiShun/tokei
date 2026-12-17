import unittest

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class ClaudeCacheWatcherTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_switch_logic(self):
        r = run_swift_check(
            [
                SRC / "ClaudeAccounts.swift",
                SRC / "ClaudeCacheWatcher.swift",
                SWIFT_TESTS_DIR / "ClaudeCacheWatcherCheck.swift",
            ]
        )
        self.assertIn("claude cache watcher checks passed", r.stdout)

    def test_wiring(self):
        main = (SRC / "AppDelegate.swift").read_text() + "\n" + (SRC / "AppStore.swift").read_text()
        loader = (SRC / "DataLoader.swift").read_text()
        # 换号时作废 60 秒复用并立刻刷新；进行中的刷新结束后补一轮；面板打开时补启动监听。
        self.assertIn("UsageFeedLoader.invalidateClaudeQuotaScanReuse()", main)
        self.assertIn("self.store.refreshForExternalChange()", main)
        self.assertIn("claudeCacheWatcher.start()", main)
        self.assertIn("if followUpRefresh {", main)
        self.assertIn("if !invalidated, let last = lastClaudeQuotaScan", loader)


if __name__ == "__main__":
    unittest.main()
