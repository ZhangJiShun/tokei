"""Gemini / Antigravity 采集（collector.tools.gemini）：角色价、同步快照、缓存、子代理与回退、protobuf 解析与坏数据。"""
import json, os, random, sqlite3, subprocess, sys, unittest
import unittest.mock as mock
from datetime import date, datetime, timezone
HERE = os.path.dirname(os.path.abspath(__file__))
for entry in (os.path.join(HERE, "collector"), os.path.dirname(HERE)):
    if entry not in sys.path:
        sys.path.insert(0, entry)
from collector.core import ledger  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.core.models import display_name  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402
from collector.tools import gemini  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402
REPO = os.path.dirname(HERE)
NOW = datetime(2026, 12, 15, 9, 0).astimezone()
STAMP = NOW.isoformat()
NANO = 1_000_000_000
def chat_event(msg_id, prompt, when, model="gemini-3.5-flash"):
    return {"id": msg_id, "timestamp": when, "type": "gemini", "model": model,
            "tokens": {"input": prompt, "output": 10, "cached": 5, "thoughts": 2}}
def write_json(path, data):
    with open(path, "w", encoding="utf-8") as out:
        json.dump(data, out)


def write_lines(path, records):
    with open(path, "w", encoding="utf-8") as out:
        out.write("".join(json.dumps(r) + "\n" for r in records))
# ---- 手工拼 protobuf（逆向出来的字段号）----
def varint(n):
    chunks = bytearray()
    while n > 0x7F:
        chunks.append((n & 0x7F) | 0x80)
        n >>= 7
    chunks.append(n)
    return bytes(chunks)


def field(number, wire_type, value):
    tag = varint(number << 3 | wire_type)
    if wire_type == 0:
        return tag + varint(value)
    body = value.encode("utf-8") if isinstance(value, str) else value
    return tag + varint(len(body)) + body
def span(seconds, nanos=0):
    return field(1, 0, seconds) + field(2, 0, nanos)
def span_ns(total):
    return span(*divmod(total, NANO))
class DatabaseFixture(CollectorTestCase):
    def scan(self, dirs=None):
        return gemini.scan(self.book, self.ranges, cache_dir=self.cache, dirs=dirs)

    def make_db(self, blobs, directory=None, name="conv.db"):
        folder = directory or self.path("conv")
        os.makedirs(folder, exist_ok=True)
        target = os.path.join(folder, name)
        conn = sqlite3.connect(target)
        conn.execute("CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER)")
        conn.executemany("INSERT INTO gen_metadata VALUES (?, ?, ?)",
                         [(i, blob, len(blob)) for i, blob in enumerate(blobs)])
        conn.commit()
        conn.close()
        return target

    @staticmethod
    def generation_blob(at, prompt=100, out=10, cached=900, thoughts=5, model="gemini-3-pro"):
        counts = field(2, 0, prompt) + field(3, 0, out) + field(5, 0, cached) + field(9, 0, thoughts)
        stamp = field(9, 2, field(4, 2, field(1, 0, at)))
        return field(1, 2, field(19, 2, model) + field(4, 2, counts) + stamp)

    def cache_files(self):
        return ToolCache(gemini.TOOL, gemini.RULES_VERSION, self.cache, valid_entry=gemini.valid_entry).load().files
    def run_with_ledger(self, ledger_file, roots, flush_now=False):
        book = ledger.Ledger(ledger_file, today=date(2026, 12, 15)).open()
        ledger.activate(book)
        try:
            return self.scan(dirs=roots), book
        finally:
            ledger.deactivate()


