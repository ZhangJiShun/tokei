"""输出外壳、同步快照、价格维护、Grok Bot 导入：结果等于录好的样本（规格 docs/collector-spec/shell-sync-pricing.md）。

样本在 fixtures/shell_sync_pricing/，当初由旧脚本对同样的输入录制（说明见该目录的 README.md）；
碰磁盘的地方（价目表、覆盖文件、扫描缓存）一律指到临时目录，时钟固定在 2026-12-15 中午。
"""

import contextlib
import copy
import io
import json
import os
import shutil
import sys
import tempfile
import threading
import time
from datetime import date, datetime
from unittest import mock

from collector import grok_bot_import, pricing_update, shell, sync
from collector.core.timeutil import Ranges
from collector.quotas.context import Context
from collector.tools import SCANNERS
from quota_replay import differences
from rewrite_support import FIXTURES, CollectorTestCase

SHELL = os.path.join(FIXTURES, "shell")
SAMPLES = os.path.join(FIXTURES, "shell_sync_pricing")
REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
OPENAI_PAGE = os.path.join(REPO, "tests", "fixtures", "openai_standard_pricing.md")

FROZEN = datetime(2026, 12, 15, 12, 0)   # 录样本时旧脚本也是这个时刻


def sample(name):
    """录好的样本（fixtures/shell_sync_pricing/<名字>.json）。"""
    with open(os.path.join(SAMPLES, name + ".json"), encoding="utf-8") as handle:
        return json.load(handle)


def frozen_clock():
    """让价格表和统计范围认为现在是 2026-12-15 12:00（本地时区）。"""
    class Frozen(datetime):
        @classmethod
        def now(cls, tz=None):
            return cls.fromtimestamp(FROZEN.timestamp(), tz)

    stack = contextlib.ExitStack()
    for target in ("collector.core.timeutil.datetime", "collector.core.pricing.datetime"):
        stack.enter_context(mock.patch(target, Frozen))
    return stack


def fixture(name):
    with open(os.path.join(SHELL, name), encoding="utf-8") as handle:
        return handle.read()


def fixture_json(name):
    return json.loads(fixture(name))


class Isolated(CollectorTestCase):
    """HOME 和 TOKEI_HOME 都在临时目录；价目表和覆盖文件先复制一份进去，免得写到仓库里的那份。"""

    def setUp(self):
        super().setUp()
        self.tokei_home = os.path.join(self.work, "tokei-home")
        os.makedirs(self.tokei_home)
        patcher = mock.patch.dict(os.environ, {"TOKEI_HOME": self.tokei_home, "TOKEI_AUTO_PRICING": "0"})
        patcher.start()
        self.addCleanup(patcher.stop)

    def seed_prices(self, directory=None):
        """放一份固定的小价目表和覆盖表（样本就是用它们录的），不受仓库里实际价格影响。"""
        directory = directory or self.tokei_home
        os.makedirs(directory, exist_ok=True)
        shutil.copy(os.path.join(SAMPLES, "pinned_pricing.json"), os.path.join(directory, "pricing.json"))
        shutil.copy(os.path.join(SAMPLES, "pinned_overrides.json"), os.path.join(directory, "pricing_overrides.json"))

    def write_config(self, **values):
        with open(os.path.join(self.tokei_home, "config.json"), "w", encoding="utf-8") as handle:
            json.dump(values, handle)


# ---------------------------------------------------------------- 外壳

