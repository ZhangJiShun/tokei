"""刷新后的原生指标网格，必须和同一份数据直接渲染出来的一模一样。"""
import tempfile
import unittest
from pathlib import Path

from _swift_harness import ROOT, SRC, run_swift_check, skip_unless_macos_swift


def block_from(text, marker):
    """按花括号配平，把生产代码里的一整块原样截出来，测试里不留第二份拷贝。"""
    first = text.index(marker)
    level, cursor = 0, text.index("{", first)
    while True:
        char = text[cursor]
        level += char == "{"
        level -= char == "}"
        cursor += 1
        if level == 0:
            return text[first:cursor]


def read(path):
    return path.read_text(encoding="utf-8")


def assemble_harness():
    panel = "\n".join(read(part) for part in sorted(SRC.glob("PanelView*.swift")))
    design, theme = read(SRC / "Design.swift"), read(SRC / "Theme.swift")
    identity_marker = "private enum MetricGridCell: Identifiable"
    pieces = {
        "PRODUCTION_INK": block_from(theme, "extension View {\n    /// 一句话定字号") + "\n"
                          + block_from(design, "extension View {\n    /// 单行显示"),
        "PRODUCTION_REVEAL": "\n".join([
            block_from(design, "struct RevealGrow: Equatable"),
            block_from(design, "private struct RevealGrowKey: EnvironmentKey"),
            block_from(design, "extension EnvironmentValues {\n    var revealGrow")]),
        "PRODUCTION_CELLS": block_from(design, "struct MetricCell: View") + "\n"
                            + block_from(design, "struct RingMetricCell: View"),
        "PRODUCTION_METRIC": block_from(panel, "struct Metric {"),
        "PRODUCTION_IDENTITY": block_from(panel, identity_marker) if identity_marker in panel else "",
        "PRODUCTION_GRID": "@ViewBuilder\n" + block_from(panel, "func metricGrid("),
    }
    template = read(ROOT / "tests/swift/MetricGridRefreshCheck.swift.in")
    for key, code in pieces.items():
        template = template.replace(f"// inject:{key}", code)
    return template


@skip_unless_macos_swift("Native SwiftUI grid is macOS-only")
class MetricGridUpdateTests(unittest.TestCase):
    def test_refresh_leaves_no_stale_metric_cells(self):
        program = assemble_harness()
        with tempfile.TemporaryDirectory(prefix="tokei-grid-regression-") as scratch:
            work = Path(scratch)
            (work / "check.swift").write_text(program, encoding="utf-8")
            outcome = run_swift_check([work / "check.swift"], args=(str(work / "renders"),),
                                      parse_as_library=False, module_name="MetricGridRefreshCheck",
                                      run_timeout=60)
        self.assertIn("native rendered updates: 40, failures: 0", outcome.stdout)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
