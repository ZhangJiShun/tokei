"""Antigravity 自动唤醒和采集器的配合。

唤醒在固定名字的目录里跑 agy，agy 把工作目录写进会话库；采集器认出这个目录就不计入用量统计
（账本只涨不跌，唤醒会话一旦被扫进来，事后删文件也去不掉）。
"""
import re
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from collector.tools import gemini  # noqa: E402

sys.path.insert(0, str(ROOT / "tests" / "collector"))
from test_rewrite_gemini import field, generation, make_database  # noqa: E402

CORE = ROOT / "Tokei" / "Sources" / "TokeiCore" / "AntigravityWakeCore.swift"
PROVIDER = ROOT / "Tokei" / "Sources" / "Tokei" / "AntigravityWakeProvider.swift"
ORCHESTRATOR = ROOT / "Tokei" / "Sources" / "Tokei" / "WakeOrchestrator.swift"


def _make_db(path, workspace):
    conn = sqlite3.connect(path)
    conn.execute("CREATE TABLE trajectory_metadata_blob (id text DEFAULT 'main', data blob, PRIMARY KEY (id))")
    conn.execute("CREATE TABLE gen_metadata (idx integer, data blob, size integer NOT NULL DEFAULT 0, PRIMARY KEY (idx))")
    conn.execute("CREATE TABLE steps (idx integer, metadata blob, PRIMARY KEY (idx))")
    blob = b"\x0a\x24some-id\x3a" + ("file://" + workspace).encode() + b"z\x00default-cli-project"
    conn.execute("INSERT INTO trajectory_metadata_blob (id, data) VALUES ('main', ?)", (blob,))
    conn.commit()
    conn.close()


class AntigravityWakeCollectorTests(unittest.TestCase):
    def test_wake_directory_name_matches_swift(self):
        swift = CORE.read_text(encoding="utf-8")
        m = re.search(r'static let workDirectoryName = "([^"]+)"', swift)
        self.assertIsNotNone(m)
        self.assertEqual(m.group(1), gemini.WAKE_DIR_NAME, "App 跑的新采集器也要认得唤醒会话")

    def test_wake_conversation_is_skipped_and_others_are_not(self):
        with tempfile.TemporaryDirectory() as tmp:
            wake = Path(tmp) / "wake.db"
            other = Path(tmp) / "other.db"
            lookalike = Path(tmp) / "lookalike.db"
            _make_db(wake, "/Users/someone/.tokei/" + gemini.WAKE_DIR_NAME)
            _make_db(other, "/Users/someone/projects/app")
            _make_db(lookalike, "/Users/someone/my" + gemini.WAKE_DIR_NAME)
            for path, expected in ((wake, True), (other, False), (lookalike, False)):
                conn = sqlite3.connect(path)
                try:
                    self.assertEqual(gemini._is_wake(conn), expected, path.name)
                finally:
                    conn.close()
            self.assertEqual(gemini.load_database(str(wake)), gemini.NOTHING, "唤醒会话整库不计用量")

    def test_wake_database_with_usage_is_dropped_but_lookalike_is_counted(self):
        # 同样带一条真实生成记录：目录名正好是唤醒目录的整库不算，名字只是相似的照常计入。
        with tempfile.TemporaryDirectory() as tmp:
            stamp = 1_800_000_000
            paths = {}
            for name, wake in (("wake", True), ("project", False)):
                paths[name] = str(Path(tmp) / (name + ".db"))
                make_database(paths[name], [field(1, generation("gemini-3.1-pro", 100, 10, 0, 0, epoch=stamp))],
                              wake=wake)
            self.assertEqual(gemini.load_database(paths["wake"]), gemini.NOTHING)
            loaded = gemini.load_database(paths["project"])
            self.assertNotIn(loaded, (None, gemini.NOTHING))
            self.assertEqual(len(loaded["events"]), 1)

    def test_old_databases_without_the_table_still_parse(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "old.db"
            conn = sqlite3.connect(path)
            conn.execute("CREATE TABLE gen_metadata (idx integer, data blob)")
            conn.commit()
            self.assertFalse(gemini._is_wake(conn))
            conn.close()


class AntigravityWakeWiringTests(unittest.TestCase):
    def test_provider_is_registered_and_cleans_up(self):
        self.assertIn("AntigravityWakeProvider()", ORCHESTRATOR.read_text(encoding="utf-8"))
        provider = PROVIDER.read_text(encoding="utf-8")
        self.assertIn("AntigravityWake.workDirectoryName", provider)
        self.assertIn("AntigravityWake.cleanArguments", provider)
        # 读额度不花钱：到点先读再决定，不按旧的重置时间盲唤醒。
        self.assertIn("let readsQuotaForFree = true", provider)
        self.assertIn("!provider.readsQuotaForFree && WakeStateMachine.wakeDue", ORCHESTRATOR.read_text(encoding="utf-8"))

    def test_failed_wake_streak_survives_the_next_quota_read(self):
        # 每轮唤醒前都会先读额度；读成功就清零连续失败的话，退避永远停在第 1 档（审查发现的每 15 分钟空烧额度）。
        source = ORCHESTRATOR.read_text(encoding="utf-8")
        self.assertIn("!(shouldWake && st.lastWakeOK == false)", source)

    def test_background_refresh_switch_only_applies_to_claude(self):
        source = ORCHESTRATOR.read_text(encoding="utf-8")
        self.assertIn('if id.tool == "claude", let provider = providers[id.tool], provider.supportsBackgroundQuota', source)
        view = (ROOT / "Tokei" / "Sources" / "Tokei" / "WakeSectionView.swift").read_text(encoding="utf-8")
        self.assertIn('let supportsBG = toolId == "claude" &&', view)


if __name__ == "__main__":
    unittest.main()
