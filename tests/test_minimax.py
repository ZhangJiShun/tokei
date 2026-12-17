"""MiniMax 采集与额度（collector.tools.minimax / collector.quotas.minimax）。"""
import datetime as dt
import json
import os
import pathlib
import sqlite3
import sys
import unittest
import unittest.mock as mock
from contextlib import closing

HERE = os.path.dirname(os.path.abspath(__file__))
for candidate in (os.path.join(HERE, "collector"), os.path.dirname(HERE)):
    if candidate not in sys.path:
        sys.path.insert(0, candidate)

from collector import sync  # noqa: E402
from collector.core.cache import ToolCache  # noqa: E402
from collector.core.models import display_name  # noqa: E402
from collector.core.pricing import PriceBook  # noqa: E402
from collector.quotas import minimax as minimax_quota  # noqa: E402
from collector.quotas.context import Context  # noqa: E402
from collector.tools import minimax  # noqa: E402
from rewrite_support import CollectorTestCase  # noqa: E402

M3 = "minimax/minimax-m3"
M27 = "minimax/minimax-m2.7"
SEPT_28 = "2026-09-28"


def log_line(session_id, turn_id, model) -> str:
    fields = {"session_id": session_id, "turn_id": turn_id, "provider": "minimax",
              "model": model, "response_status": 200}  # 与真实日志字段一致
    return "[16:20:26.013] INFO: [] llm_response_identifiers %s\n" % json.dumps(fields)


def price(rate_in, rate_out):
    return {"in": rate_in, "out": rate_out, "cache_read": rate_in / 5,
            "cache_write": rate_in * 1.25}


def minimax_book():
    """价目表里有 M3 和 M2.7；highspeed 走内置的官方价。"""
    listed = {M3: price(0.3, 1.2), M27: price(0.3, 1.2)}
    return PriceBook(catalog={"models": listed}, overrides={}, official={})


class MiniMaxHome(object):
    # 目录布局照抄真实安装
    """最小化的 ~/.minimax/v2：sqlite/runtime-state.sqlite 加 observability/logs。"""

    def __init__(self, root) -> None:
        self.root = pathlib.Path(root)
        self.logs = self.root.joinpath("observability", "logs")
        self.logs.mkdir(parents=True, exist_ok=False)
        self.db = self.root.joinpath("sqlite", "runtime-state.sqlite")
        self.db.parent.mkdir(parents=True)
        with closing(sqlite3.connect(self.db)) as conn, conn:
            conn.execute("""CREATE TABLE local_runtime_token_usage (
                id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL,
                agent_name TEXT NOT NULL, framework_type TEXT NOT NULL, turn_id TEXT,
                model TEXT, ts INTEGER NOT NULL, input_tokens INTEGER NOT NULL,
                output_tokens INTEGER NOT NULL, reasoning_tokens INTEGER NOT NULL,
                cache_read_tokens INTEGER NOT NULL, cache_write_tokens INTEGER NOT NULL,
                cost_usd REAL, raw TEXT)""")
            conn.execute("""CREATE TABLE local_runtime_sessions (
                session_id TEXT PRIMARY KEY, record_json TEXT NOT NULL,
                updated_at_ms INTEGER NOT NULL, workspace_dir TEXT,
                project_workspace_dir TEXT, is_default_workspace INTEGER)""")

    def session(self, session_id, workdir, is_default=0) -> None:
        with closing(sqlite3.connect(self.db)) as conn, conn:
            conn.execute("INSERT INTO local_runtime_sessions VALUES (?, '{}', 0, ?, ?, ?)",
                         (session_id, workdir, workdir, is_default))

    def usage(self, session_id, turn_id, *, ts, inp=100, out=10, cr=0, cw=0, reasoning=0,
              model=None, total=None):
        grand = inp + out + cr + cw if total is None else total
        raw = {"input": inp, "output": out, "cacheRead": cr, "cacheWrite": cw, "totalTokens": grand}
        columns = ("session_id, agent_name, framework_type, turn_id, model, ts, input_tokens, "
                   "output_tokens, reasoning_tokens, cache_read_tokens, cache_write_tokens, "
                   "cost_usd, raw")
        with closing(sqlite3.connect(self.db)) as conn, conn:
            conn.execute("INSERT INTO local_runtime_token_usage (%s) "
                         "VALUES (?, 'mavis', 'pi-agent', ?, ?, ?, ?, ?, ?, ?, ?, 0, ?)" % columns,
                         (session_id, turn_id, model, ts, inp, out, reasoning, cr, cw,
                          json.dumps(raw)))

    def log(self, name, text) -> None:
        with open(self.logs / name, "a", encoding="utf-8") as fh:
            fh.write(text)