class UsageTests(DatabaseFixture):
    def test_orchestrator_aliases_resolve_to_official_gemini_4_prices_offline(self):
        flagship, mid, light = (4, 20, 0.2), (3, 15, 0.15), (1.5, 7.5, 0.075)
        table = dict(zip(
            ("gemini-pro-orchestrator-g1-pro", "gemini-pro-orchestrator-argon", "gemini-pro-orchestrator",
             "gemini-pro-orchestrator-neon", "gemini-flash-worker-agy"),
            (("google/gemini-4-argon", flagship), ("google/gemini-4-argon", flagship),
             ("google/gemini-4-carbon", flagship), ("google/gemini-4-neon", mid),
             ("google/gemini-4-hydrogen", light))))
        for alias, (target, rates) in table.items():
            for vendor in ("", "google/"):
                with self.subTest(alias=alias, vendor=vendor):
                    name = vendor + alias
                    self.assertEqual(self.book.resolve(name), target)
                    quoted = self.book.price(name)
                    self.assertEqual(tuple(quoted[k] for k in ("in", "out", "cache_read")), rates)
                    self.assertEqual(self.book.resolve(display_name(name)), target)

    def test_current_models_price_the_same_in_ui_rows_and_sync_snapshot(self):
        cases = [
            ("gemini-4-neon-xhigh", "Gemini 4 Neon", "neon", (3, 15, 0.15)),
            ("gemini-pro-orchestrator-neon", "Gemini Pro Orchestrator Neon", "neon", (3, 15, 0.15)),
            ("gemini-4-carbon-medium", "Gemini 4 Carbon", "carbon", (4, 20, 0.2)),
            ("gemini-4-hydrogen-tiered-high", "Gemini 4 Hydrogen", "hydrogen", (1.5, 7.5, 0.075)),
        ]
        opus_rate, sonnet_rate = (4, 20, 0.2), (2, 10, 0.1)
        cases = [(raw, label, "google/gemini-4-" + tail, rate) for raw, label, tail, rate in cases]
        cases += [("claude-opus-5-5-high", "Opus 5.5", "anthropic/claude-opus-5.5", opus_rate),
                  ("claude-opus-5-5-medium", "Opus 5.5", "anthropic/claude-opus-5.5", opus_rate),
                  ("claude-sonnet-5-5-medium", "Sonnet 5.5", "anthropic/claude-sonnet-5.5", sonnet_rate)]
        chats = self.path(".gemini", "tmp", "fixture", "chats")
        sync_dir, state_dir = self.path("sync"), self.path(".tokei")
        for folder in (chats, sync_dir, state_dir):
            os.makedirs(folder)
        write_json(os.path.join(state_dir, "config.json"),
                   {"sync_dir": sync_dir, "device_id": "fixture", "auto_pricing_enabled": False})
        stamped = datetime.now().astimezone().isoformat()
        events = []
        for i, (raw, *_rest) in enumerate(cases):
            evt = chat_event(str(i), 1_000, stamped, model=raw)
            evt["tokens"].update(output=20, cached=200, thoughts=10)
            events.append(evt)
        write_json(os.path.join(chats, "session-usage.json"), {"sessionId": "fixture-usage", "messages": events})
        keep = {"PATH", "TMPDIR", "TZ"}
        env = {k: v for k, v in os.environ.items() if k.upper() in keep}
        env.update(HOME=self.home, TOKEI_AUTO_PRICING="0", PYTHONUTF8="1", PYTHONPATH=REPO)
        produced = json.loads(subprocess.check_output(
            [sys.executable, "-m", "collector", "--json", "--local-only"], env=env, timeout=60, cwd=REPO))
        with open(os.path.join(sync_dir, "fixture.json"), encoding="utf-8") as src:
            shipped = json.load(src)

        self.assertEqual(produced["gemini"], shipped["gemini"])
        self.assertNotIn("antigravity", shipped)
        everything = produced["gemini"]["ranges"]["all"]
        self.assertEqual(len(everything["models"]), 6)
        by_name = {m["name"]: m for m in everything["models"]}
        grand = 0.0
        for _raw, label, ident, rates in cases:
            row = by_name[label]
            self.assertEqual(row["model_id"], ident)
            self.assertEqual(tuple(row[k] for k in ("pin", "pout", "pcr")), rates)
            expect = (800 * rates[0] + 30 * rates[1] + 200 * rates[2]) / 1e6
            grand += expect
            self.assertAlmostEqual(row["cost"], expect * (2 if label == "Opus 5.5" else 1))
        self.assertEqual(by_name["Opus 5.5"]["in"], 1_600)
        self.assertAlmostEqual(everything["cost"], grand)

    def test_new_role_prices_reprice_unchanged_logs_but_leave_tokens_alone(self):
        spent = {"gemini-pro-orchestrator-g1-pro": (5_773_214, 2_538_442, 17_810, 16_348, 14.1299364),
                 "gemini-flash-worker-agy": (11_527_793, 11_185_955, 57_358, 21_453, 1.942786125)}
        events = []
        for model, (prompt, cached, out, thoughts, _cost) in spent.items():
            evt = chat_event(model, prompt, STAMP, model=model)
            evt["tokens"].update(cached=cached, output=out, thoughts=thoughts)
            events.append(evt)
        folder = self.path("gem")
        os.makedirs(folder)
        write_json(os.path.join(folder, "session-roles.json"), {"sessionId": "roles", "messages": events})
        # 旧口径：角色名只能借用目录里的别的价；新口径：官方角色价
        stand_in = {"in": 2.0, "out": 12.0, "cache_read": 0.2, "cache_write": 0.0}
        stale_book = PriceBook(catalog={}, official={}, overrides={"models": {
            "google/gemini-4-argon": stand_in, "google/gemini-4-hydrogen": {**stand_in, "in": 0.5}}})
        before = gemini.scan(stale_book, self.ranges, cache_dir=self.cache, dirs=[folder])["ranges"]["all"]
        with mock.patch.object(gemini, "load_session_file", side_effect=AssertionError("pricing reparsed token logs")):
            after = gemini.scan(self.book, self.ranges, cache_dir=self.cache, dirs=[folder])["ranges"]["all"]
            third = gemini.scan(self.book, self.ranges, cache_dir=self.cache, dirs=[folder])["ranges"]["all"]
        self.assertNotAlmostEqual(before["cost"], after["cost"])
        for key in ("in", "out", "cached", "thoughts", "sessions"):
            self.assertEqual(after[key], before[key])
        for model, (*_counts, cost) in spent.items():
            row = next(r for r in after["models"]
                       if r["name"] == display_name(model) or r.get("model_id") == self.book.resolve(model))
            self.assertEqual(row["cost"], round(cost, 6))  # 各行成本保留 6 位小数
        self.assertEqual(third, after)
        self.assertEqual(len({r["model_id"] for r in after["models"]}), 2)

    def test_ledger_leaves_archived_days_untouched_once_logs_are_gone(self):
        """账本里已归档的 Gemini 日子（日志早被清掉）保持原样；只有今天的才按日志对账。"""
        archived_day = "2026-12-01"
        figures = {"in": 5_773_214, "cached": 2_538_442, "out": 17_810, "thoughts": 16_348, "cost": 7.3871284}
        entry = {**figures, "models": {"gemini-pro-orchestrator-g1-pro": dict(figures)}, "cost": figures["cost"],
                 "_ledger_version": gemini.LEDGER_VERSION, "hours": [5_807_372] + [0] * 23,
                 "perf": {"n": 32, "o": 16_501, "g": 328.78}}
        file = os.path.join(self.work, "ledger.json")
        write_json(file, {"v": 1, "tools": {"gemini": {archived_day: entry}}})
        self.addCleanup(ledger.deactivate)
        got, book = self.run_with_ledger(file, [])
        self.assertIsNone(book.flush())
        everything = got["ranges"]["all"]
        self.assertEqual([everything["cached"], everything["out"]], [2_538_442, 17_810])
        with open(file, encoding="utf-8") as src:
            persisted = json.load(src)["tools"]["gemini"][archived_day]
        for key in ("in", "out", "cached", "thoughts", "hours"):
            self.assertEqual(persisted[key], entry[key])

    def test_ledger_keeps_today_even_after_the_session_file_disappears(self):
        folder = self.path("gem")
        os.makedirs(folder)
        session_file = os.path.join(folder, "session-x.json")
        write_json(session_file, {"sessionId": "x", "messages": [chat_event("m1", 1000, STAMP, model="gemini-3.1-pro")]})
        file = os.path.join(self.work, "ledger.json")
        self.addCleanup(ledger.deactivate)

        def one_run():
            got, book = self.run_with_ledger(file, [folder])
            with mock.patch.object(ledger, "TODAY_FLUSH_INTERVAL", 0):
                self.assertIsNone(book.flush())
            return got["ranges"]["all"]

        before = one_run()
        os.unlink(session_file)
        after = one_run()
        for key in ("in", "out", "cached", "thoughts"):
            self.assertEqual(after[key], before[key])
        self.assertAlmostEqual(after["cost"], before["cost"])

    def test_implausible_token_counts_and_timeless_events_are_discarded(self):
        db = self.make_db([self.generation_blob(1780000000, prompt=200_000_000),
                           self.generation_blob(5), self.generation_blob(1780000000)])
        self.assertEqual(len(gemini.load_database(db)["events"]), 1)
    def test_jsonl_patches_nested_subagents_and_migration_dedupe(self):
        root = self.path("gem")
        chats = os.path.join(root, "project", "chats")
        child_dir = os.path.join(chats, "parent-session")
        os.makedirs(child_dir)
        write_json(os.path.join(chats, "session-old.json"),
                   {"sessionId": "main-session", "projectHash": "project", "lastUpdated": STAMP,
                    "messages": [chat_event("legacy-msg", 500, STAMP)]})
        write_lines(os.path.join(chats, "session-new.jsonl"),
                    [{"sessionId": "main-session", "projectHash": "project", "lastUpdated": STAMP},
                     chat_event("main-msg", 50, STAMP), chat_event("main-msg", 150, STAMP)])
        write_lines(os.path.join(child_dir, "sub-session.jsonl"),
                    [{"sessionId": "sub-session", "projectHash": "project", "kind": "subagent"},
                     chat_event("sub-msg", 1000, STAMP)])
        first = self.scan(dirs=[root])
        with mock.patch.object(gemini, "load_session_file", side_effect=AssertionError("unchanged Gemini files were reparsed")):
            second = self.scan(dirs=[root])
        total = first["ranges"]["all"]
        self.assertEqual([total[k] for k in ("in", "out", "cached", "thoughts")], [1150 - 10, 20, 10, 4])
        self.assertEqual(total["sessions"], 2)
        self.assertEqual(second["ranges"]["all"]["out"], 20)
        self.assertEqual(len(self.cache_files()), 3)

    def test_rewind_and_checkpoint_follow_the_journal_rules(self):
        journal = self.path("session.jsonl")
        write_lines(journal, [
            {"sessionId": "session", "projectHash": "project"}, chat_event("one", 10, STAMP),
            chat_event("two", 20, STAMP), {"$rewindTo": "two"},
            {"$set": {"messages": [chat_event("three", 30, STAMP)]}}, chat_event("three", 40, STAMP)])
        events = gemini.load_session_file(journal)["events"]
        self.assertEqual(len(events), 1)
        self.assertEqual([events[0]["id"], events[0]["in"]], ["three", 40])
        self.assertIsNone(events[0]["timing"])

    def test_antigravity_protobuf_rows_parse_and_scan(self):
        def conversation_step(model, prompt, out, cached, thoughts, at, answer_only=False):
            usage = field(2, 0, prompt) + field(3, 0, out + thoughts) + field(5, 0, cached) + field(9, 0, thoughts)
            if answer_only:
                usage += field(10, 0, out)
            inner = (field(19, 2, model) + field(4, 2, usage) + field(9, 2, field(4, 2, field(1, 0, at)))
                     + field(11, 2, span(2, 500_000_000)) + field(12, 2, span(0, 500_000_000)))
            return field(1, 2, inner)

        base = int(NOW.timestamp())
        blobs = [conversation_step("gemini-3.7-flash", 200, 50, 800, 20, base),
                 conversation_step("gemini-3.7-flash", 500, 100, 1200, 40, base + 10, answer_only=True)]
        folder = self.path("antigravity-cli", "conversations")
        db = self.make_db(blobs, directory=folder, name="session-12345.db")
        parsed = gemini.load_database(db)
        self.assertEqual((parsed["sid"], len(parsed["events"])), ("session-12345", 2))
        one, two = parsed["events"]
        self.assertEqual([one[k] for k in ("in", "cached", "out", "thoughts")], [1000, 800, 50, 20])
        self.assertEqual((two["out"], two["in"]), (100, 1700))
        self.assertEqual(one["timing"], [2.5, 0.5])

        got = self.scan(dirs=[folder])
        with mock.patch.object(gemini, "load_database", side_effect=AssertionError("unchanged Antigravity DB was reparsed")):
            again = self.scan(dirs=[folder])
        total = got["ranges"]["all"]
        self.assertEqual([total["cached"], total["out"], total["thoughts"]], [2000, 150, 60])
        self.assertEqual(total["in"], 2700 - 2000)  # 展示的输入不含缓存
        self.assertEqual(total["perf"]["tps"], 150.0)  # 回复 token ÷ 流式时长：150 ÷ 1 秒
        self.assertEqual(total["sessions"], 1)
        self.assertEqual(again, got)


