import Foundation

private enum TestFailure: Error {
    case assertion(String)
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure.assertion(message) }
}

@main
struct MiniPanelCheck {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func window(_ id: String, remaining: Double, resetInMinutes: Double? = nil, total: Double? = nil,
                       stale: Bool = false) -> MiniPanelBuilder.Window {
        .init(id: id, title: id, remaining: remaining,
              reset: resetInMinutes.map { Int(now.timeIntervalSince1970 + $0 * 60) },
              windowMinutes: total, stale: stale)
    }

    static func main() throws {
        Lingo.forcedLanguage = .zh

        // 窗口已重置：不写旧百分比，也不画配速线
        let reset = MiniPanelBuilder.row(window("5h", remaining: 40, resetInMinutes: -5, total: 300), shown: true, now: now)
        try expect(reset.state == .reset && reset.remaining == nil && reset.pace == nil, "重置的窗口应写 —")

        // 过期读数：保留数字，不画配速线，不告急
        let stale = MiniPanelBuilder.row(window("5h", remaining: 10, resetInMinutes: 60, total: 300, stale: true),
                                         shown: false, now: now)
        try expect(stale.state == .stale && stale.remaining == 10 && stale.pace == nil && stale.tone == .ok,
                   "过期读数应淡化、不告急")

        // 新鲜读数：有配速线、告急分级
        let fresh = MiniPanelBuilder.row(window("5h", remaining: 12, resetInMinutes: 150, total: 300), shown: true, now: now)
        try expect(fresh.pace != nil && fresh.tone == .crit && fresh.resetIn != nil, "新鲜读数应有配速线并告急")

        // 窗口刚开始计时：配速刻度会压在条尾，不画
        let justStarted = MiniPanelBuilder.row(window("5h", remaining: 100, resetInMinutes: 298, total: 300), shown: true, now: now)
        try expect(justStarted.pace == nil, "刚开始计时的窗口不画配速刻度")

        // 结论：用尽 > 会用完 > 剩余最少
        let exhausted = MiniPanelBuilder.verdict([
            ("5 小时", window("5h", remaining: 50, resetInMinutes: 60, total: 300)),
            ("本周", window("week", remaining: 0, resetInMinutes: 600, total: 10080)),
        ], now: now)
        try expect(exhausted?.tone == .crit && exhausted?.text.contains("本周额度已用尽") == true,
                   "用尽的窗口优先: \(String(describing: exhausted))")

        let plenty = MiniPanelBuilder.verdict([
            ("5 小时", window("5h", remaining: 90, resetInMinutes: 60, total: 300)),
        ], now: now)
        try expect(plenty?.tone == .ok && plenty?.text.contains("额度充足") == true, "充足: \(String(describing: plenty))")

        // 全是过期读数：不下结论
        let none = MiniPanelBuilder.verdict([
            ("5 小时", window("5h", remaining: 50, resetInMinutes: 60, total: 300, stale: true)),
        ], now: now)
        try expect(none == nil, "过期读数不下结论")

        // 标题行：读数都过期才写「N 分钟前」
        let staleRow = MiniPanelBuilder.row(window("5h", remaining: 50, resetInMinutes: 60, total: 300, stale: true),
                                            shown: true, now: now)
        let updated = Int(now.timeIntervalSince1970) - 12 * 60
        try expect(MiniPanelBuilder.staleStatus(updated: updated, rows: [staleRow], now: now) == .staleReading(minutes: 12),
                   "应写 12 分钟前")
        try expect(MiniPanelBuilder.staleStatus(updated: updated, rows: [fresh], now: now) == nil, "新鲜读数不写旧读数")

        // identity：数字变了不算换了一块，工具或行数变了才算
        let a = MiniPanelContent(groups: [.init(toolID: "codex", name: "Codex", status: .inUse, rows: [fresh])])
        var changed = fresh
        changed.remaining = 5
        let b = MiniPanelContent(groups: [.init(toolID: "codex", name: "Codex", status: .idle, rows: [changed])])
        try expect(a.identity == b.identity, "数字和状态变化不应换块")
        let c = MiniPanelContent(groups: [.init(toolID: "claude", name: "Claude", status: .inUse, rows: [fresh])])
        try expect(a.identity != c.identity, "换工具应换块")

        // 同时在用的工具变了，也算换了一块（面板高度会变）
        var withAlso = a
        withAlso.also = [.init(toolID: "grok", name: "Grok", remaining: 86)]
        try expect(a.identity != withAlso.identity, "同时在用的工具变了应换块")

        // Antigravity：两组模型各 5 小时 + 周，分小组、组内 5 小时在前，Argon 排最后；判断结论带小组名
        let agy = MiniPanelBuilder.orderedForDisplay([
            window("antigravity-gemini-argon-weekly", remaining: 50),
            window("antigravity-gemini-weekly", remaining: 60), window("antigravity-gemini-5h", remaining: 70),
            window("antigravity-3p-weekly", remaining: 90), window("antigravity-3p-5h", remaining: 95)])
        try expect(agy.map(\.id) == ["antigravity-gemini-5h", "antigravity-gemini-weekly",
                                     "antigravity-3p-5h", "antigravity-3p-weekly",
                                     "antigravity-gemini-argon-weekly"], "Antigravity 应按小组、5 小时在前、Argon 排最后排序")
        let agyRow = MiniPanelBuilder.row(agy[1], shown: false, now: now)
        try expect(agyRow.section == "Gemini 模型" && agyRow.title == "周", "行应带小组名和短窗口名")
        try expect(agyRow.verdictTitle == "Gemini 模型 周", "判断结论里要带小组名")
        let argonRow = MiniPanelBuilder.row(agy[4], shown: false, now: now)
        try expect(argonRow.title == "Gemini 4 Argon 周", "Argon 行名不应与普通 Gemini 周重名")
        let plain = [window("5h", remaining: 50), window("week", remaining: 40)]
        try expect(MiniPanelBuilder.orderedForDisplay(plain).map(\.id) == ["5h", "week"], "其他工具顺序不变")

        print("mini panel checks passed")
    }
}
