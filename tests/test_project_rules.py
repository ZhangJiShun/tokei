import getpass
import os
import subprocess
import tempfile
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
        text = (ROOT / "AGENTS.md").read_text(encoding="utf-8")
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

    def test_agents_md_stays_concise_and_links_split_docs(self):
        agents_path = ROOT / "AGENTS.md"
        text = agents_path.read_text(encoding="utf-8")
        lines = text.splitlines()
        self.assertLessEqual(len(lines), 130, f"AGENTS.md 应保持精简索引（当前 {len(lines)} 行）")
        self.assertLessEqual(
            len(text.encode("utf-8")),
            12288,
            f"AGENTS.md 字节数超出精简上限（当前 {len(text.encode('utf-8'))} B）",
        )
        for doc_rel in (
            "REVIEW.md",
            "CONTEXT.md",
            "docs/sync-and-backup.md",
            "docs/fork-features.md",
            "docs/runtime-side-effects.md",
            "docs/incidents.md",
        ):
            self.assertIn(doc_rel, text, f"AGENTS.md 缺少拆分文档索引：{doc_rel}")
            self.assertTrue((ROOT / doc_rel).is_file(), f"索引指向的文件不存在：{doc_rel}")

    def test_review_md_exists_and_stays_concise(self):
        review_path = ROOT / "REVIEW.md"
        self.assertTrue(review_path.is_file(), "缺少根目录 REVIEW.md")
        text = review_path.read_text(encoding="utf-8")
        lines = text.splitlines()
        self.assertLessEqual(len(lines), 120, f"REVIEW.md 应保持精简（当前 {len(lines)} 行）")
        for needle in ("高危红线区", "忽略路径", "三轮刹车", "必须修", "小建议", "历史遗留"):
            self.assertIn(needle, text, f"REVIEW.md 缺少核心章节或规则：{needle}")

    def test_pre_commit_hook_syntax_and_guards(self):
        hook = ROOT / "scripts" / "hooks" / "pre-commit"
        self.assertTrue(hook.is_file(), "缺少 scripts/hooks/pre-commit")
        self.assertTrue(os.access(hook, os.X_OK), "scripts/hooks/pre-commit 必须具备可执行权限")

        syntax = subprocess.run(
            ["bash", "-n", str(hook)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(syntax.returncode, 0, f"pre-commit bash -n 失败：{syntax.stderr}")

        def run_hook(repo: Path) -> subprocess.CompletedProcess:
            return subprocess.run(
                [str(hook)],
                cwd=repo,
                capture_output=True,
                text=True,
                check=False,
            )

        def unstage_and_remove(repo: Path, rel: str) -> None:
            subprocess.run(
                ["git", "--literal-pathspecs", "rm", "--cached", "-f", "-q", "--", rel],
                cwd=repo,
                check=True,
            )
            target = repo / rel
            if target.exists():
                target.unlink()

        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            subprocess.run(["git", "init", "-q"], cwd=repo, check=True)
            (repo / "AGENTS.md").write_text("# rules\n", encoding="utf-8")
            os.symlink("AGENTS.md", repo / "CLAUDE.md")
            subprocess.run(["git", "add", "AGENTS.md", "CLAUDE.md"], cwd=repo, check=True)

            # 1. 干净提交应放行
            clean = run_hook(repo)
            self.assertEqual(clean.returncode, 0, f"正常提交被误拦：{clean.stderr}")

            # 2. 敏感文件与中文路径下的敏感文件必须拦截（验证 core.quotePath=false）
            (repo / "中文目录").mkdir()
            (repo / "中文目录" / ".env").write_text("SECRET=1\n", encoding="utf-8")
            subprocess.run(["git", "add", "-f", "中文目录/.env"], cwd=repo, check=True)
            self.assertNotEqual(run_hook(repo).returncode, 0, "中文目录下的 .env 未被拦住")
            unstage_and_remove(repo, "中文目录/.env")

            (repo / "中文文档.md").write_text("联系邮箱：alice@gmail.com\n", encoding="utf-8")
            subprocess.run(["git", "add", "中文文档.md"], cwd=repo, check=True)
            self.assertNotEqual(run_hook(repo).returncode, 0, "中文文件名内的个人邮箱未被拦住")
            unstage_and_remove(repo, "中文文档.md")

            # 3. 超过管道缓冲（> 100KB）的大文件前段出现敏感内容不能因 SIGPIPE 静默放行；
            #    同时覆盖 sk-ant-/sk-proj- 新版密钥与带前缀 *_APP_SECRET（动态拼接避免误触仓库日志扫描）
            user = getpass.getuser()
            large_pad = ("x" * 100 + "\n") * 1100
            for label, line in (
                ("large_mail", "alice@gmail.com"),
                ("large_path", f"dir = /Users/{user}/secret"),
                ("claude_oat", "token = " + "sk-ant-" + "oat01-" + "a" * 24),
                ("openai_proj", "key = " + "sk-proj-" + "b" * 24),
                ("app_secret", "MY_" + "APP_SECRET=" + "c" * 20),
            ):
                rel = f"{label}.txt"
                (repo / rel).write_text(line + "\n" + large_pad, encoding="utf-8")
                subprocess.run(["git", "add", rel], cwd=repo, check=True)
                self.assertNotEqual(run_hook(repo).returncode, 0, f"{label} 未被 pre-commit 拦住")
                unstage_and_remove(repo, rel)

            # 4. '+' 开头的新增行、color.ui=always 与方括号通配符/0: 前缀文件名均不能绕过
            (repo / "plus_line.md").write_text("+ contact: alice@gmail.com\n", encoding="utf-8")
            subprocess.run(["git", "add", "plus_line.md"], cwd=repo, check=True)
            self.assertNotEqual(run_hook(repo).returncode, 0, "'+' 开头新增行里的个人邮箱未被拦住")
            unstage_and_remove(repo, "plus_line.md")

            subprocess.run(["git", "config", "color.ui", "always"], cwd=repo, check=True)
            subprocess.run(["git", "config", "color.diff", "always"], cwd=repo, check=True)
            (repo / "color.txt").write_text("alice@gmail.com\n", encoding="utf-8")
            subprocess.run(["git", "add", "color.txt"], cwd=repo, check=True)
            self.assertNotEqual(run_hook(repo).returncode, 0, "color.ui=always 导致扫描失效")
            unstage_and_remove(repo, "color.txt")
            subprocess.run(["git", "config", "--unset", "color.ui"], cwd=repo, check=True)
            subprocess.run(["git", "config", "--unset", "color.diff"], cwd=repo, check=True)

            (repo / "draft[1].md").write_text("alice@gmail.com\n", encoding="utf-8")
            subprocess.run(["git", "--literal-pathspecs", "add", "draft[1].md"], cwd=repo, check=True)
            self.assertNotEqual(run_hook(repo).returncode, 0, "含方括号文件名绕过了扫描")
            unstage_and_remove(repo, "draft[1].md")

            (repo / "0:broken.sh").write_text("#!/bin/bash\nif true; then\n", encoding="utf-8")
            subprocess.run(["git", "--literal-pathspecs", "add", "0:broken.sh"], cwd=repo, check=True)
            self.assertNotEqual(run_hook(repo).returncode, 0, "'0:' 前缀脚本语法检查失败")
            unstage_and_remove(repo, "0:broken.sh")

            # 5. 必须校验暂存区而非工作区（暂存后删工作区文件 / 暂存坏脚本但工作区已修复）
            (repo / "deleted_after_stage.txt").write_text("alice@gmail.com\n", encoding="utf-8")
            subprocess.run(["git", "add", "deleted_after_stage.txt"], cwd=repo, check=True)
            (repo / "deleted_after_stage.txt").unlink()
            self.assertNotEqual(run_hook(repo).returncode, 0, "暂存后删除工作区文件绕过了扫描")
            unstage_and_remove(repo, "deleted_after_stage.txt")

            (repo / "broken.sh").write_text("#!/bin/bash\nif true; then\n", encoding="utf-8")
            subprocess.run(["git", "add", "broken.sh"], cwd=repo, check=True)
            (repo / "broken.sh").write_text("#!/bin/bash\necho ok\n", encoding="utf-8")
            self.assertNotEqual(run_hook(repo).returncode, 0, "暂存区坏脚本因工作区已修复被放行")
            unstage_and_remove(repo, "broken.sh")

            # 6. 禁止从暂存区移除 CLAUDE.md 或暂存带尾随换行的损坏软链接
            subprocess.run(["git", "rm", "--cached", "-q", "CLAUDE.md"], cwd=repo, check=True)
            self.assertNotEqual(run_hook(repo).returncode, 0, "git rm --cached CLAUDE.md 未被拦住")
            bad_blob = subprocess.run(
                ["git", "hash-object", "-w", "--stdin"],
                cwd=repo,
                input=b"AGENTS.md\n",
                capture_output=True,
                check=True,
            ).stdout.decode().strip()
            subprocess.run(
                ["git", "update-index", "--add", "--cacheinfo", f"120000,{bad_blob},CLAUDE.md"],
                cwd=repo,
                check=True,
            )
            self.assertNotEqual(run_hook(repo).returncode, 0, "带尾随换行的 CLAUDE.md 软链接未被拦住")
            subprocess.run(["git", "add", "CLAUDE.md"], cwd=repo, check=True)


if __name__ == "__main__":
    unittest.main()
