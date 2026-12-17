"""打包脚本的护栏：通用二进制（Intel Mac 也能装，issue #13）、会话同步脚本进包、更新只查自己的仓库、公开发布的每道闸。"""
import pathlib, re, unittest
REPO = pathlib.Path(__file__).resolve().parents[1]
def read(*parts):
    return REPO.joinpath(*parts).read_text(encoding="utf-8")
class PackageScriptTests(unittest.TestCase):
    package = read("Tokei", "package.sh")
    def test_default_build_covers_arm64_and_x86_64(self):
        declared = re.search(r'ARCHS="\$\{TOKEI_ARCHS:-([^}]*)\}"', self.package)
        self.assertIsNotNone(declared)
        self.assertEqual(declared.group(1).split(), ["arm64", "x86_64"])
        self.assertIn('swift build -c release --arch "$arch"', self.package)
    def test_each_shipped_executable_is_lipo_merged_and_checked(self):
        for name, dest in (("Tokei", "$APP/Contents/MacOS/Tokei"),
                           ("TokeiGrokBotHelper", "$APP/Contents/Helpers/TokeiGrokBotHelper")):
            self.assertIn(f'merge_arches {name} "{dest}"', self.package)
        for step in ("lipo -create", '-verify_arch "$arch"'):
            self.assertIn(step, self.package)
        # 旧写法是直接拷单架构产物，不能回来
        self.assertNotIn('cp "$BIN"', self.package)
    def test_claude_session_sync_script_travels_with_the_app(self):
        """「账号」页的会话同步靠它；没打进包，别人的电脑上就显示「不可用」。"""
        script = REPO / "scripts" / "sync-claude-sessions"
        self.assertTrue(script.is_file())
        self.assertTrue(script.stat().st_mode & 0o111, "仓库里的脚本要有可执行权限")
        self.assertIn('"$PROJ_DIR/scripts/sync-claude-sessions" "$APP/Contents/Resources/"', self.package)
        self.assertIn('res + "/sync-claude-sessions"', read("Tokei", "Sources", "Tokei", "AccountSync.swift"))
    def test_updates_are_checked_against_our_own_repository(self):
        """自己装的、发给朋友的包，都查自己仓库的发布页。"""
        for needle in ('UPDATE_REPO="${TOKEI_UPDATE_REPO:-ZhangJiShun/tokei}"',
                       "<key>TokeiUpdateRepo</key><string>${UPDATE_REPO}</string>"):
            self.assertIn(needle, self.package)
        self.assertNotIn("TOKEI_UPDATE_REPO=", read("scripts", "dev-install.sh"))
        updater = read("Tokei", "Sources", "Tokei", "Updater.swift")
        for needle in ('"TokeiUpdateRepo"', 'static let defaultRepo = "ZhangJiShun/tokei"',
                       "UpdateSecurity.latestReleaseAPI(repo: Self.updateRepo)"):
            self.assertIn(needle, updater)
        trust = read("Tokei", "Sources", "TokeiUpdateSecurity", "UpdateTrust.swift")
        self.assertIn('"https://\\(metadataHost)/repos/\\(repo)/releases/latest"', trust)
        self.assertIn('private static let metadataHost = "api.github.com"', trust)
    def test_zh_hans_is_the_only_bundle_language(self):
        self.assertIn("<array><string>zh-Hans</string></array>", self.package)
class PublishScriptTests(unittest.TestCase):
    GUARDS = (
        "git ls-remote private",      # 先备份，再公开
        '= "private"',                # 备份仓库必须是私有的
        '= "public"',                 # 目标必须是公开仓库，防推错地方
        "users.noreply.github.com",   # 新提交只放行匿名邮箱
        "publish-allowed-emails",     # 其他邮箱只能进本机不入库的放行名单
        "BEGIN (RSA |OPENSSH |EC )?PRIVATE KEY",
        'TOKEI_UPDATE_REPO="$PUBLIC_REPO"',
        "git archive",                # 从提交快照打包，不带别人没提交的改动
        "gh release create",
        "--auto",                     # 改完一批自动判断要不要发版
        "--now",                      # 每天最多发一次，急的时候用它忽略
        "今天已经发过版",
        "grep -v -E '^- 发版 '",       # 更新内容不列「发版」这类内部提交
        '"${APP_PATHS[@]}"',          # 只列影响 App 的提交
        'static let releaseTag = \\"$NEXT_TAG\\"',   # 版本号末位自动加 1
        'git diff --quiet "$LAST_SHA" HEAD',          # 只改文档和测试就不发版
    )
    def test_every_publish_guard_is_still_there_and_nothing_force_pushes(self):
        """公开仓库只能经 scripts/publish-public.sh 更新。"""
        script = REPO / "scripts" / "publish-public.sh"
        text = script.read_text(encoding="utf-8")
        self.assertTrue(script.stat().st_mode & 0o111, "脚本要有可执行权限")
        missing = [guard for guard in self.GUARDS if guard not in text]
        self.assertEqual(missing, [])
        for forbidden in ("--force", "push -f", "+refs"):
            self.assertNotIn(forbidden, text)
        # 一键安装只认自己仓库发布页下面的下载地址；版本号写法和 App 里比较用的一致
        updater = read("Tokei", "Sources", "Tokei", "Updater.swift")
        self.assertIn("Self.isTrustedDownload(url)", updater)
        self.assertRegex(updater, r'static let releaseTag = "v\d+\.\d+\.\d+"')
        self.assertNotIn("forkRevision", updater + text)
        # macOS 自带 bash 3.2 在 set -u 下会把 $VAR 后紧跟的中文吞进变量名，必须写成 ${VAR}
        glued = re.findall(r"\$[A-Za-z_][A-Za-z0-9_]*[^\x00-\x7F]", text)
        self.assertEqual(glued, [], f"变量后紧跟中文必须加花括号：{glued}")
