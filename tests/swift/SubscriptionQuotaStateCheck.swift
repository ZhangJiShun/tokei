import Foundation

private struct Mismatch: Error, CustomStringConvertible {
    let description: String
}

private func require(_ ok: Bool, _ label: String) throws {
    guard ok else { throw Mismatch(description: label) }
}

private typealias Reading = (value: Double?, stale: Bool?)

@main
struct SubscriptionQuotaStateCheck {
    static func main() throws {
        Lingo.forcedLanguage = AppLanguage.zh
        try stateResolution()
        try resetDetection()
        try remainingText()
        print("subscription quota state checks passed")
    }

    private static func stateResolution() throws {
        let cases: [(readings: [Reading], expected: SubscriptionQuotaState, why: String)] = [
            ([(nil, nil), (nil, true)], .unavailable, "没有数值就是不可用"),
            ([(42, false), (73, nil)], .available, "没有过期标记就是可用"),
            ([(42, false), (73, true)], .partiallyStale, "新旧混合"),
            ([(100, true), (73, true)], .expired, "全部过期"),
        ]
        for item in cases {
            try require(SubscriptionQuotaState.resolve(item.readings) == item.expected, item.why)
        }
    }

    private static func resetDetection() throws {
        let t = 1_800_000_000
        let now = Date(timeIntervalSince1970: TimeInterval(t))
        func crossed(stale: Bool, reset: Int?) -> Bool {
            SubscriptionQuotaPresentation.hasResetSinceReading(stale: stale, reset: reset, now: now)
        }
        try require(crossed(stale: true, reset: t - 60), "过期读数且窗口已重置 → 属于上一个窗口")
        try require(!crossed(stale: true, reset: t + 60), "过期读数仍在窗口内 → 照常显示")
        try require(crossed(stale: true, reset: t), "重置时刻正好是现在也算已重置")
        try require(!crossed(stale: false, reset: t - 60), "新鲜读数不处理")
        try require(!crossed(stale: true, reset: nil), "没有重置时刻无从比较")
    }

    private static func remainingText() throws {
        let cases: [(Double, String)] = [(0, "已用尽"), (-4, "已用尽"), (0.4, "已用尽"), (0.5, "0%"), (0.6, "1%"),(42.4, "42%"), (120, "100%")]
        for (input, expected) in cases {
            try require(SubscriptionQuotaPresentation.remainingLabel(input) == expected,
                        "剩余 \(input) 应显示 \(expected)")
        }
    }
}
