"""用量卡片的排序：按所选时间范围的 token 数排，同一份数据在 macOS 原生端和 Windows 前端必须排出同样的顺序。"""
import copy, json, pathlib, shutil, subprocess, tempfile, unittest
from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift
FIXTURE = ROOT / "tests" / "fixtures" / "usage_card_sorting.json"
PERIODS = ("today", "yesterday", "week", "last_week", "month", "year")
PROVIDERS_ALWAYS_PRESENT = ("claude", "codex", "gemini", "grok", "hermes", "openclaw", "opencode")
BLANK_PERIOD = {"hit": 0, "tokens": 0, "in": 0, "out": 0, "cr": 0, "cw": 0, "cached": 0, "reason": 0,
                "thoughts": 0, "cost": 0, "credits": 0, "requests": 0, "sessions": 0, "tasks": 0,
                "completed": 0, "failed": 0, "models": []}
def fill_periods(stat):
    """给一个工具的 ranges / reserve_ranges 补齐每个时间范围的空白统计，并递归处理嵌套的 usage / quota。"""
    for group in ("ranges", "reserve_ranges"):
        if group in stat:
            for period in PERIODS:
                stat[group][period] = {**copy.deepcopy(BLANK_PERIOD), **stat[group].get(period, {})}
    for nested in ("usage", "quota"):
        if nested in stat:
            fill_periods(stat[nested])
def load_normalized_fixture():
    data = json.loads(FIXTURE.read_text(encoding="utf-8"))
    by_tool = data["usage"]
    for name in PROVIDERS_ALWAYS_PRESENT:
        by_tool.setdefault(name, {"ranges": {}})
    by_tool["claude"].update(session_name="", session_total=0)
    for stat in by_tool.values():
        fill_periods(stat)
    return data
NODE_CHECK = r"""
const { strict: assert } = require('node:assert');
const { readFileSync } = require('node:fs');
const { cardTokens, sortedUsageCards } = require(process.argv[1]);
const data = JSON.parse(readFileSync(process.argv[2], 'utf8'));
data.cases.forEach(({ id, range, tokens }) => {
  assert.equal(cardTokens(id, data.usage, range), tokens, `${id}/${range}`);
});
data.orders.forEach(({ ids, range, expected }) => {
  const cards = Object.freeze(ids.map((id) => Object.freeze({ id })));
  assert.deepEqual(sortedUsageCards(cards, data.usage, range).map((card) => card.id), expected);
});
assert.strictEqual(cardTokens('cursor', {}, 'today'), 0);
console.log('usage card ordering checks passed');  // 前面的断言都通过才会走到这里
"""

class CardOrderingTests(unittest.TestCase):
    @skip_unless_macos_swift("Swift app is macOS-only")
    def test_swift_ordering_follows_the_shared_fixture(self):
        sources = [SRC / "Model.swift", SRC / "L10n.swift", SRC / "UsageCardOrdering.swift",
                   SWIFT_TESTS_DIR / "UsageCardOrderingCheck.swift"]
        with tempfile.TemporaryDirectory() as folder:
            fixture_path = pathlib.Path(folder, "fixture.json")
            fixture_path.write_text(json.dumps(load_normalized_fixture()), encoding="utf-8")
            output = run_swift_check(sources, args=(str(fixture_path),)).stdout
        self.assertIn("usage card ordering checks passed", output)
    def test_windows_frontend_ordering_follows_the_shared_fixture(self):
        node, tsc = shutil.which("node"), ROOT / "windows" / "node_modules" / "typescript" / "bin" / "tsc"
        if not node or not tsc.is_file():
            self.skipTest("windows/node_modules 里没有 TypeScript，跳过 Windows 前端排序检查")
        with tempfile.TemporaryDirectory() as out_dir:
            build = subprocess.run([node, str(tsc), "--ignoreConfig", "--module", "commonjs", "--target", "ES2020",
                                    "--skipLibCheck", "--outDir", out_dir, "src/lib/cardOrder.ts"],
                                   cwd=ROOT / "windows", capture_output=True, text=True)
            self.assertEqual(0, build.returncode, build.stderr + build.stdout)
            compiled = str(pathlib.Path(out_dir) / "cardOrder.js")
            run = subprocess.run([node, "-e", NODE_CHECK, compiled, str(FIXTURE)], capture_output=True, text=True)
            self.assertEqual(0, run.returncode, run.stderr)
            self.assertIn("usage card ordering checks passed", run.stdout)