class JsonShellTests(Isolated):
    def test_local_only_equals_the_recorded_output_field_by_field(self):
        self.install_claude_fixture()
        os.environ.pop("TOKEI_HOME")   # 样本按 HOME/.tokei 录的
        self.seed_prices(os.path.join(self.home, ".tokei"))
        with frozen_clock():
            new = shell.build(SCANNERS, local_only=True, cache_dir=self.cache)
        new.pop("_meta")   # 有意差别：新采集器多一个 _meta
        expected = sample("json_local_only")
        self.assertEqual(differences(expected, new), [])
        self.assertEqual(expected["claude"]["q5"], None)   # 空形状：键在，值是 null
        self.assertEqual((new["antigravity"], new["devin"]["quota"]), ({}, {}))

    def test_errors_use_the_legacy_keys_and_failed_tools_keep_their_shape(self):
        def boom(book, ranges, cache_dir=None):
            raise RuntimeError("日志坏了")

        scanners = dict(SCANNERS, claude=boom, qoder=boom)
        new = shell.build(scanners, local_only=True, cache_dir=self.cache)
        self.assertNotIn("errors", new)
        self.assertEqual(new["_errors"], {"claude": "RuntimeError: 日志坏了", "qoder_ide": "RuntimeError: 日志坏了"})
        for name in shell.REQUIRED_TOOLS:
            self.assertIn(name, new)
        self.assertEqual(set(new["claude"]["ranges"]), {"today", "yesterday", "week", "last_week", "month", "year", "all"})
        self.assertEqual(new["claude"]["ranges"]["all"]["in"], 0)
        self.assertIn("qoder", new)

    def test_no_errors_means_no_errors_key(self):
        new = shell.build({"claude": SCANNERS["claude"]}, local_only=True, cache_dir=self.cache)
        self.assertNotIn("_errors", new)
        self.assertNotIn("errors", new)
        self.assertEqual(set(new["_pricing"]), {"updated_at", "count", "official_source", "official_verified_at",
                                                "official_count"})

    def test_pricing_metadata_reads_both_files(self):
        with open(os.path.join(self.tokei_home, "pricing.json"), "w") as handle:
            json.dump({"_meta": {"updated_at": "2026-12-01", "count": 7}, "models": {}}, handle)
        with open(os.path.join(self.tokei_home, "pricing_official.json"), "w") as handle:
            json.dump({"_meta": {"source": "s", "verified_at": 5, "count": 3}}, handle)
        self.assertEqual(shell.pricing_metadata(), {"updated_at": "2026-12-01", "count": 7, "official_source": "s",
                                                    "official_verified_at": 5, "official_count": 3})

    def test_provider_keys_from_stdin_follow_the_legacy_conditions(self):
        body = json.dumps({"SUB2API_API_KEY": "k1", "Z_AI_API_KEY": 5, "TOKEI_MINIMAX_API_KEY": "k3", "OTHER": "x"})
        tauri = {"TOKEI_HOST": "tauri", "TOKEI_PROVIDER_KEYS_STDIN": "1"}

        def read(data, env, platform="linux"):
            return shell.read_provider_keys(io.BytesIO(data.encode() if isinstance(data, str) else data),
                                            env, platform)

        env = dict(tauri)
        self.assertEqual(read(body, env), {"SUB2API_API_KEY": "k1", "TOKEI_MINIMAX_API_KEY": "k3"})
        self.assertNotIn("TOKEI_PROVIDER_KEYS_STDIN", env)   # 读完就去掉开关
        self.assertEqual(read(body, dict(tauri), "darwin"), {})
        self.assertEqual(read(body, {"TOKEI_PROVIDER_KEYS_STDIN": "1"}), {})
        self.assertEqual(read(body, {"TOKEI_HOST": "tauri"}), {})
        self.assertEqual(read("x" * 70000, dict(tauri)), {})
        self.assertEqual(read("not json", dict(tauri)), {})
        self.assertEqual(read("[1]", dict(tauri)), {})

    def test_provider_keys_equal_the_recorded_ones(self):
        body = json.dumps({"SUB2API_API_KEY": "k1", "Z_AI_API_KEY": 5, "TOKEI_MINIMAX_API_KEY": "k3"}).encode()
        rows = sample("provider_keys_stdin")
        self.assertEqual(len(rows), 3)
        for row in rows:
            env = {"TOKEI_HOST": row["host"], "TOKEI_PROVIDER_KEYS_STDIN": row["flag"]}
            self.assertEqual(shell.read_provider_keys(io.BytesIO(body), dict(env), row["platform"]), row["keys"], row)

    def test_unknown_commands_fall_through(self):
        self.assertIsNone(shell.dispatch(["--tools", "claude"]))
        self.assertIsNone(shell.dispatch([]))

    def test_json_command_prints_one_line_and_skips_snapshot_when_asked(self):
        out = io.StringIO()
        with mock.patch.object(sync, "write_configured") as writer:
            self.assertEqual(shell.dispatch(["--json", "--no-sync-snapshot", "--local-only"],
                                            {"claude": SCANNERS["claude"]}, out=out), 0)
        writer.assert_not_called()
        self.assertEqual(out.getvalue().count("\n"), 1)
        self.assertIn("claude", json.loads(out.getvalue()))

    def test_json_command_writes_snapshot_then_schedules_pricing(self):
        sync_dir = os.path.join(self.work, "sync")
        os.makedirs(sync_dir)
        self.write_config(sync_dir=sync_dir, device_id="测试 Mac")
        out = io.StringIO()
        with mock.patch.object(pricing_update, "schedule_refresh") as schedule:
            shell.dispatch(["--json"], {"claude": SCANNERS["claude"]}, out=out)
        schedule.assert_called_once()
        snapshot = json.load(open(os.path.join(sync_dir, "测试 Mac.json"), encoding="utf-8"))
        self.assertEqual(snapshot["_device"], "测试 Mac")
        self.assertIn("claude", snapshot)
        # 输出里的东西没被去掉（去账号信息只作用在快照的拷贝上）
        self.assertIn("claude", json.loads(out.getvalue()))

    def test_local_only_does_not_schedule_pricing(self):
        with mock.patch.object(pricing_update, "schedule_refresh") as schedule:
            shell.dispatch(["--json", "--local-only", "--no-sync-snapshot"], {"claude": SCANNERS["claude"]},
                           out=io.StringIO())
        schedule.assert_not_called()

    def test_unreadable_ledger_means_no_snapshot_but_output_still_there(self):
        sync_dir = os.path.join(self.work, "sync")
        os.makedirs(sync_dir)
        self.write_config(sync_dir=sync_dir, device_id="mac")
        with open(os.path.join(self.tokei_home, "ledger.json"), "w") as handle:
            handle.write("{broken")
        out = io.StringIO()
        shell.dispatch(["--json", "--local-only"], {"claude": SCANNERS["claude"]}, out=out)
        self.assertEqual(os.listdir(sync_dir), [])
        self.assertIn("claude", json.loads(out.getvalue()))


