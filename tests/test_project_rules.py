import os
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ProjectRulesTests(unittest.TestCase):
    def test_claude_md_is_a_symlink_to_agents_md(self):
        """Claude Code 读 CLAUDE.md、Codex 读 AGENTS.md：靠软链接保持一份内容，不复制。"""
        claude = ROOT / "CLAUDE.md"
        self.assertTrue(claude.is_symlink(), "CLAUDE.md 必须是软链接")
        self.assertEqual(os.readlink(claude), "AGENTS.md")
        self.assertTrue((ROOT / "AGENTS.md").is_file())

    def test_agents_md_keeps_the_backup_and_sync_manual(self):
        text = (ROOT / "AGENTS.md").read_text()
        for needle in (
            "ZhangJiShun/tokei-glass",      # 私有备份仓库
            "git push private glass-redesign",
            "同步上游",
            "同步记录",
            "scripts/publish-public.sh",      # 公开仓库只能经这个脚本更新（有安全检查）
            "不手敲 `git push origin`",
            "scripts/dev-install.sh",
            "release.sh",
        ):
            self.assertIn(needle, text, f"AGENTS.md 缺少：{needle}")


if __name__ == "__main__":
    unittest.main()
