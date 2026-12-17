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


class AccountingCase(CodexTestCase):
    def setUp(self):
        super().setUp()
        self.ledger_path = os.path.join(self.work, "ledger.json")
        self.n = 0
        # 这里测的是落盘时的合并；只改了今天时攒着不写的逻辑另有测试
        patcher = mock.patch.object(ledger_module, "TODAY_FLUSH_INTERVAL", 0)
        patcher.start()
        self.addCleanup(patcher.stop)

    # ---- 构造日志
    def row(self, kind, payload, second=0):
        return {"timestamp": f"{DAY}T08:00:{second:02d}+08:00", "type": kind, "payload": payload}

    def usage(self, inp=100, out=20, reason=10):
        return dict(input_tokens=inp, cached_input_tokens=0, output_tokens=out,
                    reasoning_output_tokens=reason, total_tokens=inp + out)

    def response(self, rid, usage, total=None, owner="s", second=0):
        return self.row("token_usage_record", {"thread_id": owner, "response_id": rid, "usage": usage,
                                               "thread_token_usage": total or usage}, second)

    def snapshot(self, usage, total=None, second=0):
        return self.row("event_msg", {"type": "token_count",
                                      "info": {"last_token_usage": usage, "total_token_usage": total or usage}}, second)

    def write(self, rows, name="s", parent=None, sid=None):
        meta = {"id": sid or name, "cwd": "/fixture"}
        if parent:
            meta["forked_from_id"] = parent
        head = [self.row("session_meta", meta), self.row("turn_context", {"model": "gpt-5.5"})]
        return self.put(f"rollout-{name}.jsonl", *[line(r) for r in [*head, *rows]])

    def append(self, path, rows):
        with open(path, "ab") as handle:
            for r in rows:
                handle.write(line(r))

    # ---- 扫描
    def scan_with(self, cache_dir):
        return codex.scan(self.book, self.ranges, cache_dir=cache_dir)["ranges"]["all"]

    def warm(self):
        return self.scan_with(self.cache)

    def cold(self):
        self.n += 1
        return self.scan_with(os.path.join(self.work, f"cold-{self.n}"))

    @staticmethod
    def tokens(bucket):
        return bucket["in"] + bucket["out"]

    def open_ledger(self):
        led = ledger_module.Ledger(self.ledger_path, today=TODAY).open()
        return led

    def use_ledger(self):
        led = self.open_ledger()
        ledger_module.activate(led)
        self.addCleanup(ledger_module.deactivate)
        return led