class BrokenInputTests(DatabaseFixture):
    """Antigravity 的 .db 是二进制加逆向字段号，坏数据必须挡在账本之外。"""

    def test_stream_speed_keeps_thinking_time_and_pairs_both_sums_per_request(self):
        t0 = int(NOW.timestamp())
        requests = (("gemini-4-neon", 3066, 500, 5_940_400_000, 56_983_100_000),
                    ("gemini-4-hydrogen", 100, 50, 15_000_000_000, 1_000_000_000))
        blobs = list()
        for idx, (model, reply, thoughts, wait, stream) in enumerate(requests):
            counts = field(3, 0, reply + thoughts) + field(9, 0, thoughts) + field(10, 0, reply)
            inner = (field(19, 2, model) + field(4, 2, counts) + field(9, 2, field(4, 2, field(1, 0, t0)))
                     + field(11, 2, span_ns(wait)) + field(12, 2, span_ns(stream)))
            blobs.append(field(1, 2, inner) + field(2, 2, varint(idx)))
        db_file = self.make_db(blobs)
        # 第一次流式在首字之后还有 27.8 秒思考：记下来的思考边界不能把供应商的流式时钟缩短
        origin = t0 * NANO
        step_meta = (field(1, 2, span_ns(origin)) + field(6, 2, span_ns(origin + 5_940_400_000))
                     + field(7, 2, span_ns(origin + 62_923_500_000)))
        step_body = field(20, 2, field(1, 2, "reply") + field(11, 2, span_ns(33_747_300_000)))
        with sqlite3.connect(db_file) as conn:
            conn.execute("CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, "
                         "metadata BLOB, step_payload BLOB)")
            conn.execute("INSERT INTO steps VALUES (0, 15, ?, ?)", (step_meta, step_body))
        conn.close()  # with 只提交，不关连接
        total = self.scan(dirs=[os.path.dirname(db_file)])["ranges"]["all"]
        speed = total["perf"]
        self.assertEqual([total["out"], total["thoughts"]], [3166, 550])
        self.assertEqual([speed[k] for k in ("n", "o", "g", "tps")], [2, 3166, 57.983, 54.6])
        self.assertEqual(speed["models"][display_name("gemini-4-neon")]["tps"], 53.8)
        self.assertEqual(speed["tn"], 2)
        timing = self.cache_files()[os.path.realpath(db_file)]["events"][0]["timing"]
        self.assertEqual(timing, [5.9404, 56.9831])
        # 目录里的日志清掉后，缓存复用也不丢速度；账本接手见账本相关用例
        self.assertEqual(self.scan(dirs=[os.path.dirname(db_file)])["ranges"]["all"], total)

    def test_current_rows_take_their_time_from_the_referenced_step(self):
        t0 = int(NOW.timestamp())
        usage = field(2, 0, 200) + field(3, 0, 50) + field(5, 0, 800) + field(9, 0, 20)
        generation = field(19, 2, "gemini-3.7-flash") + field(4, 2, usage)
        # 现行格式的行没有内嵌时间：字段 2 是所引用的步骤号，时间放在步骤元数据里
        row = field(2, 2, varint(4) + varint(5)) + field(1, 2, generation)
        stamp_meta = field(1, 2, field(1, 0, t0))
        db_file = self.path("current.db")
        conn = sqlite3.connect(db_file)
        conn.executescript("CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER);"
                           "CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB);")
        conn.execute("INSERT INTO gen_metadata VALUES (0, ?, ?)", (row, len(row) + 0))
        conn.executemany("INSERT INTO steps VALUES (?, ?)", [(4, stamp_meta), (5, stamp_meta)])
        conn.commit(); conn.close()
        events = gemini.load_database(db_file)["events"]
        self.assertEqual(len(events), 1)
        self.assertEqual([events[0]["model"], events[0]["in"], events[0]["cached"]], ["gemini-3.7-flash", 1000, 800])
        self.assertEqual(events[0]["ts"], datetime.fromtimestamp(t0, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
    def test_runaway_varint_raises_instead_of_looping(self):
        with self.assertRaises(ValueError):  # 超长的变长整数
            gemini._varint(b"\xff" * 200_000, 0)
    def test_noise_bytes_never_turn_into_usage(self):
        rng = random.Random(7)
        for _round in range(200):
            noise = bytes(rng.getrandbits(8) for _ in range(64))
            try:
                self.assertIsNone(gemini.generation(noise))
            except ValueError:
                pass  # 抛错同样算挡住（读库时会逐条捕获）
    def test_a_single_bad_row_keeps_the_rest_of_the_database(self):
        db_file = self.make_db([self.generation_blob(1780000000), self.generation_blob(10 ** 18)])
        self.assertEqual(len(gemini.load_database(db_file)["events"]), 1)
    def test_query_characters_in_the_path_cannot_unlock_write_mode(self):
        db_file = self.make_db([self.generation_blob(1780000000)], directory=self.path("proj?mode=rwc&x="))
        self.assertEqual(len(gemini.load_database(db_file)["events"]), 1)
    def test_cache_signature_includes_the_wal_sidecar(self):
        db_file = self.make_db([self.generation_blob(1780000000)])
        conn = sqlite3.connect(db_file)
        conn.execute("pragma journal_mode=wal")
        extra = self.generation_blob(1780000100)
        conn.execute("INSERT INTO gen_metadata VALUES (1, ?, 0)", (extra,))
        conn.commit()  # 落盘
        self.scan(dirs=[os.path.dirname(db_file)])
        conn.close()  # 关闭后 -wal 文件仍可被签名覆盖
        # 新数据可能整段还在 -wal 里；签名不含它就等于文件没变，用量会被冻住
        self.assertIn("-wal", self.cache_files()[os.path.realpath(db_file)]["sig"])
if __name__ == '__main__':
    raise SystemExit(unittest.main())
