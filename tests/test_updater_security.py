import subprocess
import sys
import unittest
from pathlib import Path

from _swift_harness import ROOT, SWIFT_TESTS_DIR, compile_swift, skip_unless_macos_swift

APP_SOURCES = Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei"
DMG_TIMEOUT = 120


def panel_text():
    pieces = sorted(APP_SOURCES.glob("PanelView*.swift"))
    return "\n".join(piece.read_text(encoding="utf-8") for piece in pieces)


def app_text(name):
    return (APP_SOURCES / name).read_text(encoding="utf-8")


class UpdaterPolicyTests(unittest.TestCase):
    def assertAllIn(self, needles, haystack):
        for needle in needles:
            self.assertIn(needle, haystack)

    def assertNoneIn(self, needles, haystack):
        for needle in needles:
            self.assertNotIn(needle, haystack)

    @skip_unless_macos_swift("Tokei updater is macOS-only")
    def test_update_security_module_passes_its_swift_checks(self):
        # 版本号、信任规则、换包脚本、shell 转义这些都在同一个模块里，一起编译
        sources = sorted((ROOT / "Tokei" / "Sources" / "TokeiUpdateSecurity").glob("*.swift"))
        binary = compile_swift(sources + [SWIFT_TESTS_DIR / "UpdaterSecurityCheck.swift"], parse_as_library=False)
        # 两次真实 DMG 创建、挂载、签名和安装在 CI 虚拟机上可能超过 30 秒
        try:
            done = subprocess.run([str(binary)], capture_output=True, text=True, timeout=DMG_TIMEOUT)
        except subprocess.TimeoutExpired as error:
            partial = error.stderr or b""
            if isinstance(partial, bytes):
                partial = partial.decode("utf-8", errors="replace")
            self.fail(f"Updater DMG integration exceeded {DMG_TIMEOUT} seconds:\n" + partial)
        sys.stderr.write(done.stderr)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("Updater security checks passed", done.stdout)

    def test_every_updater_state_has_an_explicit_settings_action(self):
        panel = panel_text()
        self.assertTrue(panel.count("settingsUpdateSection") >= 1)
        begin = panel.index("var settingsUpdateSection: some View")
        finish = panel.index("var settingsSystemCard: some View", begin)
        section = panel[begin:finish]

        # 版本与更新是设置目录底部「系统」卡的第一块（2026-11-26 起不再单独一个子页）
        system_card = panel[finish:panel.index('settingsControlRow(L("退出 Tokei"))', finish)]
        self.assertIn("settingsUpdateSection", system_card)
        self.assertAllIn([
            'Text(L("当前版本 %@", Updater.currentVersion))',
            "case .idle, .available:", 'title: L("重新检查")', "updater.checkForUpdate(userInitiated: true)",
            "case .checking:", 'Text(L("正在检查"))',
            "case .upToDate:", '"已是最新版本"',
        ], section)
        # 查到新版本：提示 + 一键升级 + 打开发布页；没有「上游有新版本」的只提示模式
        self.assertAllIn(["if let tag = updater.availableUpdateTag {", 'Text(L("有新版本 %@", tag))',
                          'L("打开发布页")'], section)
        self.assertNoneIn(["上游", "升级到"], section)
        self.assertEqual(section.count("performUpdate"), 1)
        self.assertAllIn([
            "case .downloading(let progress):", 'Text(L("下载中 %@%%", Int(progress * 100)))',
            "case .installing:", 'Text(L("正在安装"))',
            "case .failed(let message):", 'title: L("重试")', "Text(message)",
        ], section)
        # 本地验证版也能手动检查：设置页不再拿「本地验证版」字样顶掉检查按钮
        self.assertFalse("if Updater.isLocalBuild {" in section)

        # 表头不放「检查更新」按钮（fork 决定）：要先同步适配再发布，不在 App 里一键升级
        head_at = panel.index("var settingsHeader: some View")
        header = panel[head_at:panel.index("func settingsSection<C: View>", head_at)]
        self.assertNotIn("headerUpdateControl", header)

        updater = app_text("Updater.swift")
        # 只查自己仓库的发布页，下载地址只认自己仓库发布页下面的安装包
        self.assertNoneIn(["tracksUpstream", "isLocalBuild", "JSONSerialization"], updater)
        self.assertAllIn([
            "Self.isTrustedDownload(url)",
            # 查到过新版本后还要继续检查，否则跳过之后发现不了更新的版本
            "case .idle, .upToDate, .failed, .available: return true",
            # 发布信息的判断交给更新安全模块（有 Swift 行为测试），App 里不再自己解析
            "UpdateSecurity.evaluate(latest:",
        ], updater)

        # 顶部箭头：点了直接升级；已跳过的版本不显示箭头和圆点
        self.assertAllIn(['.iconTip(L("升级 %@", tag))',
                          "case .available(let tag, _, _) where tag == updater.skippedTag:",
                          "badged: updater.pendingUpdateTag == nil"], panel)
        self.assertAllIn(["updater.skipUpdate()", "updater.restoreSkippedUpdate()"], section)

        delegate = app_text("AppDelegate.swift")
        self.assertGreaterEqual(delegate.count("Updater.shared.checkForUpdate()"), 2)
        self.assertNotIn("checkForUpdate(userInitiated: true)", delegate)
        # 自动检查仍按 automaticCheckInterval 排期（睡眠暂停后按上次检查时间补算剩余等待）
        self.assertAllIn(["interval: Updater.automaticCheckInterval",
                          "Updater.shared.checkForUpdate()\n            self.scheduleUpdateCheck()"], delegate)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
