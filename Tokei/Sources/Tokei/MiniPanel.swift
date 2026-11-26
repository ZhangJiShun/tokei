import Foundation

// 菜单栏悬停迷你面板：写什么、结论怎么挑。纯数据，不碰界面（界面见 StatusHoverCard.swift），
// 只依赖 QuotaPace 和 L()，所以能单独编译、单独测试。
//
// 定位：迷你面板 = 菜单栏这一格的展开说明。菜单栏显示谁，面板就讲谁：
//   标题行（工具 + 状态）→ 每个额度窗口一行（剩余 %、倒计时、配速竖线）→ 一句结论 → 页脚（按需）。

struct MiniPanelContent: Equatable {
    enum Tone: Equatable { case ok, warn, crit }

    enum Status: Equatable {
        case inUse
        case idle
        /// 读数都过期了：写「N 分钟前的读数」。
        case staleReading(minutes: Int)
        /// 空闲时的第二组：标题行右边不写状态（第一组已经写了「空闲」）。
        case none
    }

    struct Row: Equatable {
        enum State: Equatable {
            case fresh
            /// 读数过期：数字和条变淡，不画竖线。
            case stale
            /// 窗口已经重置、还没读到新数：写「—」，条为空。
            case reset
            /// 窗口总长已知但还没开始计时。
            case notStarted
        }

        var id: String
        var title: String
        /// nil = 已重置（没有可写的数）。
        var remaining: Double?
        var state: State
        /// 「2h14m」；没有重置时间或已过时为 nil。
        var resetIn: String?
        /// 匀速消耗时此刻应剩的比例 0…1（配速竖线的位置）；算不出配速时为 nil。
        var pace: Double?
        /// 菜单栏上正在显示的就是这个窗口（名称前画小圆点）。
        var shown: Bool
        var tone: Tone
        /// 同一工具里再分小组（Antigravity：Gemini 模型 / Claude · GPT 模型）；nil = 不分组。
        var section: String? = nil
        /// 不写百分比、改写这段（豆包额度包写剩余点数「7,200」）；数字和到期时间靠右排。
        var valueText: String? = nil
        /// 右边这段替代「N 后重置」（豆包额度包写「12-24 到期」）。
        var trailingText: String? = nil

        /// 判断结论里用的全名（带小组名）。
        var verdictTitle: String { section.map { "\($0) \(title)" } ?? title }
    }

    struct Big: Equatable {
        /// 大数字，如「1.2万」。
        var value: String
        var label: String
        var note: String?
        /// 大数字是 token 时，下面的构成条（输入 / 输出 / 缓存读 / 缓存写）；读不到分项时为 nil。
        var parts: TokenParts?
        /// 大数字下面一行小字，如「64 积分 · 48 次请求」。
        var footnote: String? = nil
        /// 需要用户处理（豆包登录过期）：大数字变淡、`note` 用橙色。
        var warning = false
    }

    struct TokenParts: Equatable {
        var input: Int
        var output: Int
        var cacheRead: Int
        var cacheWrite: Int
        var total: Int { input + output + cacheRead + cacheWrite }
    }

    struct OtherAccount: Equatable {
        var number: Int
        var text: String
    }

    struct Group: Equatable {
        var toolID: String
        var name: String
        /// Claude 多账号时的角标数字。
        var account: Int?
        var status: Status
        var rows: [Row] = []
        /// 没有额度的工具：一个大数字代替窗口行。
        var big: Big?
        /// 多账号时，其他账号压成一行摘要。
        var otherAccounts: [OtherAccount] = []
        /// 窗口行下面一行小字（豆包额度包：「其余额度 7,100 · 今日新建会话 7」）。
        var after: String? = nil
    }

    struct Verdict: Equatable {
        var text: String
        var tone: Tone
    }

    struct Footnote: Equatable {
        var text: String
        /// 橙色（同步失败）。
        var warning = false
        /// 行首放这个工具的 App 小图标（「同时在用：Codex」）。
        var toolID: String?
    }

