import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("ledger_check", ROOT / "scripts/ledger_check.py")
CHECK = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CHECK)


class LedgerCheckTests(unittest.TestCase):
    def check(self, raw):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "ledger.json"
            path.write_text(raw if isinstance(raw, str) else json.dumps(raw))
            before = path.read_bytes(), path.stat().st_mtime_ns
            result = CHECK.check(path)
            self.assertEqual((path.read_bytes(), path.stat().st_mtime_ns), before)
            self.assertEqual([x.name for x in Path(directory).iterdir()], ["ledger.json"])
            return result

    def codes(self, raw):
        return {x["code"] for x in self.check(raw)["issues"]}

    def test_valid_ledger_and_subset_accounting(self):
        raw = {"v": 1, "tools": {"codex": {"2026-10-01": {
            "in": 100, "cached": 80, "out": 20, "reason": 10, "hours": [0]*24,
            "sessions": [], "models": {}, "_sources": {}}}}}
        self.assertEqual(self.codes(raw), set())

    def test_duplicate_keys_are_not_silently_accepted(self):
        self.assertIn("duplicate_json_key", self.codes('{"v":1,"tools":{},"tools":{}}'))

    def test_truncation_and_nonfinite_numbers(self):
        for raw in ('{"v":1', '{"v":1,"tools":{},"x":NaN}',
                    '{"v":1,"tools":{},"x":Infinity}', '{"v":1,"tools":{},"x":1e309}'):
            self.assertIn("invalid_json", self.codes(raw))

    def test_invalid_schema_and_tools(self):
        for version in (True, 2, "1"):
            self.assertIn("unsupported_schema", self.codes({"v": version, "tools": {}}))
        self.assertIn("invalid_tools", self.codes({"v": 1, "tools": []}))

    def test_negative_fractional_and_large_counters(self):
        codes = self.codes({"v": 1, "tools": {"pi": {"2026-10-01": {
            "in": -1, "out": 0.5, "cr": 10**13, "cost": -0.1}}}})
        self.assertTrue({"negative_value", "fractional_counter", "large_value"} <= codes)

    def test_dates_hours_duplicates_and_sensitive_values_are_not_printed(self):
        raw = {"v": 1, "tools": {"private-tool-label": {"bad-date": {
            "hours": [1], "projects": ["/private/project", "/private/project"],
            "sessions": ["private-session", "private-session"]}}}}
        result = self.check(raw)
        text = json.dumps(result)
        self.assertNotIn("/private/project", text)
        self.assertNotIn("private-session", text)
        self.assertNotIn("private-tool-label", text)
        self.assertTrue({"invalid_date", "invalid_hours", "duplicate_project", "duplicate_session"}
                        <= {x["code"] for x in result["issues"]})

    def test_gaps_warn_without_claiming_data_loss(self):
        result = self.check({"v": 1, "tools": {"pi": {"2026-09-01": {}, "2026-09-03": {}}}})
        self.assertEqual([i["severity"] for i in result["issues"]], ["warning"])

    def test_nested_sources_and_models_have_their_numbers_checked(self):
        codes = self.codes({"v": 1, "tools": {"pi": {"2026-10-01": {
            "_sources": {"secret-id": {"in": -1}}, "models": {"model": {"out": "bad"}}}}}})
        self.assertTrue({"negative_value", "invalid_number"} <= codes)

    def test_size_limit_and_no_default_path(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "ledger.json"
            path.write_text(" "*100)
            self.assertEqual(CHECK.check(path, max_bytes=10)["issues"][0]["code"], "size_limit")
            self.assertEqual(CHECK.check(path, max_bytes=10**400)["issues"][0]["code"], "invalid_size_limit")
        result = subprocess.run(["python3", str(ROOT / "scripts/ledger_check.py")], capture_output=True)
        self.assertEqual(result.returncode, 2)

    def test_huge_integer_and_model_hours_do_not_crash_or_escape_validation(self):
        codes = self.codes({"v": 1, "tools": {"pi": {"2026-10-01": {
            "in": 10**400, "duration": 0.5,
            "model_hours": {"private-model": ["bad"]}}}}})
        self.assertTrue({"large_value", "invalid_hours"} <= codes)
        self.assertNotIn("fractional_counter", codes)
