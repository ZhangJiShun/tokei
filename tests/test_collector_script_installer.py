import unittest

from _swift_harness import ROOT, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class CollectorInstallerPolicyTests(unittest.TestCase):
    @skip_unless_macos_swift("Tokei installer is macOS-only")
    def test_installer_policy_checks_pass_under_swift(self):
        security = ROOT / "Tokei/Sources/TokeiUpdateSecurity/UpdateSecurity.swift"
        installer = ROOT / "Tokei/Sources/TokeiUpdateSecurity/CollectorScriptInstaller.swift"
        harness = SWIFT_TESTS_DIR / "CollectorScriptInstallerCheck.swift"

        run_result = run_swift_check(
            [security, installer, harness],
            parse_as_library=False,
            compile_timeout=300,
        )
        self.assertIn("Collector script installer checks passed", run_result.stdout)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
