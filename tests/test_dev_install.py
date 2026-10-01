import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "dev-install.sh"


class DevInstallTests(unittest.TestCase):
    def test_script_parses_and_is_executable(self):
        subprocess.run(["bash", "-n", str(SCRIPT)], check=True)
        self.assertTrue(SCRIPT.stat().st_mode & 0o111, "dev-install.sh 要有执行权限")

    def test_script_never_deletes_the_installed_app_and_can_roll_back(self):
        """替换正在使用的版本前必须有回退办法：旧版本是 mv 到备份目录，不是 rm。"""
        text = SCRIPT.read_text()
        self.assertIn('mv "$INSTALLED" "$backup"', text)
        self.assertNotIn("rm -rf", text, "脚本里不该有 rm -rf")
        self.assertIn("--rollback", text)
        # 只退出装在目标目录里的那个 Tokei，不误杀别的进程
        self.assertIn('pgrep -f "$INSTALLED/Contents/MacOS/Tokei"', text)

    def test_it_builds_privately_and_skips_the_dmg(self):
        text = SCRIPT.read_text()
        # 在缓存目录里编译，不碰仓库里的 Tokei.app；本地验证只编 Apple 芯片、跳过 DMG
        self.assertIn("tokei-dev-build", text)
        self.assertIn("TOKEI_SKIP_DMG=1", text)
        self.assertIn('TOKEI_ARCHS="${TOKEI_ARCHS:-arm64}"', text)
        package = (ROOT / "Tokei" / "package.sh").read_text()
        self.assertIn('"${TOKEI_SKIP_DMG:-0}" != "1"', package)

    def test_it_prefers_a_stable_local_certificate(self):
        text = SCRIPT.read_text()
        self.assertIn("Tokei Local Dev", text)
        self.assertIn("TOKEI_CODESIGN_IDENTITY", text)
        self.assertIn("Tokei Local Dev", (ROOT / "AGENTS.md").read_text(), "证书名要和项目规则里写的一致")


if __name__ == "__main__":
    unittest.main()
