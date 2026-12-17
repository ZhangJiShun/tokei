"""Codex token 记账：续写会话、复制前缀、新旧两种记录并存、历史账本对账，以及 Qwen Code 的累计补差。"""

import copy
import json
import os
import unittest
from unittest import mock
from datetime import date, datetime

from codex_support import CodexTestCase, line, read_json, write_json
from collector.commands import daily, wrapped
from collector.commands.inputs import Inputs
from collector.core import ledger as ledger_module
from collector.core import output
from collector.tools import _shared, codex, qwencode
from rewrite_support import fixed_book

DAY = "2026-12-15"
TODAY = date(2026, 12, 15)


class CodexAccountingCase(CodexTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.ledger_path = os.path.join(self.work, "ledger.json")
        self.n = 0
        # 这里测的是落盘时的合并；只改了今天时攒着不写的逻辑另有测试
        patcher = mock.patch.object(ledger_module, "TODAY_FLUSH_INTERVAL", 0)
        patcher.start()
        self.addCleanup(patcher.stop)

    # ---- 构造日志
    def log_row(self, kind, payload, second=0):
        return {"timestamp": f"{DAY}T08:00:{second:02d}+08:00", "type": kind, "payload": payload}

    def counts(self, inp=100, out=20, reason=10):
        return {"input_tokens": inp, "cached_input_tokens": 0, "output_tokens": out,
                "reasoning_output_tokens": reason, "total_tokens": inp + out}

    def reply(self, rid, usage, total=None, owner="s", second=0):
        return self.log_row("token_usage_record", {"thread_id": owner, "response_id": rid, "usage": usage,
                                               "thread_token_usage": total or usage}, second)

    def cumulative(self, usage, total=None, second=0):
        return self.log_row("event_msg", {"type": "token_count",
                                      "info": {"last_token_usage": usage, "total_token_usage": total or usage}}, second)

    def make_log(self, rows, name="s", parent=None, sid=None):
        meta = {"id": sid or name, "cwd": "/fixture"}
        if parent is not None:
            meta["forked_from_id"] = parent
        head = [self.log_row("session_meta", meta), self.log_row("turn_context", {"model": "gpt-5.5"})]
        return self.put(f"rollout-{name}.jsonl", *[line(r) for r in [*head, *rows]])

    def extend_log(self, path, rows):
        with open(path, "ab") as handle:
            for r in rows:
                handle.write(line(r))

    # ---- 扫描
    def scan_into(self, cache_dir):
        return codex.scan(self.book, self.ranges, cache_dir=cache_dir)["ranges"]["all"]

    def scan_warm(self):
        return self.scan_into(self.cache)

    def scan_cold(self):
        self.n += 1
        return self.scan_into(os.path.join(self.work, f"cold-{self.n}"))

    def volume(self, bucket):
        return sum(bucket[key] for key in ("in", "out"))

    def fresh_ledger(self):
        led = ledger_module.Ledger(self.ledger_path, today=TODAY).open()
        return led

    def bind_ledger(self):
        led = self.fresh_ledger()
        ledger_module.activate(led)
        self.addCleanup(ledger_module.deactivate)
        return led


class SegmentScanTests(CodexAccountingCase):
    def test_resumed_segments_of_one_thread_both_count(self):
        self.make_log([self.reply("old-1", self.counts()), self.reply("old-2", self.counts(50, 5, 0))])
        self.make_log([self.reply("new-1", self.counts(70, 7, 0))], name="segment", sid="s")
        self.assertEqual(self.volume(self.scan_warm()), 252)

    def test_overlapping_segments_and_appends_stay_single_counted(self):
        self.make_log([self.reply("r1", self.counts()), self.reply("r2", self.counts(50, 5, 0))])
        segment = self.make_log([self.reply("r2", self.counts(50, 5, 0)), self.reply("r3", self.counts(70, 7, 0))],
                             name="segment", sid="s")
        self.assertEqual(self.volume(self.scan_warm()), 252)
        self.assertEqual(self.volume(self.scan_warm()), 252)
        self.extend_log(segment, [self.reply("r4", self.counts(30, 3, 0))])
        warm = self.scan_warm()
        self.assertEqual(self.volume(warm), 285)
        self.assertEqual(warm, self.scan_cold())

    def test_segment_growing_into_a_superset_rebuilds_warm_dedup(self):
        self.make_log([self.reply("r1", self.counts()), self.reply("r2", self.counts(50, 5, 0))])
        segment = self.make_log([self.reply("r2", self.counts(50, 5, 0)), self.reply("r3", self.counts(70, 7, 0))],
                             name="segment", sid="s")
        self.scan_warm()
        self.extend_log(segment, [self.reply("r1", self.counts()), self.reply("r4", self.counts(30, 3, 0))])
        warm = self.scan_warm()
        self.assertEqual(self.volume(warm), 285)
        self.assertEqual(warm, self.scan_cold())

    def test_legacy_first_overlap_keeps_reply_identity_between_scans(self):
        for incremental in [False, True]:
            with self.subTest(warmed_first=incremental):
                self.cache = os.path.join(self.work, f"cache-{incremental}")
                path = self.make_log([self.cumulative(self.counts())])
                if incremental is True:
                    self.scan_warm()
                self.extend_log(path, [self.reply("r1", self.counts()), self.reply("r2", self.counts(50, 5, 0))])
                segment = self.make_log([self.reply("r1", self.counts()), self.reply("r3", self.counts(70, 7, 0))],
                                     name="segment", sid="s")
                self.assertEqual(self.volume(self.scan_warm()), 252)
                os.unlink(segment)

    def test_compaction_written_as_reply_only_or_both_forms(self):
        regular, compact, following = self.counts(), self.counts(254769, 1249, 0), self.counts(50, 5, 0)
        self.make_log([self.reply("r1", regular), self.cumulative(regular),
                    self.reply("compact", compact, self.counts(254869, 1269, 10), second=1),
                    self.cumulative(self.counts(0, 0, 0), regular, second=1),
                    self.reply("r2", following, self.counts(254919, 1274, 10), second=2),
                    self.cumulative(following, self.counts(150, 25, 10), second=2)])
        self.assertEqual(self.volume(self.scan_warm()), 120 + 256018 + 55)

    def test_append_between_reply_and_mirror_matches_cold_scan(self):
        path = self.make_log([self.reply("r1", self.counts())])
        self.assertEqual(self.scan_warm()["in"], 100)
        self.extend_log(path, [self.cumulative(self.counts()), self.reply("r1", self.counts()),
                           self.reply("r2", self.counts(50, 5, 0), self.counts(150, 25, 10), second=1)])
        warm = self.scan_warm()
        self.assertEqual(warm, self.scan_cold())
        self.assertEqual(self.volume(warm), 175)

    def test_own_replies_are_not_mistaken_for_a_replay_burst(self):
        self.make_log([self.reply(f"r{i}", self.counts(), self.counts(100 * (i + 1), 20 * (i + 1))) for i in range(6)])
        self.assertEqual(self.scan_warm()["in"], 600)

    def test_replies_interleaved_with_legacy_first_mirrors(self):
        a, b, total = self.counts(), self.counts(50, 5, 0), self.counts(150, 25, 10)
        self.make_log([self.reply("r1", a), self.reply("r2", b, total), self.cumulative(a), self.cumulative(b, total),
                    self.cumulative(a, self.counts(250, 45, 20), second=1),
                    self.reply("r3", a, self.counts(250, 45, 20), second=1)])
        self.assertEqual(self.volume(self.scan_warm()), 295)

    def test_fork_prefix_of_legacy_rows_matches_the_parents_new_record(self):
        self.make_log([self.reply("r1", self.counts()), self.cumulative(self.counts())])
        self.make_log([self.cumulative(self.counts()),
                    self.cumulative(self.counts(50, 5, 0), self.counts(150, 25), second=1)], "child", "s")
        self.assertEqual(self.volume(self.scan_warm()), 175)

    def test_forked_reply_and_legacy_mirror_count_once(self):
        rows = [self.reply("r1", self.counts()), self.cumulative(self.counts())]
        self.make_log(rows)
        self.make_log([*rows, self.reply("r2", self.counts(50, 5, 0), self.counts(150, 25), owner="child", second=1)],
                   "child", "s")
        self.assertEqual(self.volume(self.scan_warm()), 175)


class LedgerAndReportTests(CodexAccountingCase):
    def gather(self, with_ledger=True):
        led = self.fresh_ledger() if with_ledger else None
        return output.collect({"codex": codex.scan}, ["codex"], cache_dir=self.cache, with_days=True,
                              now=datetime(2026, 12, 15, 12, 0).astimezone(), ledger=led)

    def derive_views(self, collected):
        inputs = Inputs({"codex": collected["codex"]}, today=TODAY)
        return daily.build_daily_costs(inputs, "all"), wrapped.build_wrapped(inputs, "all")

    def test_codex_totals_match_across_scan_dashboard_and_wrapped(self):
        use = dict(input_tokens=100, cached_input_tokens=60, output_tokens=20, reasoning_output_tokens=10,
                   total_tokens=120)
        self.make_log([self.cumulative(use)])
        collected = self.gather()
        daily_view, wrapped_view = self.derive_views(collected)
        self.assertEqual(daily_view["daily"][0]["tokens"], 120)
        self.assertEqual(daily_view["models"][0]["tokens"], 120)
        self.assertEqual(wrapped_view["total_tokens"], 120)
        self.assertEqual(sum(wrapped_view["hours"]), 120)
        self.assertEqual(wrapped_view["top_model"]["tokens"], 120)

    def test_ledger_survives_delete_new_session_flush_and_restart(self):
        old = self.make_log([self.cumulative(self.counts(100, 0, 0))])
        self.assertEqual(self.gather()["codex"]["ranges"]["all"]["in"], 100)
        os.unlink(old)
        self.make_log([self.cumulative(self.counts(60, 0, 0))], "new")
        self.assertEqual(self.gather()["codex"]["ranges"]["all"]["in"], 160)
        # 重启：缓存也清掉，只剩落盘的账本和现存日志
        self.cache = os.path.join(self.work, "restarted")
        collected = self.gather()
        self.assertEqual(collected["codex"]["ranges"]["all"]["in"], 160)
        daily_view, wrapped_view = self.derive_views(collected)
        self.assertEqual(sum(v["tokens"] for v in daily_view["daily"]), 160)
        self.assertEqual(sum(v["tokens"] for v in daily_view["models"]), 160)
        self.assertEqual(wrapped_view["total_tokens"], 160)
        self.assertEqual(sum(wrapped_view["hours"]), 160)

    def test_ledger_covers_for_fully_deleted_logs(self):
        old = self.make_log([self.cumulative(self.counts(100, 0, 0))])
        self.assertEqual(self.gather()["codex"]["ranges"]["all"]["in"], 100)
        os.unlink(old)
        self.assertEqual(self.gather()["codex"]["ranges"]["all"]["in"], 100)

    def test_source_ledger_migration_keeps_history_single(self):
        write_json(self.ledger_path, {"v": 1, "tools": {"codex": {DAY: {"in": 100, "out": 0}}}})
        led = self.fresh_ledger()
        a = {"a": {DAY: {"in": 60, "out": 0}}}
        self.assertEqual(led.reconcile("codex", {DAY: {"in": 60}}, a)[DAY]["in"], 100)
        led.flush()
        led = self.fresh_ledger()
        b = {"b": {DAY: {"in": 20, "out": 0}}}
        self.assertEqual(led.reconcile("codex", {DAY: {"in": 20}}, b)[DAY]["in"], 120)
        self.assertEqual(led.reconcile("codex", {DAY: {"in": 60}}, a)[DAY]["in"], 120)

    def test_parallel_source_saves_merge_and_keep_the_larger_one(self):
        first, second = self.fresh_ledger(), self.fresh_ledger()
        first.reconcile("codex", {DAY: {"in": 100}}, {"a": {DAY: {"in": 100}}})
        second.reconcile("codex", {DAY: {"in": 60}}, {"b": {DAY: {"in": 60}}})
        second.flush()
        first.flush()
        self.assertEqual(read_json(self.ledger_path)["tools"]["codex"][DAY]["in"], 160)
        later = self.fresh_ledger()
        later.reconcile("codex", {DAY: {"in": 120}}, {"a": {DAY: {"in": 120}}})
        later.flush()
        self.assertEqual(read_json(self.ledger_path)["tools"]["codex"][DAY]["in"], 180)

    def test_accounting_version_bump_corrects_an_old_overcount(self):
        def reconcile(led, amount, version):
            return led.reconcile("codex", {DAY: {"in": amount}},
                                 {"a": {DAY: {"in": amount, "_accounting_version": version}}})[DAY]["in"]
        led = self.fresh_ledger()
        self.assertEqual(reconcile(led, 200, 1), 200)
        led.flush()
        led = self.fresh_ledger()
        self.assertEqual(reconcile(led, 100, 2), 100)
        led.flush()
        self.assertEqual(read_json(self.ledger_path)["tools"]["codex"][DAY]["in"], 100)

    def test_legacy_remainder_adds_no_duplicate_models_or_hours(self):
        old = {"in": 100, "out": 0, "cached": 0, "reason": 0, "models": {"old-model": {"in": 100}},
               "hours": [110] + [0] * 23}
        live = {"in": 60, "out": 0, "cached": 0, "reason": 0, "models": {"new-model": {"in": 60}},
                "hours": [60] + [0] * 23}
        write_json(self.ledger_path, {"v": 1, "tools": {"codex": {DAY: old}}})
        led = self.fresh_ledger()
        day = led.reconcile("codex", {DAY: live}, {"s": {DAY: live}})[DAY]
        self.assertEqual(day["in"], 100)
        self.assertEqual(sum(v.get("in", 0) for v in day["models"].values()), 100)
        self.assertEqual(day["models"]["unknown"]["in"], 40)
        self.assertEqual(sum(day["hours"]), 60)
        led.flush()
        saved = read_json(self.ledger_path)["tools"]["codex"][DAY]
        self.assertEqual(saved["models"], day["models"])
        self.assertEqual(saved["hours"], day["hours"])


class QwenFallbackTests(unittest.TestCase):
    MODEL = "qwen3-coder-plus"

    def request_line(self, record_id, session, tokens):
        when = datetime(2026, 12, 15, 8, 0).astimezone()
        return {"schemaVersion": 1, "id": record_id, "timestamp": when.isoformat(), "localDate": DAY,
                "sessionId": session, "model": self.MODEL, "inputTokens": tokens, "outputTokens": 0,
                "cachedTokens": 0, "thoughtsTokens": 0, "totalTokens": tokens}

    def summary_line(self, session, tokens):
        when = datetime(2026, 12, 15, 9, 0).astimezone()
        return {"version": 1, "sessionId": session, "timestamp": int(when.timestamp() * 1000),
                "startTime": int(when.timestamp() * 1000) - 1000, "project": "/tmp/qwen-project",
                "models": {self.MODEL: {"requests": 1, "inputTokens": tokens, "outputTokens": 0, "cachedTokens": 0,
                                        "thoughtsTokens": 0, "totalTokens": tokens}}}

    def test_qwen_gaps_in_request_log_come_from_the_summary(self):
        import tempfile
        with tempfile.TemporaryDirectory() as root:
            request, summary = os.path.join(root, "requests.jsonl"), os.path.join(root, "summary.jsonl")
            book = fixed_book()

            def write(path, records):
                with open(path, "w", encoding="utf-8") as handle:
                    handle.write("\n".join(json.dumps(r) for r in records) + "\n")

            def total():
                found = qwencode.entries([request], summary, book)
                return (sum(_shared.token_total(e) for e in found),
                        sum(sum(_shared.token_total(v) for v in e["models"].values()) for e in found))

            write(request, [self.request_line("r2", "s", 60)])
            write(summary, [self.summary_line("s", 160)])
            self.assertEqual(total(), (160, 160))
            write(request, [self.request_line(rid, "s", n) for rid, n in (("r1", 100), ("r2", 60), ("r3", 20))])
            self.assertEqual(total()[0], 180)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
