"""Gemini / Antigravity 采集（新采集器 collector.tools.gemini）：角色价、同步快照、缓存、子代理与回退、protobuf 解析与坏数据。"""

import json
import os
import random
import sqlite3
import subprocess
import sys
import unittest
from datetime import date, datetime, timezone
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.core import ledger  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.core.models import display_name  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402
from collector.tools import gemini  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

REPO = os.path.dirname(_HERE)
NOW = datetime(2026, 12, 15, 9, 0).astimezone()
STAMP = NOW.isoformat()


def gemini_message(message_id, input_tokens, timestamp, model="gemini-3.5-flash"):
    return {"id": message_id, "timestamp": timestamp, "type": "gemini", "model": model,
            "tokens": {"input": input_tokens, "output": 10, "cached": 5, "thoughts": 2}}


def varint(val):
    out = bytearray()
    while True:
        b = val & 0x7F
        val >>= 7
        if val:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def field(num, wire, val):
    key = varint((num << 3) | wire)
    if wire == 0:
        return key + varint(val)
    if isinstance(val, str):
        val = val.encode("utf-8")
    return key + varint(len(val)) + val


def duration(seconds, nanos=0):
    return field(1, 0, seconds) + field(2, 0, nanos)


class GeminiBase(CollectorTestCase):
    def scan(self, dirs=None):
        return gemini.scan(self.book, self.ranges, cache_dir=self.cache, dirs=dirs)

    def write_db(self, blobs, directory=None, name="conv.db"):
        directory = directory or self.path("conv")
        os.makedirs(directory, exist_ok=True)
        path = os.path.join(directory, name)
        conn = sqlite3.connect(path)
        conn.execute("CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER)")
        for idx, blob in enumerate(blobs):
            conn.execute("INSERT INTO gen_metadata VALUES (?, ?, ?)", (idx, blob, len(blob)))
        conn.commit()
        conn.close()
        return path

    @staticmethod
    def step(ts_sec, inp=100, out=10, cached=900, thoughts=5, model="gemini-3-pro"):
        tokens = field(2, 0, inp) + field(3, 0, out) + field(5, 0, cached) + field(9, 0, thoughts)
        return field(1, 2, field(19, 2, model) + field(4, 2, tokens)
                     + field(9, 2, field(4, 2, field(1, 0, ts_sec))))


