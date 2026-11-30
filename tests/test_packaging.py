"""打包出的是通用二进制，Intel Mac 也能直接装（issue #13）。"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class UniversalBuildTests(unittest.TestCase):
    def setUp(self):
        self.script = (ROOT / "Tokei" / "package.sh").read_text(encoding="utf-8")

    def test_both_architectures_are_built_by_default(self):
        default = re.search(r'ARCHS="\$\{TOKEI_ARCHS:-([^}]*)\}"', self.script)
        self.assertIsNotNone(default)
        self.assertEqual(default.group(1).split(), ["arm64", "x86_64"])
        self.assertIn('swift build -c release --arch "$arch"', self.script)

    def test_every_shipped_binary_is_merged_and_verified(self):
        self.assertIn('merge_arches Tokei "$APP/Contents/MacOS/Tokei"', self.script)
        self.assertIn('merge_arches TokeiGrokBotHelper "$APP/Contents/Helpers/TokeiGrokBotHelper"',
                      self.script)
        self.assertIn("lipo -create", self.script)
        self.assertIn('-verify_arch "$arch"', self.script)
        # 不能再有直接拷单架构产物的旧写法
        self.assertNotIn('cp "$BIN"', self.script)

    def test_session_sync_script_ships_inside_the_app(self):
        """「账号」页的会话同步靠这个脚本；不带进包，别人的电脑上就显示「不可用」。"""
        script = ROOT / "scripts" / "sync-claude-sessions"
        self.assertTrue(script.is_file())
        self.assertTrue(script.stat().st_mode & 0o111, "仓库里的脚本要有可执行权限")
        self.assertIn('"$PROJ_DIR/scripts/sync-claude-sessions" "$APP/Contents/Resources/"', self.script)
        swift = (ROOT / "Tokei" / "Sources" / "Tokei" / "AccountSync.swift").read_text(encoding="utf-8")
        self.assertIn('res + "/sync-claude-sessions"', swift)

    def test_update_repo_is_per_package(self):
        """发给别人的包查 fork 自己的发布页；自己 dev-install 的包仍查上游（提醒同步上游）。"""
        self.assertIn('UPDATE_REPO="${TOKEI_UPDATE_REPO:-ZhangJiShun/tokei}"', self.script)
        self.assertIn("<key>TokeiUpdateRepo</key><string>${UPDATE_REPO}</string>", self.script)
        dev = (ROOT / "scripts" / "dev-install.sh").read_text(encoding="utf-8")
        self.assertIn('TOKEI_UPDATE_REPO="${TOKEI_UPDATE_REPO:-cclank/tokei}"', dev)
        updater = (ROOT / "Tokei" / "Sources" / "Tokei" / "Updater.swift").read_text(encoding="utf-8")
        self.assertIn('"TokeiUpdateRepo"', updater)
        self.assertIn("repos/\\(Updater.updateRepo)/releases/latest", updater)
        # 本地版不能再写死上游仓库地址
        self.assertNotIn("repos/cclank/tokei/releases/latest\")!]\n        : [", updater)

    def test_public_publish_script_keeps_its_guards(self):
        """公开仓库只能经 scripts/publish-public.sh 更新：每道闸都要在，且不能出现强推。"""
        path = ROOT / "scripts" / "publish-public.sh"
        text = path.read_text(encoding="utf-8")
        self.assertTrue(path.stat().st_mode & 0o111, "脚本要有可执行权限")
        for guard in (
            'git ls-remote private',            # 先备份、再公开
            '= "private"',                      # 备份仓库必须是私有
            '= "public"',                       # 目标必须是公开仓库（防推错地方）
            "users.noreply.github.com",         # 新提交只放行匿名邮箱
            "publish-allowed-emails",           # 其他邮箱只能写进本机不入库的放行名单
            "BEGIN (RSA |OPENSSH |EC )?PRIVATE KEY",
            "TOKEI_UPDATE_REPO=\"$PUBLIC_REPO\"",
            "git archive",                      # 从提交快照打包，不带别人没提交的改动
            "gh release create",
            "--auto",                           # 改完一批自动判断要不要发版
            "--now",                            # 每天最多发一次，急的时候用 --now 忽略
            "今天已经发过版",
            "grep -v -E '^- 发版 '",             # 更新内容不列「发版」这类内部提交
            "\"${APP_PATHS[@]}\"",              # 只列影响 App 的提交
            "static let forkRevision = $CUR",   # 自动加发布序号
            "git diff --quiet \"$LAST_SHA\" HEAD",  # 只改文档/测试就不发版
        ):
            self.assertIn(guard, text)
        self.assertNotIn("--force", text)
        self.assertNotIn("push -f", text)
        self.assertNotIn("+refs", text)
        # 版本号来源必须和 App 里比较用的一致
        updater = (ROOT / "Tokei" / "Sources" / "Tokei" / "Updater.swift").read_text(encoding="utf-8")
        self.assertIn("static let forkRevision = ", updater)
        # fork 版一键安装：安装包只认自己仓库发布页下面的下载地址
        self.assertIn("isTrustedForkDownload", updater)
        self.assertIn("installsInApp", updater)
        self.assertIn("static let releaseTag = ", updater)
        # macOS bash 3.2 在 set -u 下会把 $VAR 后紧跟的中文字符吞进变量名，必须写成 ${VAR}
        bare_before_utf8 = re.findall(r"\$[A-Za-z_][A-Za-z0-9_]*[^\x00-\x7F]", text)
        self.assertEqual(bare_before_utf8, [], f"变量紧跟中文字符必须加花括号：{bare_before_utf8}")


if __name__ == "__main__":
    unittest.main()
