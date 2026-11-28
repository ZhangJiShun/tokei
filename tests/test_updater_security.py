import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


class UpdaterSecurityTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin", "Tokei updater is macOS-only")
    def test_swift_security_policy(self):
        swiftc = shutil.which("swiftc")
        self.assertIsNotNone(swiftc, "swiftc is required")

        root = Path(__file__).resolve().parents[1]
        policy = root / "Tokei" / "Sources" / "TokeiUpdateSecurity" / "UpdateSecurity.swift"
        harness = root / "tests" / "swift" / "UpdaterSecurityCheck.swift"

        with tempfile.TemporaryDirectory(prefix="tokei-updater-test-") as temp_dir:
            binary = Path(temp_dir) / "updater-security-check"
            compile_result = subprocess.run(
                [swiftc, str(policy), str(harness), "-o", str(binary)],
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertEqual(
                compile_result.returncode,
                0,
                compile_result.stdout + compile_result.stderr,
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

    @unittest.skipUnless(sys.platform == "darwin", "DMG release tooling requires macOS")
    def test_release_metadata_includes_dmg_sha256(self):
        root = Path(__file__).resolve().parents[1]
        generator = root / "Tokei" / "generate_update_metadata.sh"

        with tempfile.TemporaryDirectory(prefix="tokei-metadata-test-") as temp_dir:
            dmg = Path(temp_dir) / "Tokei.dmg"
            output = Path(temp_dir) / "latest.json"
            dmg.write_bytes(b"test-dmg")

            result = subprocess.run(
                ["/bin/bash", str(generator), "v1.0.14", str(dmg), str(output)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

            metadata = json.loads(output.read_text())
            self.assertEqual(metadata["tag_name"], "v1.0.14")
            self.assertEqual(
                metadata["download_url"],
                "https://dl.lanshuagent.com/tokei/Tokei-v1.0.14.dmg",
            )
            self.assertEqual(metadata["sha256"], hashlib.sha256(b"test-dmg").hexdigest())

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
        # 查到上游新版只出提示，不给安装按钮：直接安装会覆盖本地玻璃界面。
        self.assertIn('if let tag = updater.upstreamUpdateTag {', section)
        # 查上游时写「上游有新版本」，查这个 fork 自己的发布页时写「有新版本」，并多一个打开发布页的按钮。
        self.assertIn('Updater.tracksUpstream ? L("上游有新版本 %@", tag) : L("有新版本 %@", tag)', section)
        self.assertIn('L("打开发布页")', section)
        # 只有「查这个 fork 自己的发布页」的包才在 App 里一键安装；查上游的本地版不能装官方包（会盖掉本地界面）。
        self.assertIn('if Updater.installsInApp {', section)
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
        # 本地验证版也检查：查上游时只出提示、不在 App 里安装（官方安装包会覆盖本地界面）；
        # 查这个 fork 自己的发布页时才可以一键安装，且下载地址只认自己仓库的发布页。
        self.assertNotIn("guard userInitiated || !Self.isLocalBuild", updater)
        self.assertIn("guard Self.installsInApp else { return }", updater)
        self.assertIn("static var installsInApp: Bool { !isLocalBuild || !tracksUpstream }", updater)
        self.assertIn("Self.tracksUpstream || Self.isTrustedForkDownload(url)", updater)
        # 查到过新版本后还要继续检查，否则跳过之后发现不了更新的版本。
        self.assertIn("alreadyAvailable || state == .idle", updater)

        # 顶部箭头：能在 App 里安装的包直接升级，查上游的本地版跳到设置页；已跳过的版本不显示箭头和圆点。
        self.assertIn("if Updater.installsInApp { updater.performUpdate() } else { openUpdateSection() }", panel)
        self.assertIn("case .available(let tag, _, _) where tag == updater.skippedTag:", panel)
        self.assertIn("badged: updater.pendingUpdateTag == nil", panel)
        self.assertIn("updater.skipUpstreamUpdate()", section)
        self.assertIn("updater.restoreSkippedUpdate()", section)

        main = (
            Path(__file__).resolve().parents[1]
            / "Tokei" / "Sources" / "Tokei" / "main.swift"
        ).read_text(encoding="utf-8")
        self.assertGreaterEqual(main.count("Updater.shared.checkForUpdate()"), 2)
        self.assertNotIn("checkForUpdate(userInitiated: true)", main)
        self.assertIn(
            "Timer.scheduledTimer(withTimeInterval: Updater.automaticCheckInterval",
            main,
        )


if __name__ == "__main__":
    unittest.main()