# ---------------------------------------------------------------- 同步快照

class SyncTests(Isolated):
    def test_safe_payload_equals_the_recorded_sample(self):
        usage = fixture_json("sync_usage_with_accounts.json")
        before = copy.deepcopy(usage)
        self.assertEqual(differences(sample("safe_payload"), sync.safe_payload(usage)), [])
        self.assertEqual(usage, before)   # 不改传入的数据

    def test_safe_payload_really_strips_the_account_information(self):
        text = json.dumps(sync.safe_payload(fixture_json("sync_usage_with_accounts.json")), ensure_ascii=False)
        for private in ("fixture@example.invalid", "org-uuid-1", "claude@", "127.0.0.1:9999", "weird@x"):
            self.assertNotIn(private, text)
        kept = sync.safe_payload(fixture_json("sync_usage_with_accounts.json"))
        self.assertEqual(kept["_errors"], {"claude": "unreadable log"})
        self.assertEqual(kept["_quota_anchors"], {"codex": [{"reset": 1700000000, "max_used": 40.0}]})
        self.assertEqual(kept["grok_bot"]["quota"], {"pct": 3})   # Grok Bot 额度按旧规则保留

    def test_only_claude_anchors_means_no_anchor_key(self):
        self.assertNotIn("_quota_anchors", sync.safe_payload({"_quota_anchors": {"claude@o": [1]}}))

    def test_file_names_equal_the_recorded_results(self):
        rows = sample("snapshot_filenames")
        self.assertEqual(len(rows), 15)
        for row in rows:
            self.assertEqual(sync.snapshot_filename(row["name"]), row["result"], repr(row["name"]))

    def test_writing_is_atomic_private_and_does_not_follow_links(self):
        root = os.path.join(self.work, "repo")
        os.makedirs(root)
        outside = os.path.join(self.work, "outside.json")
        with open(outside, "w") as handle:
            handle.write("untouched")
        os.symlink(outside, os.path.join(root, "mac.json"))
        self.assertTrue(sync.write_file(root, "mac", {"n": 1}))
        self.assertEqual(open(outside).read(), "untouched")
        path = os.path.join(root, "mac.json")
        self.assertFalse(os.path.islink(path))
        self.assertEqual(json.load(open(path)), {"n": 1})
        self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
        self.assertEqual(sorted(os.listdir(root)), ["mac.json"])

    def test_existing_name_is_reused_case_insensitively_and_bad_names_refused(self):
        root = os.path.join(self.work, "repo")
        os.makedirs(root)
        open(os.path.join(root, "Mac-A.json"), "w").write("{}")
        self.assertTrue(sync.write_file(root, "mac-a", {"n": 3}))
        self.assertEqual(os.listdir(root), ["Mac-A.json"])
        for bad in ("../o", "a/b", ".", "", "x" * 129):
            self.assertFalse(sync.write_file(root, bad, {"n": 1}), bad)
        self.assertFalse(sync.write_file(os.path.join(root, "missing"), "mac", {}))

    def test_range_bounds_equal_the_recorded_ones(self):
        self.assertEqual(sync.range_bounds(), sync.range_bounds(Ranges()))   # 不给范围就按现在
        rows = sample("range_bounds")
        self.assertEqual(len(rows), 4)
        for row in rows:
            day = datetime.fromisoformat(row["day"])
            self.assertEqual(sync.range_bounds(Ranges(day)), row["bounds"], row["day"])

    def write_snapshot_config(self, device="dev"):
        sync_dir = os.path.join(self.work, "sync")
        os.makedirs(sync_dir, exist_ok=True)
        self.write_config(sync_dir=sync_dir, device_id=device)
        return sync_dir

    def test_configured_snapshot_has_the_legacy_extra_keys(self):
        sync_dir = self.write_snapshot_config()

        class Sources(sync.Sources):
            def dashboard(self):
                return {"daily": [{"date": "2026-12-15"}], "wrapped": {"all": {}}}

        usage = fixture_json("sync_usage_with_accounts.json")
        self.assertTrue(sync.write_configured(usage, Sources(), now=1234.9))
        snapshot = json.load(open(os.path.join(sync_dir, "dev.json"), encoding="utf-8"))
        self.assertEqual((snapshot["_device"], snapshot["_ts"]), ("dev", 1234))
        self.assertEqual(snapshot["_range_bounds"], sync.range_bounds())
        self.assertEqual(snapshot["_dashboard"]["daily"], [{"date": "2026-12-15"}])
        self.assertNotIn("quota_identity", snapshot)

    def test_snapshot_without_dashboard_data_just_omits_it(self):
        sync_dir = self.write_snapshot_config()

        class Sources(sync.Sources):
            def dashboard(self):
                return None

        self.assertTrue(sync.write_configured({"claude": {}}, Sources()))
        self.assertNotIn("_dashboard", json.load(open(os.path.join(sync_dir, "dev.json"))))

    def test_failing_dashboard_data_still_writes_the_snapshot(self):
        """统计页数据是附带的：算的时候出错，用量主体照样写出去。"""
        sync_dir = self.write_snapshot_config()

        class Sources(sync.Sources):
            def dashboard(self):
                raise ValueError("坏数据")

        self.assertTrue(sync.write_configured({"claude": {}}, Sources()))
        snapshot = json.load(open(os.path.join(sync_dir, "dev.json")))
        self.assertIn("claude", snapshot)
        self.assertNotIn("_dashboard", snapshot)

    def test_default_dashboard_source_is_the_collector_dashboard(self):
        from collector import dashboard
        with mock.patch.object(dashboard, "sync_dashboard", return_value={"daily": [], "wrapped": {}}) as made:
            self.assertEqual(sync.Sources().dashboard(), {"daily": [], "wrapped": {}})
        made.assert_called_once_with()

    def test_missing_or_bad_config_writes_nothing(self):
        self.assertFalse(sync.write_configured({}))
        self.write_config(sync_dir=os.path.join(self.work, "nope"), device_id="dev")
        self.assertFalse(sync.write_configured({}))
        self.write_snapshot_config("../evil")
        self.assertFalse(sync.write_configured({}))

    def test_unserializable_snapshot_leaves_no_temp_file(self):
        root = os.path.join(self.work, "repo")
        os.makedirs(root)
        self.assertFalse(sync.write_file(root, "mac", {"x": {1, 2}}))
        self.assertEqual(os.listdir(root), [])

    def test_non_text_sync_dir_counts_as_not_configured(self):
        self.write_config(sync_dir=None, device_id="dev")
        self.assertFalse(sync.write_configured({}))

    def test_default_sync_dir_is_inside_the_state_directory(self):
        default = os.path.join(self.tokei_home, "sync")
        os.makedirs(default)
        self.write_config(device_id="dev", sync_dir="")
        self.assertTrue(sync.write_configured({}))
        self.assertTrue(os.path.isfile(os.path.join(default, "dev.json")))

    def test_write_sync_adds_ledger_and_anchors_and_reports_the_exit_code(self):
        sync_dir = self.write_snapshot_config()
        ledger = {"tools": {"copilot": {"2026-12-15": {"out": 13, "cost": 1.25}}}}

        class Sources(sync.Sources):
            def ledger(self):
                return ledger

            def anchors(self):
                return {"codex": [{"reset": 1}], "claude@o": [{"reset": 2}]}

        self.assertEqual(sync.write_sync({"claude": {}}, Sources()), 0)
        snapshot = json.load(open(os.path.join(sync_dir, "dev.json")))
        self.assertEqual(snapshot["_ledger"], ledger)
        self.assertEqual(snapshot["_quota_anchors"], {"codex": [{"reset": 1}]})   # 账号级锚点不进快照

    def test_write_sync_without_ledger_tools_or_with_unreadable_ledger(self):
        sync_dir = self.write_snapshot_config()
        self.assertEqual(sync.write_sync({"claude": {}}), 0)   # 没有账本文件：照写，不带 _ledger
        self.assertNotIn("_ledger", json.load(open(os.path.join(sync_dir, "dev.json"))))
        os.remove(os.path.join(sync_dir, "dev.json"))
        open(os.path.join(self.tokei_home, "ledger.json"), "w").write("{bad")
        self.assertEqual(sync.write_sync({"claude": {}}), 1)
        self.assertEqual(os.listdir(sync_dir), [])

    def test_write_sync_fails_without_config(self):
        self.assertEqual(sync.write_sync({}), 1)

    def test_default_anchor_source(self):
        self.assertIsNone(sync.Sources().anchors())
        with open(os.path.join(self.tokei_home, "quota_cycles.json"), "w") as handle:
            json.dump({"anchors": {"codex": [1]}}, handle)
        self.assertEqual(sync.Sources().anchors(), {"codex": [1]})
        open(os.path.join(self.tokei_home, "quota_cycles.json"), "w").write("{bad")
        self.assertIsNone(sync.Sources().anchors())


