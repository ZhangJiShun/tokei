import Foundation

/// 统计区间的日期边界，以及把另一台设备的区间对齐到本机区间。
/// 快照可能是昨天写的：它的「今日」边界等于本机的「昨日」，就该并进本机「昨日」。
enum SyncPeriods {
    /// 一对区间：对端的 `peer` 区间并进本机的 `local` 区间。
    struct Pairing: Equatable {
        var peer: TimeSpan
        var local: TimeSpan
    }

    /// 某一时刻在当前日历上各区间的 [start, end) 日期；周从周一开始，「全部」两端为空。
    static func boundaries(at moment: Date, calendar: Calendar = .current) -> [TimeSpan: RangeBoundary] {
        let day = calendar.startOfDay(for: moment)
        func shift(_ date: Date, _ component: Calendar.Component, _ amount: Int) -> Date {
            calendar.date(byAdding: component, value: amount, to: date) ?? date
        }
        func span(_ start: Date, _ end: Date) -> RangeBoundary {
            RangeBoundary(start: stamp(start, calendar), end: stamp(end, calendar))
        }
        // weekday：周日 = 1 … 周六 = 7；退回到本周一。
        let mondayOffset = (calendar.component(.weekday, from: day) + 5) % 7
        let monday = shift(day, .day, -mondayOffset)
        let firstOfMonth = calendar.date(from: calendar.dateComponents([.year, .month], from: day)) ?? day
        let firstOfYear = calendar.date(from: calendar.dateComponents([.year], from: day)) ?? day
        return [
            .today: span(day, shift(day, .day, 1)),
            .yesterday: span(shift(day, .day, -1), day),
            .week: span(monday, shift(monday, .day, 7)),
            .priorWeek: span(shift(monday, .day, -7), monday),
            .month: span(firstOfMonth, shift(firstOfMonth, .month, 1)),
            .year: span(firstOfYear, shift(firstOfYear, .year, 1)),
            .all: RangeBoundary(start: nil, end: nil),
        ]
    }

    /// 快照里的边界（键是 RangeKey.rawValue）；老快照没有时按写入时刻在本机日历上推算。
    static func keyedByName(_ bounds: [TimeSpan: RangeBoundary]) -> [String: RangeBoundary] {
        Dictionary(uniqueKeysWithValues: bounds.map { ($0.key.rawValue, $0.value) })
    }

    /// 对端每个区间该并进本机哪个区间。「全部」总是对「全部」；其它区间边界要与本机某个区间完全相等，
    /// 对不上的（快照太旧）丢弃；对端没写的区间也不合并。
    static func pairings(peerBounds: [String: RangeBoundary], now: Date) -> [Pairing] {
        let local = boundaries(at: now)
        return TimeSpan.allCases.compactMap { peerKey in
            guard let bound = peerBounds[peerKey.rawValue] else { return nil }
            if peerKey == .all { return Pairing(peer: .all, local: .all) }
            return TimeSpan.allCases.first { local[$0] == bound }.map { Pairing(peer: peerKey, local: $0) }
        }
    }

    private static func stamp(_ date: Date, _ calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