def epoch_ms(year=2026, month=9, day=28, hour=16) -> int:
    return int(dt.datetime(year, month, day, hour).timestamp() * 1000)


def fresh_state(pending=None, runs=None, through=0):
    return {"logs": {}, "pending": {**(pending or {})}, "runs": [*(runs or [])],
            "through": through}


def total(day):
    return sum(day[key] for key in ("in", "out", "cr", "cw", "reason"))


class MiniMaxLogTests(CollectorTestCase):
    def test_log_is_read_incrementally_and_an_unfinished_line_waits(self):
        home = MiniMaxHome(self.path("v2"))
        unrelated = '[16:21:00.000] INFO: [] unrelated {"turn_id":"x"}\n'
        unfinished = log_line("s1", "t2", "MiniMax-M3").rstrip("\n")
        home.log("runtime-2026092816.log", log_line("s1", "t1", "MiniMax-M3") + unrelated + unfinished)
        offsets, pending = {}, {}
        learned = minimax.learn_turn_models(str(home.logs), offsets, pending, now=1)
        self.assertEqual(1, learned)
        self.assertEqual({"t1"}, set(pending), "只认 llm_response_identifiers，没写完的半行不读")

        home.log("runtime-2026092816.log", "\n")
        learned = minimax.learn_turn_models(str(home.logs), offsets, pending, now=2)
        self.assertEqual(1, learned, "只读新增的部分，t1 不会被重复认一次")
        self.assertEqual(["MiniMax-M3", 2], pending["t2"])

    def test_rotated_log_is_forgotten_and_a_shrunken_one_is_reread(self):
        home = MiniMaxHome(self.path("v2"))
        first = home.logs / "runtime-2026092816.log"
        second = home.logs / "runtime-2026092817.log"
        home.log(first.name, log_line("s1", "t1", "MiniMax-M3"))
        offsets, pending = {}, {}
        minimax.learn_turn_models(str(home.logs), offsets, pending, now=1)
        first.unlink()
        home.log(second.name, log_line("s1", "t2", "MiniMax-M3") * 3)
        minimax.learn_turn_models(str(home.logs), offsets, pending, now=1)
        self.assertEqual({second.name}, set(offsets))

        second.write_text(log_line("s1", "t3", "MiniMax-M2.7"), encoding="utf-8")
        minimax.learn_turn_models(str(home.logs), offsets, pending, now=1)
        self.assertIn("t3", pending, "文件变短说明被重写过，要从头再读")


