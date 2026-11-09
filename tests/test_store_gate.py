import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


class StoreGateTests(unittest.TestCase):
    def test_hidden_gate_blocks_body_recompute(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "store-gate-check"
            subprocess.run(
                [
                    "swiftc",
                    "-parse-as-library",
                    "-module-cache-path", str(Path(tmp) / "module-cache"),
                    str(ROOT / "Tokei/Sources/Tokei/StoreGate.swift"),
                    str(ROOT / "tests/swift/StoreGateCheck.swift"),
                    "-o", str(binary),
                ],
                check=True,
                cwd=ROOT,
            )
            result = subprocess.run(
                [str(binary)], check=True, capture_output=True, text=True
            )
            self.assertIn("store gate checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
