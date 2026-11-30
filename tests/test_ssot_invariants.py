import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class SSOTInvariantTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_tool_registry_usage_metrics_quota_policy_and_antigravity_alerts(self):
        result = run_swift_check(
            [
                SRC / "Model.swift",
                SRC / "L10n.swift",
                SRC / "Motion.swift",
                SRC / "JSONIntegrity.swift",
                SRC / "LedgerBackup.swift",
                SRC / "ToolRegistry.swift",
                SRC / "AppPreferences.swift",
                SRC / "QuotaPolicy.swift",
                SRC / "UsageMetrics.swift",
                SRC / "ToolActivity.swift",
                SRC / "QuotaAlertPolicy.swift",
                SRC / "QuotaFeatures.swift",
                SWIFT_TESTS_DIR / "SSOTRegressionCheck.swift",
            ]
        )
        self.assertIn("ssot invariants checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