    /// 「同时在用」里的一个配角工具：一行（图标 · 名字 · 细条 · 百分比）。
    struct Also: Equatable {
        var toolID: String
        var name: String
        /// 菜单栏上会显示的那个窗口的剩余 %；nil = 没有额度可画（没有额度的工具，或窗口已重置）。
        var remaining: Double?
        /// 读数过期：条和数字变淡。
        var stale = false
        /// 没有额度的工具写一小段文字代替条（「今日 1.2万 积分」）。
        var text: String?
    }

    var groups: [Group]
    var verdict: Verdict?
    var also: [Also] = []
    var footnotes: [Footnote] = []

    var isEmpty: Bool { groups.isEmpty }

    /// 面板「是哪一块」：讲的工具、账号和行。打开期间只接受同一块的更新（数字可以变，工具和行数不变），
    /// 免得面板在鼠标下面换了个工具或长高一截。
    var identity: String {
        groups.map { g in "\(g.toolID)#\(g.account ?? 0):\(g.rows.map(\.id).joined(separator: ","))|\(g.big != nil)" }
            .joined(separator: ";") + "|" + also.map(\.toolID).joined(separator: ",")
    }
}

enum MiniPanelBuilder {
    /// 一个额度窗口的原始读数（从 `QuotaDialWindow` 转过来，这里不依赖界面类型）。
    struct Window: Equatable {
        var id: String
        var title: String
        var remaining: Double
        var reset: Int?
        var windowMinutes: Double?
        var stale = false
        var timeBased = false
    }

    static func tone(_ remaining: Double) -> MiniPanelContent.Tone {
        remaining <= 15 ? .crit : remaining <= 30 ? .warn : .ok
    }

    /// 面板上的窗口名：5h、周写全称，其余沿用表盘的叫法。
    static func title(_ w: Window) -> String {
        if w.id == "antigravity-gemini-argon-weekly" { return L("Gemini 4 Argon 周") }
        if let split = antigravitySplit(w.id) { return split.cadence }
        switch w.id {
        case "5h": return L("5 小时")
        case "week": return L("本周")
        default: return w.title
        }
    }

    /// Antigravity 的窗口 id 形如 antigravity-gemini-5h / antigravity-3p-weekly：拆成「模型组」与「窗口」。
    static func antigravitySplit(_ id: String) -> (section: String, cadence: String)? {
        guard id.hasPrefix("antigravity-"), id != "antigravity-gemini-argon-weekly" else { return nil }
        let section: String
        if id.hasPrefix("antigravity-gemini-") { section = L("Gemini 模型") }
        else if id.hasPrefix("antigravity-3p-") { section = L("Claude · GPT 模型") }
        else { return nil }
        return (section, id.hasSuffix("5h") ? L("5 小时") : L("周"))
    }

    /// 同一小组内 5 小时排在周前面，Argon 放最后不挤掉 Claude/GPT；其余窗口保持原顺序。
    static func orderedForDisplay(_ windows: [Window]) -> [Window] {
        guard windows.contains(where: { antigravitySplit($0.id) != nil }) else { return windows }
        func key(_ w: Window) -> (Int, Int) {
            if w.id == "antigravity-gemini-argon-weekly" { return (2, 1) }
            let group = w.id.hasPrefix("antigravity-gemini-") ? 0 : (w.id.hasPrefix("antigravity-3p-") ? 1 : 2)
            return (group, w.id.hasSuffix("-5h") || w.id.hasSuffix("5h") ? 0 : 1)
        }
        return windows.enumerated().sorted { a, b in
            let ka = key(a.element), kb = key(b.element)
            return ka != kb ? ka < kb : a.offset < b.offset
        }.map(\.element)
    }

