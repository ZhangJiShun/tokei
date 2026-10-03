import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ReviewActivityBoundaryTests(unittest.TestCase):
    def test_stickiness_boundary_enabled_changes_sleep_and_midnight(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp, "activity-boundary")
            subprocess.run(["swiftc", "-parse-as-library", "-module-cache-path", str(Path(tmp, "modules")),
                            str(ROOT / "Tokei/Sources/Tokei/ToolActivity.swift"),
                            str(ROOT / "tests/swift/ReviewActivityBoundaryCheck.swift"), "-o", str(binary)],
                           check=True, capture_output=True, text=True, timeout=90)
            result = subprocess.run([str(binary)], check=True, capture_output=True, text=True, timeout=15)
            self.assertIn("activity boundary checks passed", result.stdout)
