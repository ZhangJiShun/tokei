import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ReviewOffscreenSafetyTests(unittest.TestCase):
    def test_fixture_guard_precedes_every_raw_collector_side_effect(self):
        source = (ROOT / "Tokei/Sources/Tokei/DataLoader.swift").read_text()
        block = source[source.index("static func runScriptRaw("):]
        guard = block.index('if RenderMode.offscreen && CommandLine.arguments.contains("--usage")')
        for call in ("prepareDeepSeekHarnessSessions()", "Process()", "nativeClaudeQuotaJSON()",
                     "ProviderCredentialStore.environmentOverrides()", "proc.run()"):
            self.assertLess(guard, block.index(call))
        self.assertIn('exitCode: -1, elapsed: 0, timedOut: false)', block[:block.index("let deepSeekSessions")])
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))
        settings = panel[panel.index(".onAppear {\n            guard !RenderMode.offscreen") :]
        for call in ("loginItem.refresh()", "loadProviderSettings()", "SyncManager.loadConfig()",
                     "store.startAutoSync(minutes: syncInterval)", "Self.gitRemoteUrl(syncDir)"):
            self.assertLess(settings.index("guard !RenderMode.offscreen else { return }"), settings.index(call))
        block = panel[panel.index("func loadProviderSettings() {"):]
        self.assertLess(block.index("guard !RenderMode.offscreen else { return }"), block.index("ProviderCredentialStore.token("))

    def test_fixture_guard_runs_without_reaching_collector_body(self):
        # Execute the production entry prefix with a sentinel standing in for
        # the heavyweight body. No App, Keychain, config or collector is used.
        source = (ROOT / "Tokei/Sources/Tokei/DataLoader.swift").read_text()
        prefix = source[source.index("static func runScriptRaw("):]
        prefix = prefix[:prefix.index("let deepSeekSessions")]
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))
        settings_prefix = panel[panel.index(".onAppear {\n            guard !RenderMode.offscreen"):]
        settings_prefix = settings_prefix[len(".onAppear {"):settings_prefix.index("loginItem.refresh()")]
        swift = '''import Foundation
enum RenderMode { static var offscreen = true }
struct Entry {
struct ScriptResult { var stdout: String; var stderr: String; var exitCode: Int32; var elapsed: TimeInterval; var timedOut: Bool }
static let collectorQueueLock = NSLock()
''' + prefix + '''fatalError("collector body reached")
}
static func settingsAppear() {''' + settings_prefix + '''fatalError("settings body reached") }
}
@main struct Check { static func main() {
let result = Entry.runScriptRaw()
precondition(result.exitCode == -1 && result.elapsed == 0 && !result.timedOut)
Entry.settingsAppear()
print("fixture side effects blocked")
} }
'''
        with tempfile.TemporaryDirectory() as tmp:
            path, binary = Path(tmp, "check.swift"), Path(tmp, "check")
            path.write_text(swift)
            subprocess.run(["swiftc", "-parse-as-library", str(path), "-o", str(binary)],
                           check=True, capture_output=True, text=True, timeout=60)
            result = subprocess.run([str(binary), "--usage", "synthetic.json"], check=True,
                                    capture_output=True, text=True, timeout=10)
            self.assertIn("fixture side effects blocked", result.stdout)