class GeminiUsageTests(GeminiBase):
    def test_orchestrator_roles_use_official_gemini_4_prices_offline(self):
        aliases = {
            "gemini-pro-orchestrator-g1-pro": ("google/gemini-4-argon", (4, 20, 0.2)),
            "gemini-pro-orchestrator-argon": ("google/gemini-4-argon", (4, 20, 0.2)),
            "gemini-pro-orchestrator": ("google/gemini-4-carbon", (4, 20, 0.2)),
            "gemini-pro-orchestrator-neon": ("google/gemini-4-neon", (3, 15, 0.15)),
            "gemini-flash-worker-agy": ("google/gemini-4-hydrogen", (1.5, 7.5, 0.075)),
        }
        for alias, (model, rates) in aliases.items():
            for prefix in ("", "google/"):
                with self.subTest(alias=alias, prefix=prefix):
                    raw = prefix + alias
                    self.assertEqual(self.book.resolve(raw), model)
                    price = self.book.price(raw)
                    self.assertEqual(tuple(price[k] for k in ("in", "out", "cache_read")), rates)
                    self.assertEqual(self.book.resolve(display_name(raw)), model)

    def test_current_models_keep_correct_prices_in_ui_and_sync_snapshot(self):
        samples = (
            ("gemini-4-neon-xhigh", "Gemini 4 Neon", "google/gemini-4-neon", (3, 15, 0.15)),
            ("gemini-pro-orchestrator-neon", "Gemini Pro Orchestrator Neon", "google/gemini-4-neon", (3, 15, 0.15)),
            ("gemini-4-carbon-medium", "Gemini 4 Carbon", "google/gemini-4-carbon", (4, 20, 0.2)),
            ("gemini-4-hydrogen-tiered-high", "Gemini 4 Hydrogen", "google/gemini-4-hydrogen", (1.5, 7.5, 0.075)),
            ("claude-opus-5-5-high", "Opus 5.5", "anthropic/claude-opus-5.5", (4, 20, 0.2)),
            ("claude-opus-5-5-medium", "Opus 5.5", "anthropic/claude-opus-5.5", (4, 20, 0.2)),
            ("claude-sonnet-5-5-medium", "Sonnet 5.5", "anthropic/claude-sonnet-5.5", (2, 10, 0.1)),
        )
        chats = self.path(".gemini", "tmp", "fixture", "chats")
        os.makedirs(chats)
        sync, state = self.path("sync"), self.path(".tokei")
        os.makedirs(sync)
        os.makedirs(state)
        with open(os.path.join(state, "config.json"), "w", encoding="utf-8") as handle:
            json.dump({"sync_dir": sync, "device_id": "fixture", "auto_pricing_enabled": False}, handle)
        messages = []
        for index, (raw, _, _, _) in enumerate(samples):
            message = gemini_message(str(index), 1_000, datetime.now().astimezone().isoformat(), model=raw)
            message["tokens"].update(output=20, cached=200, thoughts=10)
            messages.append(message)
        with open(os.path.join(chats, "session-usage.json"), "w", encoding="utf-8") as handle:
            json.dump({"sessionId": "fixture-usage", "messages": messages}, handle)
        env = {key: value for key, value in os.environ.items() if key.upper() in {"PATH", "TMPDIR", "TZ"}}
        env.update(HOME=self.home, TOKEI_AUTO_PRICING="0", PYTHONUTF8="1", PYTHONPATH=REPO)
        payload = json.loads(subprocess.check_output(
            [sys.executable, "-m", "collector", "--json", "--local-only"], env=env, timeout=60, cwd=REPO))
        with open(os.path.join(sync, "fixture.json"), encoding="utf-8") as handle:
            snapshot = json.load(handle)

        self.assertEqual(payload["gemini"], snapshot["gemini"])
        self.assertNotIn("antigravity", snapshot)
        result = payload["gemini"]["ranges"]["all"]
        self.assertEqual(len(result["models"]), 6)
        rows = {row["name"]: row for row in result["models"]}
        expected_total = 0.0
        for _, name, identity, rates in samples:
            row = rows[name]
            inp, out, cache_read = rates
            self.assertEqual(row["model_id"], identity)
            self.assertEqual((row["pin"], row["pout"], row["pcr"]), rates)
            cost = (800 * inp + 30 * out + 200 * cache_read) / 1e6
            expected_total += cost
            self.assertAlmostEqual(row["cost"], cost * (2 if name == "Opus 5.5" else 1))
        self.assertEqual(rows["Opus 5.5"]["in"], 1_600)
        self.assertAlmostEqual(result["cost"], expected_total)

    def test_role_prices_recompute_unchanged_logs_without_changing_tokens(self):
        models = {"gemini-pro-orchestrator-g1-pro": (5_773_214, 2_538_442, 17_810, 16_348, 14.1299364),
                  "gemini-flash-worker-agy": (11_527_793, 11_185_955, 57_358, 21_453, 1.942786125)}
        messages = []
        for model, (inp, cached, out, thoughts, _) in models.items():
            event = gemini_message(model, inp, STAMP, model=model)
            event["tokens"].update(cached=cached, output=out, thoughts=thoughts)
            messages.append(event)
        folder = self.path("gem")
        os.makedirs(folder)
        with open(os.path.join(folder, "session-roles.json"), "w", encoding="utf-8") as handle:
            json.dump({"sessionId": "roles", "messages": messages}, handle)
        # 旧价：角色名当作没有专门价（只用目录里一个别的价）；新价：官方角色价
        custom = {"in": 2.0, "out": 12.0, "cache_read": 0.2, "cache_write": 0.0}
        cheap = PriceBook(catalog={}, overrides={"models": {"google/gemini-4-argon": custom,
                                                            "google/gemini-4-hydrogen": dict(custom, **{"in": 0.5})}},
                          official={})
        old = gemini.scan(cheap, self.ranges, cache_dir=self.cache, dirs=[folder])["ranges"]["all"]
        with mock.patch.object(gemini, "load_session_file", side_effect=AssertionError("pricing reparsed token logs")):
            updated = gemini.scan(self.book, self.ranges, cache_dir=self.cache, dirs=[folder])["ranges"]["all"]
            again = gemini.scan(self.book, self.ranges, cache_dir=self.cache, dirs=[folder])["ranges"]["all"]
        self.assertNotAlmostEqual(old["cost"], updated["cost"])
        for key in ("in", "out", "cached", "thoughts", "sessions"):
            self.assertEqual(updated[key], old[key])
        rows = {row["model_id"]: row for row in updated["models"]}
        for model, (inp, cached, _, _, cost) in models.items():
            row = next(r for r in updated["models"] if r["name"] == display_name(model) or r.get("model_id") == self.book.resolve(model))
            self.assertAlmostEqual(row["cost"], cost, places=4)
        self.assertEqual(again, updated)
        self.assertEqual(len(rows), 2)

    def test_ledger_keeps_archived_gemini_days_after_files_are_removed(self):
        """账本里已归档的 Gemini 天（日志已清）保持原样、不被清零；今天的天按日志对账。"""
        old_day = "2026-12-01"
        usage = {"in": 5_773_214, "cached": 2_538_442, "out": 17_810, "thoughts": 16_348, "cost": 7.3871284}
        day = {**usage, "models": {"gemini-pro-orchestrator-g1-pro": usage.copy()}, "cost": usage["cost"],
               "_ledger_version": gemini.LEDGER_VERSION, "hours": [5_807_372] + [0] * 23,
               "perf": {"n": 32, "o": 16_501, "g": 328.78}}
        path = os.path.join(self.work, "ledger.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump({"v": 1, "tools": {"gemini": {old_day: day}}}, handle)
        self.addCleanup(ledger.deactivate)
        book = ledger.Ledger(path, today=date(2026, 12, 15)).open()
        ledger.activate(book)
        result = self.scan(dirs=[])
        ledger.deactivate()
        self.assertIsNone(book.flush())
        total = result["ranges"]["all"]
        self.assertEqual((total["in"] + total["cached"] if False else total["cached"], total["out"]), (2_538_442, 17_810))
        with open(path, encoding="utf-8") as handle:
            saved = json.load(handle)["tools"]["gemini"][old_day]
        for key in ("in", "out", "cached", "thoughts", "hours"):
            self.assertEqual(saved[key], day[key])

    def test_ledger_retains_today_after_session_files_are_removed(self):
        root = self.path("gem")
        os.makedirs(root)
        session = os.path.join(root, "session-x.json")
        with open(session, "w", encoding="utf-8") as handle:
            json.dump({"sessionId": "x", "messages": [gemini_message("m1", 1000, STAMP, model="gemini-3.1-pro")]}, handle)
        path = os.path.join(self.work, "ledger.json")
        self.addCleanup(ledger.deactivate)

        def run():
            book = ledger.Ledger(path, today=date(2026, 12, 15)).open()
            ledger.activate(book)
            try:
                return self.scan(dirs=[root])["ranges"]["all"]
            finally:
                ledger.deactivate()
                with mock.patch.object(ledger, "TODAY_FLUSH_INTERVAL", 0):
                    self.assertIsNone(book.flush())

        first = run()
        os.unlink(session)
        second = run()
        for key in ("in", "out", "cached", "thoughts"):
            self.assertEqual(second[key], first[key])
        self.assertAlmostEqual(second["cost"], first["cost"])

    def test_events_with_absurd_tokens_or_missing_time_are_dropped(self):
        path = self.write_db([self.step(1780000000, inp=200_000_000), self.step(5), self.step(1780000000)])
        self.assertEqual(len(gemini.load_database(path)["events"]), 1)

    def test_jsonl_updates_nested_subagents_and_migration_dedup(self):
        root = self.path("gem")
        chats = os.path.join(root, "project", "chats")
        nested = os.path.join(chats, "parent-session")
        os.makedirs(nested)
        legacy = {"sessionId": "main-session", "projectHash": "project", "lastUpdated": STAMP,
                  "messages": [gemini_message("legacy-msg", 500, STAMP)]}
        with open(os.path.join(chats, "session-old.json"), "w", encoding="utf-8") as handle:
            json.dump(legacy, handle)
        main_records = [{"sessionId": "main-session", "projectHash": "project", "lastUpdated": STAMP},
                        gemini_message("main-msg", 50, STAMP), gemini_message("main-msg", 150, STAMP)]
        with open(os.path.join(chats, "session-new.jsonl"), "w", encoding="utf-8") as handle:
            handle.write("\n".join(json.dumps(item) for item in main_records) + "\n")
        sub_records = [{"sessionId": "sub-session", "projectHash": "project", "kind": "subagent"},
                       gemini_message("sub-msg", 1000, STAMP)]
        with open(os.path.join(nested, "sub-session.jsonl"), "w", encoding="utf-8") as handle:
            handle.write("\n".join(json.dumps(item) for item in sub_records) + "\n")
        result = self.scan(dirs=[root])
        with mock.patch.object(gemini, "load_session_file", side_effect=AssertionError("unchanged Gemini files were reparsed")):
            cached = self.scan(dirs=[root])
        usage = result["ranges"]["all"]
        self.assertEqual((usage["in"], usage["out"], usage["cached"], usage["thoughts"]), (1150 - 5 * 2 + 0, 20, 10, 4))
        self.assertEqual(usage["sessions"], 2)
        self.assertEqual(cached["ranges"]["all"]["out"], 20)
        saved = ToolCache(gemini.TOOL, gemini.RULES_VERSION, self.cache, valid_entry=gemini.valid_entry).load()
        self.assertEqual(len(saved.files), 3)

    def test_rewind_and_checkpoint_follow_gemini_journal_semantics(self):
        path = self.path("session.jsonl")
        records = [{"sessionId": "session", "projectHash": "project"}, gemini_message("one", 10, STAMP),
                   gemini_message("two", 20, STAMP), {"$rewindTo": "two"},
                   {"$set": {"messages": [gemini_message("three", 30, STAMP)]}}, gemini_message("three", 40, STAMP)]
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("\n".join(json.dumps(item) for item in records) + "\n")
        parsed = gemini.load_session_file(path)
        self.assertEqual(len(parsed["events"]), 1)
        self.assertEqual(parsed["events"][0]["id"], "three")
        self.assertEqual(parsed["events"][0]["in"], 40)
        self.assertIsNone(parsed["events"][0]["timing"])

    def test_antigravity_sqlite_protobuf_parsing_and_scan(self):
        def make_gen_step(model, inp, out, cached, thoughts, ts_sec, with_response=False):
            tok_sub = (field(2, 0, inp) + field(3, 0, out + thoughts) + field(5, 0, cached) + field(9, 0, thoughts))
            if with_response:
                tok_sub += field(10, 0, out)
            sub1 = (field(19, 2, model) + field(4, 2, tok_sub) + field(9, 2, field(4, 2, field(1, 0, ts_sec)))
                    + field(11, 2, duration(2, 500_000_000)) + field(12, 2, duration(0, 500_000_000)))
            return field(1, 2, sub1)

        now_sec = int(NOW.timestamp())
        step0 = make_gen_step("gemini-3.7-flash", 200, 50, 800, 20, now_sec)
        step1 = make_gen_step("gemini-3.7-flash", 500, 100, 1200, 40, now_sec + 10, with_response=True)
        conv_dir = self.path("antigravity-cli", "conversations")
        db_path = self.write_db([step0, step1], directory=conv_dir, name="session-12345.db")
        parsed = gemini.load_database(db_path)
        self.assertEqual(parsed["sid"], "session-12345")
        self.assertEqual(len(parsed["events"]), 2)
        first, second = parsed["events"]
        self.assertEqual((first["in"], first["cached"], first["out"], first["thoughts"]), (1000, 800, 50, 20))
        self.assertEqual(second["out"], 100)
        self.assertEqual(first["timing"], [2.5, 0.5])
        self.assertEqual(second["in"], 1700)

        result = self.scan(dirs=[conv_dir])
        with mock.patch.object(gemini, "load_database", side_effect=AssertionError("unchanged Antigravity DB was reparsed")):
            cached_res = self.scan(dirs=[conv_dir])
        usage = result["ranges"]["all"]
        self.assertEqual(usage["cached"], 2000)
        self.assertEqual(usage["out"], 150)
        self.assertEqual(usage["thoughts"], 60)
        self.assertEqual(usage["in"], 2700 - 2000)   # 展示的输入不含缓存
        self.assertEqual(usage["perf"]["tps"], 150.0)   # 回复 token / 流式时长：150 / 1 秒
        self.assertEqual(usage["sessions"], 1)
        self.assertEqual(cached_res, result)


class AntigravityRobustnessTests(GeminiBase):
    """Antigravity 的 .db 是二进制 + 逆向字段号，坏数据必须挡在账本之外。"""

    def test_stream_rate_keeps_thinking_time_and_uses_the_same_requests_for_both_sums(self):
        stamp = int(NOW.timestamp())

        def dur(nanoseconds):
            seconds, nanos = divmod(nanoseconds, 1_000_000_000)
            return duration(seconds, nanos)

        samples = (("gemini-4-neon", 3066, 500, 5_940_400_000, 56_983_100_000),
                   ("gemini-4-hydrogen", 100, 50, 15_000_000_000, 1_000_000_000))
        blobs = []
        for idx, (model, reply, thoughts, wait, stream) in enumerate(samples):
            tokens = field(3, 0, reply + thoughts) + field(9, 0, thoughts) + field(10, 0, reply)
            record = (field(19, 2, model) + field(4, 2, tokens) + field(9, 2, field(4, 2, field(1, 0, stamp)))
                      + field(11, 2, dur(wait)) + field(12, 2, dur(stream)))
            blobs.append(field(1, 2, record) + field(2, 2, varint(idx)))
        path = self.write_db(blobs)
        # 第一次流式在首字之后还有 27.8 秒思考：记录下来的思考边界不能缩短供应商的流式时钟
        clock = stamp * 1_000_000_000
        metadata = (field(1, 2, dur(clock)) + field(6, 2, dur(clock + 5_940_400_000))
                    + field(7, 2, dur(clock + 62_923_500_000)))
        payload = field(20, 2, field(1, 2, "reply") + field(11, 2, dur(33_747_300_000)))
        with sqlite3.connect(path) as db:
            db.execute("CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, metadata BLOB, step_payload BLOB)")
            db.execute("INSERT INTO steps VALUES (0, 15, ?, ?)", (metadata, payload))
        db.close()
        usage = self.scan(dirs=[os.path.dirname(path)])["ranges"]["all"]
        perf = usage["perf"]
        self.assertEqual((usage["out"], usage["thoughts"]), (3166, 550))
        self.assertEqual((perf["n"], perf["o"], perf["g"], perf["tps"]), (2, 3166, 57.983, 54.6))
        self.assertEqual(perf["models"][display_name("gemini-4-neon")]["tps"], 53.8)
        self.assertEqual(perf["tn"], 2)
        cache = ToolCache(gemini.TOOL, gemini.RULES_VERSION, self.cache, valid_entry=gemini.valid_entry).load()
        self.assertEqual(cache.files[os.path.realpath(path)]["events"][0]["timing"], [5.9404, 56.9831])
        # 目录里的日志被清掉：缓存复用不丢速度，账本接管见账本测试
        self.assertEqual(self.scan(dirs=[os.path.dirname(path)])["ranges"]["all"], usage)

    def test_current_antigravity_rows_use_referenced_step_timestamp(self):
        now_sec = int(NOW.timestamp())
        tokens = field(2, 0, 200) + field(3, 0, 50) + field(5, 0, 800) + field(9, 0, 20)
        generation = field(19, 2, "gemini-3.7-flash") + field(4, 2, tokens)
        # 当前的行没有内嵌时间：字段 2 是引用的步骤号列表，时间在步骤元数据里
        row = field(2, 2, varint(4) + varint(5)) + field(1, 2, generation)
        step_metadata = field(1, 2, field(1, 0, now_sec))
        path = self.path("current.db")
        conn = sqlite3.connect(path)
        conn.execute("CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER)")
        conn.execute("CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB)")
        conn.execute("INSERT INTO gen_metadata VALUES (0, ?, ?)", (row, len(row)))
        conn.execute("INSERT INTO steps VALUES (4, ?)", (step_metadata,))
        conn.execute("INSERT INTO steps VALUES (5, ?)", (step_metadata,))
        conn.commit()
        conn.close()
        parsed = gemini.load_database(path)
        self.assertEqual(len(parsed["events"]), 1)
        event = parsed["events"][0]
        self.assertEqual((event["model"], event["in"], event["cached"]), ("gemini-3.7-flash", 1000, 800))
        self.assertEqual(event["ts"], datetime.fromtimestamp(now_sec, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))

    def test_oversized_varint_is_rejected_instead_of_hanging(self):
        with self.assertRaises(ValueError):
            gemini._varint(b"\xff" * 200_000, 0)

    def test_random_bytes_never_become_usage_events(self):
        random.seed(7)
        for _ in range(200):
            blob = bytes(random.getrandbits(8) for _ in range(64))
            try:
                self.assertIsNone(gemini.generation(blob))
            except ValueError:
                pass   # 坏数据抛错也是挡住（读库时逐条捕获）

    def test_one_bad_row_does_not_discard_the_whole_database(self):
        path = self.write_db([self.step(1780000000), self.step(10 ** 18)])
        parsed = gemini.load_database(path)
        self.assertEqual(len(parsed["events"]), 1)

    def test_question_mark_in_path_cannot_override_read_only_mode(self):
        path = self.write_db([self.step(1780000000)], directory=self.path("proj?mode=rwc&x="))
        parsed = gemini.load_database(path)
        self.assertEqual(len(parsed["events"]), 1)

    def test_db_cache_signature_covers_the_wal_file(self):
        path = self.write_db([self.step(1780000000)])
        conn = sqlite3.connect(path)
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("INSERT INTO gen_metadata VALUES (1, ?, 0)", (self.step(1780000100),))
        conn.commit()
        self.scan(dirs=[os.path.dirname(path)])
        conn.close()
        cache = ToolCache(gemini.TOOL, gemini.RULES_VERSION, self.cache, valid_entry=gemini.valid_entry).load()
        # 新数据可能整段落在 -wal 里，签名不含它就等于文件永远没变，用量冻住
        self.assertIn("-wal", cache.files[os.path.realpath(path)]["sig"])


if __name__ == "__main__":
    unittest.main()
