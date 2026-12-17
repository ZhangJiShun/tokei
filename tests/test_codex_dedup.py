"""Codex 去重：同一次会话的多份文件、分叉复制的开头、续页、归档搬家，以及单行记录的识别。

照新采集器 collector/tools/codex.py 的行为写：事件列表直接喂 canonical_copies / copied_prefix / file_days，
整条链路用 codex.scan 走临时 HOME 下的真实文件。
"""

import json
import os
import unittest
from datetime import datetime
from unittest import mock

import codex_support as cs
from codex_support import CodexTestCase, entry, event
from collector.tools import codex


def days_of(entries):
    """和 codex.summarize 同一套流程：留正本、剔除复制的开头、按天汇总，返回 {路径: 按天}。"""
    kept = codex.canonical_copies(entries)
    return {path: codex.file_days(kept[path]["events"][codex.copied_prefix(path, kept):], _book())
            for path in kept}


def _book():
    from rewrite_support import fixed_book
    return fixed_book()


E1 = event("2026-07-10T00:00:00+00:00", "2026-07-10", (100, 80, 5, 2), (100, 80, 5, 2))
E2 = event("2026-07-10T00:01:00+00:00", "2026-07-10", (150, 120, 8, 3), (50, 40, 3, 1))


class DedupedDaysTests(unittest.TestCase):
    def test_file_days_sums_each_model_row_from_increments(self):
        days = codex.file_days([E1, E2], _book())
        usage = days["2026-07-10"]["models"]["gpt-5.4"]
        self.assertEqual((usage["in"], usage["out"], usage["cr"], usage["reason"]), (30, 8, 120, 3))
        self.assertEqual(usage["credits"], 0.0)
        self.assertEqual(days["2026-07-10"]["in"], 150)

    def test_replayed_parent_snapshot_is_counted_once(self):
        replay = event("2026-07-10T01:00:00+00:00", "2026-07-10", (100, 80, 5, 2), (100, 80, 5, 2))
        child_inc = event("2026-07-10T01:01:00+00:00", "2026-07-10", (150, 120, 8, 3), (50, 40, 3, 1))
        days = days_of({"/p": entry("parent", [E1]),
                        "/c": entry("child", [replay, child_inc], parent="parent")})
        self.assertEqual(days["/p"]["2026-07-10"]["in"], 100)
        self.assertEqual(days["/c"]["2026-07-10"]["in"], 50)
        self.assertEqual(days["/c"]["2026-07-10"]["out"], 3)
        ph = datetime.fromisoformat(E1[0]).astimezone().hour
        ch = datetime.fromisoformat(child_inc[0]).astimezone().hour
        self.assertEqual(days["/p"]["2026-07-10"]["_hours"][False][ph], 105)
        self.assertEqual(days["/c"]["2026-07-10"]["_hours"][False][ch], 53)

    def test_matching_snapshots_in_independent_sessions_are_kept(self):
        other = event("2026-07-10T01:00:00+00:00", "2026-07-10", (100, 80, 5, 2), (100, 80, 5, 2))
        days = days_of({"/a": entry("a", [E1]), "/b": entry("b", [other])})
        self.assertEqual(days["/a"]["2026-07-10"]["in"], 100)
        self.assertEqual(days["/b"]["2026-07-10"]["in"], 100)

    def test_long_replay_without_parent_metadata_uses_indexed_prefix(self):
        c1 = event("2026-07-10T01:00:00+00:00", "2026-07-10", (100, 80, 5, 2), (100, 80, 5, 2))
        c2 = event("2026-07-10T01:01:00+00:00", "2026-07-10", (150, 120, 8, 3), (50, 40, 3, 1))
        c3 = event("2026-07-10T01:02:00+00:00", "2026-07-10", (175, 140, 10, 4), (25, 20, 2, 1))
        days = days_of({"/p": entry("parent", [E1, E2]), "/c": entry("child", [c1, c2, c3])})
        self.assertEqual(days["/p"]["2026-07-10"]["in"], 150)
        self.assertEqual(days["/c"]["2026-07-10"]["in"], 25)

    def test_events_without_cumulative_total_are_kept(self):
        a = event("2026-07-10T00:00:00+00:00", "2026-07-10", (None,) * 4, (25, 20, 2, 1))
        b = event("2026-07-10T00:01:00+00:00", "2026-07-10", (None,) * 4, (25, 20, 2, 1))
        days = days_of({"/a": entry("a", [a]), "/b": entry("b", [b])})
        self.assertEqual(days["/a"]["2026-07-10"]["in"], 25)
        self.assertEqual(days["/b"]["2026-07-10"]["in"], 25)