# ---------------------------------------------------------------- 价格维护

class FakeResponse:
    def __init__(self, data):
        self.data = data

    def read(self, limit=None):
        return self.data[:limit] if limit else self.data

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


class PricingTests(Isolated):
    def setUp(self):
        super().setUp()
        self.out, self.err = io.StringIO(), io.StringIO()

    def test_openai_page_parses_to_the_recorded_prices(self):
        page = open(OPENAI_PAGE, encoding="utf-8").read()
        self.assertEqual(differences(sample("openai_page_prices"), pricing_update.parse_openai_page(page)), [])
        self.assertEqual(len(pricing_update.parse_openai_page(page)), 4)

    def test_changed_or_truncated_openai_page_is_refused(self):
        page = open(OPENAI_PAGE, encoding="utf-8").read()
        for broken in (page.replace("### Standard pricing data", "### Other"), page.replace("Prices per 1M tokens", "Prices"),
                       page.replace("$1.00", "n/a").replace("$2.00", "n/a").replace("$10.00", "n/a"),
                       page.replace("Short context: ≤272K input tokens", "")):
            with self.assertRaises(ValueError):   # 旧脚本对这四种坏页面同样抛 ValueError（录样本时核对过）
                pricing_update.parse_openai_page(broken)

    def test_catalog_update_writes_the_recorded_file_and_line(self):
        raw = fixture("openrouter_models.json").encode()
        target = os.path.join(self.tokei_home, "pricing.json")
        shutil.copy(os.path.join(SHELL, "pricing_previous.json"), target)
        line = pricing_update.update_catalog(fetch=lambda: raw)
        data = json.load(open(target, encoding="utf-8"))
        data["_meta"].pop("updated_at")
        recorded = sample("catalog_update")
        self.assertEqual(differences(recorded, {"file": data, "line": line.replace(target, "<file>")}), [])
        models = data["models"]
        self.assertEqual(set(models), {"anthropic/claude-sonnet-5.5", "vendor/fixture-max", "vendor/retired-one"})
        self.assertTrue(models["vendor/retired-one"]["retired"])
        self.assertEqual(models["anthropic/claude-sonnet-5.5"]["in"], 2.0)
        self.assertEqual(recorded["line"], "已更新 2 个在线模型，保留 1 个历史模型 → <file>")

    def test_empty_or_bad_catalog_keeps_the_old_file(self):
        target = os.path.join(self.tokei_home, "pricing.json")
        shutil.copy(os.path.join(SHELL, "pricing_previous.json"), target)
        before = open(target).read()
        for raw in (b'{"data": []}', b'{"data": [{"id": "a", "pricing": {"prompt": "0", "completion": "0"}}]}',
                    b"not json", b'{"nodata": 1}'):
            with self.assertRaises((ValueError, KeyError)):
                pricing_update.update_catalog(fetch=lambda raw=raw: raw)
        self.assertEqual(open(target).read(), before)

    def test_openai_update_writes_the_recorded_official_file(self):
        page = open(OPENAI_PAGE, "rb").read()
        line = pricing_update.update_openai(fetch=lambda: page, now=1_800_000_000)
        recorded = sample("openai_official_update")
        self.assertEqual(differences(recorded, {"file": json.load(open(pricing_update.official_path())), "line": line}), [])
        self.assertEqual(line, "已核对 4 个 OpenAI 官方模型价格")

    def test_update_prices_records_state_and_exit_codes(self):
        calls = []
        sources = {"catalog": lambda: calls.append("c") or "目录行", "openai": lambda: calls.append("o") or "官方行"}
        self.assertEqual(pricing_update.update_prices(out=self.out, err=self.err, sources=sources, now=1_000_000), 0)
        self.assertEqual(self.out.getvalue(), "目录行\n官方行\n")
        state = json.load(open(pricing_update.state_path()))
        self.assertEqual((state["last_attempt"], state["errors"], state["scheduled_at"]), (1_000_000, [], 0))
        self.assertIn("catalog_checked_at", state)
        self.assertIn("openai_checked_at", state)

        def fail():
            raise OSError("没网")

        for sources, code in (({"catalog": fail, "openai": lambda: "ok"}, 0), ({"catalog": fail, "openai": fail}, 1)):
            err = io.StringIO()
            self.assertEqual(pricing_update.update_prices(out=io.StringIO(), err=err, sources=sources), code)
            self.assertIn("catalog 价格核对失败，保留已有价格: OSError", err.getvalue())
            self.assertEqual(json.load(open(pricing_update.state_path()))["errors"],
                             ["catalog"] if code == 0 else ["catalog", "openai"])
        self.assertIn("更新失败:没网", err.getvalue())

    def test_update_prices_while_another_run_holds_the_lock(self):
        fd = pricing_update.lock()
        self.addCleanup(lambda: pricing_update.unlock(fd))
        self.assertEqual(pricing_update.update_prices(out=self.out, sources={"catalog": lambda: 1 / 0}), 0)
        self.assertEqual(self.out.getvalue(), "价格核对已在后台进行\n")

    def test_auto_update_skips_when_not_due_and_keeps_pending(self):
        now = time.time()
        state = {"last_attempt": now - 600, "catalog_checked_at": now, "openai_checked_at": now, "checked_models": [],
                 "errors": [], "pending_models": []}
        pricing_update.write_json(pricing_update.state_path(), state)
        self.seed_prices()
        open(pricing_update.official_path(), "w").write(json.dumps(
            {"models": {"openai/gpt-9": {"in": 1, "out": 2, "cache_read": 0, "source": pricing_update.OPENAI_URL}}}))
        called = []
        self.assertEqual(pricing_update.update_prices(auto=True, sources={"catalog": lambda: called.append(1)}), 0)
        self.assertEqual(called, [])
        self.assertEqual(json.load(open(pricing_update.state_path()))["scheduled_at"], 0)

    def test_refresh_due_equals_the_recorded_answers(self):
        rows = sample("refresh_due")
        self.assertEqual(len(rows), 11)
        for row in rows:
            self.assertEqual(pricing_update.refresh_due(row["state"], tuple(row["unknown"]), row["now"],
                                                        official_known=row["official_known"]),
                             row["expected"], row)

    def test_update_unknown_writes_the_recorded_output_and_overrides(self):
        self.seed_prices()
        recorded = sample("update_unknown")
        out = io.StringIO()
        self.assertEqual(pricing_update.update_unknown(models=recorded["models"], out=out), 0)
        self.assertEqual(differences(recorded["output"], json.loads(out.getvalue())), [])
        self.assertEqual(differences(recorded["overrides"],
                                     json.load(open(os.path.join(self.tokei_home, "pricing_overrides.json")))), [])

    def test_update_unknown_when_everything_matches(self):
        self.seed_prices()
        out = io.StringIO()
        self.assertEqual(pricing_update.update_unknown(models=["claude-sonnet-5.5"], out=out), 0)
        self.assertEqual(json.loads(out.getvalue()), {"status": "ok", "message": "所有模型价格已匹配", "count": 0, "added": []})

    def test_local_model_names_come_from_the_logs(self):
        self.install_claude_fixture()
        names = pricing_update.local_models()
        self.assertTrue(names)
        self.assertNotIn("<synthetic>", names)

    def test_background_refresh_launches_one_child_and_records_the_queue(self):
        self.seed_prices()
        usage = {"claude": {"ranges": {"today": {"models": [{"model_id": "some-new-model-x", "name": "X"}]}}}}
        launched = []
        with mock.patch.dict(os.environ, {"TOKEI_AUTO_PRICING": "1"}):
            self.assertTrue(pricing_update.schedule_refresh(usage, launch=lambda: launched.append(1) or 4242, now=2_000_000))
            state = json.load(open(pricing_update.state_path()))
            self.assertEqual((state["pid"], state["scheduled_at"]), (4242, 2_000_000))
            self.assertEqual(state["pending_models"], sorted(pricing_update.unknown_models(usage)))
            self.assertNotIn("some-new-model-x", json.dumps(state))   # 只落哈希，不落模型名
            # 刚排过队：不重复启动
            self.assertFalse(pricing_update.schedule_refresh(usage, launch=lambda: launched.append(2) or 1, now=2_000_100))
        self.assertEqual(launched, [1])

    def test_background_refresh_off_switches(self):
        self.seed_prices()
        usage = {"claude": {"ranges": {"today": {"models": [{"model_id": "some-new-model-x"}]}}}}
        launch = mock.Mock(return_value=1)
        for env, config in (({"TOKEI_AUTO_PRICING": "0"}, None), ({"TOKEI_AUTO_PRICING": "off"}, None),
                            ({"TOKEI_AUTO_PRICING": "1"}, {"auto_pricing_enabled": False})):
            if config:
                self.write_config(**config)
            with mock.patch.dict(os.environ, env):
                self.assertFalse(pricing_update.schedule_refresh(usage, launch=launch))
        launch.assert_not_called()

    def test_failed_launch_is_recorded_and_never_raises(self):
        self.seed_prices()

        def fail():
            raise OSError("no python")

        with mock.patch.dict(os.environ, {"TOKEI_AUTO_PRICING": "1"}):
            self.assertFalse(pricing_update.schedule_refresh({}, launch=fail, now=3_000_000))
        self.assertEqual(json.load(open(pricing_update.state_path()))["errors"], ["launch"])

    def test_child_command(self):
        with mock.patch.object(sys, "argv", ["/x/tokei-collector.pyz"]):
            self.assertEqual(pricing_update.child_command()[1:], ["/x/tokei-collector.pyz", "--auto-update-prices"])
        with mock.patch.object(sys, "argv", ["-m"]):
            self.assertEqual(pricing_update.child_command()[1:], ["-m", "collector", "--auto-update-prices"])

    def test_redirects_only_stay_on_the_same_https_host(self):
        import urllib.request
        from urllib.error import URLError

        class Redirecting(urllib.request.BaseHandler):
            handler_order = 100

            def __init__(self, target):
                self.target = target

            def https_open(self, req):
                import http.client
                import urllib.response
                headers = http.client.HTTPMessage()
                if req.full_url == self.target:
                    ok = urllib.response.addinfourl(io.BytesIO(b"{}"), headers, req.full_url, 200)
                    ok.msg = "OK"
                    return ok
                headers["Location"] = self.target
                response = urllib.response.addinfourl(io.BytesIO(b""), headers, req.full_url, 302)
                response.msg = "Found"
                return response

        for target, ok in (("https://openrouter.ai/other", True), ("https://evil.example/x", False),
                           ("http://openrouter.ai/x", False)):
            real = urllib.request.build_opener

            def build(*handlers, target=target):
                return real(*handlers, Redirecting(target))

            with mock.patch("urllib.request.build_opener", build):
                if ok:
                    self.assertEqual(pricing_update._fetch("https://openrouter.ai/api", 100, 5), b"{}")
                else:
                    with self.assertRaises((ValueError, URLError)):
                        pricing_update._fetch("https://openrouter.ai/api", 100, 5)

    def test_background_child_does_not_depend_on_the_working_directory(self):
        seen = {}

        def fake_popen(command, **kwargs):
            seen.update(kwargs)
            return mock.Mock(pid=1)

        with mock.patch.object(sys, "argv", ["-m"]), mock.patch("subprocess.Popen", fake_popen):
            pricing_update._launch()
        self.assertEqual(seen["cwd"], REPO)

    def test_nothing_in_the_collector_talks_to_the_upstream_author(self):
        for name in sorted(os.listdir(os.path.join(REPO, "collector"))):
            if name.endswith(".py"):
                text = open(os.path.join(REPO, "collector", name), encoding="utf-8").read()
                for banned in ("lanshuagent", "cclank"):
                    self.assertNotIn(banned, text, name)
        self.assertEqual({pricing_update.CATALOG_URL.split("/")[2], pricing_update.OPENAI_URL.split("/")[2]},
                         {"openrouter.ai", "developers.openai.com"})


