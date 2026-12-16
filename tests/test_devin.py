"""Devin 额度快照与 CLI 用量（新采集器 collector.quotas.devin / collector.tools.devin）。"""

import json
import os
import sqlite3
import sys
import unittest
from contextlib import closing
from datetime import datetime, timedelta
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector.quotas import devin as devin_quota  # noqa: E402
from collector.quotas.context import Context  # noqa: E402
from collector.tools import devin  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

PRO_PLAN = {
    "planName": "Pro",
    "billingStrategy": "quota",
    "isDevinUser": True,
    "duration": 29,
    "startTimestamp": 1789296110000,
    "endTimestamp": 1791888110000,
    # -1 是付费套餐表示「不适用」的写法，不是计数
    "remainingMessages": -1,
    "totalMessages": -1,
    "dailyRemainingPercent": 98,
    "weeklyRemainingPercent": 99,
    "overageBalanceMicros": 10000000,
    "hideDailyQuota": False,
    "hideWeeklyQuota": False,
    "isDevinFree": False,
    "accountIdentityText": "someone@example.com - My Team",
}

FREE_PLAN = {
    "planName": "Free",
    "isDevinUser": True,
    "startTimestamp": 0,
    "endTimestamp": 0,
    "remainingMessages": 1750,
    "totalMessages": 2500,
    "dailyRemainingPercent": 100,
    "weeklyRemainingPercent": 100,
    "overageBalanceMicros": 0,
    "isDevinFree": True,
}


def plan_key(account="user-" + "a" * 32):
    return f"windsurf.reactSettings.cachedPlanInfoData:{account}"


class DevinQuotaTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.library = self.path("Library", "Application Support")

    def write_store(self, rows, launched_at=None, folder="Devin"):
        support = os.path.join(self.library, folder)
        storage = os.path.join(support, "User", "globalStorage")
        os.makedirs(storage, exist_ok=True)
        with closing(sqlite3.connect(os.path.join(storage, "state.vscdb"))) as connection:
            connection.execute("CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value BLOB)")
            for key, plan in rows.items():
                connection.execute("INSERT INTO ItemTable VALUES (?, ?)", (key, json.dumps(plan)))
            connection.commit()
        if launched_at is not None:
            os.makedirs(os.path.join(support, "logs", launched_at.strftime("%Y%m%dT%H%M%S")))
        return support

    def quota(self, rows, launched_at, folder="Devin"):
        self.write_store(rows, launched_at, folder)
        return devin_quota.fetch(Context(env={}))

    def windows(self, quota):
        return {window["id"]: window for window in quota["windows"]}

    def test_paid_plan_draws_both_percentages_and_the_overage_balance(self):
        now = datetime.now().astimezone()
        plan = dict(PRO_PLAN)
        plan["dailyResetAtUnix"] = int((now + timedelta(hours=3)).timestamp())
        plan["weeklyResetAtUnix"] = int((now + timedelta(days=4)).timestamp())
        quota = self.quota({plan_key(): plan}, now - timedelta(minutes=2))

        self.assertTrue(quota["available"])
        self.assertEqual(quota["plan"], "Devin Pro")
        self.assertEqual(quota["source"], "devin-app-cache")
        self.assertFalse(quota["stale"])
        windows = self.windows(quota)
        # 保存的是「剩余」，卡片画的是「已用」，只反转一次
        self.assertAlmostEqual(windows["devin-daily"]["used_pct"], 2)
        self.assertAlmostEqual(windows["devin-weekly"]["used_pct"], 1)
        self.assertEqual(windows["devin-daily"]["window_minutes"], 1440)
        self.assertEqual(windows["devin-weekly"]["window_minutes"], 10080)
        self.assertEqual(windows["devin-daily"]["reset"], plan["dailyResetAtUnix"])
        # -1 不是计数，不画消息额度
        self.assertNotIn("devin-messages", windows)
        self.assertEqual(quota["details"], [{"label": "超额余额", "value": "$10.00"}])
        # 这一行自带的人类可读账号，比键里那串 user-<32 hex> 有用
        self.assertEqual(quota["account"], "someone@example.com - My Team")

    def test_a_row_without_an_identity_shows_no_account(self):
        now = datetime.now().astimezone()
        plan = dict(PRO_PLAN, dailyResetAtUnix=int((now + timedelta(hours=2)).timestamp()))
        plan.pop("accountIdentityText")
        # 不拿键里那串 id 顶上
        self.assertIsNone(self.quota({plan_key(): plan}, now - timedelta(minutes=1))["account"])

    def test_free_plan_draws_its_message_pool(self):
        now = datetime.now().astimezone()
        window = self.windows(self.quota({plan_key(): FREE_PLAN}, now - timedelta(minutes=1)))["devin-messages"]
        self.assertAlmostEqual(window["used_pct"], 30)
        # 消息池没有周期，也不编一个出来
        self.assertIsNone(window["window_minutes"])
        self.assertIsNone(window["reset"])
        self.assertEqual(window["detail"], "剩余 1,750 / 2,500 条")

    def test_hidden_window_is_dropped_and_booleans_are_not_percentages(self):
        now = datetime.now().astimezone()
        plan = dict(PRO_PLAN, hideDailyQuota=True, weeklyRemainingPercent=42)
        plan["weeklyResetAtUnix"] = int((now + timedelta(days=2)).timestamp())
        windows = self.windows(self.quota({plan_key(): plan}, now - timedelta(minutes=1)))
        self.assertNotIn("devin-daily", windows)
        self.assertAlmostEqual(windows["devin-weekly"]["used_pct"], 58)

    def test_a_window_whose_reset_has_passed_is_dropped_not_aged(self):
        now = datetime.now().astimezone()
        plan = dict(PRO_PLAN)
        plan["dailyResetAtUnix"] = int((now - timedelta(hours=1)).timestamp())
        plan["weeklyResetAtUnix"] = int((now + timedelta(days=3)).timestamp())
        windows = self.windows(self.quota({plan_key(): plan}, now - timedelta(minutes=30)))
        # 那个数字属于一个已经不存在的窗口
        self.assertNotIn("devin-daily", windows)
        self.assertIn("devin-weekly", windows)

    def test_a_snapshot_past_ten_minutes_is_stale_and_stamped_with_the_launch(self):
        now = datetime.now().astimezone()
        launched = now - timedelta(hours=5)
        plan = dict(PRO_PLAN)
        plan["dailyResetAtUnix"] = int((now + timedelta(hours=2)).timestamp())
        plan["weeklyResetAtUnix"] = int((now + timedelta(days=2)).timestamp())
        quota = self.quota({plan_key(): plan}, launched)
        self.assertTrue(quota["stale"])
        # 落款是那次启动，不是抓取时刻
        self.assertEqual(quota["updated"], int(launched.timestamp()))

    def test_day_old_snapshot_is_marked_expired_without_quota_readings(self):
        now = datetime.now().astimezone()
        plan = dict(PRO_PLAN, dailyResetAtUnix=int((now + timedelta(days=9)).timestamp()))
        # 没有启动记录：没有可信落款，不展示读数
        self.write_store({plan_key(): plan}, None)
        self.assertEqual(devin_quota._read(Context(env={})), {})
        launched = (now - timedelta(hours=25)).replace(microsecond=0)
        os.makedirs(os.path.join(self.library, "Devin", "logs", launched.strftime("%Y%m%dT%H%M%S")))
        self.assertEqual(devin_quota._read(Context(env={})), {
            "status": "cache_expired", "updated": int(launched.timestamp()), "source": "devin-app-cache"})
        # 未来的落款同样不可信
        future = (now + timedelta(hours=1)).replace(microsecond=0)
        os.makedirs(os.path.join(self.library, "Devin", "logs", future.strftime("%Y%m%dT%H%M%S")))
        self.assertEqual(devin_quota._read(Context(env={})), {})

    def test_an_unparseable_log_directory_carries_no_launch_evidence(self):
        support = os.path.join(self.work, "support")
        for name in ("not-a-stamp", "20261332T000000", "20260914T09200"):
            os.makedirs(os.path.join(support, "logs", name))
        self.assertIsNone(devin_quota.last_launch(support))
        os.makedirs(os.path.join(support, "logs", "20260914T092003"))
        self.assertEqual(devin_quota.last_launch(support), datetime(2026, 9, 14, 9, 20, 3).astimezone())

    def test_two_accounts_resolve_to_the_longest_running_subscription(self):
        now = datetime.now().astimezone()
        reset = int((now + timedelta(hours=6)).timestamp())
        lapsed = dict(PRO_PLAN, planName="Lapsed", endTimestamp=1000, dailyRemainingPercent=10, dailyResetAtUnix=reset)
        active = dict(PRO_PLAN, planName="Team", endTimestamp=9_999_999_999_999,
                      dailyRemainingPercent=80, dailyResetAtUnix=reset)
        quota = self.quota({plan_key("user-" + "a" * 32): lapsed, plan_key("user-" + "b" * 32): active},
                           now - timedelta(minutes=1))
        self.assertEqual(quota["plan"], "Devin Team")
        self.assertAlmostEqual(self.windows(quota)["devin-daily"]["used_pct"], 20)
        self.assertIn({"label": "本机账号", "value": "2 个", "secondary": "取订阅期最长的一个"}, quota["details"])

    def test_the_renamed_windsurf_directory_is_read_too(self):
        now = datetime.now().astimezone()
        plan = dict(PRO_PLAN, dailyResetAtUnix=int((now + timedelta(hours=4)).timestamp()))
        quota = self.quota({plan_key(): plan}, now - timedelta(minutes=1), folder="Windsurf")
        self.assertTrue(quota["available"])

    def test_a_machine_that_never_ran_devin_reports_nothing(self):
        # 新采集器对「没装」给出明确的状态，而不是空字典；读不到快照本身仍是空
        self.assertEqual(devin_quota._read(Context(env={})), {})
        self.assertEqual(devin_quota.fetch(Context(env={})), {"status": "desktop_cache_missing"})

    def test_the_quota_is_on_by_default_and_the_kill_switch_wins(self):
        self.assertTrue(devin_quota.common.provider_enabled(Context(env={}), "devin"))
        off = Context(env={"TOKEI_DEVIN_QUOTA": "0"})
        self.assertTrue(devin_quota.common.provider_enabled(Context(env={"TOKEI_DEVIN_QUOTA": "1"}), "devin"))
        with mock.patch.object(devin_quota, "_read", side_effect=AssertionError("read while disabled")):
            self.assertEqual(devin_quota.fetch(off), {})


