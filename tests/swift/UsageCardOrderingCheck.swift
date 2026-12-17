import Foundation

private struct TotalsCase: Decodable {
    let id: String
    let range: String
    let tokens: Int
}

private struct SortCase: Decodable {
    let range: String
    let ids: [String]
    let expected: [String]
}

private struct Scenario: Decodable {
    let usage: UsageSnapshot
    let cases: [TotalsCase]
    let orders: [SortCase]
}

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("UsageCardOrderingCheck 失败：\(message)\n".utf8))
    exit(1)
}

@main
struct UsageCardOrderingCheck {
    static func main() {
        guard let path = CommandLine.arguments.dropFirst().first,
              let raw = FileManager.default.contents(atPath: path),
              let scenario = try? JSONDecoder().decode(Scenario.self, from: raw) else {
            fail("读不到或解不开样例文件")
        }
        let usage = scenario.usage

        for item in scenario.cases {
            guard let range = TimeSpan(rawValue: item.range) else { fail("未知区间 \(item.range)") }
            let got = UsageCardOrdering.tokens(for: item.id, usage: usage, range: range)
            if got != item.tokens { fail("\(item.id)/\(item.range) 得到 \(got)，应为 \(item.tokens)") }
        }

        for item in scenario.orders {
            guard let range = TimeSpan(rawValue: item.range) else { fail("未知区间 \(item.range)") }
            let got = UsageCardOrdering.sorted(item.ids) { UsageCardOrdering.tokens(for: $0, usage: usage, range: range) }
            if got != item.expected { fail("\(item.range) 排成 \(got)，应为 \(item.expected)") }
        }

        // 只有账本里的 Codex 用量（没有实时会话信息）也要算作有用量
        let ledgerOnly = usage.codexStat.periods.get(.today)
        if ledgerOnly.sessionCount != 0 || !ledgerOnly.hasUsage || CodexSpan().hasUsage {
            fail("Codex 账本里的 token 在没有实时会话信息时也必须可见")
        }
        print("usage card ordering checks passed (\(scenario.cases.count) totals, \(scenario.orders.count) orders)")
    }
}