    static func row(_ w: Window, shown: Bool, now: Date) -> MiniPanelContent.Row {
        let minutes = w.reset.map { (Double($0) - now.timeIntervalSince1970) / 60 }
        let resetPassed = minutes.map { $0 <= 0 } ?? false
        let pct = max(0, min(100, w.remaining))
        var row = MiniPanelContent.Row(id: w.id, title: title(w), remaining: pct, state: .fresh,
                                       resetIn: nil, pace: nil, shown: shown, tone: tone(pct),
                                       section: antigravitySplit(w.id)?.section)
        // 窗口已经重置：旧百分比属于上一个窗口，不能再写成「剩余」（issue #63）。
        if resetPassed {
            row.remaining = nil
            row.state = .reset
            row.tone = .ok
            return row
        }
        if let minutes { row.resetIn = QuotaPace.duration(minutes: minutes) }
        if w.stale {
            row.state = .stale
            row.tone = .ok
            return row
        }
        if !w.timeBased, let total = w.windowMinutes, total > 0 {
            if let minutes {
                row.pace = QuotaPace.evaluate(remainingPct: pct, minutesToReset: minutes, windowMinutes: total)?
                    .expectedRemaining
                // 窗口刚开始计时：应剩 ≈100%，刻度会压在条尾，看着像没画好的端点，也没有信息量，不画。
                if let pace = row.pace, pace >= 0.97 { row.pace = nil }
            } else {
                row.state = .notStarted
            }
        }
        return row
    }

    /// 结论只说最紧的那个窗口：用尽 > 按速度会用完（最早用尽的）> 剩余最少的。
    /// 全是过期或刚重置的读数时不下结论（标题行已经说明是旧读数）。
    /// - Parameter windows: (前缀, 窗口)；前缀是结论里窗口的叫法（「5 小时」「Codex 本周」）。
    static func verdict(_ windows: [(label: String, window: Window)], now: Date) -> MiniPanelContent.Verdict? {
        struct Candidate { var label: String; var line: QuotaPace.Line; var remaining: Double }
        var candidates: [Candidate] = []
        for (label, w) in windows {
            let minutes = w.reset.map { (Double($0) - now.timeIntervalSince1970) / 60 }
            guard let line = QuotaPace.line(remainingPct: w.remaining, minutesToReset: minutes,
                                            windowMinutes: w.windowMinutes, stale: w.stale,
                                            timeBased: w.timeBased) else { continue }
            candidates.append(Candidate(label: label, line: line, remaining: max(0, min(100, w.remaining))))
        }
        for c in candidates {
            if case let .exhausted(minutes) = c.line {
                let text = minutes.map { L("%@额度已用尽 · %@ 后重置", c.label, QuotaPace.duration(minutes: $0)) }
                    ?? L("%@额度已用尽", c.label)
                return .init(text: text, tone: .crit)
            }
        }
        let running = candidates.compactMap { c -> (Candidate, Double, QuotaPace.Tone)? in
            if case let .runsOut(_, minutes, tone) = c.line { return (c, minutes, tone) }
            return nil
        }
        if let (c, minutes, tone) = running.min(by: { $0.1 < $1.1 }) {
            return .init(text: L("%@ · 预计 %@ 后用尽", c.label, QuotaPace.duration(minutes: minutes)),
                         tone: tone == .crit ? .crit : .warn)
        }
        guard let tightest = candidates.min(by: { $0.remaining < $1.remaining }) else { return nil }
        let t = tone(tightest.remaining)
        return t == .ok
            ? .init(text: L("%@ · 额度充足，预计可撑到重置", tightest.label), tone: .ok)
            : .init(text: L("%@ · 剩得不多，预计可撑到重置", tightest.label), tone: t)
    }

    /// 读数距今多少分钟（标题行「N 分钟前的读数」）；读数都过期时才用。
    static func staleStatus(updated: Int?, rows: [MiniPanelContent.Row], now: Date) -> MiniPanelContent.Status? {
        guard !rows.isEmpty, rows.allSatisfy({ $0.state == .stale || $0.state == .reset }),
              rows.contains(where: { $0.state == .stale }), let updated else { return nil }
        return .staleReading(minutes: max(1, Int((now.timeIntervalSince1970 - Double(updated)) / 60)))
    }
}
