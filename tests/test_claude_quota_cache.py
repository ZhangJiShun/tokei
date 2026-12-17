"""Claude 订阅额度：从桌面版 Chromium 缓存里找 /usage 响应，增量扫描、记住命中的文件、过期判断。

照新采集器 collector/quotas/claude.py。解压函数 decompress 在这里换成按标记返回内容的替身。
"""

import json, os, time, unittest
import datetime as dt
import pathlib
import unittest.mock as mock
import codex_support as cs
from codex_support import CodexTestCase, FakeCtx
from collector.core import paths
from collector.quotas import claude as quota
MAGIC = b"\x28\xb5\x2f\xfd"   # zstd 帧头
class ClaudeQuotaCacheTests(CodexTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.now = int(time.time())  # 每个用例各取一次当前时间
        self.cache_dir = pathlib.Path(self.work) / "cache"
        self.cache_dir.mkdir()
        os.environ["TOKEI_CLAUDE_CACHE_DIR"] = str(self.cache_dir)
        self.addCleanup(os.environ.pop, "TOKEI_CLAUDE_CACHE_DIR", None)
        os.environ.pop("TOKEI_CLAUDE_QUOTA_JSON", None)
    @property
    def state_file(self):
        return os.path.join(paths.user_dir(), quota.STATE_FILE)

    def iso(self, epoch):
        return dt.datetime.fromtimestamp(epoch, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f+00:00").replace("+00:00", "Z")
    def payload(self, q5, q7, qf=None):
        payload = {"five_hour": {"utilization": q5, "resets_at": self.iso(self.now + 3600)},
                   "seven_day": {"utilization": q7, "resets_at": self.iso(self.now + 7 * 86400)}}
        if qf is None:
            return payload
        scope = {"model": {"display_name": "Fable", "id": None}, "surface": None}
        payload["limits"] = [{"group": "weekly", "kind": "weekly_scoped", "percent": qf,
                              "resets_at": self.iso(self.now + 7 * 86400), "scope": scope}]
        return payload   # 供 decoder 序列化
    def write_entry(self, name, marker, modified):
        path = self.cache_dir / f"{name}_0"
        path.write_bytes(b"organizations/test/usage\n" + MAGIC + marker.encode())
        stamp_ns = modified * 10 ** 9
        os.utime(path, ns=(stamp_ns, stamp_ns))
        return path   # 调用方要拿路径去断言候选文件
    @staticmethod
    def decoder(payloads):
        def decode(raw):
            value = payloads.get(raw[len(MAGIC):].decode("ascii"))
            if value is None:
                return None
            return b"{" if value == "corrupt" else json.dumps(value).encode("utf-8")
        return decode   # 替身：按标记查表，代替真正的 zstd 解压
    def scan(self, decoder, now=None):
        with mock.patch.object(quota, "decompress", side_effect=decoder):
            return quota.from_cache_files(self.now if now is None else now)

    def state(self):
        return cs.read_json(self.state_file)

    def test_finds_entry_among_many_then_reuses_and_replaces_candidate(self):
        valid = self.write_entry("valid", "old", self.now - 500)
        for index in range(250):
            path = self.cache_dir / f"noise-{index}_0"
            path.write_bytes(b"ordinary chromium cache")
            modified = self.now - 499 + index
            os.utime(path, ns=(modified * 1_000_000_000, modified * 1_000_000_000))
        payloads = {"old": self.payload(37.0, 62.0, 81.0), "new": self.payload(41.0, 65.0, 83.0)}
        first = self.scan(self.decoder(payloads))
        self.assertEqual((first["q5"], first["qf"]), (37.0, 81.0))
        self.assertFalse(first["q5_stale"])
        self.assertFalse(first["qf_stale"])
        self.assertEqual(self.state()["candidate"]["path"], str(valid.resolve()))

        def should_not_decode(_):
            raise AssertionError("unchanged candidate should use the persisted snapshot")

        self.assertEqual(self.scan(should_not_decode, now=self.now + 10)["q7"], 62.0)
        newest = self.write_entry("newest", "new", self.now + 20)
        replaced = self.scan(self.decoder(payloads), now=self.now + 20)
        self.assertEqual((replaced["q5"], replaced["qf"]), (41.0, 83.0))
        self.assertEqual(self.state()["candidate"]["path"], str(newest.resolve()))
    def test_a_deleted_candidate_file_falls_back_to_the_next_cache_entry(self):
        backup = self.write_entry("backup", "backup", self.now - 120)
        primary = self.write_entry("primary", "primary", self.now - 60)
        payloads = {"backup": self.payload(22.0, 44.0), "primary": self.payload(33.0, 55.0)}
        self.assertEqual(self.scan(self.decoder(payloads))["q5"], 33.0)
        primary.unlink()
        self.assertEqual(self.scan(self.decoder(payloads), now=self.now + 5)["q5"], 22.0)
        self.assertEqual(self.state()["candidate"]["path"], str(backup.resolve()))
    def test_a_corrupt_newer_response_does_not_replace_the_last_good_reading(self):
        valid = self.write_entry("valid", "valid", self.now - 60)
        payloads = {"valid": self.payload(18.0, 29.0), "bad": "corrupt"}
        self.scan(self.decoder(payloads))
        self.write_entry("bad", "bad", self.now + 5)
        result = self.scan(self.decoder(payloads), now=self.now + 5)
        self.assertEqual(result["q5"], 18.0)
        self.assertEqual(self.state()["candidate"]["path"], str(valid.resolve()))
    def test_staleness_depends_on_the_reading_age_and_on_each_windows_own_reset(self):
        snapshot = {"q5": 10.0, "q5_reset": self.now + 300, "q7": 20.0, "q7_reset": self.now - 1,
                    "qf": 30.0, "qf_reset": self.now + 300, "q_updated": self.now - 30}
        fresh = quota.with_freshness(snapshot, self.now)
        self.assertEqual((fresh["q5_stale"], fresh["q7_stale"], fresh["qf_stale"]), (False, True, False))
        snapshot["q_updated"] = self.now - quota.STALE_AFTER - 1
        expired = quota.with_freshness(snapshot, self.now)
        self.assertEqual((expired["q5_stale"], expired["q7_stale"], expired["qf_stale"]), (True, True, True))
    def test_quota_json_from_the_app_skips_the_python_zstd_path_entirely(self):
        native = {"q5": 36.0, "q5_reset": self.now + 3600, "q7": 13.0, "q7_reset": self.now + 7 * 86400,
                  "qf": 26.0, "qf_reset": self.now + 7 * 86400, "q_updated": self.now - 10,
                  "ignored": "not forwarded"}
        ctx = FakeCtx(now=self.now, env={"TOKEI_CLAUDE_QUOTA_JSON": json.dumps(native)})
        with mock.patch.object(quota, "from_cache_files", side_effect=AssertionError("native quota should bypass")):
            result = quota.fetch(ctx)
        self.assertEqual((result["q5"], result["q7"], result["qf"]), (36.0, 13.0, 26.0))
        self.assertIs(result["q7_stale"], False)
        self.assertNotIn("ignored", result.keys())
    def test_invalid_native_quota_environment_falls_back_to_cache_scan(self):
        fallback = {"q_updated": self.now, "q5": 9.0}
        ctx = FakeCtx(now=self.now, env={"TOKEI_CLAUDE_QUOTA_JSON": "not-json"})
        with mock.patch.object(quota, "from_cache_files", return_value=fallback) as scan:
            result = quota.fetch(ctx)
        self.assertEqual(fallback, result)
        scan.assert_called_once_with(self.now)
    def test_a_file_dated_far_in_the_future_never_becomes_the_scan_watermark(self):
        """Chromium 缓存里残留过 mtime 为 2037 年的文件。它若成了水位线，之后真实的新 /usage 永远比水位线旧。"""
        self.write_entry("decoy", "junk", self.now + 11 * 365 * 86400)
        self.write_entry("old", "old", self.now - 500)
        payloads = {"old": self.payload(37.0, 62.0)}
        self.assertEqual(self.scan(self.decoder(payloads))["q5"], 37.0)
        self.assertEqual(self.state()["scan_mtime_ns"], (self.now - 500) * 1_000_000_000)
        self.write_entry("new", "new", self.now + 600)   # 六小时全量兜底之内，只能靠增量扫描捡到
        payloads["new"] = self.payload(41.0, 65.0)
        self.assertEqual(self.scan(self.decoder(payloads), now=self.now + 700)["q5"], 41.0)
    def test_a_file_dated_in_the_future_is_neither_decoded_nor_chosen(self):
        self.write_entry("future", "future", self.now + 3600)
        self.write_entry("old", "old", self.now - 500)
        payloads = {"future": self.payload(99.0, 99.0), "old": self.payload(37.0, 62.0)}
        seen = []

        def spy(data):
            seen.append(data[len(MAGIC):].decode("ascii"))
            return self.decoder(payloads)(data)

        self.assertEqual(self.scan(spy)["q5"], 37.0)
        self.assertNotIn("future", seen)
        self.assertEqual(self.scan(spy, now=self.now + 3700)["q5"], 99.0)   # 时间走到它之后就是普通的新文件
    def test_a_few_minutes_of_clock_skew_is_tolerated(self):
        self.write_entry("skewed", "skewed", self.now + 120)
        self.assertEqual(self.scan(self.decoder({"skewed": self.payload(12.0, 34.0)}))["q5"], 12.0)
    def test_state_left_behind_by_an_older_version_is_thrown_away(self):
        self.write_entry("old", "old", self.now - 500)
        os.makedirs(paths.user_dir(), exist_ok=True)
        cs.write_json(self.state_file, {"version": 2, "scan_mtime_ns": (self.now + 11 * 365 * 86400) * 1_000_000_000,
                                        "last_full_scan": self.now, "snapshot": {"q5": 1.0, "q_updated": self.now - 60}})
        self.assertEqual(self.scan(self.decoder({"old": self.payload(37.0, 62.0)}))["q5"], 37.0)
        self.assertEqual(self.state()["version"], quota.STATE_VERSION)
class SwiftDecoderParityTests(unittest.TestCase):
    """App 内置的 Swift 解码器和采集器是同一套算法，改一边必须同时改另一边。"""
    @classmethod
    def setUpClass(cls):
        loader = pathlib.Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei" / "DataLoader.swift"
        cls.swift = loader.read_text(encoding="utf-8")
    def test_swift_skips_future_dated_files_with_the_same_tolerance(self):
        self.assertEqual(5 * 60, quota.FUTURE_SKEW)
        for needle in ("claudeQuotaFutureSkew: TimeInterval = 5 * 60",
                       "claudeCacheRecords().filter { $0.modified <= horizon }"):
            self.assertIn(needle, self.swift)
    def test_swift_state_version_follows_the_collector_version(self):
        self.assertIn(f"var version = {quota.STATE_VERSION}", self.swift)
        self.assertIn(f"state.version == {quota.STATE_VERSION} else", self.swift)
