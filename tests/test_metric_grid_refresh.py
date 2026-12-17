"""A refreshed native metric grid must match a fresh render of the same data."""
from pathlib import Path
import tempfile
import unittest

from _swift_harness import ROOT, SRC, run_swift_check, skip_unless_macos_swift


def source_block(source, marker):
    """Compile the production renderer directly; do not maintain a test copy."""
    start = source.index(marker)
    opening = source.index("{", start)
    depth, end = 1, opening + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]


@skip_unless_macos_swift("Native SwiftUI grid is macOS-only")
class MetricGridRefreshTests(unittest.TestCase):
    def test_updates_do_not_keep_old_metric_cells(self):
        panel = "\n".join(p.read_text(encoding="utf-8") for p in sorted((SRC).glob("PanelView*.swift")))
        design = (SRC / "Design.swift").read_text(encoding="utf-8")
        source = (ROOT / "tests/swift/MetricGridRefreshCheck.swift.in").read_text(encoding="utf-8")
        cells = source_block(design, "struct MetricCell: View")
        cells += "\n" + source_block(design, "struct RingMetricCell: View")
        reveal = source_block(design, "struct RevealGrow: Equatable")
        reveal += "\n" + source_block(design, "private struct RevealGrowKey: EnvironmentKey")
        reveal += "\n" + source_block(design, "extension EnvironmentValues {\n    var revealGrow")
        theme = (SRC / "Theme.swift").read_text(encoding="utf-8")
        source = source.replace("/* PRODUCTION_INK */", source_block(theme, "extension View {\n    /// 一句话定字号"))
        source = source.replace("/* PRODUCTION_REVEAL */", reveal)
        identity_marker = "private enum MetricGridCell: Identifiable"
        identity = source_block(panel, identity_marker) if identity_marker in panel else ""
        source = source.replace("/* PRODUCTION_CELLS */", cells)
        source = source.replace("/* PRODUCTION_METRIC */", source_block(panel, "struct Metric {"))
        source = source.replace("/* PRODUCTION_IDENTITY */", identity)
        source = source.replace("/* PRODUCTION_GRID */", "@ViewBuilder\n" + source_block(panel, "func metricGrid("))
        with tempfile.TemporaryDirectory(prefix="tokei-grid-regression-") as tmp:
            directory = Path(tmp)
            swift = directory / "check.swift"
            swift.write_text(source, encoding="utf-8")
            result = run_swift_check(
                [swift],
                args=(str(directory / "renders"),),
                parse_as_library=False,
                module_name="MetricGridRefreshCheck",
                run_timeout=60,
            )
            self.assertIn("native rendered updates: 40, failures: 0", result.stdout)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
