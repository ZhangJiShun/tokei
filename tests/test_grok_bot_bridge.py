import subprocess
import unittest

from _swift_harness import ROOT, SWIFT_TESTS_DIR, compile_swift, skip_unless_macos_swift


class GrokBridgeFixtureTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_safe_storage_fixture_round_trip(self):
        binary = compile_swift(
            [
                ROOT / "Tokei/Sources/GrokBotBridge/GrokBotQuotaBridge.swift",
                SWIFT_TESTS_DIR / "GrokBotQuotaBridgeCheck.swift",
            ],
            parse_as_library=False,
            extra_flags=("-D", "TOKEI_GROK_BOT_KEYCHAIN_TEST"),
        )
        def run(*args):
            done = subprocess.run([str(binary), *args], check=True, capture_output=True, text=True)
            return done.stdout.strip()

        self.assertEqual(run(), "ok")
        self.assertEqual(run("--grok-bot-helper-version"), "5")

    def test_reauthorizing_same_path_drops_the_old_code_requirement(self):
        text = (ROOT / "Tokei/Sources/GrokBotBridge/GrokBotQuotaBridge.swift").read_text()
        replace_all = "applications.removeAll { trustedApplicationPath($0) == executablePath }"
        keep_old = "applications.contains(where: { trustedApplicationPath($0) == executablePath })"
        self.assertIn(replace_all, text)
        self.assertNotIn(keep_old, text)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
