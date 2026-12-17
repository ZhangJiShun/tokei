"""去上游化的两道守门：

1. App、采集脚本、打包和安装脚本运行时不能再连上游作者的服务器或仓库
   （心跳、下载站、更新源、安装说明都已改到自己的 GitHub 仓库）。
2. 上游写的代码行只许减不许增（基线见 scripts/upstream_residue_baseline.json）。
   残留减少后运行 `python3 scripts/upstream_residue.py --write-baseline` 更新基线。
"""
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RUNTIME_PATHS = ["Tokei/Sources", "Tokei/package.sh", "collector", "install.sh",
                 "scripts", "skills", "doubaowork-quota.js"]
UPSTREAM_MARKERS = ["lanshuagent.com", "cclank/tokei"]
# 只在本机给 Jason 看上游动态的工具：只读上游、不进安装包，允许写上游地址。
DEV_ONLY_UPSTREAM_READERS = ["scripts/upstream_residue.py", "scripts/upstream_watch.py"]


class UpstreamIndependenceTests(unittest.TestCase):
    def test_runtime_code_never_contacts_upstream(self):
        hits = []
        for marker in UPSTREAM_MARKERS:
            out = subprocess.run(
                ["git", "-C", str(ROOT), "grep", "-n", "-I", "-F", marker, "--", *RUNTIME_PATHS,
                 *[f":!{p}" for p in DEV_ONLY_UPSTREAM_READERS]],
                capture_output=True, text=True)
            hits += [line for line in out.stdout.splitlines() if line]
        self.assertEqual(hits, [], "运行时代码里还有上游的地址，改成自己仓库的（见 Updater.updateRepo、"
                                   "SyncSetupService.publicRawBase）：\n" + "\n".join(hits))

    def test_upstream_residue_only_shrinks(self):
        out = subprocess.run([sys.executable, str(ROOT / "scripts" / "upstream_residue.py"), "--check"],
                             capture_output=True, text=True)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)

    def test_lines_without_content_are_not_counted_as_upstream(self):
        """空行、只有括号标点的行、单纯的 import、语言关键字独占一行：谁写都一样，不算作者的内容。"""
        sys.path.insert(0, str(ROOT / "scripts"))
        import upstream_residue
        for line in ("", "   ", "}", "  })", "];", "} else {", "import SwiftUI", "@testable import Tokei",
                     "import os.path", "from pathlib import Path", "from . import common",
                     "#!/usr/bin/env python3", "fi", "done", "esac", "    return", "pass", "else:", "default:",
                     "```", "```bash", "  ```sql", "---", "|---|---|", "| --- | :---: | ---: |",
                     '<p align="center">', "</p>", "<details>", "</details>", "<br>", "<br/>",
                     "var body: some View {", "@main", "static func main() throws {", "static func main() {",
                     "@ViewBuilder", "@MainActor", "@propertyWrapper", "var wrappedValue: Value {", "_modify {",
                     "///", "ZStack {", "Group {", "DispatchQueue.main.async {",
                     "let app = NSApplication.shared", "_ = NSApplication.shared",
                     "extension View {", "Spacer(minLength: 0)", "Spacer()"):
            with self.subTest(line=line):
                self.assertTrue(upstream_residue.is_trivial(line))
        for line in ("return total", "let x = 1", "import json, re  # 解析价格", "struct Card: View {",
                     "if a {", "} else if b {", "def scan(path):", "from x import (a, b,", "print('hi')",
                     "```bash run.sh", "| 工具 | 金额 |", "<summary>展开</summary>", "<p>说明</p>", "--- 注释",
                     "var header: some View {", "@State private var hover = false", "case .expired:",
                     "return total > 0", "VStack(alignment: .leading, spacing: 5) {", "/// 重置卡的时区说明",
                     "DispatchQueue.main.asyncAfter(deadline: .now() + 1) {", "Spacer(minLength: 4)",
                     "extension View { func tip() {} }", "case 2:", "return false",
                     "DispatchQueue.global(qos: .utility).async {", "func makeNSView(context: Context) -> NSView {"):
            with self.subTest(line=line):
                self.assertFalse(upstream_residue.is_trivial(line))

    def test_upstream_readers_never_ship_in_the_app(self):
        package = (ROOT / "Tokei" / "package.sh").read_text(encoding="utf-8")
        for path in DEV_ONLY_UPSTREAM_READERS:
            self.assertNotIn(Path(path).name, package, f"{path} 只在本机用，不能打进安装包")


if __name__ == "__main__":
    unittest.main()
