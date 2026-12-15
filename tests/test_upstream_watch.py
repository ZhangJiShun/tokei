"""上游动态周报：面板读报告的规则（Swift）和脚本记录状态的规则（Python）。"""
import importlib.util
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from _swift_harness import CORE_SRC, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift

ROOT = Path(__file__).resolve().parent.parent


def load_watch(watch_dir):
    with mock.patch.dict(os.environ, {"TOKEI_UPSTREAM_WATCH_DIR": str(watch_dir)}):
        spec = importlib.util.spec_from_file_location("upstream_watch", ROOT / "scripts" / "upstream_watch.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
    return module


class UpstreamWatchPanelTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_report_parsing_and_status(self):
        result = run_swift_check(
            [CORE_SRC / "TokeiPaths.swift", SRC / "L10n.swift", SRC / "UpstreamWatch.swift",
             SWIFT_TESTS_DIR / "UpstreamWatchCheck.swift"],
            parse_as_library=True,
        )
        self.assertIn("Upstream watch checks passed", result.stdout)

    def test_section_only_shows_when_a_report_exists(self):
        settings = (SRC / "PanelView+Settings.swift").read_text(encoding="utf-8")
        self.assertIn("if let report = UpstreamWatchReport.load() { settingsUpstreamSection(report)", settings)


class UpstreamWatchScriptTests(unittest.TestCase):
    def test_finish_archives_report_and_records_state(self):
        with tempfile.TemporaryDirectory() as tmp:
            watch = load_watch(Path(tmp) / "watch")
            report = Path(tmp) / "r.md"
            report.write_text("# 上游动态 2026-12-22\n", encoding="utf-8")
            watch.finish(str(report), "abc123")
            state = json.loads((Path(tmp) / "watch" / "state.json").read_text())
            self.assertEqual(state["last_seen"], "abc123")
            self.assertEqual(state["checked_at"], state["reported_at"])
            self.assertTrue((Path(tmp) / "watch" / "latest.md").is_file())
            self.assertEqual(len(list((Path(tmp) / "watch" / "reports").glob("*.md"))), 1)

    def test_write_state_keeps_other_fields_and_survives_corrupt_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            watch = load_watch(Path(tmp))
            (Path(tmp) / "state.json").write_text("not json")
            self.assertEqual(watch.last_seen(), watch.FREEZE)
            watch.write_state(last_seen="a", reported_at="2026-12-15")
            watch.write_state(checked_at="2026-12-22")
            state = json.loads((Path(tmp) / "state.json").read_text())
            self.assertEqual(state, {"last_seen": "a", "reported_at": "2026-12-15", "checked_at": "2026-12-22"})


if __name__ == "__main__":
    unittest.main()