class ScanTests(AccountingCase):
    def test_resumed_session_segments_with_same_thread_are_both_counted(self):
        self.write([self.response("old-1", self.usage()), self.response("old-2", self.usage(50, 5, 0))])
        self.write([self.response("new-1", self.usage(70, 7, 0))], name="segment", sid="s")
        self.assertEqual(self.tokens(self.warm()), 252)

    def test_resumed_segments_overlap_and_incremental_append_do_not_double_count(self):
        self.write([self.response("r1", self.usage()), self.response("r2", self.usage(50, 5, 0))])
        segment = self.write([self.response("r2", self.usage(50, 5, 0)), self.response("r3", self.usage(70, 7, 0))],
                             name="segment", sid="s")
        self.assertEqual(self.tokens(self.warm()), 252)
        self.assertEqual(self.tokens(self.warm()), 252)
        self.append(segment, [self.response("r4", self.usage(30, 3, 0))])
        warm = self.warm()
        self.assertEqual(self.tokens(warm), 285)
        self.assertEqual(warm, self.cold())

    def test_segment_becoming_superset_rebuilds_warm_deduplication(self):
        self.write([self.response("r1", self.usage()), self.response("r2", self.usage(50, 5, 0))])
        segment = self.write([self.response("r2", self.usage(50, 5, 0)), self.response("r3", self.usage(70, 7, 0))],
                             name="segment", sid="s")
        self.warm()
        self.append(segment, [self.response("r1", self.usage()), self.response("r4", self.usage(30, 3, 0))])
        warm = self.warm()
        self.assertEqual(self.tokens(warm), 285)
        self.assertEqual(warm, self.cold())

    def test_legacy_first_overlap_keeps_response_identity_across_scans(self):
        for incremental in (False, True):
            with self.subTest(incremental=incremental):
                self.cache = os.path.join(self.work, f"cache-{incremental}")
                path = self.write([self.snapshot(self.usage())])
                if incremental:
                    self.warm()
                self.append(path, [self.response("r1", self.usage()), self.response("r2", self.usage(50, 5, 0))])
                segment = self.write([self.response("r1", self.usage()), self.response("r3", self.usage(70, 7, 0))],
                                     name="segment", sid="s")
                self.assertEqual(self.tokens(self.warm()), 252)
                os.unlink(segment)

    def test_response_only_and_dual_written_compaction(self):
        regular, compact, following = self.usage(), self.usage(254769, 1249, 0), self.usage(50, 5, 0)
        self.write([self.response("r1", regular), self.snapshot(regular),
                    self.response("compact", compact, self.usage(254869, 1269, 10), second=1),
                    self.snapshot(self.usage(0, 0, 0), regular, second=1),
                    self.response("r2", following, self.usage(254919, 1274, 10), second=2),
                    self.snapshot(following, self.usage(150, 25, 10), second=2)])
        self.assertEqual(self.tokens(self.warm()), 120 + 256018 + 55)

    def test_append_between_response_and_mirror_equals_cold_scan(self):
        path = self.write([self.response("r1", self.usage())])
        self.assertEqual(self.warm()["in"], 100)
        self.append(path, [self.snapshot(self.usage()), self.response("r1", self.usage()),
                           self.response("r2", self.usage(50, 5, 0), self.usage(150, 25, 10), second=1)])
        warm = self.warm()
        self.assertEqual(warm, self.cold())
        self.assertEqual(self.tokens(warm), 175)

    def test_owned_response_is_not_dropped_as_replay_burst(self):
        self.write([self.response(f"r{i}", self.usage(), self.usage(100 * (i + 1), 20 * (i + 1))) for i in range(6)])
        self.assertEqual(self.warm()["in"], 600)

    def test_interleaved_responses_and_legacy_first_mirrors(self):
        a, b, total = self.usage(), self.usage(50, 5, 0), self.usage(150, 25, 10)
        self.write([self.response("r1", a), self.response("r2", b, total), self.snapshot(a), self.snapshot(b, total),
                    self.snapshot(a, self.usage(250, 45, 20), second=1),
                    self.response("r3", a, self.usage(250, 45, 20), second=1)])
        self.assertEqual(self.tokens(self.warm()), 295)

    def test_legacy_only_fork_prefix_matches_new_parent_record(self):
        self.write([self.response("r1", self.usage()), self.snapshot(self.usage())])
        self.write([self.snapshot(self.usage()),
                    self.snapshot(self.usage(50, 5, 0), self.usage(150, 25), second=1)], "child", "s")
        self.assertEqual(self.tokens(self.warm()), 175)

    def test_fork_replayed_response_and_legacy_mirror_not_counted_twice(self):
        rows = [self.response("r1", self.usage()), self.snapshot(self.usage())]
        self.write(rows)
        self.write([*rows, self.response("r2", self.usage(50, 5, 0), self.usage(150, 25), owner="child", second=1)],
                   "child", "s")
        self.assertEqual(self.tokens(self.warm()), 175)


