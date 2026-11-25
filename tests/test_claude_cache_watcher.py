import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei/Sources/Tokei"


class ClaudeCacheWatcherTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin", "Native Swift app tests require macOS")
    def test_switch_logic(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "claude-cache-watcher-check"
            build = subprocess.run(
                ["swiftc", "-parse-as-library", "-module-cache-path", str(Path(tmp) / "mc"),
                 str(SRC / "ClaudeAccounts.swift"), str(SRC / "ClaudeCacheWatcher.swift"),
                 str(ROOT / "tests/swift/ClaudeCacheWatcherCheck.swift"), "-o", str(binary)],
                capture_output=True, text=True, timeout=180, cwd=ROOT)
            self.assertEqual(build.returncode, 0, build.stderr)
            r = subprocess.run([str(binary)], capture_output=True, text=True, timeout=15)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("claude cache watcher checks passed", r.stdout)

    def test_wiring(self):
        main = (SRC / "main.swift").read_text()
        loader = (SRC / "DataLoader.swift").read_text()
        # 换号时作废 60 秒复用并立刻刷新；进行中的刷新结束后补一轮；面板打开时补启动监听。
        self.assertIn("DataLoader.invalidateClaudeQuotaScanReuse()", main)
        self.assertIn("self.store.refreshForExternalChange()", main)
        self.assertIn("claudeCacheWatcher.start()", main)
        self.assertIn("if followUpRefresh {", main)
        self.assertIn("if !invalidated, let last = lastClaudeQuotaScan", loader)


if __name__ == "__main__":
    unittest.main()
