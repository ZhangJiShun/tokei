"""Claude 多账号额度周期：账号列表、周期认领、用量归属、可疑周期标记、锚点落盘。

直接测新采集器的 collector/commands（quota_detail、quota_cycles、refresh、cli）。
状态文件都放进临时 HOME / TOKEI_HOME，不读真实 ~/.tokei；事件来源用假的，不读真实日志。
"""
import json
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from collector.commands import cli, quota_cycles, quota_detail, refresh  # noqa: E402

DAY = 86400
NOW = 1_800_000_000
ORG_A = "bdd716b7-1111-4222-8333-444455556666"
ORG_B = "ea7f7362-aaaa-4bbb-8ccc-ddddeeeeffff"
SESSION = "2059f132-ddb8-412a-8e94-58f4ce0a5e03"
OTHER = "52c3b7b3-780e-407d-8781-12e968cb77dd"
THIRD = "11111111-2222-4333-8444-555555555555"
FOURTH = "66666666-7777-4888-8999-aaaaaaaaaaaa"


def _account(org, number, q7, reset, updated, live=False):
    return {"org": org, "number": number, "live": live, "q7": q7, "q7_reset": reset,
            "q_updated": updated, "q7_stale": not live}


class StateTestCase(unittest.TestCase):
    """HOME 和 TOKEI_HOME 都指到临时目录；账号文件、周期锚点、设置文件都在里面。"""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.state = self.root / ".tokei"
        self.state.mkdir()
        patcher = mock.patch.dict(os.environ, {"HOME": str(self.root), "TOKEI_HOME": str(self.state),
                                               "TZ": "Asia/Shanghai"}, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        time.tzset()
        self.addCleanup(time.tzset)

    def write_state(self, name, value):
        (self.state / name).write_text(value if isinstance(value, str) else json.dumps(value), encoding="utf-8")


class ClaudeAccountHelpersTests(StateTestCase):
    def test_accounts_only_count_with_two_or_more(self):
        one = {"claude": {"accounts": [_account(ORG_A, 1, 10, 9 * DAY, 100)]}}
        two = {"claude": {"accounts": [_account(ORG_A, 1, 10, 9 * DAY, 100),
                                       _account(ORG_B, 2, 20, 9 * DAY, 200, live=True)]}}
        self.assertEqual(quota_detail.claude_accounts(one), [])
        self.assertEqual(quota_detail.claude_accounts({}), [])
        self.assertEqual(quota_detail.claude_accounts({"claude": {"accounts": "junk"}}), [])
        self.assertEqual([a["org"] for a in quota_detail.claude_accounts(two)], [ORG_A, ORG_B])

    def test_legacy_mixed_cycles_go_to_the_account_with_the_same_weekly_reset_time(self):
        week = 7 * DAY
        a_reset, b_reset = 40 * DAY + 5000, 40 * DAY + 90000
        anchors = {"claude": [
            {"reset": a_reset - 3 * week + 30, "max_used": 92.0},      # A 的老周期（差几十秒的抖动）
            {"reset": a_reset - week, "max_used": 100.0},
            {"reset": b_reset - week, "max_used": 15.0},               # B 的老周期
            {"reset": a_reset - 2 * week + 40000, "max_used": 55.0},   # 谁的时刻都对不上：不认领
            {"reset": a_reset, "max_used": 97.0}]}                     # A 已有的当前周期（下面先放进去）
        anchors["claude@" + ORG_A] = [{"reset": a_reset, "max_used": 97.0}]
        accounts = [_account(ORG_A, 1, 97, a_reset, 10), _account(ORG_B, 2, 0, b_reset, 10)]
        quota_cycles.adopt_legacy_claude_anchors(anchors, accounts)
        self.assertEqual(sorted(r["max_used"] for r in anchors["claude@" + ORG_A]), [92.0, 97.0, 100.0])
        self.assertEqual([r["max_used"] for r in anchors["claude@" + ORG_B]], [15.0])
        self.assertEqual(len(anchors["claude"]), 5)                      # 原表不动

    def test_signed_out_account_keeps_its_own_anchor_until_its_reset_passes(self):
        anchors = {}
        accounts = [_account(ORG_A, 1, 77, 5 * DAY, 100),          # 没登录，重置时间还没到：照记
                    _account(ORG_B, 2, 4, 6 * DAY, 200, live=True),
                    _account("c0ffee00-0000-4000-8000-000000000000", 3, 9, 1 * DAY, 50)]  # 重置时间已过：不记
        self.assertTrue(quota_detail.record_account_anchors(anchors, accounts, now=2 * DAY))
        self.assertEqual(sorted(anchors), ["claude@" + ORG_A, "claude@" + ORG_B])
        self.assertEqual(anchors["claude@" + ORG_A][0]["max_used"], 77.0)
        self.assertEqual(anchors["claude@" + ORG_A][0]["last_seen"], 100)

    def test_segment_org_follows_the_switch_timeline(self):
        segments = [(100, 200, ORG_A), (200, 400, ORG_B), (400, None, ORG_A)]
        self.assertIsNone(quota_detail.segment_org(segments, 50))
        self.assertEqual(quota_detail.segment_org(segments, 150), ORG_A)
        self.assertEqual(quota_detail.segment_org(segments, 200), ORG_B)
        self.assertEqual(quota_detail.segment_org(segments, 999), ORG_A)
        self.assertIsNone(quota_detail.segment_org([], 150))

    def test_resolver_layers_tag_subagent_scratchpad(self):
        sep = os.sep
        main = f"/p/proj/{SESSION}.jsonl"
        sub = f"/p/proj/{SESSION}{sep}subagents{sep}agent-1.jsonl".replace("/", sep)
        main = main.replace("/", sep)
        scratch = f"{sep}p{sep}tmp-{SESSION}-scratchpad-t1{sep}{OTHER}.jsonl"
        scratch_sub = f"{sep}p{sep}tmp-{SESSION}-scratchpad-t1{sep}{OTHER}{sep}subagents{sep}agent-2.jsonl"
        untagged = f"{sep}p{sep}proj{sep}{THIRD}.jsonl"
        mixed = f"{sep}p{sep}proj{sep}{FOURTH}.jsonl"
        resolve = quota_detail.path_resolver({
            main: [ORG_A], sub: [], scratch: [], scratch_sub: [], untagged: [], mixed: [ORG_A, ORG_B]})
        self.assertEqual(resolve(main), (ORG_A, "tag"))
        self.assertEqual(resolve(sub), (ORG_A, "inherit"))
        self.assertEqual(resolve(scratch), (ORG_A, "inherit"))
        self.assertEqual(resolve(scratch_sub), (ORG_A, "inherit"))      # 临时会话下的子任务，沿着两层找
        self.assertEqual(resolve(untagged), (None, None))
        self.assertEqual(resolve(mixed), (None, None))                  # 一个文件里两个账号：不下结论

    def test_window_attribution_prefers_timeline_then_tags_then_unknown(self):
        sep = os.sep
        main = f"{sep}p{sep}{SESSION}.jsonl"
        sub = f"{sep}p{sep}{SESSION}{sep}subagents{sep}a.jsonl"
        loose = f"{sep}p{sep}{THIRD}.jsonl"
        resolve = quota_detail.path_resolver({main: [ORG_A], sub: [], loose: []})
        segments = [(100, 200, ORG_B)]
        events = [(10, "d", 1000, None, main),      # 周期外
                  (50, "d", 100, None, main),       # 时间线之前：用自带标记
                  (60, "d", 20, None, sub),         # 时间线之前：子任务继承
                  (120, "d", 40, None, main),       # 时间线说 B，标记说 A：以时间线为准，记一笔冲突
                  (150, "d", 7, None, loose),       # 没标记，时间线说 B
                  (300, "d", 5, None, loose)]       # 时间线之后又没标记：未知
        by_org, unknown, layers, _cost = quota_detail.window_attribution(events, resolve, segments, 20, 400)
        self.assertEqual(by_org, {ORG_A: 120, ORG_B: 47})
        self.assertEqual(unknown, 5)
        self.assertEqual(layers, {"tag": 100, "inherit": 20, "timeline": 47, "conflict": 40})

    def test_file_orgs_cache_rereads_only_changed_files(self):
        log = self.root / "a.jsonl"
        log.write_text('{"type":"bridge-session","ownerOrganizationUuid":"%s"}\n{"x":1}\n' % ORG_A)
        cache = str(self.root / "orgs.json")
        self.assertEqual(quota_detail.file_orgs([str(log)], cache), {str(log): [ORG_A]})
        real_open = open
        reads = []

        def spy(path, *args, **kwargs):
            reads.append(str(path))
            return real_open(path, *args, **kwargs)
        with mock.patch("builtins.open", spy):
            quota_detail.file_orgs([str(log)], cache)
        self.assertNotIn(str(log), reads)                                # 没变过的文件命中缓存，不重读
        log.write_text('{"ownerOrganizationUuid":"%s"}\n' % ORG_B)
        self.assertEqual(quota_detail.file_orgs([str(log)], cache), {str(log): [ORG_B]})
        self.assertEqual(quota_detail.file_orgs([], cache), {})

    def test_suspect_flags_cycles_far_from_the_typical_ratio(self):
        cycles = [{"tokens": 1000, "used_pct": 10, "tokens_known": True},
                  {"tokens": 2100, "used_pct": 20, "tokens_known": True},
                  {"tokens": 1900, "used_pct": 20, "tokens_known": True},
                  {"tokens": 50000, "used_pct": 10, "tokens_known": True},
                  {"tokens": 0, "used_pct": 0, "tokens_known": True}]
        quota_detail.flag_suspect(cycles)
        self.assertEqual([bool(c.get("suspect")) for c in cycles], [False, False, False, True, False])
        few = [{"tokens": 1, "used_pct": 50, "tokens_known": True}]
        quota_detail.flag_suspect(few)
        self.assertNotIn("suspect", few[0])                              # 样本太少不下结论

    def test_timeline_file_roundtrip_and_junk(self):
        path = self.root / "claude_accounts.json"
        path.write_text(json.dumps({"timeline": [
            {"t": 300, "org": ORG_B}, {"t": 100, "org": ORG_A}, {"t": "x", "org": ORG_A}, "nope", {"t": 5}]}))
        self.assertEqual(quota_detail.account_segments(str(path)), [(100, 300, ORG_A), (300, None, ORG_B)])
        self.assertEqual(quota_detail.account_segments(str(self.root / "missing.json")), [])
        path.write_text("not json")
        self.assertEqual(quota_detail.account_segments(str(path)), [])


class FakeEvents:
    """额度周期要的带时间戳事件，直接给定，不读真实日志缓存。"""

    def __init__(self, claude_events=(), file_orgs=None):
        self.claude_events = list(claude_events)
        self.orgs = dict(file_orgs or {})

    def claude_paths(self):
        return list(self.orgs)

    def claude(self, with_path=False):
        return [tuple(e) if with_path else tuple(e[:4]) for e in self.claude_events]

    def codex(self, spans):
        return []

    def gemini_entries(self):
        return {}

    gemini_cost = None


class AccountCyclesDetailTests(StateTestCase):
    def _detail(self, payload, anchors, segments, events, charted=("claude", "codex"), file_orgs=None):
        """charted：哪些工具有周期锚点；账号锚点（claude@…）直接写在 anchors 里。"""
        anchors = {tool: rows for tool, rows in anchors.items()
                   if tool in charted or tool.startswith(quota_cycles.CLAUDE_ACCOUNT_PREFIX)}
        self.write_state("quota_cycles.json", {"anchors": anchors})
        timeline = [{"t": lo, "org": org} for lo, _hi, org in segments]
        self.write_state("claude_accounts.json", {"timeline": timeline})
        orgs = dict(file_orgs or {})
        fake = FakeEvents(events, orgs)
        with mock.patch.object(quota_detail, "file_orgs",
                               lambda found, cache_path=None: {p: v for p, v in orgs.items() if p in found}):
            return quota_detail.build_quota_detail(payload, {}, fake, None, {}, NOW)

    def _two_account_payload(self, reset):
        return {"claude": {"accounts": [_account(ORG_A, 1, 77, reset, NOW - 600),
                                        _account(ORG_B, 2, 4, reset, NOW - 30, live=True)]}}

    def test_two_accounts_replace_the_mixed_claude_cycles(self):
        reset = NOW + 3 * DAY
        payload = self._two_account_payload(reset)
        anchors = {
            "claude": [{"reset": reset, "max_used": 50}],
            "codex": [{"reset": reset, "max_used": 20}],
            "claude@" + ORG_A: [{"reset": reset, "max_used": 77}],
            "claude@" + ORG_B: [{"reset": reset, "max_used": 4}],
        }
        start = reset - 7 * DAY
        segments = [(start, start + 1000, ORG_A), (start + 1000, None, ORG_B)]
        events = [(start - 5, "d", 1, None, "/x/old.jsonl"),        # 日志从周期开头之前就有，所以算覆盖到了
                  (start + 500, "d", 700, None, "/x/a.jsonl"), (start + 2000, "d", 30, None, "/x/b.jsonl"),
                  (start + 3000, "d", 9, None, "/x/none.jsonl")]
        result = self._detail(payload, anchors, segments, events, file_orgs={"/x/a.jsonl": [ORG_B]})
        by_account = {c.get("account"): c for c in result["cycles"] if c["tool"] == "claude"}
        self.assertEqual(set(by_account), {ORG_A, ORG_B})          # 没有混合的 claude 周期
        self.assertEqual(by_account[ORG_A]["tokens"], 700)            # 时间线说是 A（哪怕文件标记写着 B）
        self.assertEqual(by_account[ORG_B]["tokens"], 30 + 9)
        self.assertEqual(by_account[ORG_B]["attribution"],
                         {"tag": 0, "inherit": 0, "timeline": 739, "conflict": 700})
        self.assertEqual(by_account[ORG_B]["unattributed"], 0)
        self.assertTrue(by_account[ORG_A]["tokens_known"])
        self.assertEqual(by_account[ORG_A]["used_pct"], 77)
        self.assertFalse(by_account[ORG_A]["approx"])
        self.assertEqual([c["tool"] for c in result["cycles"] if c["tool"] == "codex"], ["codex"])

    def test_account_cycle_cost_follows_the_same_attribution_as_tokens(self):
        reset = NOW + 3 * DAY
        payload = self._two_account_payload(reset)
        anchors = {"claude@" + ORG_A: [{"reset": reset, "max_used": 77}],
                   "claude@" + ORG_B: [{"reset": reset, "max_used": 4}]}
        start = reset - 7 * DAY
        segments = [(start, start + 1000, ORG_A), (start + 1000, None, ORG_B)]
        events = [(start + 500, "d", 700, 2.5, "/x/a.jsonl"),
                  (start + 2000, "d", 30, 0.25, "/x/b.jsonl"),
                  (start + 3000, "d", 9, None, "/x/b.jsonl")]   # 这条没有成本：B 的成本就不给半截的数
        result = self._detail(payload, anchors, segments, events, charted=())
        by_account = {c.get("account"): c for c in result["cycles"] if c["tool"] == "claude"}
        self.assertEqual(by_account[ORG_A]["cost"], 2.5)
        self.assertIsNone(by_account[ORG_B]["cost"])
        self.assertEqual(by_account[ORG_A]["window"], "week")

    def test_cycle_before_the_logs_begin_does_not_claim_tokens(self):
        reset = NOW + 3 * DAY
        payload = self._two_account_payload(reset)
        anchors = {"claude@" + ORG_A: [{"reset": reset, "max_used": 77}],
                   "claude@" + ORG_B: [{"reset": reset, "max_used": 4}]}
        # 日志只从 100 秒前开始，周期却是 4 天前开始的；保留期只有 1 天，说明更早的被清掉了：说不清，不认领。
        (self.root / ".claude").mkdir()
        (self.root / ".claude" / "settings.json").write_text('{"cleanupPeriodDays": 1}')
        result = self._detail(payload, anchors, [(NOW - 600, None, ORG_B)],
                              [(NOW - 100, "d", 999, None, "/x/a.jsonl")], charted=())
        claude_cycles = [c for c in result["cycles"] if c["tool"] == "claude"]
        self.assertEqual(len(claude_cycles), 2)
        for cycle in claude_cycles:
            self.assertFalse(cycle["tokens_known"])
            self.assertEqual(cycle["tokens"], 0)

    def test_cycle_inside_the_retention_window_is_known_even_if_first_event_is_later(self):
        reset = NOW + 3 * DAY
        payload = self._two_account_payload(reset)
        anchors = {"claude@" + ORG_A: [{"reset": reset, "max_used": 77}],
                   "claude@" + ORG_B: [{"reset": reset, "max_used": 4}]}
        # 周期 4 天前开始，第一条事件 100 秒前才有（周期开头那几天没用）；保留 30 天内日志是全的，所以算已知。
        (self.root / ".claude").mkdir()
        (self.root / ".claude" / "settings.json").write_text('{"cleanupPeriodDays": 30}')
        result = self._detail(payload, anchors, [(NOW - 600, None, ORG_B)],
                              [(NOW - 100, "d", 999, None, "/x/a.jsonl")], charted=())
        claude_cycles = [c for c in result["cycles"] if c["tool"] == "claude"]
        self.assertEqual(len(claude_cycles), 2)
        self.assertTrue(all(c["tokens_known"] for c in claude_cycles))

    def test_retention_days_reads_settings_and_falls_back_to_30(self):
        os.makedirs(self.root / ".claude")
        path = self.root / ".claude" / "settings.json"
        self.assertEqual(quota_detail.log_retention_days(), 30)           # 没文件
        for raw, expect in (('{"cleanupPeriodDays": 90}', 90), ('{"cleanupPeriodDays": 0}', 30),
                            ('{"cleanupPeriodDays": true}', 30), ('{"cleanupPeriodDays": "7"}', 30),
                            ("not json", 30), ("{}", 30)):
            path.write_text(raw)
            self.assertEqual(quota_detail.log_retention_days(), expect, raw)

    def test_single_account_keeps_the_plain_claude_cycles(self):
        reset = NOW + 3 * DAY
        payload = {"claude": {"q7": 30, "q7_reset": reset}}
        anchors = {"claude": [{"reset": reset, "max_used": 30}]}
        result = self._detail(payload, anchors, [], [], charted=("claude",))
        self.assertEqual(len(result["cycles"]), 1)
        self.assertNotIn("account", result["cycles"][0])

    def test_record_local_quota_readings_saves_per_account_anchors_from_file(self):
        now = 20 * DAY
        self.write_state("claude_accounts.json", {"accounts": {
            ORG_A: {"number": 1, "q7": 42, "q7Reset": now + 3 * DAY, "updated": now - 100},
            ORG_B: {"number": 2, "q7": 12, "q7Reset": now + 4 * DAY, "updated": now - 500,
                    "cliQ7": 68, "cliQ7Reset": now + 4 * DAY, "cliUpdated": now - 10},
        }})
        self.assertTrue(refresh.record_quota_readings({"claude": {}}, now=now))
        saved = json.loads((self.state / "quota_cycles.json").read_text())["anchors"]
        self.assertEqual(saved["claude@" + ORG_A][0]["max_used"], 42.0)
        self.assertEqual(saved["claude@" + ORG_B][0]["max_used"], 68.0)

    def test_quota_detail_inputs_backfills_accounts_from_file_on_compute_fallback(self):
        now = 20 * DAY
        self.write_state("claude_accounts.json", {"accounts": {
            ORG_A: {"number": 1, "q7": 42, "q7Reset": now + 3 * DAY, "updated": now - 100},
            ORG_B: {"number": 2, "q7": 15, "q7Reset": now + 4 * DAY, "updated": now - 50},
        }})
        # 没有新鲜的上次结果，重新采一遍；采到的 Claude 里没有账号列表，用账号文件补上
        self.assertIsNone(cli.recent_payload())
        with mock.patch("collector.core.output.collect", return_value={"claude": {"q7": 15}}):
            payload = cli.fresh_payload(None)
        self.assertEqual([a["org"] for a in quota_detail.claude_accounts(payload)], [ORG_A, ORG_B])

    def test_reconcile_quota_anchor_peaks_isolates_claude_org_points(self):
        now = 20 * DAY
        reset_a = now + 2 * DAY
        reset_b = now + 3 * DAY
        self.write_state("quota_history.json", {
            "version": 1,
            "points": [
                {"timestamp": now - 200, "claudeWeekRemaining": 10.0, "claudeOrg": ORG_A},
                {"timestamp": now - 100, "claudeWeekRemaining": 45.0, "claudeOrg": ORG_B},
                {"timestamp": now - 50, "claudeWeekRemaining": 70.0},
            ],
        })
        anchors = {
            "claude": [{"reset": reset_a, "max_used": 20.0, "window": "week"}],
            "claude@" + ORG_A: [{"reset": reset_a, "max_used": 50.0, "window": "week"}],
            "claude@" + ORG_B: [{"reset": reset_b, "max_used": 40.0, "window": "week"}],
        }
        boundaries = {k: [dict(r) for r in v] for k, v in anchors.items()}
        dirty = quota_cycles.reconcile_peaks(anchors, boundaries, now)
        self.assertTrue(dirty)
        self.assertEqual(anchors["claude"][0]["max_used"], 30.0)
        self.assertEqual(anchors["claude@" + ORG_A][0]["max_used"], 90.0)
        self.assertEqual(anchors["claude@" + ORG_B][0]["max_used"], 55.0)


if __name__ == "__main__":
    unittest.main()
