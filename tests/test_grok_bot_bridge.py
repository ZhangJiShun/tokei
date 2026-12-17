import subprocess
import unittest

from _swift_harness import ROOT, SWIFT_TESTS_DIR, compile_swift, skip_unless_macos_swift


class GrokBotQuotaBridgeTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_electron_safe_storage_fixture(self):
        binary = compile_swift(
            [
                ROOT / "Tokei/Sources/GrokBotBridge/GrokBotQuotaBridge.swift",
                SWIFT_TESTS_DIR / "GrokBotQuotaBridgeCheck.swift",
            ],
            parse_as_library=False,
            extra_flags=("-D", "TOKEI_GROK_BOT_KEYCHAIN_TEST"),
        )
        result = subprocess.run(
            [str(binary)], check=True, capture_output=True, text=True
        )
        version = subprocess.run(
            [str(binary), "--grok-bot-helper-version"],
            check=True,
            capture_output=True,
            text=True,
        )

        self.assertEqual(result.stdout.strip(), "ok")
        self.assertEqual(version.stdout.strip(), "5")

    def test_same_path_authorization_replaces_stale_code_requirement(self):
        source = (ROOT / "Tokei/Sources/GrokBotBridge/GrokBotQuotaBridge.swift").read_text()
        self.assertIn(
            "applications.removeAll { trustedApplicationPath($0) == executablePath }",
            source,
        )
        self.assertNotIn(
            "applications.contains(where: { trustedApplicationPath($0) == executablePath })",
            source,
        )


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
