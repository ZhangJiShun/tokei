import subprocess
import tempfile
import unittest
from pathlib import Path

from _swift_harness import ROOT, SRC, compile_swift, skip_unless_macos_swift


class LocalLeanPackagingTests(unittest.TestCase):
    def setUp(self):
        self.package_sh = (ROOT / "Tokei" / "package.sh").read_text(encoding="utf-8")

    def test_package_sh_syntax_valid(self):
        proc = subprocess.run(
            ["bash", "-n", str(ROOT / "Tokei" / "package.sh")],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_local_build_strips_symbols_before_codesign(self):
        """仅本地开发装机在签名前对合并产物 strip -S -x，不在自定义目录写/删额外副本。"""
        merge_pos = self.package_sh.index('merge_arches TokeiGrokBotHelper "$APP/Contents/Helpers/TokeiGrokBotHelper"')
        local_start = self.package_sh.index('if [ "$LOCAL_BUILD" = true ]; then', merge_pos)
        codesign_pos = self.package_sh.index('codesign --force --deep --sign "$CODESIGN_IDENTITY" "$APP"')
        block = self.package_sh[local_start:codesign_pos]
        local_end = block.index("\nfi")
        local_block = block[:local_end]

        self.assertIn("strip -S -x", local_block)
        self.assertIn("Contents/MacOS/Tokei", local_block)
        self.assertIn("Contents/Helpers/TokeiGrokBotHelper", local_block)
        self.assertNotIn("dsymutil", local_block)
        self.assertNotIn("rm -rf", local_block)
        self.assertNotIn("cp -f", local_block)
        self.assertNotIn(".dSYM", local_block)
        self.assertNotIn(".unstripped", local_block)
        self.assertNotIn("$APP_DIR", local_block)

    def test_release_script_still_uses_non_local_build(self):
        release_sh = (ROOT / "release.sh").read_text(encoding="utf-8")
        self.assertIn("TOKEI_LOCAL_BUILD=0", release_sh)

    @skip_unless_macos_swift()
    def test_strip_keeps_source_copy_untouched_and_signs_and_runs(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            src = tmp_path / "LeanCheck.swift"
            src.write_text(
                'import Foundation\n'
                '@main enum LeanCheck {\n'
                '    static func main() { print("lean-ok") }\n'
                '}\n',
                encoding="utf-8",
            )
            compiled = compile_swift([src], extra_flags=["-g"], module_name="LeanCheck")
            release_dir = tmp_path / "release"
            release_dir.mkdir()
            source_bin = release_dir / "LeanCheck"
            source_bin.write_bytes(compiled.read_bytes())
            source_bin.chmod(0o755)
            source_bytes = source_bin.read_bytes()
            source_stat = source_bin.stat()

            app_dir = tmp_path / "out"
            app_macos = app_dir / "Tokei.app" / "Contents" / "MacOS"
            app_macos.mkdir(parents=True)
            app_bin = app_macos / "LeanCheck"
            app_bin.write_bytes(source_bytes)
            app_bin.chmod(0o755)

            subprocess.run(["strip", "-S", "-x", str(app_bin)], check=True, capture_output=True)
            self.assertEqual(source_bin.read_bytes(), source_bytes)
            self.assertEqual(source_bin.stat().st_size, len(source_bytes))
            self.assertEqual(source_bin.stat().st_mtime_ns, source_stat.st_mtime_ns)
            self.assertEqual([p.name for p in app_dir.iterdir()], ["Tokei.app"])
            self.assertLess(app_bin.stat().st_size, len(source_bytes))

            subprocess.run(["codesign", "--force", "--sign", "-", str(app_bin)], check=True, capture_output=True)
            subprocess.run(["codesign", "--verify", "--strict", str(app_bin)], check=True, capture_output=True)
            run = subprocess.run([str(app_bin)], check=True, capture_output=True, text=True)
            self.assertEqual(run.stdout.strip(), "lean-ok")


class DeadCodeRemovalTests(unittest.TestCase):
    def test_unused_symbols_are_removed_and_active_ones_kept(self):
        design = (SRC / "Design.swift").read_text(encoding="utf-8")
        self.assertNotIn("struct ChoiceMenu", design)

        image_export = (SRC / "ImageExport.swift").read_text(encoding="utf-8")
        self.assertNotIn("func fullPixelImage", image_export)
        self.assertNotIn("func writeToPasteboard(", image_export)
        self.assertIn("func writeToPasteboardAsync(", image_export)
        self.assertIn("func writePNG(", image_export)
        self.assertIn("func pngData(", image_export)

        aggregator = (SRC / "DashboardAggregator.swift").read_text(encoding="utf-8")
        self.assertNotIn("func tokenUsageTotal(", aggregator)
        self.assertNotIn("func hermesTotal(", aggregator)
        self.assertNotIn("func openClawTotal(", aggregator)
        self.assertIn("func usageTotalTokens(", aggregator)
        self.assertIn("func usageTotalCost(", aggregator)
        self.assertIn("func tokenModelTotal(", aggregator)

        reset_display = (SRC / "ResetDisplay.swift").read_text(encoding="utf-8")
        self.assertNotIn("func dayTime(", reset_display)
        self.assertNotIn("func activeTitle(", reset_display)

        data_loader = (SRC / "DataLoader.swift").read_text(encoding="utf-8")
        self.assertNotIn("func writeSyncSnapshot(", data_loader)
        self.assertNotIn("claudeExhaustedQuotaStaleTTL", data_loader)
        self.assertIn("func loadSync(", data_loader)
        self.assertIn("func syncSnapshotCommand(", data_loader)


if __name__ == "__main__":
    unittest.main()
