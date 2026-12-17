import subprocess
import unittest

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, compile_swift, skip_unless_macos_swift


class HelperManagerChecks(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_helper_is_installed_once_then_reused_across_scenarios(self):
        binary = compile_swift(
            [
                SRC / "GrokBotHelperManager.swift",
                SWIFT_TESTS_DIR / "GrokBotHelperManagerCheck.swift",
            ]
        )
        for scenario in (None, "preserve-v2", "blocked-v2", "modern-v2", "unsafe-modern-v2",
                         "protocol4-old-system", "protocol4-modern", "protocol5-modern",
                         "unrecognized-v2", "missing-helper", "invalid-helper"):
            with self.subTest(scenario=scenario):
                result = subprocess.run(
                    [str(binary)] + ([scenario] if scenario else []),
                    check=True, capture_output=True, text=True,
                )
                self.assertIn("grok bot helper manager checks passed", result.stdout)

    def test_release_bundle_ships_the_helper(self):
        read = lambda rel: (ROOT / rel).read_text()
        expectations = [
            ("Tokei/Package.swift", 'name: "TokeiGrokBotHelper"'),
            ("Tokei/package.sh", "Contents/Helpers/TokeiGrokBotHelper"),
            ("Tokei/Sources/Tokei/DataLoader.swift", "GrokBotHelperManager.resolvedHelperURL()"),
        ]
        for rel, needle in expectations:
            self.assertIn(needle, read(rel), rel)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
