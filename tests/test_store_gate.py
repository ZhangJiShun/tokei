import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class StoreGateTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_hidden_gate_blocks_body_recompute(self):
        result = run_swift_check(
            [
                SRC / "StoreGate.swift",
                SWIFT_TESTS_DIR / "StoreGateCheck.swift",
            ]
        )
        self.assertIn("store gate checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