class MiniMaxDatabaseTests(CollectorTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.book = minimax_book()
        self.store = MiniMaxHome(self.path("v2"))

    def read(self, state):
        return minimax.read_database(str(self.store.db), state, self.book)

    def test_four_token_buckets_with_model_taken_from_the_log(self):
        self.store.usage("s1", "t1", ts=epoch_ms(), inp=9124, out=690, cr=128)
        state = fresh_state({"t1": ["MiniMax-M3", 0]})
        day = self.read(state)[SEPT_28]
        self.assertEqual((9124, 690, 128, 0), (day["in"], day["out"], day["cr"], day["cw"]))
        self.assertEqual(9942, total(day), "要和 raw.totalTokens 对得上")
        self.assertEqual([M3], list(day["models"]))
        self.assertGreater(day["cost"], 0, "按 MiniMax-M3 的价格折算")
        self.assertEqual({}, state["pending"], "对上号的轮次不再挂起")
        self.assertEqual(([[1, "MiniMax-M3"]], 1), (state["runs"], state["through"]))

    def test_log_rotation_does_not_lose_models_already_matched(self):
        """按小时轮转的日志被删掉以后，之前对上的模型不能跟着丢。"""
        for turn in ("t1", "t2"):
            self.store.usage("s1", turn, ts=epoch_ms())
        state = fresh_state({"t1": ["MiniMax-M3", 0], "t2": ["MiniMax-M2.7", 0]})
        self.read(state)
        self.store.usage("s1", "t3", ts=epoch_ms())
        state["pending"] = {"t3": ["MiniMax-M2.7", 0]}
        by_model = self.read(state)[SEPT_28]["models"]
        self.assertEqual(100, by_model[M3]["in"])
        self.assertEqual(200, by_model[M27]["in"])
        self.assertEqual([[1, "MiniMax-M3"], [2, "MiniMax-M2.7"]], state["runs"], "按行号区间压缩")
        self.assertEqual(3, state["through"])

    def test_session_level_guess_is_displayed_but_not_kept_as_proof(self):
        for turn in ("t1", "t2"):
            self.store.usage("s1", turn, ts=epoch_ms())
        state = fresh_state({"t1": ["MiniMax-M3", 0]})
        days = self.read(state)
        self.assertEqual(200, days[SEPT_28]["models"][M3]["in"])
        self.assertEqual([[1, "MiniMax-M3"], [2, None]], state["runs"])

    def test_rebuilt_database_drops_the_old_row_runs(self):
        self.store.usage("s1", "t1", ts=epoch_ms())
        state = fresh_state(runs=[[1, "MiniMax-M3"], [5, "MiniMax-M2.7"]], through=9)
        days = self.read(state)
        self.assertEqual(["minimax"], list(days[SEPT_28]["models"]))
        self.assertEqual(([[1, None]], 1), (state["runs"], state["through"]))

    def test_scratch_workspaces_are_not_projects(self):
        scratch = os.path.join(self.home, ".minimax", "sessions", "s1", "workspace")
        agent_dir = os.path.join(self.home, ".minimax-agent-cn", "projects")
        self.store.session("s1", scratch, is_default=1)
        self.store.session("s2", agent_dir)
        self.store.session("s3", "/work/tokei")
        for name in ("s1", "s2", "s3"):
            self.store.usage(name, "t-" + name, ts=epoch_ms())
        day = self.read(fresh_state())[SEPT_28]
        self.assertEqual(["/work/tokei"], list(day.get("projects", {})))
        self.assertEqual(["s3"], day["projects"]["/work/tokei"]["sessions"])
        self.assertEqual(["s1", "s2", "s3"], day["sessions"], "会话数照常统计")

    def test_reasoning_is_added_only_when_raw_total_shows_it_is_separate(self):
        self.store.usage("s1", "t1", ts=epoch_ms(), inp=100, out=10, reasoning=5)
        self.store.usage("s1", "t2", ts=epoch_ms(), inp=100, out=10, reasoning=5, total=115)
        day = self.read(fresh_state())[SEPT_28]
        self.assertEqual(5, day["reason"])
        self.assertEqual(225, total(day))

    def test_database_without_usage_table_reads_as_empty(self):
        blank = self.path("empty.sqlite")
        sqlite3.connect(blank).close()
        state = fresh_state()
        self.assertEqual({}, minimax.read_database(blank, state, self.book))
        self.assertEqual(([], 0), (state["runs"], state["through"]))


class MiniMaxScanTests(CollectorTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.book = minimax_book()

    def scan(self):
        return minimax.scan(self.book, self.ranges, cache_dir=self.cache)

    def stored_cache(self):
        return ToolCache(minimax.TOOL, minimax.RULES_VERSION, self.cache,
                         valid_entry=minimax.valid_entry).load()

    def models_today(self, result):
        return [m["model_id"] for m in result["ranges"]["today"]["models"]]

    def home_with_db(self):
        home = MiniMaxHome(self.path("v2"))
        os.environ["TOKEI_MINIMAX_DB"] = str(home.db)
        return home

    def test_model_is_filled_in_when_the_log_arrives_after_the_row(self):
        home = self.home_with_db()
        home.usage("s1", "t1", ts=epoch_ms(2026, 12, 15, 9))
        self.assertEqual(["minimax"], self.models_today(self.scan()))

        home.log("runtime-2026121509.log", log_line("s1", "t1", "MiniMax-M3"))
        result = self.scan()
        record = next(iter(self.stored_cache().files.values()))
        self.assertEqual([M3], self.models_today(result))
        self.assertEqual({}, record["pending"], "对上的 turn 已固化进 runs，不再暂存")
        self.assertEqual([[1, "MiniMax-M3"]], record["runs"])

    def test_cache_entry_without_daily_figures_keeps_evidence_from_rotated_logs(self):
        home = self.home_with_db()
        home.usage("s1", "t1", ts=epoch_ms(2026, 12, 15, 9))
        # 证据是以前从已轮转的日志里攒的；这条缓存还没有算好的逐日用量，要重读但不能丢证据
        seeded = self.stored_cache()
        seeded.put(os.path.realpath(home.db), {"logs": {}, "pending": {}, "through": 1,
                                               "runs": [[1, "MiniMax-M3"]], "days": None})
        seeded.save()
        self.assertEqual([M3], self.models_today(self.scan()))

    def test_missing_database_gives_empty_ranges(self):
        os.environ["TOKEI_MINIMAX_DB"] = self.path("missing.sqlite")
        result = self.scan()
        self.assertEqual(0, total(result["ranges"]["all"]))
        self.assertEqual({}, result["days"])

    def test_minimax_usage_is_attributed_to_projects(self):
        home = self.home_with_db()
        home.session("s1", "/work/tokei")
        home.usage("s1", "t1", ts=epoch_ms(2026, 12, 15, 9))
        per_day = self.scan()["project_usage_days"]
        self.assertEqual(["/work/tokei"], list(per_day["2026-12-15"]))

    def test_display_names_and_price_lookup_for_minimax_models(self):
        self.assertEqual("MiniMax M3", display_name(M3))
        self.assertEqual("MiniMax M2.7 Highspeed", display_name("MiniMax-M2.7-highspeed"))
        self.assertEqual(M3, self.book.pricing_id("MiniMax-M3"))
        # highspeed 用 MiniMax 官方的按量价（OpenRouter 没收录）
        self.assertEqual("minimax/minimax-m2.7-highspeed",
                         self.book.pricing_id("MiniMax-M2.7-highspeed"))
        self.assertEqual(0.6, self.book.price("MiniMax-M2.7-highspeed")["in"])
        # 还没公开定价的预览版，沿用同系列上一个版本（M3）的价；价目表里只有 M3 时也一样
        m3_only = PriceBook(catalog={"models": {M3: price(0.3, 1.2)}}, overrides={}, official={})
        self.assertEqual(M3, m3_only.pricing_id("MiniMax-M3.1-Flash-Preview"))


class MiniMaxQuotaTests(CollectorTestCase):
    NOW = 1_790_000_000

    def ctx(self, **env):
        return Context(env=dict(env))

    def enabled(self, **env):
        return self.ctx(TOKEI_MINIMAX_QUOTA="1", **env)

    def windows(self, answer):
        parsed = minimax_quota.normalize(answer, self.NOW, "cn")
        return {w["id"]: w for w in parsed["windows"]}

    def test_remaining_percent_fields(self):
        row = {"model_name": "general",
               "current_interval_remaining_percent": 70, "end_time": 1_790_003_600_000,
               "current_weekly_remaining_percent": 95, "weekly_end_time": 1_790_500_000_000,
               "interval_boost_permille": 1500}
        got = self.windows({"model_remains": [row]})
        five_hour = got["minimax-5h"]
        self.assertEqual((30, 1_790_003_600, 300),
                         (five_hour["used_pct"], five_hour["reset"], five_hour["window_minutes"]))
        self.assertEqual(5, got["minimax-weekly"]["used_pct"])

    def test_used_and_boosted_total_as_percent_strings(self):
        row = {"model_name": "general",
               "current_interval_used_percent": "75%", "current_interval_total_percent": "150%",
               "current_weekly_used_percent": "10", "current_weekly_total_percent": ""}
        got = self.windows({"model_remains": [row]})
        self.assertEqual(50, got["minimax-5h"]["used_pct"], "赠送后总额是 150%")
        self.assertEqual(10, got["minimax-weekly"]["used_pct"])

    def test_usage_count_field_actually_holds_the_remaining_count(self):
        """官方字段叫 usage_count，桌面端的解析实测它其实是「剩余」次数。"""
        row = {"model_name": "MiniMax-M2", "current_interval_total_count": 1500,
               "current_interval_usage_count": 1200, "remains_time": 3_600_000}
        window = self.windows({"model_remains": [row]})["minimax-5h"]
        self.assertEqual(20, window["used_pct"])
        self.assertEqual("300/1,500 次", window["detail"])
        self.assertEqual(1_790_003_600, window["reset"])

    def test_unlimited_plan_and_separate_video_pool(self):
        video = {"model_name": "video-01", "current_interval_total_count": 10,
                 "current_interval_usage_count": 4}
        unlimited = {"model_name": "general", "current_interval_status": 3,
                     "current_weekly_status": 3}
        got = self.windows({"model_remains": [video, unlimited]})
        self.assertEqual(0, got["minimax-5h"]["used_pct"])
        self.assertEqual("不限量", got["minimax-5h"]["detail"])
        self.assertEqual(60, got["minimax-video"]["used_pct"])

    def test_empty_answer_means_unavailable(self):
        parsed = minimax_quota.normalize({"model_remains": []}, self.NOW, "cn")
        self.assertFalse(parsed["available"])

    def test_query_needs_both_the_opt_in_and_a_key(self):
        with mock.patch.object(minimax_quota.common, "json_request") as request:
            no_opt_in = self.ctx(TOKEI_MINIMAX_API_KEY="sk-cp-test")
            self.assertEqual({}, minimax_quota.fetch(no_opt_in))
            self.assertEqual({}, minimax_quota.fetch(self.enabled()))
        self.assertEqual(0, request.call_count)

    def test_key_for_the_other_region_is_tried_there_next(self):
        urls = []

        def fake_request(ctx, url, headers=None, timeout=None, **_):
            urls.append(url)
            self.assertEqual({"Authorization": "Bearer sk-cp-test"}, headers)
            if url.count("minimaxi.com"):
                missing = {"status_code": 1004, "status_msg": "cookie is missing"}
                return {"base_resp": missing}
            row = {"model_name": "general", "current_interval_remaining_percent": 40}
            return {"model_remains": [row], "base_resp": {"status_code": 0}}

        ctx = self.enabled(TOKEI_MINIMAX_API_KEY="sk-cp-test")
        with mock.patch.object(minimax_quota.common, "json_request", side_effect=fake_request):
            first = minimax_quota.fetch(ctx)
            self.assertEqual("global", first["region"])
            self.assertEqual(60, first["windows"][0]["used_pct"])
            self.assertEqual(2, len(urls))
            self.assertEqual(first, minimax_quota.fetch(ctx), "有效期内直接用缓存")
            self.assertEqual(2, len(urls))

    def test_missing_endpoint_falls_back_to_the_documented_address(self):
        def fake_request(ctx, url, headers=None, timeout=None, **_):
            if url.count("openplatform"):
                raise RuntimeError("HTTP 404 Not Found")
            row = {"model_name": "general", "current_interval_remaining_percent": 90}
            return {"model_remains": [row]}

        ctx = self.enabled(TOKEI_MINIMAX_API_KEY="sk-cp-test", TOKEI_MINIMAX_REGION="cn")
        with mock.patch.object(minimax_quota.common, "json_request", side_effect=fake_request):
            result = minimax_quota.fetch(ctx)
        self.assertEqual(10, result["windows"][0]["used_pct"])

    def test_rejected_key_is_not_retried_on_every_refresh(self):
        denial = {"base_resp": {"status_code": 1004, "status_msg": "unauthorized"}}
        ctx = self.enabled(TOKEI_MINIMAX_API_KEY="sk-cp-wrong")
        with mock.patch.object(minimax_quota.common, "json_request", return_value=denial) as request:
            self.assertRaises(PermissionError, minimax_quota.fetch, ctx)
            self.assertEqual(2, request.call_count, "两个区域各试一次")
            self.assertEqual({}, minimax_quota.fetch(ctx))
            self.assertEqual(2, request.call_count, "失败一样按有效期节流")

    def test_sync_snapshots_never_carry_quota(self):
        data = {"minimax": {"ranges": {"today": {"in": 1}}, "quota": {"available": True}},
                "devin": {"ranges": {}, "quota": {"account": "someone@example.com"}}}
        shared = sync.safe_payload(data)
        self.assertEqual({"ranges": {"today": {"in": 1}}}, shared["minimax"])
        self.assertEqual({"ranges": {}}, shared["devin"])
        self.assertIn("quota", data["devin"], "只处理要同步出去的副本，本机数据不动")
