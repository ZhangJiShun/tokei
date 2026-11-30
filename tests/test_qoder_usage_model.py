import unittest

from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class QoderUsageModelTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_qoder_harness_models_keep_exact_usage_separate(self):
        result = run_swift_check(
            [
                SRC / "Model.swift",
                SRC / "L10n.swift",
                SWIFT_TESTS_DIR / "QoderUsageModelCheck.swift",
            ]
        )
        self.assertIn("qoder usage model checks passed", result.stdout)

    def test_usage_decoder_does_not_fallback_qoderwork_to_qoder(self):
        source = (ROOT / "Tokei/Sources/Tokei/Model.swift").read_text()
        start = source.index("qoderwork =")
        end = source.index("qoder =", start)
        qoderwork_decode = source[start:end]

        self.assertIn("forKey: .qoderwork", qoderwork_decode)
        self.assertNotIn("forKey: .qoder)", qoderwork_decode)

    def test_qoder_cards_use_only_their_selected_ranges(self):
        source = "\n".join(p.read_text(encoding="utf-8") for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))
        cards_start = source.index("func toolCards(for u: Usage)")
        # toolCards 之后紧跟的是总览页（表盘 + 头卡 + 工具列表）的构建函数。
        cards_end = source.index("private func dialTools(for u: Usage", cards_start)
        cards = source[cards_start:cards_end]

        self.assertIn("active: qr.calls > 0 || qr.in + qr.cached + qr.out > 0", cards)
        self.assertIn("active: qwr.calls > 0 || qwr.totalTokens > 0", cards)
        self.assertIn("active: qclir.calls > 0 || qclir.totalTokens > 0", cards)
        self.assertIn("active: qclicnr.calls > 0 || qclicnr.totalTokens > 0", cards)
        self.assertIn("u.qodercliCN, qclicnr", cards, "国内版卡片只读自己的范围")

        work_start = source.index("func qoderworkBlock")
        cli_start = source.index("func qodercliBlock", work_start)
        work_block = source[work_start:cli_start]
        cli_end = source.index("// MARK:", cli_start + 20)
        cli_block = source[cli_start:cli_end]

        self.assertIn("Fmt.human(r.totalTokens)", work_block)
        self.assertIn("Fmt.human(r.totalTokens)", cli_block)
        self.assertIn('"缓存读"', cli_block)
        self.assertIn('"缓存写"', cli_block)
        self.assertIn('"Credits"', cli_block)

    def test_qoder_cli_summary_and_sync_use_cli_exact_tokens(self):
        summary = (ROOT / "Tokei/Sources/Tokei/UsageSummaryBuilder.swift").read_text()
        self.assertIn('appendQoderCli(&lines, id: "qodercli", name: "Qoder CLI",\n'
                      '                           range: usage.qodercli.ranges.get(range))', summary)
        self.assertIn('appendQoderCli(&lines, id: "qodercli_cn", name: "Qoder CN",\n'
                      '                           range: usage.qodercliCN.ranges.get(range))', summary)
        cli_start = summary.index("private static func appendQoderCli")
        cli_end = summary.index("if !line.isEmpty", cli_start)
        cli_line = summary[cli_start:cli_end]
        self.assertIn("tokens: r.totalTokens", cli_line)
        self.assertIn("input: r.in", cli_line)
        self.assertIn("cacheRead: r.cr", cli_line)
        self.assertIn("cacheWrite: r.cw", cli_line)

        sync = (ROOT / "Tokei/Sources/Tokei/SyncManager.swift").read_text()
        self.assertIn(
            "mergeRanges(&u.qodercli.ranges, peer.usage.qodercli.ranges, pairs)",
            sync,
        )
        self.assertIn(
            "mergeRanges(&u.qodercliCN.ranges, peer.usage.qodercliCN.ranges, pairs)",
            sync,
        )
        merge_start = sync.index("private static func mergeRanges(_ dst: inout QoderRanges")
        merge_end = sync.index("private static func mergeRanges(_ dst: inout QoderIdeRanges", merge_start)
        merge = sync[merge_start:merge_end]
        self.assertIn("d.cr += s.cr", merge)
        self.assertIn("d.cw += s.cw", merge)
        self.assertIn("d.credits += s.credits", merge)

    def test_qoder_cli_exact_tokens_reach_dashboard_and_menu_bar(self):
        dashboard = (
            (ROOT / "Tokei/Sources/Tokei/DashboardView.swift").read_text()
            + "\n"
            + (ROOT / "Tokei/Sources/Tokei/DashboardAggregator.swift").read_text()
        )
        usage_metrics = (ROOT / "Tokei/Sources/Tokei/UsageMetrics.swift").read_text()
        registry = (ROOT / "Tokei/Sources/TokeiCore/ToolRegistry.swift").read_text()
        self.assertIn("UsageMetrics.totalTokens(in: usage, range: key)", dashboard)
        self.assertIn("usage.qodercli.ranges.get(range).totalTokens", usage_metrics)
        self.assertIn("usage.qodercliCN.ranges.get(range).totalTokens", usage_metrics)
        self.assertIn('("qodercli", "Qoder CLI", usage.qodercli)', dashboard)
        self.assertIn('("qodercli_cn", "Qoder CN", usage.qodercliCN)', dashboard)
        self.assertIn("Theme.toolColor(for: tool, fallback: Theme.claude)", dashboard)
        self.assertIn('id: "qodercli_cn"', registry)

        main = (ROOT / "Tokei/Sources/Tokei/AppDelegate.swift").read_text()
        self.assertIn('showKey: "showQoderCli"', registry)
        self.assertIn("UsageMetrics.totalVisibleTodayTokens(in: u, defaults: ud)", main)


if __name__ == "__main__":
    unittest.main()