class SessionMetaAndPagesTests(CodexTestCase):
    def test_session_meta_prefers_own_id_over_parent_session_id(self):
        path = self.put("rollout-child.jsonl", cs.session_meta("child", "parent"))
        sid, parent, _ = codex.session_meta(path)
        self.assertEqual((sid, parent), ("child", "parent"))

    def test_session_meta_reads_legacy_nested_parent_id(self):
        meta = {"timestamp": "2024-01-08T00:00:00Z", "type": "session_meta",
                "payload": {"id": "child", "source": {"subagent": {"thread_spawn": {"parent_thread_id": "parent"}}}}}
        path = self.put("rollout-child.jsonl", cs.line(meta))
        sid, parent, _ = codex.session_meta(path)
        self.assertEqual((sid, parent), ("child", "parent"))

    def test_session_meta_reads_the_page_a_continuation_follows(self):
        base = {"thread_id": "session-A", "end_ordinal_exclusive": 20467}
        path = self.put("rollout-page.jsonl", cs.session_meta("session-A", history_base=base))
        self.assertEqual(codex.session_meta(path)[2], base)

    @staticmethod
    def paged(count, base=None, ts="2026-09-20T01:00:00+00:00", rids=()):
        events = [event(ts, "2026-09-20", (None,) * 4, (1, 0, 0, 0)) for _ in range(count)]
        return entry("session-A", events, page=base, rids=rids, size=count * 10)

    def test_continuation_pages_without_ids_are_both_kept(self):
        """旧式续页没有响应 ID。它事件更少，不能被当成前一页的副本整个丢掉。"""
        entries = {"page-a": self.paged(2366),
                   "page-b": self.paged(1379, {"thread_id": "session-A", "end_ordinal_exclusive": 20467},
                                        ts="2026-09-20T02:00:00+00:00")}
        self.assertEqual(sorted(codex.canonical_copies(entries)), ["page-a", "page-b"])

    def test_mirrors_of_one_continuation_page_count_once(self):
        base = {"thread_id": "session-A", "end_ordinal_exclusive": 20467}
        entries = {"sessions/page-a": self.paged(2366), "sessions/page-b": self.paged(1300, base),
                   "archived/page-b": self.paged(1379, dict(base))}
        self.assertEqual(sorted(codex.canonical_copies(entries)), ["archived/page-b", "sessions/page-a"])

    def test_two_copies_of_a_first_page_still_count_once(self):
        entries = {"sessions/a": self.paged(10), "archived/a": self.paged(12)}
        self.assertEqual(list(codex.canonical_copies(entries)), ["archived/a"])

    def test_parse_file_records_the_page_header_in_the_cache_entry(self):
        base = {"thread_id": "session-A", "end_ordinal_exclusive": 2}
        path = self.put("rollout-b.jsonl", cs.session_meta("session-A", history_base=base))
        parsed = codex.parse_file(path, os.stat(path), None)
        self.assertEqual(parsed["page"], base)
        self.assertEqual(parsed["sid"], "session-A")

    def test_canonical_choice_never_touches_the_disk(self):
        entries = {"/nowhere/a": entry("s", [E1] * 3), "/nowhere/b": entry("s", [E1] * 2, rids=["x"])}
        with mock.patch("builtins.open", side_effect=AssertionError("no file read needed")):
            self.assertEqual(len(codex.canonical_copies(entries)), 2)

    def test_scan_counts_both_pages_of_a_paginated_session(self):
        """前页累计 300（100 + 200），续页再加 50，合计 350。"""
        base = {"thread_id": "session-A", "end_ordinal_exclusive": 2}
        self.put("rollout-page-a.jsonl", cs.session_meta("session-A"),
                 cs.turn_context("2024-01-08T00:00:00Z", "gpt-5.5"),
                 cs.token_count("2024-01-08T00:01:00Z", (100, 0, 0, 0), (100, 0, 0, 0)),
                 cs.token_count("2024-01-08T00:02:00Z", (300, 0, 0, 0), (200, 0, 0, 0)))
        self.put("rollout-page-b.jsonl", cs.session_meta("session-A", history_base=base),
                 cs.turn_context("2024-01-08T00:03:00Z", "gpt-5.5"),
                 cs.token_count("2024-01-08T00:04:00Z", (350, 0, 0, 0), (50, 0, 0, 0)))
        usage = self.total()
        self.assertEqual(usage["in"], 350)
        self.assertEqual(usage["sessions"], 1, "两页是同一次会话")


