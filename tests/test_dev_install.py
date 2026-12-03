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

    def test_it_copies_every_repo_file_package_needs(self):
        """package.sh 从仓库根目录取的每个文件（$PROJ_DIR/…），装机脚本都要复制进构建目录，否则装机在打包时失败。"""
        import re
        package = (ROOT / "Tokei" / "package.sh").read_text()
        text = SCRIPT.read_text()
        needed = sorted(set(re.findall(r'\$PROJ_DIR/([A-Za-z0-9_./-]+)', package)))
        self.assertTrue(needed)
        for path in needed:
            self.assertIn(f'"$REPO/{path}"', text,
                          f"package.sh 用到 {path}：在 dev-install.sh 里把它复制到 $BUILD_DIR/{path}")

    def test_it_prefers_a_stable_local_certificate(self):
        text = SCRIPT.read_text()
        self.assertIn("Tokei Local Dev", text)
        self.assertIn("TOKEI_CODESIGN_IDENTITY", text)
        self.assertIn("Tokei Local Dev", (ROOT / "AGENTS.md").read_text(), "证书名要和项目规则里写的一致")

    def test_variables_next_to_chinese_text_use_braces(self):
        """`$latest）` 在 macOS 默认编码下会把全角括号当成变量名的一部分，set -u 直接报错中断（回退后不再自动打开）。"""
        import re
        bad = [line for line in SCRIPT.read_text().splitlines()
               if re.search(r'\$[A-Za-z_][A-Za-z0-9_]*[^\x00-\x7F]', line)]
        self.assertEqual(bad, [], "紧挨中文的变量要写成 ${name}")

    def test_it_stops_when_other_worktrees_have_uncommitted_app_changes(self):
        """别的工作目录（如 Antigravity）有没提交的改动时，装机会让 App 里看不到它们：先停下提示。"""
        text = SCRIPT.read_text()
        self.assertIn("git -C \"$REPO\" worktree list --porcelain", text)
        self.assertIn("TOKEI_ALLOW_DIRTY_OTHERS", text)
        self.assertIn("\nensure_no_dirty_worktrees\n", text)
        self.assertLess(text.index("\nensure_no_dirty_worktrees\n"), text.index("# ---------- 编译 ----------"))
        self.assertIn("装机前三条", (ROOT / "AGENTS.md").read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
