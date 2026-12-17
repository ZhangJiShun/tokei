"""Codex 文件派生部分的整工具结果复用：命中时不重扫；输入变了必须重算；联网读额度不受复用影响。"""
import json
import os
import unittest
import urllib.request
from unittest import mock

from codex_support import CodexTestCase, line, session_meta, token_count, turn_context
from collector.core import ledger as ledger_module
from collector.core.pricing import PriceBook
from collector.tools import codex

LIMITS = {"limit_id": "codex", "plan_type": "plus",
          "primary": {"used_percent": 12.0, "window_minutes": 300, "resets_at": 4102444800}}
STAMP = "2026-12-15T02:00:00Z"
FIRST = "rollout-2026-12-15T10-00-00-aaaa.jsonl"


def counts(totals):
    """按每次新增的 token 数，生成累计递增的 token_count 记录。"""
    running = 0
    for count in totals:
        running += count
        yield token_count(STAMP, (running, 0, 1, 0), (count, 0, 1, 0), rate_limits=LIMITS)


class CodexMemoTests(CodexTestCase):
    def setUp(self):
        super().setUp()
        os.environ.pop("TOKEI_NO_SCAN_MEMO", None)   # 基类为工具测试关掉了，这里要开
        self.addCleanup(ledger_module.deactivate)
        self.rollout(FIRST, [100, 50])

    def rollout(self, name, totals):
        return self.put(name, session_meta(name), turn_context(STAMP, "gpt-5.4"), *counts(totals))

    def settle(self):
        for _ in range(3):
            result = self.scan()
        return result

    def forbid_scan(self):
        return mock.patch.object(codex, "_scan", side_effect=AssertionError("命中复用时不该重新扫描"))

    def test_settled_run_is_served_from_memo_without_reading_the_cache(self):
        first = self.settle()
        self.assertEqual(first["ranges"]["all"]["in"], 150)
        with self.forbid_scan():
            self.assertEqual(self.scan(), first)

    def test_hit_equals_a_fresh_uncached_scan(self):
        self.settle()
        with self.forbid_scan():
            hit = self.scan()
        with mock.patch.dict(os.environ, {"TOKEI_NO_SCAN_MEMO": "1"}):
            fresh = self.scan()
        self.assertEqual(hit, fresh)

    def test_new_rollout_content_invalidates(self):
        self.settle()
        self.rollout(FIRST, [100, 50, 25])
        self.assertEqual(self.scan()["ranges"]["all"]["in"], 175)

    def test_new_and_deleted_rollouts_invalidate(self):
        self.settle()
        other = self.rollout("rollout-2026-12-15T11-00-00-bbbb.jsonl", [10])
        self.assertEqual(self.settle()["ranges"]["all"]["in"], 160)
        os.unlink(other)
        # 没有账本时历史不保留：删掉的文件不再计入，会话数只剩一个
        result = self.scan()
        self.assertEqual(result["ranges"]["all"]["in"], 150)
        self.assertEqual(result["ranges"]["all"]["sessions"], 1)

    def test_missing_or_broken_memo_file_means_a_fresh_scan(self):
        # 旧版测的是“扫描缓存分片被删就不能凭旧结果复用”；新采集器的复用结果是单独一个文件，
        # 它丢了或坏了都要照常重扫，并且重新存好
        first = self.settle()
        memo_dir = os.path.join(self.cache, "memo")
        for name in os.listdir(memo_dir):
            with open(os.path.join(memo_dir, name), "w", encoding="utf-8") as handle:
                handle.write("{坏")
        with mock.patch.object(codex, "_scan", wraps=codex._scan) as scanned:
            self.assertEqual(self.scan(), first)
        scanned.assert_called_once()
        with self.forbid_scan():
            self.assertEqual(self.scan(), first)

    def test_a_hit_never_touches_the_network_and_custom_provider_is_decided_elsewhere(self):
        # 旧版把联网读额度、config.toml 的第三方 provider 判断挂在扫描尾部，每轮照做；
        # 新采集器里这两件事在 quotas/codex，不经过扫描，所以复用命中时扫描本身不应联网
        self.settle()
        with self.forbid_scan(), mock.patch.object(urllib.request, "urlopen",
                                                   side_effect=AssertionError("扫描不该联网")):
            self.assertEqual(self.scan()["ranges"]["all"]["in"], 150)

    def test_pending_price_change_bypasses_the_memo(self):
        self.settle()
        changed = PriceBook(catalog={}, overrides={"openai/gpt-5.4": {"in": 9, "out": 9, "cache_read": 1,
                                                                      "cache_write": 0}}, official={})
        with mock.patch.object(codex, "_scan", wraps=codex._scan) as scanned:
            codex.scan(changed, self.ranges, cache_dir=self.cache)
        scanned.assert_called_once()


if __name__ == "__main__":
    unittest.main()