# ---------------------------------------------------------------- Grok Bot 导入

class GrokBotImportTests(Isolated):
    def run_new(self, args):
        """跑一次导入，结果写成和样本同样的形状（路径换成占位符）。"""
        archive = os.path.join(self.work, "archive.json")
        if os.path.exists(archive):
            os.remove(archive)
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(grok_bot_import, "export_path", return_value=archive):
            code = grok_bot_import.run(args, out=out, err=err)

        def plain(text):
            return text.replace(SHELL, "<SHELL>").replace(self.work, "<WORK>")

        return {"code": code, "stdout": plain(out.getvalue()), "stderr": plain(err.getvalue()),
                "archive": json.load(open(archive)) if os.path.exists(archive) else None}

    def test_import_equals_the_recorded_result_and_keeps_no_private_values(self):
        csv_path = os.path.join(SHELL, "grok_bot_usage.csv")
        result = self.run_new([csv_path, "2026-12-01"])
        self.assertEqual(differences(sample("grok_bot_import")["normal"], result), [])
        self.assertEqual(result["code"], 0)
        self.assertEqual(json.loads(result["stdout"]), {"from": "2026-12-10", "through": "2026-12-11", "days": 2,
                                                        "tokens": 106, "events": 2})
        day = result["archive"]["2026-12-10"]
        self.assertEqual((day["in"], day["out"], day["cr"], day["cw"], day["tokens"], day["requests"]), (18, 9, 70, 3, 100, 1))
        self.assertEqual(set(result["archive"]["2026-12-11"]["models"]), {"unknown"})
        text = json.dumps(result)
        for private in ("bill-1", "fixture-principal", "fixture@example.invalid"):
            self.assertNotIn(private, text)

    def test_second_import_does_not_double_count_and_keeps_larger_days(self):
        csv_path = os.path.join(SHELL, "grok_bot_usage.csv")
        archive = os.path.join(self.work, "a.json")
        with mock.patch.object(grok_bot_import, "export_path", return_value=archive):
            for _ in range(2):
                self.assertEqual(grok_bot_import.run([csv_path, "2026-12-01"], out=io.StringIO()), 0)
            saved = json.load(open(archive))
            saved["2026-12-10"]["tokens"] = 9999
            json.dump(saved, open(archive, "w"))
            grok_bot_import.run([csv_path, "2026-12-01"], out=io.StringIO())
        self.assertEqual(json.load(open(archive))["2026-12-10"]["tokens"], 9999)

    def test_error_cases_equal_the_recorded_results(self):
        csv_path = os.path.join(SHELL, "grok_bot_usage.csv")
        bad = os.path.join(self.work, "bad.csv")
        open(bad, "w").write("a,b\n1,2\n")
        two = os.path.join(self.work, "two.csv")
        text = open(csv_path, encoding="utf-8").read().replace("fixture-principal", "p2", 1)
        open(two, "w", encoding="utf-8").write(text)
        recorded = sample("grok_bot_import")["errors"]
        cases = {"bad_header": [bad, "2026-12-01"], "future_date": [csv_path, "2027-01-01"],
                 "bad_date": [csv_path, "bad-date"], "two_principals": [two, "2026-12-01"],
                 "missing_file": [os.path.join(self.work, "missing.csv"), "2026-12-01"], "no_date": [csv_path]}
        self.assertEqual(set(cases), set(recorded))
        for name, args in cases.items():
            result = self.run_new(args)
            self.assertEqual(differences(recorded[name], result), [], name)
            self.assertEqual((result["code"], result["archive"]), (1, None), name)

    def test_authorization_is_required(self):
        err = io.StringIO()
        ctx = Context({})
        self.assertEqual(grok_bot_import.run([os.path.join(SHELL, "grok_bot_usage.csv"), "2026-12-01"], ctx=ctx, err=err), 1)
        self.assertEqual(err.getvalue().strip(), "Grok Bot import: An active Grok Bot authorization is required")

    def test_archive_location_equals_the_recorded_scope(self):
        account = "a" * 64
        secrets = os.path.join(self.work, "secrets.json")
        json.dump({"cursor-accounts": json.dumps({"active": account, "accounts": {account: {}}})}, open(secrets, "w"))
        marker = os.path.join(self.work, "marker")
        open(marker, "w").write("x")
        env = {"TOKEI_GROK_BOT_SECRETS": secrets, "TOKEI_GROK_BOT_AUTH_MARKER": marker, "TOKEI_GROK_BOT_QUOTA": "1"}
        path = grok_bot_import.export_path(Context(env))
        self.assertEqual(os.path.relpath(path, self.tokei_home), sample("grok_bot_archive_path")["relative_to_state_dir"])
        self.assertEqual(grok_bot_import.export_path(Context({**env, "TOKEI_GROK_BOT_QUOTA": "0"})), None)
        os.remove(marker)
        self.assertIsNone(grok_bot_import.export_path(Context(env)))


class SecurityTests(Isolated):
    def test_snapshot_file_never_contains_account_fields_even_through_the_full_pipeline(self):
        sync_dir = os.path.join(self.work, "sync")
        os.makedirs(sync_dir)
        self.write_config(sync_dir=sync_dir, device_id="dev")
        usage = fixture_json("sync_usage_with_accounts.json")
        self.assertTrue(sync.write_configured(usage))
        text = open(os.path.join(sync_dir, "dev.json"), encoding="utf-8").read()
        for private in ("fixture@example.invalid", "org-uuid-1", "a" * 64, "127.0.0.1:9999"):
            self.assertNotIn(private, text)
        snapshot = json.loads(text)
        for key in sync.ACCOUNT_TOOLS + ("quota_identity",):
            self.assertNotIn(key, snapshot)
        self.assertNotIn("account", snapshot["codex"])
        self.assertNotIn("quota", snapshot["devin"])


if __name__ == "__main__":
    import unittest
    unittest.main()
