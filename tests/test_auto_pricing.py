"""自动核对公开价格：必须离线安全、不阻塞采集。"""

import hashlib
import io
import json
import os
import subprocess
import time
import unittest
from unittest import mock

from codex_support import read_json, write_json
from collector import pricing_update, shell
from collector.core import price_data
from collector.core.models import token_model_rows
from collector.core.pricing import PriceBook
from collector.tools import SCANNERS
from rewrite_support import CollectorTestCase, fixed_book

PAGE_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures", "openai_standard_pricing.md")
with open(PAGE_PATH, encoding="utf-8") as _handle:
    PAGE = _handle.read()
SOURCE = price_data.OPENAI_PRICING_SOURCE
TERRA = "openai/gpt-9.1-terra"


class AutoPricingTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.root = os.path.join(self.work, "tokei-home")
        os.makedirs(self.root)
        patcher = mock.patch.dict(os.environ, {"TOKEI_HOME": self.root, "TOKEI_AUTO_PRICING": "1"})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.state = os.path.join(self.root, "pricing_update_state.json")
        self.official = os.path.join(self.root, "pricing_official.json")

    def fresh_state(self):
        return {"last_attempt": time.time() - 600, "catalog_checked_at": time.time(),
                "openai_checked_at": time.time(), "checked_models": [], "errors": []}

    @staticmethod
    def snapshot(model="gpt-9.1-terra"):
        return {"codex": {"ranges": {"today": {"models": [{"model_id": model, "name": model}]}}}}

    def write_official(self, models):
        write_json(self.official, {"models": models})

    def test_standard_only_including_a_model_the_app_did_not_know(self):
        prices = pricing_update.parse_openai_page(PAGE)
        self.assertEqual(len(prices), 4)
        p = prices[TERRA]
        self.assertEqual((p["in"], p["out"], p["cache_read"], p["cache_write"]), (1, 5, .05, 1.25))
        self.assertEqual(p["long_context"], {"threshold": 272000, "in": 2, "out": 7.5, "cache_read": .1})
        self.assertEqual(prices["openai/gpt-5.4-mini"]["out"], 4.5)

    def test_changed_or_truncated_page_does_not_create_zero_prices(self):
        for page in ("", "<html>unavailable</html>", PAGE.replace("Standard pricing data", "renamed"),
                     PAGE.replace("Prices per 1M tokens.", "Prices per 1K tokens."),
                     PAGE.replace("Short context: ≤272K input tokens.", "")):
            with self.subTest(page=page[:50]), self.assertRaises(ValueError):
                pricing_update.parse_openai_page(page)
        malformed = PAGE.replace("$0.05 | $1.25", "TBD | $1.25", 1)
        self.assertNotIn(TERRA, pricing_update.parse_openai_page(malformed))

    def test_verified_prices_replace_copied_defaults_but_keep_manual_values(self):
        model = "openai/gpt-6.1-terra"
        official = {model: {"in": 2.0, "out": 7.0, "cache_read": .1, "cache_write": 2.5, "source": SOURCE}}
        installed = {"models": {model: dict(price_data.BUILTIN_PRICE_FIXES[model])}}
        self.assertEqual(PriceBook(catalog={}, overrides=installed, official={"models": official}).overrides[model]["out"], 7)
        installed["models"][model]["in"] = 9.0
        self.assertEqual(PriceBook(catalog={}, overrides=installed, official={"models": official}).overrides[model]["in"], 9)

    def test_official_context_threshold_and_prices_are_used_directly(self):
        price = {"in": 1, "out": 5, "cache_read": .05, "cache_write": 1.25, "source": SOURCE,
                 "long_context": {"threshold": 400000, "in": 4, "out": 11, "cache_read": .2}}
        book = PriceBook(catalog={}, overrides={}, official={"models": {TERRA: price}})
        self.assertAlmostEqual(book.codex_cost(TERRA, 300000, 0, 10000), .35)
        self.assertAlmostEqual(book.codex_cost(TERRA, 500000, 400000, 10000), .59)

    def test_source_and_time_are_saved_and_old_models_are_retained(self):
        old = {"in": 1, "out": 2, "cache_read": .1, "source": SOURCE, "verified_at": 1}
        self.write_official({"openai/gpt-4-old": old})
        pricing_update.update_openai(fetch=lambda: PAGE.encode())
        data = read_json(self.official)
        self.assertEqual(data["models"]["openai/gpt-4-old"], old)
        price = data["models"][TERRA]
        self.assertEqual(price["source"], SOURCE)
        self.assertGreater(price["verified_at"], time.time() - 10)

    def test_failed_parse_preserves_the_last_valid_file(self):
        with open(self.official, "w") as handle:
            handle.write('{"kept": true}')
        with self.assertRaises(ValueError):
            pricing_update.update_openai(fetch=lambda: b"<html>changed page</html>")
        with open(self.official) as handle:
            self.assertEqual(handle.read(), '{"kept": true}')

    def test_daily_verification_does_not_change_prices_when_only_time_changes(self):
        price = {"in": 1, "out": 5, "cache_read": .05, "cache_write": 1.25, "source": SOURCE}
        one = PriceBook(catalog={}, overrides={}, official={"models": {TERRA: dict(price, verified_at=1)}})
        two = PriceBook(catalog={}, overrides={}, official={"models": {TERRA: dict(price, verified_at=2)}})
        self.assertIn(TERRA, one.official)
        self.assertEqual(one.overrides, two.overrides)
        self.assertEqual(one.price(TERRA), two.price(TERRA))

    def test_each_source_can_succeed_while_the_other_is_offline(self):
        def offline():
            raise OSError("offline")
        out, err = io.StringIO(), io.StringIO()
        code = pricing_update.update_prices(out=out, err=err, sources={"catalog": offline, "openai": lambda: None})
        self.assertEqual(code, 0)
        state = read_json(self.state)
        self.assertEqual(state["errors"], ["catalog"])
        self.assertIn("openai_checked_at", state)
        self.assertFalse(pricing_update.refresh_due(state, now=time.time() + 600))
        self.assertTrue(pricing_update.refresh_due(state, now=time.time() + 3601))

    def test_recent_prices_are_reused_and_new_unknown_model_checks_early(self):
        state = self.fresh_state()
        self.assertFalse(pricing_update.refresh_due(state))
        self.assertTrue(pricing_update.refresh_due(state, ["new-model-hash"]))
        state["checked_models"] = ["new-model-hash"]
        self.assertFalse(pricing_update.refresh_due(state, ["new-model-hash"]))
        self.assertTrue(pricing_update.refresh_due(state, now=time.time() + 86401))

    def test_clock_jumps_do_not_disable_checks_forever(self):
        state = self.fresh_state()
        state.update(last_attempt=time.time() + 86400, catalog_checked_at=time.time() + 86400,
                     openai_checked_at=time.time() + 86400)
        self.assertTrue(pricing_update.refresh_due(state))

    def test_background_worker_is_detached_and_requests_are_coalesced(self):
        with mock.patch.object(pricing_update.subprocess, "Popen", return_value=mock.Mock(pid=123)) as spawn:
            self.assertTrue(pricing_update.schedule_refresh(self.snapshot()))
            self.assertFalse(pricing_update.schedule_refresh(self.snapshot()))
        self.assertEqual(spawn.call_count, 1)
        args, kwargs = spawn.call_args
        self.assertEqual(args[0][-1], "--auto-update-prices")
        self.assertNotIn("gpt-9.1-terra", str(args))
        self.assertEqual(kwargs["stdout"], subprocess.DEVNULL)
        self.assertTrue(kwargs["start_new_session"])
        with open(self.state) as handle:
            text = handle.read()
        self.assertNotIn("gpt-9.1-terra", text)
        self.assertEqual(len(json.loads(text)["pending_models"][0]), 64)

    def test_windows_worker_does_not_open_a_console_or_use_a_shell(self):
        with mock.patch.object(pricing_update.os, "name", "nt"), \
             mock.patch.object(subprocess, "CREATE_NO_WINDOW", 0x08000000, create=True), \
             mock.patch.object(pricing_update.subprocess, "Popen", return_value=mock.Mock(pid=123)) as spawn:
            pricing_update._launch()
        self.assertEqual(spawn.call_args.kwargs["creationflags"], 0x08000000)
        self.assertNotIn("start_new_session", spawn.call_args.kwargs)
        self.assertNotIn("shell", spawn.call_args.kwargs)

    def test_disabled_and_local_preview_do_not_start_network_work(self):
        with mock.patch.dict(os.environ, {"TOKEI_AUTO_PRICING": "0"}), \
             mock.patch.object(pricing_update.subprocess, "Popen") as spawn:
            self.assertFalse(pricing_update.schedule_refresh(self.snapshot()))
            spawn.assert_not_called()
        with mock.patch.object(pricing_update, "schedule_refresh") as schedule:
            shell.dispatch(["--json", "--local-only", "--no-sync-snapshot"], {"claude": SCANNERS["claude"]},
                           out=io.StringIO())
            schedule.assert_not_called()

    def test_readonly_state_does_not_break_collection(self):
        with mock.patch.object(pricing_update, "lock", side_effect=PermissionError("readonly")):
            self.assertFalse(pricing_update.schedule_refresh(self.snapshot()))

    def test_unknown_codex_price_is_marked_with_its_actual_reference(self):
        book = fixed_book()
        row = token_model_rows({"gpt-9.1-terra": {"in": 1000}}, book, price_model=book.codex_price_model)[0]
        self.assertEqual(row["pref"], "GPT-6.1 Terra")

    def test_both_sources_failing_preserves_prices_and_records_retry(self):
        def offline():
            raise OSError("offline")

        def changed():
            raise ValueError("changed")
        code = pricing_update.update_prices(out=io.StringIO(), err=io.StringIO(),
                                            sources={"catalog": offline, "openai": changed})
        self.assertEqual(code, 1)
        state = read_json(self.state)
        self.assertEqual(state["errors"], ["catalog", "openai"])
        self.assertFalse(pricing_update.refresh_due(state, now=time.time() + 600))

    def test_source_download_is_bounded_and_uses_only_a_fixed_public_url(self):
        response = mock.MagicMock()
        response.__enter__.return_value = response
        response.geturl.return_value = pricing_update.OPENAI_URL
        response.read.return_value = PAGE.encode()
        opener = mock.Mock()
        opener.open.return_value = response
        with mock.patch("urllib.request.build_opener", return_value=opener):
            self.assertIn(TERRA, pricing_update.parse_openai_page(pricing_update._fetch(
                pricing_update.OPENAI_URL, pricing_update.OPENAI_MAX_BYTES, 5).decode()))
            request = opener.open.call_args.args[0]
            self.assertEqual(request.full_url, pricing_update.OPENAI_URL)
            self.assertIsNone(request.data)
            self.assertNotIn("Authorization", request.headers)
            response.read.assert_called_once_with(2 * 1024 * 1024 + 1)
            response.read.return_value = b"x" * (2 * 1024 * 1024 + 1)
            with self.assertRaises(ValueError):
                pricing_update._fetch(pricing_update.OPENAI_URL, pricing_update.OPENAI_MAX_BYTES, 5)

    def test_invalid_official_cache_cannot_supply_nonfinite_prices(self):
        self.write_official({TERRA: {"source": SOURCE, "in": float("nan"), "out": 5, "cache_read": .05}})
        self.assertEqual(PriceBook().official, {})

    def test_config_can_disable_background_checks(self):
        write_json(os.path.join(self.root, "config.json"), {"auto_pricing_enabled": False})
        with mock.patch.object(pricing_update.subprocess, "Popen") as spawn:
            self.assertFalse(pricing_update.schedule_refresh(self.snapshot()))
            spawn.assert_not_called()

    def test_large_unknown_sets_do_not_refetch_every_five_minutes(self):
        unknown = [f"model-{i:04d}" for i in range(300)]
        state = self.fresh_state()
        state["checked_models"] = unknown[-256:]
        state["unknown_signature"] = hashlib.sha256("\n".join(sorted(unknown)).encode()).hexdigest()
        self.assertFalse(pricing_update.refresh_due(state, unknown))
        self.assertTrue(pricing_update.refresh_due(state, unknown + ["brand-new-model"]))

    def test_broken_optional_metadata_does_not_break_usage_json(self):
        with open(self.official, "w") as handle:
            handle.write("[]")
        self.assertIsNone(shell.pricing_metadata()["official_verified_at"])

    def test_auto_update_writes_user_cache_even_when_development_catalog_is_selected(self):
        development = os.path.join(self.work, "development")
        os.makedirs(development)
        write_json(os.path.join(development, "pricing.json"), {"models": {}})
        seen = []

        def catalog():
            seen.append(pricing_update.writable_file("pricing.json"))
        with mock.patch("collector.core.paths.bundle_dir", return_value=development):
            pricing_update.update_prices(auto=True, out=io.StringIO(), err=io.StringIO(),
                                         sources={"catalog": catalog, "openai": lambda: None})
        self.assertEqual(seen, [os.path.join(self.root, "pricing.json")])
        self.assertTrue(os.path.exists(os.path.join(self.root, "pricing.json")), "开发目录的价目表被复制进用户目录再改")


if __name__ == "__main__":
    unittest.main()
