"""Claude Code 的"侧调用"用量。
这类调用（WebSearch / WebFetch 由小模型代办，主模型压缩上下文等）不会写 assistant 消息，
只会在会话收尾时往日志末尾追加一条 cost-state 记录，里面带各模型的累计用量；续聊时在上一条
的基础上接着累加。被测的是 collector/tools/claude.py 里的 side_calls 与 continuations。"""
import hashlib, json, os
from datetime import timedelta
from codex_support import ClaudeTestCase, claude_assistant, claude_user, cost_state, compact
from collector.commands.quota_events import EventSource
from collector.core import ledger as ledger_module
from collector.core.pricing import strip_context_suffix
from collector.tools import claude
OPUS, HAIKU = "claude-opus-5-5", "claude-haiku-5-5"
DISPLAY_TO_ID = {"Opus 5.5": OPUS, "Haiku 5.5": HAIKU}
ZERO4 = {"in": 0, "out": 0, "cr": 0, "cw": 0}
def turn_start(n, when):
    return claude_user("00000000-0000-0000-0000-%012d" % n, when)
def reply(msg_id, when, model=OPUS, **counts):
    return claude_assistant(msg_id, when, model=model, **counts)
# 账本构造
def ledger_slice(model, cr, cost, version=None):
    """账本里一段"每日 / 单来源"记录：只有缓存读取一项非零。"""
    piece = dict(ZERO4, cr=cr, cost=cost, models={model: dict(ZERO4, cr=cr, cost=cost)})
    if version is not None:
        piece["_accounting_version"] = version
    return piece
