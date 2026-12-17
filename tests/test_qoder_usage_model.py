from unittest import TestCase
from _swift_harness import ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift, sync_source_text
class QoderModelTests(TestCase):
    @skip_unless_macos_swift()
    def test_harness_models_decode_exact_usage_separately(self):
        result = run_swift_check(
            [
                SRC / "Model.swift",
                SRC / "L10n.swift",
                SWIFT_TESTS_DIR / "QoderUsageModelCheck.swift",
            ]
        )
        self.assertIn("qoder usage model checks passed", result.stdout)
    def test_qoderwork_decoding_never_borrows_the_qoder_key(self):
        model = (ROOT / "Tokei/Sources/Tokei/Model.swift").read_text(encoding="utf-8")
        begin = model.index("qoderwork =")
        decode = model[begin:model.index("qoder =", begin)]
        self.assertIn("forKey: .qoderwork", decode)
        self.assertNotIn("forKey: .qoder)", decode)
    def test_each_qoder_card_reads_only_its_own_selected_range(self):
        source = "\n".join(p.read_text(encoding="utf-8") for p in sorted((ROOT / "Tokei/Sources/Tokei").glob("PanelView*.swift")))
        cards_start = source.index("func toolCards(for u: Usage)")
        # toolCards 之后紧跟的是总览页（表盘 + 头卡 + 工具列表）的构建函数。
        cards_end = source.index("private func dialTools(for u: Usage", cards_start)
        cards = source[cards_start:cards_end]  # 工具卡片的构建函数
        self.assertIn("active: qoderR.calls > 0 || qoderR.in + qoderR.cached + qoderR.out > 0", cards)
        self.assertIn("active: qoderWorkR.calls > 0 || qoderWorkR.totalTokens > 0", cards)
        self.assertIn("active: qoderCliR.calls > 0 || qoderCliR.totalTokens > 0", cards)
        self.assertIn("active: qoderCnR.calls > 0 || qoderCnR.totalTokens > 0", cards)
        self.assertIn("u.qodercliCN, qoderCnR", cards, "国内版卡片只读自己的范围")
        work_at = source.index("func qoderworkBlock")
        cli_at = source.index("func qodercliBlock", work_at)
        blocks = {"work": source[work_at:cli_at], "cli": source[cli_at:source.index("// MARK:", cli_at + 20)]}
        for name in ("work", "cli"):
            self.assertIn("Fmt.human(r.totalTokens)", blocks[name])
        for label in ('"缓存读"', '"缓存写"', '"Credits"'):
            self.assertIn(label, blocks["cli"])
    def test_copied_summary_and_sync_merge_use_the_cli_exact_tokens(self):
        summary = (ROOT / "Tokei/Sources/Tokei/UsageSummaryBuilder.swift").read_text(encoding="utf-8")
        # 复制用量文字里 Qoder CLI / CN 各一行，按 CLI 给的精确 token（行为另见 tests/swift/UsageSummaryBuilderCheck.swift）。
        self.assertIn('qoderCliLine(id: "qodercli", name: "Qoder CLI", u.qodercli.ranges.get(k))', summary)
        self.assertIn('qoderCliLine(id: "qodercli_cn", name: "Qoder CN", u.qodercliCN.ranges.get(k))', summary)
        cli_start = summary.index("private static func qoderCliLine")
        cli_line = summary[cli_start:summary.index("\n    }\n", cli_start)]
        for field in ("tokens: r.totalTokens", "input: r.in", "cacheRead: r.cr", "cacheWrite: r.cw"):
            self.assertIn(field, cli_line)
        sync = sync_source_text()
        self.assertIn("add(\\.qodercli.ranges)", sync)
        self.assertIn("add(\\.qodercliCN.ranges)", sync)
        merge_start = sync.index("extension QoderRange: SyncAbsorbing")
        merge_end = sync.index("extension QoderIdeRange: SyncAbsorbing", merge_start)
        merge = sync[merge_start:merge_end]  # QoderRange 的同步合并实现
        for statement in ("cr += o.cr", "cw += o.cw", "credits += o.credits"):
            self.assertIn(statement, merge)
    def test_cli_exact_tokens_flow_into_the_dashboard_and_menu_bar(self):
        dashboard = (
            (ROOT / "Tokei/Sources/Tokei/DashboardView.swift").read_text()
            + "\n"
            + (ROOT / "Tokei/Sources/Tokei/DashboardRankings.swift").read_text()
            + "\n"
            + (ROOT / "Tokei/Sources/Tokei/DashboardAggregator.swift").read_text()
        )
        usage_metrics = (ROOT / "Tokei/Sources/Tokei/UsageMetrics.swift").read_text()
        registry = (ROOT / "Tokei/Sources/TokeiCore/ToolRegistry.swift").read_text()
        self.assertIn("UsageMetrics.totalTokens(in: usage, range: key)", dashboard)
        self.assertIn("usage.qodercli.ranges.get(range).totalTokens", usage_metrics)
        self.assertIn("usage.qodercliCN.ranges.get(range).totalTokens", usage_metrics)
        for entry in ('("qodercli", "Qoder CLI", usage.qodercli)', '("qodercli_cn", "Qoder CN", usage.qodercliCN)'):
            self.assertIn(entry, dashboard)
        self.assertIn("Theme.toolColor(for: model.tool, fallback: Theme.claude)", dashboard)
        self.assertIn('id: "qodercli_cn"', registry)
        main = (ROOT / "Tokei/Sources/Tokei/AppDelegate.swift").read_text()
        self.assertIn('showKey: "showQoderCli"', registry)
        self.assertIn("UsageMetrics.totalVisibleTodayTokens(in: u, defaults: ud)", main)
