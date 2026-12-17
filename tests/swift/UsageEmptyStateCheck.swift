import Foundation

private struct Mismatch: Error, CustomStringConvertible {
    let description: String
}

private func require(_ ok: Bool, _ label: String) throws {
    guard ok else { throw Mismatch(description: label) }
}

/// 把「各区间的 token 数」写成字典，缺的区间算 0。
private func counts(_ table: [TimeSpan: Int]) -> (TimeSpan) -> Int {
    { table[$0] ?? 0 }
}

private func resolveToday(refreshing: Bool, _ table: [TimeSpan: Int]) -> CardEmptyReason {
    CardEmptyReason.decide(selected: .today, refreshing: refreshing, tokens: counts(table))
}

@main
struct UsageEmptyStateCheck {
    static func main() throws {
        Lingo.forcedLanguage = AppLanguage.zh

        // 刷新中：不论数据如何，都先显示「正在刷新」。
        try require(resolveToday(refreshing: true, [:]) == .loading, "刷新中 + 全空")
        try require(resolveToday(refreshing: true, [.yesterday: 999]) == .loading, "刷新中 + 昨日有量")

        // 今日为空时，按 昨日 → 本周 → 本月 的顺序找一个有量的区间作旁证。
        let witnessCases: [(table: [TimeSpan: Int], expected: String?, why: String)] = [
            ([.yesterday: 12_300_000], "昨日 1230.0万", "昨日第一"),
            ([.yesterday: 104_000_000], "昨日 1.0亿", "亿级写法跟 Fmt.compactCount"),
            ([.week: 2_000, .month: 9_000], "本周 2000", "本周先于本月"),
            ([:], nil, "没有旁证就不编"),
            ([.today: 5, .week: 100, .month: 100], nil, "今日有量时不给旁证"),
            ([.today: 5, .yesterday: 100, .week: 100, .month: 100, .year: 100], nil, "今日有量时一律不给旁证"),
            ([.yesterday: 100, .week: 200, .month: 300], "昨日 100", "昨日先于本周和本月"),
        ]
        for item in witnessCases {
            let got = resolveToday(refreshing: false, item.table)
            try require(got == .idle(lastUsed: item.expected), item.why)
        }

        // 非「今日」的区间一律不给旁证。
        let others: [TimeSpan] = [.yesterday, .week, .month, .year, .all]
        for key in others {
            let got = CardEmptyReason.decide(
                selected: key, refreshing: false, tokens: counts([.yesterday: 500]))
            try require(got == .idle(lastUsed: nil), "\(key.rawValue) 不应有旁证")
        }

        print("usage empty state checks passed")
    }
}
