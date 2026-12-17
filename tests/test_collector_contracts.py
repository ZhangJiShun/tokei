import importlib.util
import json
import os
import re
import stat
import sys
import tempfile
import unittest
from datetime import datetime
from pathlib import Path
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
for _path in (os.path.join(_HERE, "collector"), os.path.dirname(_HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

from collector import quotas as quota_sources  # noqa: E402
from collector import pricing_update  # noqa: E402
from collector.commands import inputs as command_inputs  # noqa: E402
from collector.commands.daily import build_daily_costs  # noqa: E402
from collector.commands.wrapped import build_wrapped  # noqa: E402
from collector.core import ledger as ledger_module  # noqa: E402
from collector.quotas import common as quota_common  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
DATALOADER_SWIFT = REPO_ROOT / "Tokei" / "Sources" / "Tokei" / "DataLoader.swift"
COLLECTOR_DIR = REPO_ROOT / "collector"


def _load_ledger_check():
    spec = importlib.util.spec_from_file_location("ledger_check", SCRIPTS_DIR / "ledger_check.py")
    mod = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(mod)
    return mod


LEDGER_CHECK = _load_ledger_check()


class CollectorContractTests(unittest.TestCase):
    def test_ledger_check_matches_collector_validation_schema(self):
        valid_ledger = {
            "v": 1,
            "qodercli_schema": 1,
            "_restore_generation": "gen-20261130",
            "tools": {
                "opencode": {
                    "2026-11-29": {
                        "in": 100,
                        "out": 40,
                        "cost": 0.25,
                        "usage_sessions": ["s1", "s2"],
                        "_custom_version": 2,
                        "projects": {
                            "/work/repo": {
                                "tokens": 140,
                                "cost": 0.25,
                                "models": {"claude-sonnet": 140},
                                "sessions": ["s1"],
                            }
                        },
                    }
                }
            },
        }
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "ledger.json"
            path.write_text(json.dumps(valid_ledger), encoding="utf-8")
            ledger_module.validate(valid_ledger)
            report = LEDGER_CHECK.check(path)
            errors = [item for item in report["issues"] if item["severity"] == "error"]
            self.assertEqual(errors, [], f"ledger_check rejected valid collector ledger: {errors}")

        invalid_cases = [
            ("bad_restore_generation", {"v": 1, "_restore_generation": 123, "tools": {}}),
            (
                "bad_project_bucket_models",
                {
                    "v": 1,
                    "tools": {
                        "opencode": {
                            "2026-11-29": {
                                "projects": {"/p": {"models": {"m": -5}}}
                            }
                        }
                    },
                },
            ),
            (
                "bad_project_bucket_sessions",
                {
                    "v": 1,
                    "tools": {
                        "opencode": {
                            "2026-11-29": {
                                "projects": {"/p": {"sessions": [123]}}
                            }
                        }
                    },
                },
            ),
            (
                "bad_custom_version",
                {
                    "v": 1,
                    "tools": {
                        "claude": {
                            "2026-11-29": {"_custom_version": 1.5}
                        }
                    },
                },
            ),
        ]
        for name, payload in invalid_cases:
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp) / "ledger.json"
                path.write_text(json.dumps(payload), encoding="utf-8")
                with self.assertRaises(ledger_module.LedgerReadError):
                    ledger_module.validate(payload)
                report = LEDGER_CHECK.check(path)
                errors = [item for item in report["issues"] if item["severity"] == "error"]
                self.assertTrue(errors, f"ledger_check failed to flag invalid case {name}")

    def test_dataloader_timeout_exceeds_collector_lock_wait(self):
        text = DATALOADER_SWIFT.read_text(encoding="utf-8")
        match = re.search(r"static let routineScanTimeout:\s*TimeInterval\s*=\s*([0-9]+(?:\.[0-9]+)?)", text)
        self.assertIsNotNone(match, "UsageFeedLoader.routineScanTimeout constant missing")
        routine_timeout = float(match.group(1))
        self.assertGreater(
            routine_timeout,
            float(ledger_module.LOCK_WAIT_SECONDS),
            "UsageFeedLoader.routineScanTimeout must strictly exceed collector ledger LOCK_WAIT_SECONDS",
        )
        self.assertGreater(
            routine_timeout,
            float(quota_sources.TOTAL_TIMEOUT),
            "UsageFeedLoader.routineScanTimeout must strictly exceed collector quotas TOTAL_TIMEOUT",
        )
        self.assertGreater(
            routine_timeout,
            float(ledger_module.LOCK_WAIT_SECONDS) + float(quota_sources.TOTAL_TIMEOUT),
            "UsageFeedLoader.routineScanTimeout must strictly exceed lock wait + provider quota total timeout",
        )

    def test_dataloader_logs_collector_errors_before_stripping(self):
        text = DATALOADER_SWIFT.read_text(encoding="utf-8")
        fn_start = text.find("static func runScript(")
        self.assertNotEqual(fn_start, -1, "UsageFeedLoader.runScript missing")
        body = text[fn_start:]
        log_pos = body.find('raw["_errors"]')
        strip_pos = body.find('for key in raw.keys where key.hasPrefix("_")')
        self.assertNotEqual(log_pos, -1, "UsageFeedLoader.runScript must inspect collector _errors")
        self.assertNotEqual(strip_pos, -1, "UsageFeedLoader.runScript must strip internal _-prefixed keys")
        self.assertLess(log_pos, strip_pos, "UsageFeedLoader.runScript must log _errors before stripping _ keys")

    def test_atomic_write_json_sets_private_permissions(self):
        for name, writer in (("quotas.common", quota_common.write_json), ("pricing_update", pricing_update.write_json)):
            with self.subTest(writer=name), tempfile.TemporaryDirectory() as tmp:
                target = Path(tmp) / "nested" / "quota.json"
                payload = {"中文": True, "v": 1}
                writer(str(target), payload)
                self.assertEqual(json.loads(target.read_text(encoding="utf-8")), payload)
                mode = stat.S_IMODE(os.stat(target).st_mode)
                self.assertEqual(mode, 0o600)
                self.assertEqual([p.name for p in target.parent.iterdir()], ["quota.json"])   # 没留临时文件

    def test_build_daily_costs_does_not_double_count_prime_agent(self):
        today = datetime.now().astimezone().date()
        day = {
            "in": 100,
            "out": 20,
            "cr": 30,
            "cw": 40,
            "reason": 10,
            "cost": 0.5,
            "hours": [200] + [0] * 23,
            "models": {
                "metarouter/gpt-5.6-sol": {
                    "in": 100,
                    "out": 20,
                    "cr": 30,
                    "cw": 40,
                    "reason": 10,
                    "cost": 0.5,
                }
            },
        }
        # 逐日表里有这一天，账本里也有同一天（日志还在时两边都有）：只能算一次
        inputs = command_inputs.Inputs({"prime_agent": {"days": {today.isoformat(): day}}},
                                       {"v": ledger_module.VERSION, "tools": {"prime_agent": {today.isoformat(): dict(day)}}},
                                       today=today)
        result = build_daily_costs(inputs, "1d")
        rows = [row for row in result["daily"] if row["date"] == today.isoformat()]
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["tokens"], 200)

    def test_build_wrapped_tolerates_oversized_opencode_and_zcode_hours(self):
        today = datetime.now().astimezone().date()
        malformed_day = {
            "in": 10,
            "out": 5,
            "cr": 0,
            "cw": 0,
            "reason": 0,
            "cost": 0.05,
            "hours": [1] * 30,
            "models": {"m": {"in": 10, "out": 5, "cost": 0.05}},
        }
        valid_day = dict(malformed_day, hours=[2] + [0] * 23)
        inputs = command_inputs.Inputs({"opencode": {"days": {today.isoformat(): malformed_day}},
                                        "zcode": {"days": {today.isoformat(): valid_day}}},
                                       {"v": ledger_module.VERSION, "tools": {}}, today=today)
        wrapped = build_wrapped(inputs, "1d")
        self.assertEqual(len(wrapped["hours"]), 24)
        self.assertEqual(sum(wrapped["hours"]), 2)
        self.assertEqual(wrapped["total_tokens"], 30)

    def test_collector_state_paths_do_not_hardcode_home_tokei(self):
        """状态文件一律走 paths.user_dir()（尊重 TOKEI_HOME）。例外只有两处：它们和 App 约定固定在 ~/.tokei
        （TokeiPaths.swift 的 dshDecompressedDir / grokBotAuthMarkerFile），且各自有环境变量可换。"""
        allowed = {
            ("collector/core/paths.py", "def user_dir"),
            ("collector/tools/deepseek_harness.py", "dsh-sessions"),
            ("collector/quotas/grok_bot_helper.py", "grok_bot_keychain_authorized"),
        }
        offenders = []
        pattern = re.compile(r'os\.path\.join\(\s*[\w.()]+\s*,\s*["\']\.tokei["\']')
        for path in sorted(COLLECTOR_DIR.rglob("*.py")):
            relative = path.relative_to(REPO_ROOT).as_posix()
            lines = path.read_text(encoding="utf-8").splitlines()
            for lineno, line in enumerate(lines, start=1):
                if not pattern.search(line):
                    continue
                context = "\n".join(lines[max(0, lineno - 3):lineno])
                if any(rel == relative and marker in context for rel, marker in allowed):
                    continue
                offenders.append(f"{relative}:{lineno}: {line.strip()}")
        self.assertEqual(offenders, [], "Hardcoded os.path.join(<home>, '.tokei', ...) found:\n" + "\n".join(offenders))


if __name__ == "__main__":
    unittest.main()