class ScanDedupTests(CodexTestCase):
    def test_scan_attributes_each_increment_to_the_active_model(self):
        self.put("rollout-models.jsonl", cs.session_meta("models"),
                 cs.turn_context("2024-01-08T00:00:00Z", "gpt-5.4"),
                 cs.token_count("2024-01-08T00:01:00Z", (100, 80, 10, 4), (100, 80, 10, 4)),
                 cs.turn_context("2024-01-08T00:02:00Z", "gpt-5.5"),
                 cs.token_count("2024-01-08T00:03:00Z", (150, 120, 15, 6), (50, 40, 5, 2)))
        rows = self.rows(self.total())
        self.assertEqual({k: rows["gpt-5.4"][k] for k in ("in", "cr", "out", "reason")},
                         {"in": 20, "cr": 80, "out": 10, "reason": 4})
        self.assertEqual((rows["openai/gpt-5.5"]["in"], rows["openai/gpt-5.5"]["cr"]), (10, 40))

    def test_late_gpt6_model_fields_after_a_huge_profile_keep_their_models(self):
        records = [cs.session_meta("late-models")]
        for index, variant in enumerate(("astra", "sol", "luna")):
            records.append(cs.line({"timestamp": f"2024-01-08T00:0{index * 2}:00Z", "type": "turn_context",
                                    "payload": {"permission_profile": {"description": "x" * 12_000,
                                                                       "model": "nested-decoy"},
                                                "model": f"gpt-6-{variant}"}}))
            records.append(cs.token_count(f"2024-01-08T00:0{index * 2 + 1}:00Z",
                                          (100 * (index + 1), 80 * (index + 1), 10 * (index + 1), 4 * (index + 1)),
                                          (100, 80, 10, 4)))
        self.put("rollout-late-models.jsonl", *records)
        first, again = self.total(), self.total()
        self.assertEqual(first, again)
        self.assertNotIn("unknown", self.rows(first))
        self.assertNotIn("nested-decoy", self.rows(first))
        self.assertEqual(len(first["models"]), 3)
        for row in first["models"]:
            self.assertEqual((row["in"], row["cr"], row["out"], row["reason"]), (20, 80, 10, 4))
        self.assertEqual((first["in"], first["out"], first["cached"], first["reason"]), (60, 30, 240, 12))

    def test_scan_ignores_runtime_quota_label_for_model_attribution(self):
        # rate_limits.limit_name 是额度/路由名，不是用户选的模型，不能凭空造出一个模型桶
        self.put("rollout-runtime-label.jsonl", cs.session_meta("runtime-label"),
                 cs.turn_context("2024-01-08T00:00:00Z", "gpt-5.5"),
                 cs.token_count("2024-01-08T00:01:00Z", (100, 80, 10, 4), (100, 80, 10, 4),
                                rate_limits={"limit_name": "GPT-5.3-Codex-Spark"}))
        rows = self.rows(self.total())
        self.assertEqual(sorted(rows), ["openai/gpt-5.5"])
        self.assertEqual((rows["openai/gpt-5.5"]["in"], rows["openai/gpt-5.5"]["cr"]), (20, 80))

    def test_scan_mixes_legacy_and_ordinal_records_with_model_attribution(self):
        self.put("rollout-mixed-formats.jsonl", cs.session_meta("mixed-formats"),
                 cs.turn_context("2024-01-08T00:00:00Z", "gpt-5.4"),
                 cs.token_count("2024-01-08T00:01:00Z", (100, 80, 10, 4), (100, 80, 10, 4), ordinal=1),
                 cs.turn_context("2024-01-08T00:02:00Z", "gpt-5.5", ordinal=2),
                 cs.token_count("2024-01-08T00:03:00Z", (150, 120, 15, 6), (50, 40, 5, 2)))
        usage = self.total()
        self.assertEqual((usage["in"], usage["cached"], usage["out"], usage["reason"]), (30, 120, 15, 6))
        self.assertEqual(usage["sessions"], 1)
        rows = self.rows(usage)
        self.assertEqual([rows["gpt-5.4"][k] for k in ("in", "cr", "out", "reason")], [20, 80, 10, 4])
        self.assertEqual([rows["openai/gpt-5.5"][k] for k in ("in", "cr", "out", "reason")], [10, 40, 5, 2])

    def test_records_without_timestamp_do_not_poison_dedup_or_model(self):
        no_ts_model = cs.line({"ordinal": 1, "type": "turn_context",
                               "payload": {"model": "gpt-5.5", "cwd": "/tmp/project"}})
        no_ts_token = json.loads(cs.token_count("2024-01-08T00:01:00Z", (100, 80, 5, 2), (100, 80, 5, 2), ordinal=2))
        no_ts_token.pop("timestamp")
        self.put("rollout-missing-timestamp.jsonl", cs.session_meta("missing-timestamp"),
                 cs.turn_context("2024-01-08T00:00:00Z", "gpt-5.4"), no_ts_model, cs.line(no_ts_token),
                 cs.token_count("2024-01-08T00:02:00Z", (100, 80, 5, 2), (100, 80, 5, 2), ordinal=3))
        usage = self.total()
        self.assertEqual((usage["in"], usage["cached"], usage["out"], usage["reason"]), (20, 80, 5, 2))
        self.assertEqual(set(self.rows(usage)), {"gpt-5.4"})

    def test_scan_keeps_child_increment_and_drops_replayed_history(self):
        inherited, total, last = (100, 80, 5, 2), (150, 120, 8, 3), (50, 40, 3, 1)
        self.put("rollout-parent.jsonl", cs.session_meta("parent"),
                 cs.token_count("2024-01-08T00:00:00Z", inherited, inherited))
        self.put("rollout-child.jsonl", cs.session_meta("child", "parent"),
                 cs.token_count("2024-01-08T01:00:00Z", inherited, inherited),
                 cs.token_count("2024-01-08T01:01:00Z", total, last))
        usage = self.total()
        self.assertEqual((usage["in"] + usage["cached"], usage["cached"], usage["out"], usage["reason"]),
                         (150, 120, 8, 3))
        self.assertEqual(usage["sessions"], 2)

    def test_scan_keeps_independent_sessions_with_same_snapshot(self):
        same = (100, 80, 5, 2)
        self.put("rollout-first.jsonl", cs.session_meta("first"), cs.token_count("2024-01-08T00:00:00Z", same, same))
        self.put("rollout-second.jsonl", cs.session_meta("second"), cs.token_count("2024-01-08T01:00:00Z", same, same))
        usage = self.total()
        self.assertEqual((usage["in"] + usage["cached"], usage["cached"], usage["out"], usage["reason"]),
                         (200, 160, 10, 4))
        self.assertEqual(usage["sessions"], 2)

    def test_scan_includes_active_and_archived_sessions(self):
        a, b = (100, 80, 5, 2), (50, 40, 3, 1)
        self.put("2024/01/08/rollout-active.jsonl", cs.session_meta("active"), cs.token_count("2024-01-08T00:01:00Z", a, a))
        self.put("rollout-archived.jsonl", cs.session_meta("archived"), cs.token_count("2024-01-08T01:01:00Z", b, b),
                 archived=True)
        usage = self.total()
        self.assertEqual((usage["in"] + usage["cached"], usage["cached"], usage["out"], usage["reason"]),
                         (150, 120, 8, 3))
        self.assertEqual(usage["sessions"], 2)

    def test_cross_directory_copy_uses_more_complete_session_once(self):
        first = cs.token_count("2024-01-08T00:01:00Z", (100, 80, 5, 2), (100, 80, 5, 2))
        second = cs.token_count("2024-01-08T00:02:00Z", (150, 120, 8, 3), (50, 40, 3, 1))
        self.put("rollout-shared-active.jsonl", cs.session_meta("shared"), first)
        self.put("rollout-shared-archived.jsonl", cs.session_meta("shared"), first, second, archived=True)
        usage = self.total()
        self.assertEqual((usage["in"] + usage["cached"], usage["cached"], usage["out"], usage["reason"]),
                         (150, 120, 8, 3))
        self.assertEqual(usage["sessions"], 1)

    def test_moving_session_to_archive_preserves_total_without_duplicates(self):
        active = self.put("rollout-moved.jsonl", cs.session_meta("moved"),
                          cs.token_count("2024-01-08T00:01:00Z", (100, 80, 5, 2), (100, 80, 5, 2)))
        before = self.total()
        target = os.path.join(self.home, ".codex", "archived_sessions", "rollout-moved.jsonl")
        os.makedirs(os.path.dirname(target))
        os.rename(active, target)
        after = self.total()
        self.assertEqual(before["in"] + before["cached"], 100)
        self.assertEqual(after["in"] + after["cached"], 100)
        self.assertEqual(after["sessions"], 1)
        files = cs.read_json(os.path.join(self.cache, "codex.json"))["files"]
        self.assertEqual(list(files), [os.path.realpath(target)])

    def test_same_response_id_in_two_copies_of_a_session_counts_once(self):
        record = cs.usage_record("2024-01-08T00:01:00Z", "resp-1", (100, 80, 5, 2), (100, 80, 5, 2))
        self.put("rollout-dup-a.jsonl", cs.session_meta("dup"), record)
        self.put("rollout-dup-b.jsonl", cs.session_meta("dup"), record, archived=True)
        usage = self.total()
        self.assertEqual((usage["in"], usage["cached"], usage["out"]), (20, 80, 5))
        self.assertEqual(usage["sessions"], 1)

    def test_same_second_replay_burst_without_ids_is_dropped(self):
        replay = [cs.token_count("2024-01-08T00:00:00Z", (n * 10, 0, 0, 0), (10, 0, 0, 0)) for n in range(1, 6)]
        real = cs.token_count("2024-01-08T00:05:00Z", (60, 0, 0, 0), (10, 0, 0, 0))
        self.put("rollout-burst.jsonl", cs.session_meta("burst"), *replay, real)
        self.assertEqual(self.total()["in"], 10)


