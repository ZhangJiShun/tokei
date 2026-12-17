"""Devin 的额度快照与 CLI 用量（collector.quotas.devin、collector.tools.devin）。"""
import json, os, sqlite3, sys, unittest
import unittest.mock as mock
from datetime import timedelta, datetime
import contextlib
closing = contextlib.closing
HERE = os.path.dirname(os.path.abspath(__file__))
for entry in (os.path.join(HERE, "collector"), os.path.dirname(HERE)):
    if entry not in sys.path:
        sys.path.insert(0, entry)
from collector.quotas import devin as devin_quota  # noqa: E402
from collector.quotas.context import Context  # noqa: E402
from collector.tools import devin  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402
# 付费套餐里 -1 表示"不适用"，并不是计数
PAID_PLAN = dict(
    planName="Pro", billingStrategy="quota", isDevinUser=True, duration=29,
    startTimestamp=1789296110000, endTimestamp=1791888110000,
    remainingMessages=-1, totalMessages=-1,
    dailyRemainingPercent=98, weeklyRemainingPercent=99, overageBalanceMicros=10000000,
    hideDailyQuota=False, hideWeeklyQuota=False, isDevinFree=False,
    accountIdentityText="someone@example.com - My Team",
)
FREE_TIER = dict(
    planName="Free", isDevinUser=True, startTimestamp=0, endTimestamp=0,
    remainingMessages=1750, totalMessages=2500,
    dailyRemainingPercent=100, weeklyRemainingPercent=100, overageBalanceMicros=0, isDevinFree=True,
)
def store_key(owner="user-" + "a" * 32):
    return "windsurf.reactSettings.cachedPlanInfoData:" + owner
def wall_clock():
    return datetime.now(tz=None).astimezone()

def in_future(base, **delta):
    return int((base + timedelta(**delta)).timestamp())

def epoch_of(*civil):
    return int(datetime(*civil).astimezone().timestamp())