class DevinCLIUsageTests(CollectorTestCase):
    def setUp(self):
        super().setUp()
        self.db = self.path(".local", "share", "devin", "cli", "sessions.db")
        os.makedirs(os.path.dirname(self.db))

    def create_db(self, rows, sessions=(), indexed=False):
        with closing(sqlite3.connect(self.db)) as connection:
            connection.execute("CREATE TABLE sessions (id TEXT PRIMARY KEY, "
                               "model TEXT, working_directory TEXT, title TEXT)")
            connection.execute("CREATE TABLE message_nodes ("
                               "row_id INTEGER PRIMARY KEY AUTOINCREMENT, "
                               "session_id TEXT NOT NULL, node_id INTEGER NOT NULL, "
                               "parent_node_id INTEGER, chat_message TEXT NOT NULL, "
                               "created_at INTEGER NOT NULL)")
            for session_id, model in sessions:
                connection.execute("INSERT INTO sessions VALUES (?, ?, ?, ?)", (session_id, model, "/tmp", "t"))
            for node_id, (session, message, created) in enumerate(rows, start=1):
                connection.execute(
                    "INSERT INTO message_nodes (session_id, node_id, parent_node_id, chat_message, created_at) "
                    "VALUES (?, ?, ?, ?, ?)", (session, node_id, None, json.dumps(message), created))
            if indexed:
                connection.execute("ALTER TABLE sessions ADD COLUMN last_activity_at INTEGER")
                connection.execute("CREATE INDEX idx_message_nodes_session ON message_nodes(session_id)")
            connection.commit()

    @staticmethod
    def assistant(model, metrics, created=None):
        metadata = {"generation_model": model, "metrics": metrics}
        if created is not None:
            metadata["created_at"] = created
        return {"role": "assistant", "metadata": metadata}

    def scan(self):
        return devin.scan(self.book, self.ranges, cache_dir=self.cache)

    def test_sibling_nodes_mirroring_one_turn_are_counted_once(self):
        """message_nodes 是森林：同一次回复会写进两个兄弟节点，用量与时刻完全一致；照单全收会翻倍。"""
        seconds = int(datetime(2026, 12, 15, 9, 0).astimezone().timestamp())
        stamp = "2026-09-20T13:49:51.721142Z"
        turn = self.assistant("claude-sonnet-4-5", {
            "input_tokens": 17349, "output_tokens": 74, "cache_read_tokens": 12160, "cache_creation_tokens": None,
        }, created=stamp)
        # 同一时刻但用量不同 = 两次真实调用，都要计
        other = self.assistant("claude-sonnet-4-5", {
            "input_tokens": 21, "output_tokens": 92, "cache_read_tokens": 29504, "cache_creation_tokens": None,
        }, created=stamp)
        self.create_db([("s1", turn, seconds), ("s1", turn, seconds), ("s1", other, seconds)])
        days = devin.read_database(self.db, self.book)
        day = days[datetime.fromtimestamp(devin._epoch_seconds(stamp)).astimezone().date().isoformat()]
        self.assertEqual((day["in"], day["out"], day["cr"]), (17370, 166, 41664))

    def test_the_session_table_supplies_the_model_when_the_turn_names_none(self):
        seconds = int(datetime(2026, 12, 15, 9, 0).astimezone().timestamp())
        turn = {"role": "assistant", "metadata": {"metrics": {"input_tokens": 100}}}
        self.create_db([("s1", turn, seconds)], sessions=[("s1", "swe-1-6-slow")])
        days = devin.read_database(self.db, self.book)
        self.assertEqual(list(days["2026-12-15"]["models"]), ["swe-1-6-slow"])

    def test_assistant_metrics_split_into_fresh_input_cache_and_output(self):
        seconds = int(datetime(2026, 12, 15, 9, 0).astimezone().timestamp())
        self.create_db([
            ("s1", self.assistant("claude-opus-5-5", {
                "input_tokens": 11486, "output_tokens": 254,
                "cache_read_tokens": 6450, "cache_creation_tokens": None}), seconds),
            # 毫秒时间戳同样认；元数据自带的 created_at 优先
            ("s2", self.assistant("claude-opus-5-5", {
                "input_tokens": 10, "output_tokens": 2,
                "cache_read_tokens": 0, "cache_creation_tokens": 5}, created=seconds * 1000), 0),
            # 没有 metrics 的消息不是用量
            ("s3", {"role": "user", "content": "hi"}, seconds),
            # 全零不计
            ("s4", self.assistant("claude-opus-5-5", {"input_tokens": 0, "output_tokens": 0}), seconds),
            # 没有时间戳的消息跳过，不拿文件修改时间顶替
            ("s5", self.assistant("claude-opus-5-5", {"input_tokens": 99}), 0),
        ])
        result = self.scan()
        today = result["ranges"]["today"]
        self.assertEqual((today["in"], today["out"], today["cr"], today["cw"]), (11496, 256, 6450, 5))
        self.assertEqual(today["reason"], 0)
        self.assertEqual(today["sessions"], 2)
        self.assertEqual(result["days"]["2026-12-15"]["sessions"], ["s1", "s2"])

        price = self.book.price("anthropic/claude-opus-5.5")
        expected = (11496 * price["in"] + 256 * price["out"]
                    + 6450 * price["cache_read"] + 5 * price["cache_write"]) / 1_000_000
        self.assertAlmostEqual(today["cost"], expected, places=6)
        # 签名没变就不重扫
        with mock.patch.object(devin, "read_database", side_effect=AssertionError("rescanned")):
            self.assertEqual(self.scan()["ranges"]["today"], today)

    def test_reasoning_variants_keep_their_name_and_use_the_exact_base_price(self):
        created = datetime(2026, 12, 15, 9, 0).astimezone().isoformat()
        entries = [
            ("claude-opus-5-5-xhigh", "anthropic/claude-opus-5.5-xhigh", "anthropic/claude-opus-5.5"),
            ("gemini-4-argon-high", "google/gemini-4-argon-high", "google/gemini-4-argon"),
            ("gemini-unlisted-high", "gemini-unlisted-high", None),
        ]
        self.create_db([("session", self.assistant(raw, {"input_tokens": 1000000}, created), 1)
                        for raw, _, _ in entries])
        rows = {row["model_id"]: row for row in self.scan()["ranges"]["all"]["models"]}
        self.assertEqual(set(rows), {identity for _, identity, _ in entries})
        for raw, identity, base in entries:
            row = rows[identity]
            if base:
                self.assertTrue(row["name"].endswith(" · " + raw.rsplit("-", 1)[-1]))
                self.assertAlmostEqual(row["cost"], self.book.price(base)["in"])
                self.assertIsNone(row["pref"])
            else:
                self.assertEqual(row["name"], raw)
                self.assertEqual(row["cost"], 0)
                self.assertEqual(row["pin"], 0)

    def test_indexed_devin_sessions_match_the_plain_scan_and_pick_up_edits(self):
        created = datetime(2026, 12, 15, 9, 0).astimezone().isoformat()
        epoch = int(datetime(2026, 12, 15, 9, 0).astimezone().timestamp())
        first = self.assistant(None, {"input_tokens": 10}, created)
        second = self.assistant(None, {"input_tokens": 20}, created)
        self.create_db([("a", first, epoch), ("b", second, epoch)],
                       sessions=[("a", "gemini-4-argon"), ("b", "claude-opus-5-5")], indexed=True)
        self.assertEqual(self.scan()["ranges"]["today"]["in"], 30)

        appended = self.assistant(None, {"input_tokens": 30}, created)
        with closing(sqlite3.connect(self.db)) as conn, conn:
            conn.execute("INSERT INTO message_nodes VALUES (NULL, 'b', 3, NULL, ?, ?)",
                         (json.dumps(appended), epoch))
        self.assertEqual(self.scan()["ranges"]["today"]["in"], 60)
        indexed_days = devin.read_database(self.db, self.book)
        # 去掉索引走普通路径，数字必须一致（浮点相加顺序不同，成本只比到 12 位）
        with closing(sqlite3.connect(self.db)) as conn, conn:
            conn.execute("DROP INDEX idx_message_nodes_session")
        plain_days = devin.read_database(self.db, self.book)
        self.assertEqual(set(indexed_days), set(plain_days))
        for key, day in indexed_days.items():
            self.assertAlmostEqual(day["cost"], plain_days[key]["cost"], places=12)
            for field in ("in", "out", "cr", "cw", "models", "sessions", "hours"):
                if field == "models":
                    self.assertEqual({m: v["in"] for m, v in day[field].items()},
                                     {m: v["in"] for m, v in plain_days[key][field].items()})
                else:
                    self.assertEqual(day[field], plain_days[key][field])

        amended = self.assistant(None, {"input_tokens": 40}, created)
        with closing(sqlite3.connect(self.db)) as conn, conn:
            conn.execute("UPDATE message_nodes SET chat_message = ? WHERE session_id = 'a'", (json.dumps(amended),))
        self.assertEqual(self.scan()["ranges"]["today"]["in"], 90)

    def test_a_store_without_the_message_table_is_empty_not_an_error(self):
        with closing(sqlite3.connect(self.db)) as connection:
            connection.execute("CREATE TABLE sessions (id TEXT)")
            connection.commit()
        self.assertEqual(devin.read_database(self.db, self.book), {})

    def test_no_cli_database_reports_empty_ranges(self):
        result = self.scan()
        total = result["ranges"]["all"]
        self.assertEqual((total["in"], total["out"], total["cr"], total["cw"], total["sessions"]), (0, 0, 0, 0, 0))


if __name__ == "__main__":
    unittest.main()
