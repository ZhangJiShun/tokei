import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


class ActivityWatcherTests(unittest.TestCase):
    def test_file_events_are_noticed_classified_and_filtered(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "activity-watcher-check"
            subprocess.run(
                [
                    "swiftc",
                    "-parse-as-library",
                    "-module-cache-path", str(Path(tmp) / "module-cache"),
                    str(ROOT / "Tokei/Sources/Tokei/ActivityWatcher.swift"),
                    str(ROOT / "Tokei/Sources/Tokei/ToolActivity.swift"),
                    str(ROOT / "tests/swift/ActivityWatcherCheck.swift"),
                    "-o", str(binary),
                ],
                check=True,
                cwd=ROOT,
            )
            result = subprocess.run([str(binary)], check=True, capture_output=True, text=True, timeout=60)
            self.assertIn("activity watcher checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
