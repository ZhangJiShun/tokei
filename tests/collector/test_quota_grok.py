"""Grok 额度：place() 照旧脚本 _compute_locked 把读数拆进 result["grok"]（回放样本只比 fetch 的返回值）。"""

import unittest

from collector.quotas import grok

IDENTITY = "a" * 64


class GrokPlaceTest(unittest.TestCase):
    def test_fields_and_identity(self):
        result = {"grok": {"ranges": {"today": {}}, "model": "grok-4"}}
        grok.place(result, {"pct": 37.5, "reset": 1766102400, "plan": "SuperGrok", "products": [{"name": "A", "pct": 1.0}],
                            "window": "week", "source": "live", "updated": 1765760400, "stale": False,
                            "_identity": IDENTITY})
        self.assertEqual(result["grok"], {
            "ranges": {"today": {}}, "model": "grok-4", "pct": 37.5, "reset": 1766102400, "plan": "SuperGrok",
            "products": [{"name": "A", "pct": 1.0}], "window": "week", "source": "live",
            "q_updated": 1765760400, "stale": False, "auth_expired": False})
        self.assertEqual(result["quota_identity"], {"grok": IDENTITY})

    def test_empty_or_failed(self):
        result = {}
        grok.place(result, {"auth_expired": True, "_identity": "short"})
        self.assertEqual(result["grok"], {"pct": None, "reset": None, "plan": None, "products": [], "window": None,
                                          "source": None, "q_updated": None, "stale": None, "auth_expired": True})
        self.assertNotIn("quota_identity", result)


if __name__ == "__main__":
    unittest.main()
