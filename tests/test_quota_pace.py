import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


class QuotaPaceTests(unittest.TestCase):
    def test_pace_derivation(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "quota-pace-check"
            subprocess.run(
                [
                    "swiftc",
                    "-parse-as-library",
                    "-module-cache-path", str(Path(tmp) / "module-cache"),
                    str(ROOT / "Tokei/Sources/Tokei/QuotaPace.swift"),
                    # QuotaPace.duration 转发到 Fmt.span（时长写法只有一处）
                    str(ROOT / "Tokei/Sources/Tokei/Model.swift"),
                    str(ROOT / "Tokei/Sources/Tokei/L10n.swift"),
                    str(ROOT / "tests/swift/QuotaPaceCheck.swift"),
                    "-o", str(binary),
                ],
                check=True,
                cwd=ROOT,
            )
            result = subprocess.run(
                [str(binary)], check=True, capture_output=True, text=True
            )
            self.assertIn("quota pace checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
