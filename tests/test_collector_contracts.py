import importlib.util
import json
import os
import re
import stat
import tempfile
import unittest
from datetime import datetime
from pathlib import Path
from unittest import mock

from test_codex_limits import USAGE

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
DATALOADER_SWIFT = REPO_ROOT / "Tokei" / "Sources" / "Tokei" / "DataLoader.swift"
USAGE_PY = REPO_ROOT / "usage.30s.py"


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
            USAGE._validate_ledger(valid_ledger)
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
                with self.assertRaises(USAGE.LedgerReadError):
                    USAGE._validate_ledger(payload)
                report = LEDGER_CHECK.check(path)
                errors = [item for item in report["issues"] if item["severity"] == "error"]
                self.assertTrue(errors, f"ledger_check failed to flag invalid case {name}")

    def test_dataloader_timeout_exceeds_collector_lock_wait(self):
        text = DATALOADER_SWIFT.read_text(encoding="utf-8")
        match = re.search(r"static let routineScanTimeout:\s*TimeInterval\s*=\s*([0-9]+(?:\.[0-9]+)?)", text)
        self.assertIsNotNone(match, "DataLoader.routineScanTimeout constant missing")
        routine_timeout = float(match.group(1))
        self.assertGreater(
            routine_timeout,
            float(USAGE._LOCK_WAIT_SECONDS),
            "DataLoader.routineScanTimeout must strictly exceed collector _LOCK_WAIT_SECONDS",
        )
        self.assertGreater(
            routine_timeout,
            float(USAGE._PROVIDER_QUOTA_TOTAL_TIMEOUT),
            "DataLoader.routineScanTimeout must strictly exceed collector _PROVIDER_QUOTA_TOTAL_TIMEOUT",
        )
        self.assertGreater(
            routine_timeout,
            float(USAGE._LOCK_WAIT_SECONDS) + float(USAGE._PROVIDER_QUOTA_TOTAL_TIMEOUT),
            "DataLoader.routineScanTimeout must strictly exceed lock wait + provider quota total timeout",
        )

    def test_dataloader_logs_collector_errors_before_stripping(self):
        text = DATALOADER_SWIFT.read_text(encoding="utf-8")
        fn_start = text.find("static func runScript(")
        self.assertNotEqual(fn_start, -1, "DataLoader.runScript missing")
        body = text[fn_start:]
        log_pos = body.find('raw["_errors"]')
        strip_pos = body.find('for key in raw.keys where key.hasPrefix("_")')
        self.assertNotEqual(log_pos, -1, "DataLoader.runScript must inspect collector _errors")
        self.assertNotEqual(strip_pos, -1, "DataLoader.runScript must strip internal _-prefixed keys")
        self.assertLess(log_pos, strip_pos, "DataLoader.runScript must log _errors before stripping _ keys")

    def test_atomic_write_json_sets_private_permissions(self):
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "nested" / "quota.json"
            payload = {"中文": True, "v": 1}
            USAGE._atomic_write_json(str(target), payload)
            self.assertEqual(json.loads(target.read_text(encoding="utf-8")), payload)
            mode = stat.S_IMODE(os.stat(target).st_mode)
            self.assertEqual(mode, 0o600)

    def test_build_daily_costs_does_not_double_count_prime_agent(self):
        today = datetime.now().astimezone().date().isoformat()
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
        cache = {
            "v": USAGE._SCAN_CACHE_VERSION,
            "_dirty": False,
            "prime_agent": {
                "/tmp/prime-session.jsonl": {
                    "days": {today: day},
                    "proj": "/tmp/prime-project",
                    "sid": "session-id",
                }
            },
        }
        ledger = {
            "v": USAGE._LEDGER_VERSION,
            "tools": {"prime_agent": {today: dict(day)}},
        }
        with mock.patch.object(USAGE, "_load_ledger", return_value=ledger):
            result = USAGE.build_daily_costs("1d", refresh=False, _cache=cache)
        rows = [row for row in result["daily"] if row["date"] == today]
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["tokens"], 200)

    def test_build_wrapped_tolerates_oversized_opencode_and_zcode_hours(self):
        today = datetime.now().astimezone().date().isoformat()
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
        cache = {
            "v": USAGE._SCAN_CACHE_VERSION,
            "_dirty": False,
            "opencode": {"f1": {"days": {today: malformed_day}}},
            "zcode": {"f2": {"days": {today: valid_day}}},
        }
        with mock.patch.object(USAGE, "_load_ledger", return_value={"v": USAGE._LEDGER_VERSION, "tools": {}}):
            wrapped = USAGE.build_wrapped("1d", refresh=False, _cache=cache)
        self.assertEqual(len(wrapped["hours"]), 24)
        self.assertEqual(sum(wrapped["hours"]), 2)
        self.assertEqual(wrapped["total_tokens"], 30)

    def test_usage_post_user_dir_paths_do_not_hardcode_home_tokei(self):
        lines = USAGE_PY.read_text(encoding="utf-8").splitlines()
        user_dir_fn_idx = next(
            (idx for idx, line in enumerate(lines) if line.startswith("def _user_dir(")),
            None,
        )
        self.assertIsNotNone(user_dir_fn_idx)
        # Skip the 5-line _user_dir() SSOT implementation itself.
        start_idx = user_dir_fn_idx + 6
        offenders = []
        pattern = re.compile(r'os\.path\.join\(\s*HOME\s*,\s*["\']\.tokei["\']')
        for lineno, line in enumerate(lines[start_idx:], start=start_idx + 1):
            if pattern.search(line):
                offenders.append(f"usage.30s.py:{lineno}: {line.strip()}")
        self.assertEqual(offenders, [], "Hardcoded os.path.join(HOME, '.tokei', ...) found after _user_dir():\n" + "\n".join(offenders))


if __name__ == "__main__":
    unittest.main()