class ReportAndLedgerTests(AccountingCase):
    def collect(self, with_ledger=True):
        led = self.open_ledger() if with_ledger else None
        return output.collect({"codex": codex.scan}, ["codex"], cache_dir=self.cache, with_days=True,
                              now=datetime(2026, 12, 15, 12, 0).astimezone(), ledger=led)

    def views(self, collected):
        inputs = Inputs({"codex": collected["codex"]}, today=TODAY)
        return daily.build_daily_costs(inputs, "all"), wrapped.build_wrapped(inputs, "all")

    def test_codex_totals_agree_in_dashboard_wrapped_and_scan(self):
        use = dict(input_tokens=100, cached_input_tokens=60, output_tokens=20, reasoning_output_tokens=10,
                   total_tokens=120)
        self.write([self.snapshot(use)])
        collected = self.collect()
        daily_view, wrapped_view = self.views(collected)
        self.assertEqual(daily_view["daily"][0]["tokens"], 120)
        self.assertEqual(daily_view["models"][0]["tokens"], 120)
        self.assertEqual(wrapped_view["total_tokens"], 120)
        self.assertEqual(sum(wrapped_view["hours"]), 120)
        self.assertEqual(wrapped_view["top_model"]["tokens"], 120)

    def test_deleted_session_then_new_session_survives_flush_and_restart(self):
        old = self.write([self.snapshot(self.usage(100, 0, 0))])
        self.assertEqual(self.collect()["codex"]["ranges"]["all"]["in"], 100)
        os.unlink(old)
        self.write([self.snapshot(self.usage(60, 0, 0))], "new")
        self.assertEqual(self.collect()["codex"]["ranges"]["all"]["in"], 160)
        # 重启：缓存也清掉，只剩落盘的账本和现存日志
        self.cache = os.path.join(self.work, "restarted")
        collected = self.collect()
        self.assertEqual(collected["codex"]["ranges"]["all"]["in"], 160)
        daily_view, wrapped_view = self.views(collected)
        self.assertEqual(sum(v["tokens"] for v in daily_view["daily"]), 160)
        self.assertEqual(sum(v["tokens"] for v in daily_view["models"]), 160)
        self.assertEqual(wrapped_view["total_tokens"], 160)
        self.assertEqual(sum(wrapped_view["hours"]), 160)

    def test_all_deleted_logs_use_ledger(self):
        old = self.write([self.snapshot(self.usage(100, 0, 0))])
        self.assertEqual(self.collect()["codex"]["ranges"]["all"]["in"], 100)
        os.unlink(old)
        self.assertEqual(self.collect()["codex"]["ranges"]["all"]["in"], 100)

    def test_source_ledger_migrates_without_adding_existing_history_twice(self):
        write_json(self.ledger_path, {"v": 1, "tools": {"codex": {DAY: {"in": 100, "out": 0}}}})
        led = self.open_ledger()
        a = {"a": {DAY: {"in": 60, "out": 0}}}
        self.assertEqual(led.reconcile("codex", {DAY: {"in": 60}}, a)[DAY]["in"], 100)
        led.flush()
        led = self.open_ledger()
        b = {"b": {DAY: {"in": 20, "out": 0}}}
        self.assertEqual(led.reconcile("codex", {DAY: {"in": 20}}, b)[DAY]["in"], 120)
        self.assertEqual(led.reconcile("codex", {DAY: {"in": 60}}, a)[DAY]["in"], 120)

    def test_concurrent_source_saves_union_sources_and_keep_larger_known_source(self):
        first, second = self.open_ledger(), self.open_ledger()
        first.reconcile("codex", {DAY: {"in": 100}}, {"a": {DAY: {"in": 100}}})
        second.reconcile("codex", {DAY: {"in": 60}}, {"b": {DAY: {"in": 60}}})
        second.flush()
        first.flush()
        self.assertEqual(read_json(self.ledger_path)["tools"]["codex"][DAY]["in"], 160)
        later = self.open_ledger()
        later.reconcile("codex", {DAY: {"in": 120}}, {"a": {DAY: {"in": 120}}})
        later.flush()
        self.assertEqual(read_json(self.ledger_path)["tools"]["codex"][DAY]["in"], 180)

    def test_source_accounting_upgrade_can_correct_old_overcount(self):
        def reconcile(led, amount, version):
            return led.reconcile("codex", {DAY: {"in": amount}},
                                 {"a": {DAY: {"in": amount, "_accounting_version": version}}})[DAY]["in"]
        led = self.open_ledger()
        self.assertEqual(reconcile(led, 200, 1), 200)
        led.flush()
        led = self.open_ledger()
        self.assertEqual(reconcile(led, 100, 2), 100)
        led.flush()
        self.assertEqual(read_json(self.ledger_path)["tools"]["codex"][DAY]["in"], 100)

    def test_legacy_remainder_does_not_duplicate_models_or_invent_hours(self):
        old = {"in": 100, "out": 0, "cached": 0, "reason": 0, "models": {"old-model": {"in": 100}},
               "hours": [110] + [0] * 23}
        live = {"in": 60, "out": 0, "cached": 0, "reason": 0, "models": {"new-model": {"in": 60}},
                "hours": [60] + [0] * 23}
        write_json(self.ledger_path, {"v": 1, "tools": {"codex": {DAY: old}}})
        led = self.open_ledger()
        day = led.reconcile("codex", {DAY: live}, {"s": {DAY: live}})[DAY]
        self.assertEqual(day["in"], 100)
        self.assertEqual(sum(v.get("in", 0) for v in day["models"].values()), 100)
        self.assertEqual(day["models"]["unknown"]["in"], 40)
        self.assertEqual(sum(day["hours"]), 60)
        led.flush()
        saved = read_json(self.ledger_path)["tools"]["codex"][DAY]
        self.assertEqual(saved["models"], day["models"])
        self.assertEqual(saved["hours"], day["hours"])


class QwenSummaryTests(unittest.TestCase):
    MODEL = "qwen3-coder-plus"

    def request(self, record_id, session, tokens):
        when = datetime(2026, 12, 15, 8, 0).astimezone()
        return {"schemaVersion": 1, "id": record_id, "timestamp": when.isoformat(), "localDate": DAY,
                "sessionId": session, "model": self.MODEL, "inputTokens": tokens, "outputTokens": 0,
                "cachedTokens": 0, "thoughtsTokens": 0, "totalTokens": tokens}

    def summary(self, session, tokens):
        when = datetime(2026, 12, 15, 9, 0).astimezone()
        return {"version": 1, "sessionId": session, "timestamp": int(when.timestamp() * 1000),
                "startTime": int(when.timestamp() * 1000) - 1000, "project": "/tmp/qwen-project",
                "models": {self.MODEL: {"requests": 1, "inputTokens": tokens, "outputTokens": 0, "cachedTokens": 0,
                                        "thoughtsTokens": 0, "totalTokens": tokens}}}

    def test_qwen_partial_request_history_is_filled_from_summary(self):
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

            write(request, [self.request("r2", "s", 60)])
            write(summary, [self.summary("s", 160)])
            self.assertEqual(total(), (160, 160))
            write(request, [self.request(rid, "s", n) for rid, n in (("r1", 100), ("r2", 60), ("r3", 20))])
            self.assertEqual(total()[0], 180)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
