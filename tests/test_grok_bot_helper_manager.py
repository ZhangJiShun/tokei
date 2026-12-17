import subprocess
import unittest

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, compile_swift, skip_unless_macos_swift


class GrokBotHelperManagerTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_persistent_helper_is_installed_once_and_reused(self):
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

    def test_release_package_contains_the_helper(self):
        package = (ROOT / "Tokei/Package.swift").read_text()
        script = (ROOT / "Tokei/package.sh").read_text()
        loader = (ROOT / "Tokei/Sources/Tokei/DataLoader.swift").read_text()
        self.assertIn('name: "TokeiGrokBotHelper"', package)
        self.assertIn('Contents/Helpers/TokeiGrokBotHelper', script)
        self.assertIn("GrokBotHelperManager.resolvedHelperURL()", loader)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
