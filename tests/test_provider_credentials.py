import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class CredentialStoreKeychainTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_keychain_round_trip_never_prompts(self):
        result = run_swift_check(
            [
                SRC / "ProviderCredentialStore.swift",
                SWIFT_TESTS_DIR / "ProviderCredentialStoreCheck.swift",
            ],
            extra_flags=("-D", "TOKEI_PROVIDER_CREDENTIAL_STORE_TEST"),
        )
        self.assertIn("provider credential keychain checks passed", result.stdout)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
