import tempfile
import unittest
from pathlib import Path

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class ActivityWatcherTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_file_events_are_noticed_classified_and_filtered(self):
        result = run_swift_check(
            [
                SRC / "ActivityWatcher.swift",
                SRC / "ToolActivity.swift",
                SWIFT_TESTS_DIR / "ActivityWatcherCheck.swift",
            ],
            run_timeout=60,
        )
        self.assertIn("activity watcher checks passed", result.stdout)

    @skip_unless_macos_swift()
    def test_wal_backoff_and_batch_prefix_guards(self):
        driver = """
import Foundation
import CoreServices

@main
struct WatcherBackoffCheck {
    static func main() {
        func check(_ c: Bool, _ m: String) {
            if !c {
                FileHandle.standardError.write(Data("FAIL: \\(m)\\n".utf8))
                exit(1)
            }
        }

        // WAL 轮询支持多级退避：2s -> 8s -> >=20s（长空闲）
        check(ActivityWatcher.pollInterval == 2, "active poll interval remains 2s")
        check(ActivityWatcher.idlePollInterval == 8, "first backoff poll interval remains 8s")
        check(ActivityWatcher.deepIdlePollInterval >= 20, "long idle backs off WAL polling further")
        check(ActivityWatcher.pollIntervalForIdleDuration(10) == ActivityWatcher.pollInterval, "recent growth -> 2s")
        check(ActivityWatcher.pollIntervalForIdleDuration(200) == ActivityWatcher.idlePollInterval, "medium idle -> 8s")
        check(ActivityWatcher.pollIntervalForIdleDuration(1000) == ActivityWatcher.deepIdlePollInterval, "long idle -> deepIdle")

        // 空批次 WALWriteFilter 快速返回
        var filter = WALWriteFilter()
        check(filter.accept([], stampOf: { _ in nil }).isEmpty, "empty WAL candidate list returns empty")

        // 同一前缀目录边界与去重仍准确
        let flags = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified)
        let roots: [ActivityLogLocations.Root] = [
            .init(path: "/tmp/claude", tool: .claude),
            .init(path: "/tmp/codex", tool: .codex),
        ]
        let batch = ActivityWatcher.toolsInBatch(
            paths: [
                "/tmp/claude-old/a.jsonl",
                "/tmp/claude/p1/a.jsonl",
                "/tmp/claude/p1/b.jsonl",
                "/tmp/codex/sessions/rollout-1.jsonl",
                "/tmp/claude/p2/c.jsonl",
            ],
            flags: Array(repeating: flags, count: 5),
            roots: roots
        )
        check(batch == [.claude, .codex], "prefix sibling ignored and duplicates collapsed (\\(batch.map(\\.id)))")

        print("watcher backoff and batch guards passed")
    }
}
"""
        with tempfile.TemporaryDirectory() as tmp:
            driver_path = Path(tmp) / "WatcherBackoffCheck.swift"
            driver_path.write_text(driver, encoding="utf-8")
            result = run_swift_check(
                [
                    SRC / "ActivityWatcher.swift",
                    SRC / "ToolActivity.swift",
                    driver_path,
                ]
            )
            self.assertIn("watcher backoff and batch guards passed", result.stdout)

    def test_watcher_avoids_nodefer_and_caches_idle_wal_dirs(self):
        watcher = (SRC / "ActivityWatcher.swift").read_text(encoding="utf-8")
        self.assertIn("noDefer: false", watcher)
        self.assertIn("deepIdlePollInterval", watcher)
        self.assertIn("pollIntervalForIdleDuration", watcher)


if __name__ == "__main__":
    unittest.main()
