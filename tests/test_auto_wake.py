import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei/Sources/Tokei"


class AutoWakeTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin", "Native Swift app tests require macOS")
    def test_parser_planner_and_engine(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "auto-wake-check"
            subprocess.run(
                [
                    "swiftc",
                    "-parse-as-library",
                    str(SRC / "AutoWakeCore.swift"),
                    str(SRC / "AutoWakeEngine.swift"),
                    str(ROOT / "tests/swift/AutoWakeCheck.swift"),
                    "-o",
                    str(binary),
                ],
                check=True,
                cwd=ROOT,
            )
            result = subprocess.run([str(binary)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("auto wake checks passed", result.stdout)

    def test_wake_command_stays_minimal_and_isolated(self):
        source = (SRC / "AutoWakeEngine.swift").read_text()
        # 唤醒必须是最小请求：不带工具定义、不写会话历史；不能用 --bare（不读钥匙串）。
        self.assertIn('"--tools", ""', source)
        self.assertIn('"--no-session-persistence"', source)
        self.assertNotIn("--bare", source.replace("不能用 `--bare`", ""))
        # 环境里的 API Key / 令牌 / 配置目录必须剔除，否则会唤醒错账号。
        for name in ("ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CONFIG_DIR"):
            self.assertIn(f'"{name}"', source)

    def test_sleep_does_not_count_as_failure(self):
        # 合盖时系统会暗唤醒几秒又睡回去：超时要按醒着的时间算，暗唤醒期间不启动检查，醒来清退避。
        engine = (SRC / "AutoWakeEngine.swift").read_text()
        self.assertIn("systemUptime + timeout", engine)
        manager = (SRC / "AutoWakeManager.swift").read_text()
        self.assertIn("willSleepNotification", manager)
        self.assertIn("guard enabled, systemAwake", manager)
        self.assertIn("failureStreak.removeAll()", manager)

    @unittest.skipUnless(sys.platform == "darwin", "Native Swift app tests require macOS")
    def test_codex_planner_and_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "codex-wake-check"
            subprocess.run(
                [
                    "swiftc",
                    "-parse-as-library",
                    str(SRC / "CodexWakeCore.swift"),
                    str(ROOT / "tests/swift/CodexWakeCheck.swift"),
                    "-o",
                    str(binary),
                ],
                check=True,
                cwd=ROOT,
            )
            result = subprocess.run([str(binary)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("codex wake checks passed", result.stdout)

    def test_codex_wake_stays_out_of_stats(self):
        source = (SRC / "CodexWakeManager.swift").read_text()
        # 唤醒不能写会话记录（否则进用量统计、菜单栏跳成「正在用 Codex」），不启动用户配置里的 MCP。
        self.assertIn('"--ephemeral"', source)
        self.assertIn('"--ignore-user-config"', source)
        self.assertIn('"read-only"', source)
        # 环境里的 API Key 会走按量计费，唤醒不了订阅窗口。
        self.assertIn('"OPENAI_API_KEY"', source)
        # 同 Claude：暗唤醒期间不启动命令行，醒来清退避。
        self.assertIn("willSleepNotification", source)
        self.assertIn("enabled && systemAwake", source)

    def test_no_extra_quota_reads(self):
        # 额度接口按令牌限流：打开账号页不强制重读，客户端已有新读数的账号窗口中途不再读。
        block = (SRC / "AutoWakeCardBlock.swift").read_text()
        self.assertNotIn("refreshStatuses", block)
        manager = (SRC / "AutoWakeManager.swift").read_text()
        self.assertNotIn("refreshStatuses", manager)
        self.assertIn("desktopCovers", manager)

    def test_manager_never_reads_credentials(self):
        text = "".join((SRC / name).read_text() for name in
                       ("AutoWakeCore.swift", "AutoWakeEngine.swift", "AutoWakeManager.swift"))
        self.assertNotIn("SecItemCopyMatching", text)
        self.assertNotIn("find-generic-password", text)
        self.assertNotIn("api.anthropic.com", text)


if __name__ == "__main__":
    unittest.main()