# 用例
class ClaudeSideUsageTests(ClaudeTestCase):
    def models_in(self, span):
        return self.scan(span)["models"]
    def scan(self, span="all"):
        """把模型行改成以内部 ID 为键，并补上旧字段名 ws / wf，断言写起来更短。"""
        bucket = super().scan(span)
        by_id = {}
        for row in bucket["models"]:
            extra = {"ws": row.get("web_searches", 0)}
            if "web_fetches" in row:
                extra["wf"] = row["web_fetches"]
            by_id[DISPLAY_TO_ID.get(row["name"], row["name"])] = {**row, **extra}
        return {**bucket, "models": by_id}

    def log(self, name, *lines):
        return self.write("project/%s.jsonl" % name, list(lines))

    def test_cost_state_credits_haiku_search_and_tokens(self):
        self.log("s1",
                 turn_start(1, self.now),
                 reply("m1", self.now, inp=8, out=350, cr=65890),
                 cost_state("s1", {OPUS: {"in": 8, "out": 350, "cr": 65890},
                                   HAIKU: {"in": 14092, "out": 680, "ws": 1}}))
        got = self.scan()
        small = got["models"][HAIKU]
        self.assertEqual([small["in"], small["out"]], [14092, 680])
        self.assertEqual(small["ws"], 1)
        # 照 Claude Code 自己的 costUSD 口径：14092 输入每百万 0.1 美元、680 输出每百万 0.5 美元，再加一次搜索 0.01
        self.assertAlmostEqual(small["cost"], 14092 * 0.1e-6 + 680 * 0.5e-6 + 0.01, places=7)
        # 主模型的消息数和 cost-state 一致，不该再补一份
        self.assertEqual(got["models"][OPUS]["in"], 8)
        self.assertEqual(got["in"], 14092 + 8)

    def test_cost_state_tops_up_main_model_beyond_logged_messages(self):
        self.log("s2",
                 turn_start(2, self.now),
                 reply("m1", self.now, inp=100, out=10, cr=1000, cw=50),
                 cost_state("s2", {OPUS: {"in": 150, "out": 30, "cr": 5000, "cw": 50}}))
        row = self.scan()["models"][OPUS]
        self.assertEqual([row[k] for k in ("in", "out", "cr", "cw")], [150, 30, 5000, 50])

    def test_logged_and_side_searches_are_billed_without_overlap(self):
        self.log("search",
                 reply("m1", self.now, model=HAIKU, inp=10, searches=1),
                 cost_state("search", {HAIKU: {"in": 10, "ws": 2}}))
        row = self.scan()["models"][HAIKU]
        self.assertEqual(row["in"], 10)
        self.assertEqual(row["ws"], 2)
        self.assertAlmostEqual(row["cost"], 0.020001)

    def test_fetch_count_outlives_dedup_and_deleted_log(self):
        self.use_ledger()   # 删掉日志以后，抓取次数要靠账本保住
        caller = json.loads(reply("trigger", self.now, inp=10))
        caller["message"]["content"] = [{"type": "tool_use", "name": "WebFetch", "id": "tool-1"}]
        target = self.log("fetch",
                          compact(caller),
                          reply("haiku-1", self.now, model=HAIKU, inp=40),
                          reply("haiku-1", self.now, model=HAIKU, inp=40, fetches=2),
                          cost_state("fetch", {OPUS: {"in": 10}, HAIKU: {"in": 50}}))
        rows = self.scan("today")["models"]
        self.assertEqual(rows[HAIKU]["in"], 50)
        self.assertEqual(rows[HAIKU]["wf"], 2)
        self.assertNotIn("wf", rows[OPUS])

        os.unlink(target)
        self.assertEqual(self.models_in("today")[HAIKU]["wf"], 2)

    def test_session_total_is_not_mistaken_for_one_long_prompt(self):
        self.log("haiku",
                 reply("m1", self.now, model=HAIKU, inp=10, searches=1),
                 cost_state("haiku", {HAIKU: {"in": 145218, "out": 21175, "ws": 6, "cost_usd": 0.0851093}}))
        row = self.scan()["models"][HAIKU]
        self.assertEqual([row["in"], row["out"]], [145218, 21175])
        self.assertAlmostEqual(row["cost"], 0.0851093)

    def test_reported_cost_usd_wins_over_recomputed_long_prompt_price(self):
        self.log("haiku-long",
                 reply("m1", self.now, inp=10),
                 cost_state("haiku-long", {HAIKU: {"in": 120000, "cost_usd": 0.06}}))
        self.assertAlmostEqual(self.models_in("all")[HAIKU]["cost"], 0.06)

    def test_unfinished_session_contributes_no_side_rows(self):
        self.log("s3",
                 turn_start(3, self.now),
                 reply("m1", self.now, inp=100, out=10))
        got = self.scan()
        self.assertEqual(set(got["models"]), {OPUS})
        self.assertEqual(got["in"], 100)

    def test_resumed_segments_land_on_their_own_days(self):
        yesterday = self.now - timedelta(days=1)
        self.log("s4",
                 turn_start(4, yesterday),
                 reply("m1", yesterday, inp=100),
                 cost_state("s4", {OPUS: {"in": 100}, HAIKU: {"in": 1000}}),
                 turn_start(5, self.now),
                 reply("m2", self.now, inp=200),
                 # 续聊后的累计：主模型 100+200=300，Haiku 在 1000 上又加了 500
                 cost_state("s4", {OPUS: {"in": 300}, HAIKU: {"in": 1500}}))
        by_range = {key: self.scan(key)["models"] for key in ("all", "yesterday", "today")}
        self.assertEqual(by_range["all"][HAIKU]["in"], 1500)
        self.assertEqual(by_range["yesterday"][HAIKU]["in"], 1000)
        self.assertEqual(by_range["today"][HAIKU]["in"], 500)
        self.assertEqual(by_range["all"][OPUS]["in"], 300)

    def test_shrinking_counter_opens_a_fresh_segment(self):
        self.log("s5",
                 reply("m1", self.now, inp=10),
                 cost_state("s5", {OPUS: {"in": 10}, HAIKU: {"in": 1000}}),
                 reply("m2", self.now, inp=20),
                 cost_state("s5", {OPUS: {"in": 20}, HAIKU: {"in": 300}}))
        rows = self.scan()["models"]
        self.assertEqual(rows[HAIKU]["in"], 1000 + 300)
        self.assertEqual(rows[OPUS]["in"], 10 + 20)

    def test_identical_cost_state_lines_collapse(self):
        tail = cost_state("s6", {OPUS: {"in": 10}, HAIKU: {"in": 700, "ws": 1}})
        self.log("s6", reply("m1", self.now, inp=10), tail, tail)
        row = self.scan()["models"][HAIKU]
        self.assertEqual([row["in"], row["ws"]], [700, 1])

    def test_cache_write_tiers_come_through_from_cost_state(self):
        tiers = {"cw": 400, "cw5": 100, "cw1": 300}
        self.log("s7",
                 reply("m1", self.now),
                 cost_state("s7", {HAIKU: tiers}))
        parsed = claude._cost_state(cost_state("s7", {HAIKU: tiers}), 2, self.now.timestamp())
        rows = claude.side_calls(
            os.path.join(self.claude_root(), "project/s7.jsonl"),
            {"events": [], "costs": [parsed]}, [], self.book)
        self.assertEqual([rows[0]["cw5"], rows[0]["cw1"]], [100, 300])
        self.assertEqual(self.models_in("all")[HAIKU]["cw"], 400)

    def test_subagent_logs_do_not_add_on_top_of_cost_state(self):
        self.log("s8",
                 reply("m1", self.now, inp=100),
                 cost_state("s8", {OPUS: {"in": 130}, HAIKU: {"in": 50}}))
        self.write("project/s8/subagents/agent-1.jsonl",
                   [reply("sub-1", self.now - timedelta(seconds=5), inp=30)])
        rows = self.scan()["models"]
        self.assertEqual(rows[OPUS]["in"], 130)
        self.assertEqual(rows[HAIKU]["in"], 50)

    def test_subagent_log_never_becomes_the_current_session(self):
        # <会话>/subagents/agent-*.jsonl 不算新会话：即便它是最新写入的，"当前会话"仍指向主会话
        self.log("s9", reply("m1", self.now - timedelta(seconds=30), inp=100))
        child = self.write("project/s9/subagents/agent-1.jsonl", [reply("sub-1", self.now, inp=30)])
        full = self.scan_all()
        self.assertEqual(full["ranges"]["all"]["sessions"], 1)
        self.assertEqual(full["session_name"], "s9.jsonl"[:8])
        self.assertEqual(full["session_total"], 130)
        self.assertTrue(os.path.exists(child))

    def test_message_mirrored_in_subagent_log_is_netted_once(self):
        shared = reply("sub-1", self.now, inp=30)
        self.log("mirror", shared, cost_state("mirror", {OPUS: {"in": 50}}))
        self.write("project/mirror/subagents/agent-1.jsonl", [shared])
        self.assertEqual(self.models_in("all")[OPUS]["in"], 50)

    def test_side_tier_writes_net_out_what_was_already_logged(self):
        self.log("cache-tiers",
                 reply("m1", self.now, model=HAIKU, cw=300, cw5=0, cw1=300),
                 cost_state("cache-tiers", {HAIKU: {"cw": 400, "cw5": 100, "cw1": 300}}))
        row = self.scan()["models"][HAIKU]
        self.assertEqual(row["cw"], 400)
        # 日志已记的 300（1 小时档）扣掉后，侧调用只剩 100 的 5 分钟档和 300-300=0……再按各档单价算
        self.assertAlmostEqual(row["cost"], (100 * 0.125 + 300 * 0.2) / 1e6)

    def test_rescan_after_append_retains_older_cost_state(self):
        ten_min_ago = self.now - timedelta(minutes=10)
        target = self.log("s9",
                          turn_start(9, ten_min_ago),
                          reply("m1", ten_min_ago, inp=100),
                          cost_state("s9", {OPUS: {"in": 100}, HAIKU: {"in": 1000}}),
                          turn_start(10, self.now),
                          reply("m2", self.now, inp=200))
        self.assertEqual(self.models_in("all")[HAIKU]["in"], 1000)
        cached = self.cache_entry(target)
        self.assertEqual(len(cached["costs"]), 1)
        self.assertGreater(cached["cut"][1], cached["costs"][0]["line"])

        self.write("project/s9.jsonl",
                   [cost_state("s9", {OPUS: {"in": 300}, HAIKU: {"in": 1400}})], append=True)
        rows = self.scan()["models"]
        self.assertEqual(rows[HAIKU]["in"], 1400)
        self.assertEqual(rows[OPUS]["in"], 300)
        self.assertEqual(len(self.cache_entry(target)["costs"]), 2)

    def test_quota_event_feed_carries_side_tokens(self):
        self.log("s10",
                 reply("m1", self.now, inp=10),
                 cost_state("s10", {OPUS: {"in": 10}, HAIKU: {"in": 900, "out": 100}}))
        self.scan("all")
        amounts = sorted(item[2] for item in EventSource(self.book, self.cache).claude())
        self.assertEqual(amounts, [10, 1000])

    def test_cost_state_context_suffix_maps_onto_base_model(self):
        long_ctx = OPUS + "[1m]"
        self.log("ctx1m",
                 turn_start(11, self.now),
                 reply("m1", self.now, model=OPUS, inp=100, out=50, cr=50_000, cw=1_000),
                 cost_state("ctx1m", {
                     long_ctx: {"in": 120, "out": 60, "cr": 52_000, "cw": 1_000},
                     HAIKU: {"in": 400, "out": 20, "ws": 1},
                 }, start_time=1_790_115_954_465))
        got = self.scan()
        self.assertEqual(set(got["models"]), {OPUS, HAIKU})
        main = got["models"][OPUS]
        self.assertEqual([main[k] for k in ("in", "out", "cr", "cw")], [120, 60, 52_000, 1_000])
        self.assertAlmostEqual(main["cost"], self.book.claude_cost(OPUS, 120, 60, 52_000, 1_000), places=9)
        self.assertEqual(strip_context_suffix(long_ctx), strip_context_suffix(OPUS))
        self.assertEqual(self.book.price(long_ctx), self.book.price(OPUS))

    def test_plain_and_suffixed_cost_state_rows_are_summed(self):
        self.log("ctx-mix",
                 reply("m1", self.now, model=OPUS, inp=100, cr=10_000),
                 cost_state("ctx-mix", {
                     OPUS: {"in": 40, "cr": 4_000},
                     OPUS + "[1m]": {"in": 80, "cr": 7_000},
                 }, start_time=1_790_115_954_466))
        got = self.scan()
        self.assertEqual(set(got["models"]), {OPUS})
        merged = got["models"][OPUS]
        self.assertEqual([merged["in"], merged["cr"]], [120, 11_000])

    def test_resume_into_new_file_starts_from_previous_cost_state(self):
        yesterday = self.now - timedelta(days=1)
        shared_start = 1_791_000_000_000
        carried = reply("m-old", yesterday, model=OPUS, inp=1_000, out=200, cr=100_000, cw=5_000)
        self.log("session-a",
                 turn_start(21, yesterday),
                 carried,
                 # 会话 A 的累计里含有早先已被压缩掉的历史，所以远大于磁盘上还在的 m-old
                 cost_state("session-a", {
                     OPUS: {"in": 20_000, "out": 5_000, "cr": 6_000_000_000, "cw": 100_000},
                     HAIKU: {"in": 50_000, "out": 1_000, "ws": 2},
                 }, start_time=shared_start))
        # 会话 B 接着 A：先重放 m-old，再新增 m-new；第一条 cost-state 继承 A 的累计，加上这一段的新增和侧调用
        later = self.now + timedelta(minutes=5)
        self.log("session-b",
                 carried,
                 turn_start(22, self.now),
                 reply("m-new", self.now, model=OPUS, inp=500, out=100, cr=3_000_000, cw=2_000),
                 cost_state("session-b", {
                     OPUS: {"in": 20_700, "out": 5_150, "cr": 6_003_500_000, "cw": 102_000},
                     HAIKU: {"in": 53_000, "out": 1_200, "ws": 3},
                 }, start_time=shared_start),
                 turn_start(23, later),
                 reply("m-new-2", later, model=OPUS, inp=100, out=50, cr=1_000_000),
                 cost_state("session-b", {
                     OPUS: {"in": 20_800, "out": 5_200, "cr": 6_004_500_000, "cw": 102_000},
                     HAIKU: {"in": 53_000, "out": 1_200, "ws": 3},
                 }, start_time=shared_start))
        old_day = self.scan("yesterday")["models"]
        new_day = self.scan("today")["models"]
        # 昨天只有 A 的 60 亿缓存读取；今天只有 B 两段的增量（Opus 缓存读 3.5M+1M，Haiku 输入 3000 / 输出 200 / 搜索 1）
        self.assertEqual(old_day[OPUS]["cr"], 6_000_000_000)
        self.assertEqual({k: new_day[OPUS][k] for k in ("cr", "in", "out")},
                         {"cr": 4_500_000, "in": 800, "out": 200})
        self.assertEqual({k: new_day[HAIKU][k] for k in ("in", "out", "ws")},
                         {"in": 3_000, "out": 200, "ws": 1})

    def test_three_link_chain_beside_an_unrelated_session(self):
        two_days, one_day, now = (self.now - timedelta(days=2), self.now - timedelta(days=1), self.now)
        chain_id = 1_792_000_000_000
        first = reply("c1", two_days, model=OPUS, cr=1_000)
        second = reply("c2", one_day, model=OPUS, cr=2_000)
        self.log("chain-a", first, cost_state("chain-a", {OPUS: {"cr": 10_000}}, start_time=chain_id))
        self.log("chain-b", first, second, cost_state("chain-b", {OPUS: {"cr": 12_500}}, start_time=chain_id))
        self.log("chain-c", first, second, reply("c3", now, model=OPUS, cr=3_000),
                 cost_state("chain-c", {OPUS: {"cr": 16_000}}, start_time=chain_id))
        # startTime 不同就是另一条独立会话，从零开始算
        self.log("independent",
                 reply("ind-1", now, model=OPUS, cr=100),
                 cost_state("independent", {OPUS: {"cr": 10_500}}, start_time=chain_id + 999))
        # 整条链按末端 16,000 算，再加独立会话 10,500
        self.assertEqual(self.scan("all")["models"][OPUS]["cr"], 16_000 + 10_500)
        # 今天只算 chain-c 比 chain-b 多出的 3,500，加独立会话的 10,500
        self.assertEqual(self.scan("today")["models"][OPUS]["cr"], 3_500 + 10_500)

    def test_v2_accounting_overwrites_v1_ledger_and_drops_ghost_day(self):
        yesterday = self.now - timedelta(days=1)
        ghost_day = (self.now - timedelta(days=2)).date().isoformat()
        this_day = self.now.date().isoformat()
        chain_id = 1_793_000_000_000
        self.log("old-a",
                 reply("oa1", yesterday, model=OPUS, cr=100),
                 cost_state("old-a", {OPUS: {"cr": 5_000_000}}, start_time=chain_id))
        self.log("resumed-b",
                 reply("oa1", yesterday, model=OPUS, cr=100),
                 reply("ob1", self.now, model=OPUS, cr=1_000),
                 cost_state("resumed-b", {OPUS: {"cr": 5_001_200}}, start_time=chain_id))
        digest = lambda name: hashlib.sha256(name.encode()).hexdigest()
        live_source, gone_source = digest("resumed-b.jsonl"), digest("archived-deleted.jsonl")
        self.use_ledger()
        book = self.ledger.data
        long_model = OPUS + "[1m]"
        today_entry = ledger_slice(OPUS, 5_001_200, 1.0)
        today_entry["_sources"] = {live_source: ledger_slice(OPUS, 5_001_200, 1.0, version=1)}
        ghost_entry = ledger_slice(long_model, 900_000, 0.5)
        ghost_entry["_sources"] = {live_source: ledger_slice(long_model, 800_000, 0.4, version=1)}
        ghost_entry["_sources"][gone_source] = ledger_slice(OPUS, 100_000, 0.1, version=1)
        book["tools"]["claude"] = {this_day: today_entry, ghost_day: ghost_entry}
        # 按新口径（v2）重算要盖掉 v1 的虚高值，并清掉在盘文件在幻影日期上的旧记录，
        # 同时原样保留已被删除的 archived-deleted.jsonl 那 100,000
        recomputed_today = self.scan("today")["cr"]
        everything = self.scan("all")
        self.assertEqual(recomputed_today, 1_200)
        self.assertEqual(book["tools"]["claude"][ghost_day]["cr"], 100_000)
        self.assertEqual(everything["cr"], 5_000_000 + 1_200 + 100_000)
        # 旧版 v1 的大数再被并进来，也得保持 v2 的修正结果
        stale = {"cr": 5_001_200, "_accounting_version": 1}
        again = ledger_module.reconcile("claude", {this_day: {"cr": 5_001_200}},
                                        {"resumed-b.jsonl": {this_day: stale}})
        self.assertEqual(again[this_day]["cr"], 1_200)


if __name__ == '__main__':
    import unittest
    raise SystemExit(unittest.main())
