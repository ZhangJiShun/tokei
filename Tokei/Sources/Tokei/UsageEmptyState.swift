import Foundation

/// 用量卡片空着的时候说什么。
///
/// 空卡片可能是真没用、数据还在路上，或者统计出了错，光看卡片分不出来。
/// 所以：正在刷新就直说在刷；刷完「今日」还是空，就附上最近一个有用量的区间（昨日、本周、本月）作旁证，
/// 让人知道统计是通的。其它区间空着一般不会让人起疑，不加旁证。
enum CardEmptyReason {
    case loading
    /// `lastUsed`：旁证文字，如「昨日 1.2万」；没有就是 nil。
    case idle(lastUsed: String?)

    /// `tokens` 给出某个区间的 token 总量。
    static func decide(selected: TimeSpan, refreshing: Bool, tokens: (TimeSpan) -> Int) -> CardEmptyReason {
        if refreshing { return .loading }
        guard selected == .today, tokens(.today) == 0 else { return .idle(lastUsed: nil) }
        let fallbacks: [TimeSpan] = [.yesterday, .week, .month]
        let hit = fallbacks.first { tokens($0) > 0 }
        return .idle(lastUsed: hit.map { "\($0.label) \(Fmt.compactCount(tokens($0)))" })
    }
}

extension CardEmptyReason: Equatable {}