class QuotaSnapshotTests(CollectorTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.support_root = self.path("Library", "Application Support")

    def seed(self, plans, launched=None, app_dir="Devin"):
        support = os.path.join(self.support_root, app_dir)
        storage = os.path.join(support, "User", "globalStorage")
        os.makedirs(storage, exist_ok=True)
        with closing(sqlite3.connect(os.path.join(storage, "state.vscdb"))) as db:
            db.execute("CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value BLOB)")
            db.executemany("INSERT INTO ItemTable VALUES (?, ?)",
                           [(key, json.dumps(plan)) for key, plan in plans.items()])
            db.commit()
        if launched:
            os.makedirs(os.path.join(support, "logs", launched.strftime("%Y%m%dT%H%M%S")))
        return support

    def fetch(self, plans, launched, app_dir="Devin"):
        self.seed(plans, launched, app_dir)
        return devin_quota.fetch(Context(env={}))
    @staticmethod
    def by_id(result):
        return {w["id"]: w for w in result["windows"]}

    def test_paid_plan_shows_both_percentages_and_overage(self):
        now = wall_clock()
        plan = {**PAID_PLAN, "dailyResetAtUnix": in_future(now, hours=3),
                "weeklyResetAtUnix": in_future(now, days=4)}
        result = self.fetch({store_key(): plan}, now - timedelta(minutes=2))

        self.assertTrue(result["available"])
        self.assertEqual((result["plan"], result["source"]), ("Devin Pro", "devin-app-cache"))
        self.assertFalse(result["stale"])
        wins = self.by_id(result)
        # 存的是"剩余"，卡片要画"已用"，只翻转一次
        self.assertAlmostEqual(wins["devin-daily"]["used_pct"], 2)
        self.assertAlmostEqual(wins["devin-weekly"]["used_pct"], 1)
        self.assertEqual([wins["devin-daily"]["window_minutes"], wins["devin-weekly"]["window_minutes"]],
                         [24 * 60, 7 * 24 * 60])
        self.assertEqual(wins["devin-daily"]["reset"], plan["dailyResetAtUnix"])
        self.assertNotIn("devin-messages", wins)  # -1 不是计数，不画消息额度
        self.assertEqual(result["details"], [{"label": "超额余额", "value": "$10.00"}])
        # 该记录自带可读账号，比键里 user-<32 位十六进制> 有用
        self.assertEqual(result["account"], "someone@example.com - My Team")

    def test_no_identity_text_means_no_account_label(self):
        now = wall_clock()
        plan = {k: v for k, v in PAID_PLAN.items() if k != "accountIdentityText"}
        plan["dailyResetAtUnix"] = in_future(now, hours=2)
        # 不能拿键里那串 id 充数
        self.assertIsNone(self.fetch({store_key(): plan}, now - timedelta(minutes=1))["account"])

    def test_free_tier_draws_the_message_pool(self):
        now = wall_clock()
        pool = self.by_id(self.fetch({store_key(): FREE_TIER}, now - timedelta(minutes=1)))["devin-messages"]
        self.assertAlmostEqual(pool["used_pct"], 30)
        # 消息池没有周期，也不凭空造一个
        self.assertEqual([pool["window_minutes"], pool["reset"]], [None, None])
        self.assertEqual(pool["detail"], "剩余 1,750 / 2,500 条")

    def test_hidden_window_disappears_and_flags_are_not_percentages(self):
        now = wall_clock()
        plan = {**PAID_PLAN, "hideDailyQuota": True, "weeklyRemainingPercent": 42,
                "weeklyResetAtUnix": in_future(now, days=2)}
        wins = self.by_id(self.fetch({store_key(): plan}, now - timedelta(minutes=1)))
        self.assertNotIn("devin-daily", wins)
        self.assertAlmostEqual(wins["devin-weekly"]["used_pct"], 58)

    def test_window_past_its_reset_is_dropped_instead_of_aged(self):
        now = wall_clock()
        plan = {**PAID_PLAN, "dailyResetAtUnix": in_future(now, hours=-1),
                "weeklyResetAtUnix": in_future(now, days=3)}
        wins = self.by_id(self.fetch({store_key(): plan}, now - timedelta(minutes=30)))
        self.assertNotIn("devin-daily", wins)  # 这个数字属于一个已经不存在的窗口
        self.assertIn("devin-weekly", wins)

    def test_snapshot_older_than_ten_minutes_is_stale_and_dated_by_launch(self):
        now = wall_clock()
        started = now - timedelta(hours=5)
        plan = {**PAID_PLAN, "dailyResetAtUnix": in_future(now, hours=2),
                "weeklyResetAtUnix": in_future(now, days=2)}
        result = self.fetch({store_key(): plan}, started)
        self.assertTrue(result["stale"])
        self.assertEqual(result["updated"], int(started.timestamp()))  # 落款是启动时刻，不是抓取时刻

    def test_day_old_snapshot_expires_and_hides_readings(self):
        now = wall_clock()
        plan = {**PAID_PLAN, "dailyResetAtUnix": in_future(now, days=9)}
        # 没有启动记录就没有可信的落款，读数不展示
        self.seed({store_key(): plan}, None)
        self.assertEqual(devin_quota._read(Context(env={})), {})
        log_dir = os.path.join(self.support_root, "Devin", "logs")
        old = (now - timedelta(hours=25)).replace(microsecond=0)
        os.makedirs(os.path.join(log_dir, old.strftime("%Y%m%dT%H%M%S")))
        self.assertEqual(devin_quota._read(Context(env={})),
                         {"status": "cache_expired", "updated": int(old.timestamp()), "source": "devin-app-cache"})
        # 落款在未来同样不可信
        ahead = (now + timedelta(hours=1)).replace(microsecond=0)
        os.makedirs(os.path.join(log_dir, ahead.strftime("%Y%m%dT%H%M%S")))
        self.assertEqual(devin_quota._read(Context(env={})), {})
    def test_unreadable_log_folder_names_are_not_launch_evidence(self):
        root = os.path.join(self.work, "support")
        for junk in ("not-a-stamp", "20261332T000000", "20260914T09200"):
            os.makedirs(os.path.join(root, "logs", junk))
        self.assertIsNone(devin_quota.last_launch(root))
        os.makedirs(os.path.join(root, "logs", "20260914T092003"))
        self.assertEqual(devin_quota.last_launch(root), datetime(2026, 9, 14, 9, 20, 3).astimezone())

    def test_with_two_accounts_the_longest_subscription_is_chosen(self):
        now = wall_clock()
        reset = in_future(now, hours=6)
        lapsed = {**PAID_PLAN, "planName": "Lapsed", "endTimestamp": 1000,
                  "dailyRemainingPercent": 10, "dailyResetAtUnix": reset}
        live = {**PAID_PLAN, "planName": "Team", "endTimestamp": 9_999_999_999_999,
                "dailyRemainingPercent": 80, "dailyResetAtUnix": reset}
        result = self.fetch({store_key("user-" + "a" * 32): lapsed, store_key("user-" + "b" * 32): live},
                            now - timedelta(minutes=1))
        self.assertEqual(result["plan"], "Devin Team")
        self.assertAlmostEqual(self.by_id(result)["devin-daily"]["used_pct"], 20)
        self.assertIn({"label": "本机账号", "value": "2 个", "secondary": "取订阅期最长的一个"},
                      result["details"])

    def test_windsurf_named_app_folder_is_read_as_well(self):
        now = wall_clock()
        plan = {**PAID_PLAN, "dailyResetAtUnix": in_future(now, hours=4)}
        result = self.fetch({store_key(): plan}, now - timedelta(minutes=1), app_dir="Windsurf")
        self.assertTrue(result["available"])

    def test_machine_without_devin_reports_a_clear_status(self):
        # 新采集器对"没装"给明确状态而不是空字典；读不到快照本身仍是空
        self.assertEqual(devin_quota._read(Context(env={})), {})
        self.assertEqual(devin_quota.fetch(Context(env={})), {"status": "desktop_cache_missing"})
    def test_quota_defaults_on_and_the_kill_switch_overrides(self):
        enabled = devin_quota.common.provider_enabled
        self.assertTrue(enabled(Context(env={}), "devin"))
        self.assertTrue(enabled(Context(env={"TOKEI_DEVIN_QUOTA": "1"}), "devin"))
        with mock.patch.object(devin_quota, "_read", side_effect=AssertionError("read while disabled")):
            self.assertEqual(devin_quota.fetch(Context(env={"TOKEI_DEVIN_QUOTA": "0"})), {})


class CliUsageTests(CollectorTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.db = self.path(".local", "share", "devin", "cli", "sessions.db")
        os.makedirs(os.path.dirname(self.db))

    def build(self, nodes, sessions=(), indexed=False):
        with closing(sqlite3.connect(self.db)) as conn:
            conn.execute("CREATE TABLE sessions (id TEXT PRIMARY KEY, model TEXT, working_directory TEXT, title TEXT)")
            conn.execute("""CREATE TABLE message_nodes (
                row_id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, node_id INTEGER NOT NULL,
                parent_node_id INTEGER, chat_message TEXT NOT NULL, created_at INTEGER NOT NULL)""")
            conn.executemany("INSERT INTO sessions VALUES (?, ?, '/tmp', 't')", list(sessions))
            for node_id, (sid, body, created) in enumerate(nodes, 1):
                conn.execute("INSERT INTO message_nodes (session_id, node_id, parent_node_id, chat_message, created_at) "
                             "VALUES (?, ?, NULL, ?, ?)", (sid, node_id, json.dumps(body), created))
            if indexed:
                conn.execute("ALTER TABLE sessions ADD COLUMN last_activity_at INTEGER")
                conn.execute("CREATE INDEX idx_message_nodes_session ON message_nodes(session_id)")
            conn.commit()
    @staticmethod  # 构造一条带用量的助手消息
    def reply(model, metrics, created=None):
        meta = {"generation_model": model, "metrics": metrics}
        if created:
            meta["created_at"] = created
        return {"role": "assistant", "metadata": meta}
    def scan(self):
        return devin.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_mirrored_sibling_nodes_count_one_turn_once(self):
        """message_nodes 是一片森林：同一次回复会写成两个兄弟节点，用量和时刻都一样，照单全收会翻倍。"""
        secs = epoch_of(2026, 12, 15, 9, 0)
        stamp = "2026-09-20T13:49:51.721142Z"  # 两个兄弟节点共用的 created_at
        twin = self.reply("claude-sonnet-4-5",
                          {"input_tokens": 17349, "output_tokens": 74, "cache_read_tokens": 12160,
                           "cache_creation_tokens": None}, created=stamp)
        # 时刻相同但用量不同，说明是两次真实调用，都得算
        distinct = self.reply("claude-sonnet-4-5",
                              {"input_tokens": 21, "output_tokens": 92, "cache_read_tokens": 29504,
                               "cache_creation_tokens": None}, created=stamp)
        self.build([("s1", twin, secs), ("s1", twin, secs), ("s1", distinct, secs)])
        parsed = devin.read_database(self.db, self.book)
        label = datetime.fromtimestamp(devin._epoch_seconds(stamp)).astimezone().date().isoformat()
        got = parsed[label]
        self.assertEqual([got["in"], got["out"], got["cr"]], [17349 + 21, 74 + 92, 12160 + 29504])

    def test_session_row_names_the_model_when_the_turn_does_not(self):
        secs = epoch_of(2026, 12, 15, 9, 0)
        anonymous = {"role": "assistant", "metadata": {"metrics": {"input_tokens": 100}}}
        self.build([("s1", anonymous, secs)], sessions=[("s1", "swe-1-6-slow")])
        parsed = devin.read_database(self.db, self.book)
        self.assertEqual(list(parsed["2026-12-15"]["models"]), ["swe-1-6-slow"])

    def test_metrics_split_into_fresh_input_cache_and_output(self):
        secs = epoch_of(2026, 12, 15, 9, 0)
        opus = "claude-opus-5-5"
        self.build([
            ("s1", self.reply(opus, {"input_tokens": 11486, "output_tokens": 254, "cache_read_tokens": 6450,
                                     "cache_creation_tokens": None}), secs),
            # 毫秒时间戳也认；消息自带的 created_at 优先
            ("s2", self.reply(opus, {"input_tokens": 10, "output_tokens": 2, "cache_read_tokens": 0,
                                     "cache_creation_tokens": 5}, created=secs * 1000), 0),
            ("s3", {"role": "user", "content": "hi"}, secs),                    # 没有 metrics，不是用量
            ("s4", self.reply(opus, {"input_tokens": 0, "output_tokens": 0}), secs),  # 全零不计
            ("s5", self.reply(opus, {"input_tokens": 99}), 0),  # 没有时间戳就跳过，不拿文件修改时间代替
        ])
        out = self.scan()
        today = out["ranges"]["today"]
        self.assertEqual([today[k] for k in ("in", "out", "cr", "cw")], [11496, 256, 6450, 5])
        self.assertEqual((today["reason"], today["sessions"]), (0, 2))
        self.assertEqual(out["days"]["2026-12-15"]["sessions"], ["s1", "s2"])

        rate = self.book.price("anthropic/claude-opus-5.5")
        want = (11496 * rate["in"] + 256 * rate["out"] + 6450 * rate["cache_read"] + 5 * rate["cache_write"]) / 1e6
        self.assertAlmostEqual(today["cost"], want, places=6)
        # 库文件签名没变就不该重扫
        with mock.patch.object(devin, "read_database", side_effect=AssertionError("rescanned")):
            self.assertEqual(self.scan()["ranges"]["today"], today)
    def test_effort_suffixed_models_keep_their_label_but_bill_at_the_base_rate(self):
        when = datetime(2026, 12, 15, 9, 0).astimezone().isoformat()
        triples = [
            ("claude-opus-5-5-xhigh", "anthropic/claude-opus-5.5-xhigh", "anthropic/claude-opus-5.5"),
            ("gemini-4-argon-high", "google/gemini-4-argon-high", "google/gemini-4-argon"),
            ("gemini-unlisted-high", "gemini-unlisted-high", None),
        ]
        self.build([("session", self.reply(raw, {"input_tokens": 1000000}, when), 1) for raw, _, _ in triples])
        by_id = {r["model_id"]: r for r in self.scan()["ranges"]["all"]["models"]}
        self.assertEqual(set(by_id), {ident for _, ident, _ in triples})
        for raw, ident, base in triples:
            row = by_id[ident]
            if base is None:
                self.assertEqual((row["name"], row["cost"], row["pin"]), (raw, 0, 0))
                continue
            self.assertTrue(row["name"].endswith(" · " + raw.rsplit("-", 1)[-1]))
            self.assertAlmostEqual(row["cost"], self.book.price(base)["in"])
            self.assertIsNone(row["pref"])

    def test_indexed_database_matches_plain_scan_and_tracks_edits(self):
        when = datetime(2026, 12, 15, 9, 0).astimezone().isoformat()
        secs = epoch_of(2026, 12, 15, 9, 0)
        nodes = [("a", self.reply(None, {"input_tokens": 10}, when), secs),
                 ("b", self.reply(None, {"input_tokens": 20}, when), secs)]
        self.build(nodes, sessions=[("a", "gemini-4-argon"), ("b", "claude-opus-5-5")], indexed=True)
        self.assertEqual(self.scan()["ranges"]["today"]["in"], 30)

        extra = self.reply(None, {"input_tokens": 30}, when)
        with closing(sqlite3.connect(self.db)) as conn, conn:
            conn.execute("INSERT INTO message_nodes VALUES (NULL, 'b', 3, NULL, ?, ?)", (json.dumps(extra), secs))
        self.assertEqual(self.scan()["ranges"]["today"]["in"], 60)
        with_index = devin.read_database(self.db, self.book)
        # 删掉索引走普通路径，数字必须一致（浮点求和顺序不同，费用只比到小数 12 位）
        with closing(sqlite3.connect(self.db)) as conn, conn:
            conn.execute("DROP INDEX idx_message_nodes_session")
        without_index = devin.read_database(self.db, self.book)
        self.assertEqual(set(with_index), set(without_index))
        for label, day in with_index.items():
            twin = without_index[label]
            self.assertAlmostEqual(day["cost"], twin["cost"], places=12)
            self.assertEqual({m: v["in"] for m, v in day["models"].items()},
                             {m: v["in"] for m, v in twin["models"].items()})
            for field in ("in", "out", "cr", "cw", "sessions", "hours"):
                self.assertEqual(day[field], twin[field], field)

        edited = self.reply(None, {"input_tokens": 40}, when)
        with closing(sqlite3.connect(self.db)) as conn, conn:
            conn.execute("UPDATE message_nodes SET chat_message = ? WHERE session_id = 'a'", (json.dumps(edited),))
        self.assertEqual(self.scan()["ranges"]["today"]["in"], 90)
    def test_database_lacking_the_message_table_reads_as_empty(self):
        with closing(sqlite3.connect(self.db)) as conn:
            conn.execute("CREATE TABLE sessions (id TEXT)")
            conn.commit()
        self.assertEqual(devin.read_database(self.db, self.book), {})
    def test_missing_cli_database_gives_zeroed_ranges(self):
        total = self.scan()["ranges"]["all"]
        self.assertEqual([total[k] for k in ("in", "out", "cr", "cw", "sessions")], [0] * 5)
if __name__ == '__main__':
    raise SystemExit(unittest.main())
