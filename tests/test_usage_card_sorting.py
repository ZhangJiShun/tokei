"""Cross-platform checks for time-range sorting and token accounting pitfalls."""
import copy
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift

FIXTURE = ROOT / "tests/fixtures/usage_card_sorting.json"


def normalized_fixture():
    fixture = json.loads(FIXTURE.read_text(encoding="utf-8"))
    usage = fixture["usage"]
    empty = dict(hit=0, tokens=0, **{"in": 0}, out=0, cr=0, cw=0, cached=0,
                 reason=0, thoughts=0, cost=0, credits=0, requests=0,
                 sessions=0, tasks=0, completed=0, failed=0, models=[])
    keys = ("today", "yesterday", "week", "last_week", "month", "year")

    def fill(stat):
        for name in ("ranges", "reserve_ranges"):
            if name in stat:
                ranges = stat[name]
                for key in keys:
                    ranges[key] = {**copy.deepcopy(empty), **ranges.get(key, {})}
        for name in ("usage", "quota"):
            if name in stat:
                fill(stat[name])

    for provider in ("claude", "codex", "gemini", "grok", "hermes", "openclaw", "opencode"):
        usage.setdefault(provider, {"ranges": {}})
    usage["claude"].update(session_name="", session_total=0)
    for stat in usage.values():
        fill(stat)
    return fixture


class UsageCardSortingTests(unittest.TestCase):
    @skip_unless_macos_swift("Swift app is macOS-only")
    def test_native_card_ordering(self):
        with tempfile.TemporaryDirectory() as tmp:
            fixture = Path(tmp) / "fixture.json"
            fixture.write_text(json.dumps(normalized_fixture()), encoding="utf-8")
            result = run_swift_check(
                [
                    SRC / "Model.swift",
                    SRC / "L10n.swift",
                    SRC / "UsageCardOrdering.swift",
                    SWIFT_TESTS_DIR / "UsageCardOrderingCheck.swift",
                ],
                args=(str(fixture),),
            )
            self.assertIn("usage card ordering checks passed", result.stdout)

    def test_windows_card_ordering(self):
        node = shutil.which("node")
        compiler = ROOT / "windows/node_modules/typescript/bin/tsc"
        if not node or not compiler.is_file():
            self.skipTest("Windows frontend dependencies are not installed")
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run([
                node, str(compiler), "--ignoreConfig", "--module", "commonjs",
                "--target", "ES2020", "--skipLibCheck", "--outDir", tmp,
                "src/lib/cardOrder.ts",
            ], cwd=ROOT / "windows", capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
            script = r"""
const assert = require('node:assert/strict');
const fs = require('node:fs');
const {cardTokens, sortedUsageCards} = require(process.argv[1]);
const fixture = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
for (const test of fixture.cases) {
  assert.equal(cardTokens(test.id, fixture.usage, test.range), test.tokens, `${test.id}/${test.range}`);
}
for (const test of fixture.orders) {
  const cards = Object.freeze(test.ids.map(id => Object.freeze({id})));
  assert.deepEqual(sortedUsageCards(cards, fixture.usage, test.range).map(card => card.id), test.expected);
}
assert.equal(cardTokens('cursor', {}, 'today'), 0);
console.log('usage card ordering checks passed');
"""
            result = subprocess.run([
                node, "-e", script, str(Path(tmp) / "cardOrder.js"), str(FIXTURE),
            ], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("usage card ordering checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