class AppendAndCacheTests(CodexTestCase):
    def test_scan_parses_only_appended_codex_records(self):
        path = self.put("rollout-growing.jsonl", cs.session_meta("growing"),
                        cs.turn_context("2024-01-08T00:00:00Z", "gpt-5.4"),
                        cs.token_count("2024-01-08T00:01:00Z", (100, 80, 5, 2), (100, 80, 5, 2)))
        self.scan()
        with open(path, "ab") as handle:
            handle.write(cs.token_count("2024-01-08T00:02:00Z", (100, 80, 5, 2), (100, 80, 5, 2)))
            handle.write(cs.token_count("2024-01-08T00:03:00Z", (150, 120, 8, 3), (50, 40, 3, 1)))
        fed = []
        real_feed = codex.FileParser.feed
        with mock.patch.object(codex, "session_meta", side_effect=AssertionError("续读应复用已记的会话信息")), \
             mock.patch.object(codex.FileParser, "feed", autospec=True,
                               side_effect=lambda self, raw: (fed.append(raw), real_feed(self, raw))[1]):
            usage = self.total()
        self.assertEqual(len(fed), 2, "只读新追加的两行")
        self.assertEqual((usage["in"] + usage["cached"], usage["cached"], usage["out"]), (150, 120, 8))
        self.assertEqual(self.rows(usage)["gpt-5.4"]["in"], 30)

    def test_rewritten_prefix_is_reparsed_from_zero(self):
        """文件前半被改写（大小没变小）：校验块对不上，不能沿用旧进度。"""
        lines = [cs.session_meta("rw"), cs.turn_context("2024-01-08T00:00:00Z", "gpt-5.4"),
                 cs.token_count("2024-01-08T00:01:00Z", (100, 80, 5, 2), (100, 80, 5, 2))]
        path = self.put("rollout-rw.jsonl", *lines)
        self.assertEqual(self.total()["in"], 20)
        lines[2] = cs.token_count("2024-01-08T00:01:00Z", (900, 80, 5, 2), (900, 80, 5, 2))
        cs.write_lines(path, lines + [cs.token_count("2024-01-08T00:02:00Z", (950, 80, 6, 2), (50, 0, 1, 0))])
        self.assertEqual(self.total()["in"] + self.total()["cached"], 950)

    def test_half_written_last_line_waits_until_it_is_complete(self):
        path = self.put("rollout-half.jsonl", cs.session_meta("half"))
        full = cs.token_count("2024-01-08T00:01:00Z", (100, 80, 5, 2), (100, 80, 5, 2))
        with open(path, "ab") as handle:
            handle.write(full[:-30])
        self.assertEqual(self.total()["in"], 0)
        with open(path, "ab") as handle:
            handle.write(full[-30:])
        usage = self.total()
        self.assertEqual((usage["in"], usage["cached"]), (20, 80))

    def test_deleted_cache_rebuilds_the_same_result(self):
        self.put("rollout-rebuild.jsonl", cs.session_meta("rebuild"),
                 cs.token_count("2024-01-08T00:01:00Z", (100, 80, 5, 2), (100, 80, 5, 2)))
        first = self.total()
        os.unlink(os.path.join(self.cache, "codex.json"))
        self.assertEqual(self.total(), first)
        self.assertTrue(os.path.exists(os.path.join(self.cache, "codex.json")))

    def test_cache_from_another_rules_version_is_discarded(self):
        self.put("rollout-rules.jsonl", cs.session_meta("rules"),
                 cs.token_count("2024-01-08T00:01:00Z", (100, 80, 5, 2), (100, 80, 5, 2)))
        first = self.total()
        cache_path = os.path.join(self.cache, "codex.json")
        payload = cs.read_json(cache_path)
        payload["rules"] = codex.RULES_VERSION - 1
        for item in payload["files"].values():
            item["events"] = []
        cs.write_json(cache_path, payload)
        self.assertEqual(self.total(), first)

    def test_cache_entry_with_broken_shape_is_parsed_again(self):
        self.put("rollout-bad.jsonl", cs.session_meta("bad"),
                 cs.token_count("2024-01-08T00:01:00Z", (100, 80, 5, 2), (100, 80, 5, 2)))
        first = self.total()
        cache_path = os.path.join(self.cache, "codex.json")
        payload = cs.read_json(cache_path)
        for item in payload["files"].values():
            item["events"] = [["not", "an", "event"]]
        cs.write_json(cache_path, payload)
        self.assertEqual(self.total(), first)


