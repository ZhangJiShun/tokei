"""自动核对公开价格：必须离线安全、不阻塞采集。"""

import hashlib, io, json, os, subprocess, time, unittest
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
    def setUp(self) -> None:
        super().setUp()
        self.root = os.path.join(self.work, "tokei-home")
        os.makedirs(self.root)
        patcher = mock.patch.dict(os.environ, {"TOKEI_HOME": self.root, "TOKEI_AUTO_PRICING": "1"})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.state = os.path.join(self.root, "pricing_update_state.json")
        self.official = os.path.join(self.root, "pricing_official.json")
    def fresh_state(self) -> dict:
        now = time.time()
        state = dict.fromkeys(("catalog_checked_at", "openai_checked_at"), now)
        state.update(last_attempt=now - 600, checked_models=[], errors=[])
        return state

    @classmethod
    def snapshot(cls, model="gpt-9.1-terra"):
        entry = {"model_id": model, "name": model}
        return {"codex": {"ranges": {"today": {"models": [entry]}}}}

    def write_official(self, models):
        write_json(self.official, {"models": models})

    def test_page_parse_keeps_standard_tier_and_new_models(self):
        prices = pricing_update.parse_openai_page(PAGE)
        self.assertEqual(4, len(prices))
        p = prices[TERRA]
        self.assertEqual((1, 5, .05, 1.25), (p["in"], p["out"], p["cache_read"], p["cache_write"]))
        self.assertEqual({"threshold": 272000, "in": 2, "out": 7.5, "cache_read": .1}, p["long_context"])
        self.assertEqual(4.5, prices["openai/gpt-5.4-mini"]["out"])
    def test_damaged_page_never_yields_zero_prices(self):
        damaged_pages = [
            "",
            "<html>unavailable</html>",
            PAGE.replace("Standard pricing data", "renamed"),
            PAGE.replace("Prices per 1M tokens.", "Prices per 1K tokens."),
            PAGE.replace("Short context: ≤272K input tokens.", ""),
        ]
        for damaged in damaged_pages:
            with self.subTest(page=damaged[:50]), self.assertRaises(ValueError):
                pricing_update.parse_openai_page(damaged)
        one_bad_cell = PAGE.replace("$0.05 | $1.25", "TBD | $1.25", 1)
        self.assertNotIn(TERRA, pricing_update.parse_openai_page(one_bad_cell))
    def test_verified_prices_override_copied_defaults_not_manual_edits(self):
        model = "openai/" + "gpt-6.1-terra"
        official = {model: {"in": 2.0, "out": 7.0, "cache_read": .1, "cache_write": 2.5, "source": SOURCE}}
        installed = {"models": {model: dict(price_data.BUILTIN_PRICE_FIXES[model])}}
        self.assertEqual(PriceBook(catalog={}, overrides=installed, official={"models": official}).overrides[model]["out"], 7)
        installed["models"][model].update({"in": 9.0})
        self.assertEqual(PriceBook(catalog={}, overrides=installed, official={"models": official}).overrides[model]["in"], 9)
    def test_official_long_context_tier_is_applied(self):
        price = {"in": 1, "out": 5, "cache_read": .05, "cache_write": 1.25, "source": SOURCE,
                 "long_context": dict(threshold=400000, **{"in": 4}, out=11, cache_read=.2)}
        book = PriceBook(catalog={}, overrides={}, official={"models": {TERRA: price}})
        self.assertAlmostEqual(book.codex_cost(TERRA, 300000, 0, 10000), .35)
        self.assertAlmostEqual(book.codex_cost(TERRA, 500000, 400000, 10000), .59)
    def test_refresh_stamps_source_and_keeps_older_models(self):
        old = {"in": 1, "out": 2, "cache_read": .1, "source": SOURCE, "verified_at": 1}
        self.write_official({"openai/gpt-4-old": old})
        pricing_update.update_openai(fetch=lambda: PAGE.encode())
        data = read_json(self.official)
        self.assertEqual(old, data["models"]["openai/gpt-4-old"])
        price = data["models"][TERRA]
        self.assertEqual(price["source"], SOURCE)
        self.assertLess(time.time() - price["verified_at"], 10)
    def test_parse_failure_leaves_previous_file_untouched(self):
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
    def test_one_source_succeeds_when_the_other_is_offline(self):
        def offline():
            raise OSError("offline")
        out, err = io.StringIO(), io.StringIO()
        code = pricing_update.update_prices(out=out, err=err, sources={"catalog": offline, "openai": lambda: None})
        self.assertEqual(code, 0)
        state = read_json(self.state)
        self.assertEqual(["catalog"], state["errors"])
        self.assertTrue(state.get("openai_checked_at"))
        self.assertFalse(pricing_update.refresh_due(state, now=time.time() + 600))
        self.assertTrue(pricing_update.refresh_due(state, now=time.time() + 3601))
    def test_fresh_prices_reused_unless_unknown_model_appears(self):
        state = self.fresh_state()
        self.assertFalse(pricing_update.refresh_due(state))
        self.assertTrue(pricing_update.refresh_due(state, ["new-model-hash"]))
        state["checked_models"] = ["new-model-hash"]
        self.assertFalse(pricing_update.refresh_due(state, ["new-model-hash"]))
        self.assertTrue(pricing_update.refresh_due(state, now=time.time() + 86401))
    def test_future_timestamps_do_not_block_refresh(self):
        tomorrow = time.time() + 86400
        state = dict(self.fresh_state())
        for key in ("last_attempt", "catalog_checked_at", "openai_checked_at"):
            state[key] = tomorrow
        self.assertTrue(pricing_update.refresh_due(state))
    def test_worker_spawns_detached_and_merges_requests(self):
        with mock.patch.object(pricing_update.subprocess, "Popen", return_value=mock.Mock(pid=123)) as spawn:
            self.assertTrue(pricing_update.schedule_refresh(self.snapshot()))
            self.assertFalse(pricing_update.schedule_refresh(self.snapshot()))
        self.assertEqual(1, spawn.call_count)
        command = spawn.call_args.args[0]
        kwargs = spawn.call_args.kwargs
        self.assertEqual("--auto-update-prices", command[-1])
        self.assertNotIn("gpt-9.1-terra", " ".join(map(str, command)))
        self.assertEqual(kwargs["stdout"], subprocess.DEVNULL)
        self.assertTrue(kwargs["start_new_session"])
        with open(self.state) as handle:
            text = handle.read()
        self.assertNotIn("gpt-9.1-terra", text)
        self.assertEqual(len(json.loads(text)["pending_models"][0]), 64)
    def test_windows_spawn_has_no_console_window_or_shell(self):
        with mock.patch.object(pricing_update.os, "name", "nt"), \
             mock.patch.object(subprocess, "CREATE_NO_WINDOW", 0x08000000, create=True), \
             mock.patch.object(pricing_update.subprocess, "Popen", return_value=mock.Mock(pid=123)) as spawn:
            pricing_update._launch()
        self.assertEqual(0x08000000, spawn.call_args.kwargs["creationflags"])
        self.assertNotIn("start_new_session", spawn.call_args.kwargs)
        self.assertFalse(spawn.call_args.kwargs.get("shell"))
    def test_opt_out_and_local_preview_skip_network(self):
        env_off = {"TOKEI_AUTO_PRICING": "0"}
        with mock.patch.dict(os.environ, env_off), \
             mock.patch.object(pricing_update.subprocess, "Popen") as spawn:
            self.assertFalse(pricing_update.schedule_refresh(self.snapshot()))
        self.assertEqual(0, spawn.call_count)
        with mock.patch.object(pricing_update, "schedule_refresh") as schedule:
            shell.dispatch(["--json", "--local-only", "--no-sync-snapshot"], {"claude": SCANNERS["claude"]},
                           out=io.StringIO())
        self.assertEqual(0, schedule.call_count)
    def test_unwritable_state_keeps_collection_working(self):
        with mock.patch.object(pricing_update, "lock", side_effect=PermissionError("readonly")):
            self.assertFalse(pricing_update.schedule_refresh(self.snapshot()))
    def test_unpriced_codex_model_shows_its_reference_name(self):
        book = fixed_book()
        row = token_model_rows({"gpt-9.1-terra": {"in": 1000}}, book, price_model=book.codex_price_model)[0]
        self.assertEqual("GPT-6.1 Terra", row["pref"])
    def test_double_failure_keeps_prices_and_schedules_retry(self):
        def offline():
            raise OSError("offline")

        def changed():
            raise ValueError("changed")
        code = pricing_update.update_prices(out=io.StringIO(), err=io.StringIO(),
                                            sources={"catalog": offline, "openai": changed})
        self.assertEqual(code, 1)
        state = read_json(self.state)
        self.assertEqual(["catalog", "openai"], state["errors"])
        self.assertFalse(pricing_update.refresh_due(state, now=time.time() + 600))
    def test_download_is_size_capped_and_pinned_to_public_url(self):
        response = mock.MagicMock(**{"geturl.return_value": pricing_update.OPENAI_URL,
                                     "read.return_value": PAGE.encode()})
        response.__enter__ = lambda _self: response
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
    def test_nan_prices_in_cache_are_rejected(self):
        self.write_official({TERRA: {"source": SOURCE, "in": float("nan"), "out": 5, "cache_read": .05}})
        self.assertEqual(PriceBook().official, {})
    def test_config_flag_turns_background_checks_off(self):
        write_json(os.path.join(self.root, "config.json"), {"auto_pricing_enabled": False})
        with mock.patch.object(pricing_update.subprocess, "Popen") as spawn:
            self.assertFalse(pricing_update.schedule_refresh(self.snapshot()))
        self.assertEqual(0, spawn.call_count)
    def test_many_unknown_models_do_not_retrigger_constantly(self):
        unknown = ["model-%04d" % n for n in range(300)]
        digest = hashlib.sha256("\n".join(sorted(unknown)).encode()).hexdigest()
        state = {**self.fresh_state(), "checked_models": unknown[-256:], "unknown_signature": digest}
        self.assertFalse(pricing_update.refresh_due(state, unknown))
        self.assertTrue(pricing_update.refresh_due(state, unknown + ["brand-new-model"]))
    def test_corrupt_metadata_file_is_tolerated_by_usage_json(self):
        with open(self.official, "w") as handle:
            handle.write("[]")
        self.assertIsNone(shell.pricing_metadata()["official_verified_at"])
    def test_update_targets_user_cache_even_with_dev_catalog(self):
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
