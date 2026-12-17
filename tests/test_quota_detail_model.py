"""原生额度明细的回归检查；输入、HOME 和缓存都是合成的。"""
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from _swift_harness import SRC, SWIFT_TESTS_DIR, compile_swift, skip_unless_macos_swift

KEPT_ENV = ("PATH", "DEVELOPER_DIR", "SDKROOT", "LANG")


def sandbox_env(base, home):
    env = {name: os.environ[name] for name in KEPT_ENV if name in os.environ}
    modules = str(base / "module-cache")
    env.update(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(base / "tmp"),
               CLANG_MODULE_CACHE_PATH=modules, SWIFTPM_MODULECACHE_OVERRIDE=modules)
    return env


@skip_unless_macos_swift("Native Swift model tests require macOS")
class QuotaDetailSwiftTests(unittest.TestCase):
    def test_cost_compat_reset_jitter_and_fixture_isolation(self):
        binary = compile_swift([SRC / "QuotaDetail.swift", SRC / "ToolActivity.swift",
                                SWIFT_TESTS_DIR / "QuotaDetailCheck.swift"], frameworks=("Combine",))
        with tempfile.TemporaryDirectory(prefix="tokei-quota-detail-") as scratch:
            base = Path(scratch)
            home = base / "home"
            (home / ".tokei").mkdir(parents=True)
            (base / "tmp").mkdir()
            (base / "module-cache").mkdir()
            cycle = {"tool": "claude", "start": 900, "end": 1100, "used_pct": 25, "tokens": 100,
                     "cost": 12.5, "devices": {"synthetic": 100}, "approx": True, "current": True}
            payload = {"daily": [], "cycles": [cycle], "devices": ["synthetic"], "missing": [], "now": 1000}
            fixture = base / "quota-fixture.json"
            with open(fixture, "w", encoding="utf-8") as handle:
                json.dump(payload, handle)
            # 假的“线上缓存”里放一个一眼能认出的哨兵金额，谁碰了谁就露馅
            live_cache = home / ".tokei" / "quota_detail.json"
            sentinel = dict(payload, cycles=[dict(cycle, cost=9999.99)])
            live_cache.write_text(json.dumps(sentinel), encoding="utf-8")
            snapshot = (fixture.read_bytes(), live_cache.read_bytes())
            env = sandbox_env(base, home)
            for mode in ["fixture", "no-fixture"]:
                with self.subTest(fixture_mode=mode):
                    done = subprocess.run([str(binary), str(fixture), mode], cwd=base, env=env,
                                          capture_output=True, text=True, timeout=15)
                    self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
                    self.assertIn("quota detail checks passed", done.stdout)
                    after = (fixture.read_bytes(), live_cache.read_bytes())
                    self.assertEqual(after, snapshot, "两种模式都不许改写夹具或合成的线上缓存")


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