class TokenLineTests(unittest.TestCase):
    """单行记录怎么认：字段顺序、紧凑 JSON、嵌套的同名字段、超大无关记录。"""

    @staticmethod
    def parse(*raws):
        parser = codex.FileParser("s")
        for raw in raws:
            parser.feed(raw)
        return parser

    @staticmethod
    def token(ts, last=(10, 0, 5, 0), total=(10, 0, 5, 0), compact=False, **extra):
        record = {"timestamp": ts, "type": "event_msg",
                  "payload": {"type": "token_count", "info": {
                      "total_token_usage": dict(zip(cs.FOUR, total)),
                      "last_token_usage": dict(zip(cs.FOUR, last))}}}
        record.update(extra)
        return (json.dumps(record, separators=(",", ":") if compact else None) + "\n").encode()

    def test_model_after_large_permission_profile(self):
        raw = (json.dumps({"timestamp": "2026-09-23T01:00:00Z", "type": "turn_context",
                           "payload": {"permission_profile": {"entries": "x" * 12_000, "model": "nested-decoy"},
                                       "model": "gpt-6-astra"}}) + "\n").encode()
        self.assertEqual(self.parse(raw).model, "gpt-6-astra")

    def test_accepts_reordered_top_level_fields_and_ignores_nested_type_decoys(self):
        model = (json.dumps({"payload": {"model": "gpt-5.5"}, "ordinal": 4, "metadata": {"type": "event_msg"},
                             "type": "turn_context", "timestamp": "2026-07-13T01:02:02Z"},
                            separators=(",", ":")) + "\n").encode()
        token = (json.dumps({"payload": {"type": "token_count", "info": {
                                 "last_token_usage": {"input_tokens": 7}, "total_token_usage": {"input_tokens": 7}}},
                             "ordinal": 5, "type": "event_msg", "timestamp": "2026-07-13T01:02:03Z"},
                            separators=(",", ":")) + "\n").encode()
        decoy = (json.dumps({"timestamp": "2026-07-13T01:02:04Z", "ordinal": 6, "type": "response_item",
                             "payload": {"content": {"type": "event_msg", "payload": {"type": "token_count"}}}},
                            separators=(",", ":")) + "\n").encode()
        parser = self.parse(model, token, decoy)
        self.assertEqual(parser.model, "gpt-5.5")
        self.assertEqual([e[codex.USAGE] for e in parser.events], [[7, 0, 0, 0]])

    def test_accepts_mixed_legacy_and_ordinal_token_and_model_records(self):
        def ctx(ts, model, **extra):
            return (json.dumps({"timestamp": ts, "type": "turn_context", "payload": {"model": model}, **extra}) + "\n").encode()
        parser = codex.FileParser("s")
        parser.feed(ctx("2026-07-13T01:02:00Z", "gpt-5.4"))
        parser.feed(self.token("2026-07-13T01:02:01Z", last=(10, 0, 0, 0), total=(10, 0, 0, 0)))
        parser.feed(ctx("2026-07-13T01:02:02Z", "gpt-5.5", ordinal=2))
        parser.feed(self.token("2026-07-13T01:02:03Z", last=(20, 0, 0, 0), total=(30, 0, 0, 0), ordinal=3))
        self.assertEqual([(e[codex.MODEL], e[codex.USAGE][0]) for e in parser.events],
                         [("gpt-5.4", 10), ("gpt-5.5", 20)])

    def test_large_unrelated_record_that_mentions_token_count_is_not_a_token_record(self):
        unrelated = (b'{"timestamp":"2026-07-13T01:02:02Z","type":"response_item",'
                     b'"payload":{"content":"mentions \\"token_count\\" ' + b"x" * (2 * 1024 * 1024) + b'"}}\n')
        parser = self.parse(unrelated, self.token("2026-07-13T01:02:03Z"))
        self.assertEqual(len(parser.events), 1)

    def test_accepts_compact_json(self):
        parser = self.parse(self.token("2026-07-13T01:02:03Z", compact=True))
        self.assertEqual([e[codex.USAGE] for e in parser.events], [[10, 0, 5, 0]])

    def test_model_from_large_ordinal_context_does_not_need_the_whole_line_shape(self):
        context = (b'{"timestamp":"2026-07-13T01:02:02Z","ordinal":2,"type":"turn_context",'
                   b'"payload":{"model":"gpt-5.4","instructions":"' + b"x" * (2 * 1024 * 1024) + b'"}}\n')
        parser = self.parse(context, self.token("2026-07-13T01:02:03Z", compact=True))
        self.assertEqual(parser.events[0][codex.MODEL], "gpt-5.4")


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
