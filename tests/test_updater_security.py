import subprocess
import sys
import unittest
from pathlib import Path

from _swift_harness import ROOT, SWIFT_TESTS_DIR, compile_swift, skip_unless_macos_swift


class UpdaterSecurityTests(unittest.TestCase):
    @skip_unless_macos_swift("Tokei updater is macOS-only")
    def test_swift_security_policy(self):
        # 整个更新安全模块（版本号、信任规则、换包脚本、shell 转义）一起编译。
        module = sorted((ROOT / "Tokei" / "Sources" / "TokeiUpdateSecurity").glob("*.swift"))
        harness = SWIFT_TESTS_DIR / "UpdaterSecurityCheck.swift"

        binary = compile_swift(
            [*module, harness],
            parse_as_library=False,
        )

        # 两次真实 DMG 创建、挂载、签名和安装在 CI 虚拟机上可能超过 30 秒。
        try:
            run_result = subprocess.run(
                [str(binary)],
                capture_output=True,
                text=True,
                timeout=120,
            )
        except subprocess.TimeoutExpired as error:
            output = error.stderr or b""
            if isinstance(output, bytes):
                output = output.decode("utf-8", errors="replace")
            self.fail("Updater DMG integration exceeded 120 seconds:\n" + output)
        sys.stderr.write(run_result.stderr)
        self.assertEqual(
            run_result.returncode,
            0,
            run_result.stdout + run_result.stderr,
        )
        self.assertIn("Updater security checks passed", run_result.stdout)

    def test_settings_page_exposes_explicit_update_actions_for_every_state(self):
        panel = "\n".join(
            p.read_text(encoding="utf-8")
            for p in sorted((Path(__file__).resolve().parents[1] / "Tokei" / "Sources" / "Tokei").glob("PanelView*.swift"))
        )

        self.assertIn("settingsUpdateSection", panel)
        start = panel.index("var settingsUpdateSection: some View")
        end = panel.index("var settingsSystemCard: some View", start)
        section = panel[start:end]

        # 版本与更新是设置目录底部「系统」卡的第一块（2026-11-26 起不再单独一个子页）。
        self.assertIn('settingsUpdateSection', panel[end:panel.index("settingsControlRow(L(\"退出 Tokei\"))", end)])
        self.assertIn('Text(L("当前版本 %@", Updater.currentVersion))', section)
        self.assertIn('case .idle, .available:', section)
        self.assertIn('title: L("重新检查")', section)
        self.assertIn('updater.checkForUpdate(userInitiated: true)', section)
        self.assertIn('case .checking:', section)
        self.assertIn('Text(L("正在检查"))', section)
        self.assertIn('case .upToDate:', section)
        self.assertIn('"已是最新版本"', section)
        # 查到新版本：提示 + 一键升级 + 打开发布页；不再有「上游有新版本」的只提示模式。
        self.assertIn('if let tag = updater.availableUpdateTag {', section)
        self.assertIn('Text(L("有新版本 %@", tag))', section)
        self.assertNotIn('上游', section)
        self.assertIn('L("打开发布页")', section)
        self.assertEqual(section.count('performUpdate'), 1)
        self.assertNotIn('升级到', section)
        self.assertIn('case .downloading(let progress):', section)
        self.assertIn('Text(L("下载中 %@%%", Int(progress * 100)))', section)
        self.assertIn('case .installing:', section)
        self.assertIn('Text(L("正在安装"))', section)
        self.assertIn('case .failed(let message):', section)
        self.assertIn('title: L("重试")', section)
        self.assertIn('Text(message)', section)

        # 本地验证版也能手动检查：设置页不再用「本地验证版」字样顶掉检查按钮。
        self.assertNotIn("if Updater.isLocalBuild {", section)

        # 表头不放「检查更新」按钮（fork 决定）：上游更新要先由用户叫我同步、适配后再发布，
        # 不在 App 里一键升级；有新版本时只出提示。
        header_start = panel.index("var settingsHeader: some View")
        header = panel[header_start:panel.index("func settingsSection<C: View>", header_start)]
        self.assertNotIn("headerUpdateControl", header)

        updater = (
            Path(__file__).resolve().parents[1]
            / "Tokei" / "Sources" / "Tokei" / "Updater.swift"
        ).read_text(encoding="utf-8")
        # 只查自己仓库的发布页，下载地址只认自己仓库发布页下面的安装包。
        self.assertNotIn("tracksUpstream", updater)
        self.assertNotIn("isLocalBuild", updater)
        self.assertIn("Self.isTrustedDownload(url)", updater)
        # 查到过新版本后还要继续检查，否则跳过之后发现不了更新的版本。
        self.assertIn("case .idle, .upToDate, .failed, .available: return true", updater)
        # 发布信息的判断交给更新安全模块（有 Swift 行为测试），App 里不再自己解析。
        self.assertIn("UpdateSecurity.evaluate(latest:", updater)
        self.assertNotIn("JSONSerialization", updater)

        # 顶部箭头：点了直接升级；已跳过的版本不显示箭头和圆点。
        self.assertIn('.iconTip(L("升级 %@", tag))', panel)
        self.assertIn("case .available(let tag, _, _) where tag == updater.skippedTag:", panel)
        self.assertIn("badged: updater.pendingUpdateTag == nil", panel)
        self.assertIn("updater.skipUpdate()", section)
        self.assertIn("updater.restoreSkippedUpdate()", section)

        main = (
            Path(__file__).resolve().parents[1]
            / "Tokei" / "Sources" / "Tokei" / "AppDelegate.swift"
        ).read_text(encoding="utf-8")
        self.assertGreaterEqual(main.count("Updater.shared.checkForUpdate()"), 2)
        self.assertNotIn("checkForUpdate(userInitiated: true)", main)
        # 自动检查仍按 automaticCheckInterval 的周期排期（睡眠暂停后按上次检查时间补算剩余等待）。
        self.assertIn("interval: Updater.automaticCheckInterval", main)
        self.assertIn("Updater.shared.checkForUpdate()\n            self.scheduleUpdateCheck()", main)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
