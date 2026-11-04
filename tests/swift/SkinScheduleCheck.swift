import Foundation

// 七曜皮肤：星期几 → 皮肤、轮换 / 固定两种设置、每套皮肤都有深浅两份配色。

@main
struct SkinScheduleCheck {
    static func expect(_ ok: Bool, _ message: String) {
        if !ok { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }

    static func main() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        func day(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Date {
            cal.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
        }
        // 2026-11-02 是周一：一周七天依次是月白 … 朝阳。
        let expected: [PanelSkin] = [.mon, .tue, .wed, .thu, .fri, .sat, .sun]
        for (i, skin) in expected.enumerated() {
            let got = SkinChoice.resolve(SkinChoice.rotate, date: day(2026, 11, 2 + i), calendar: cal)
            expect(got == skin, "2026-11-\(2 + i) 应为 \(skin.rawValue)，实际 \(got.rawValue)")
        }
        // 0 点前后换套：周日 23 点还是朝阳，周一 0 点就是月白。
        expect(SkinChoice.resolve(SkinChoice.rotate, date: day(2026, 11, 8, 23), calendar: cal) == .sun, "周日深夜")
        expect(SkinChoice.resolve(SkinChoice.rotate, date: day(2026, 11, 9, 0), calendar: cal) == .mon, "周一零点")
        // 固定某套：不管星期几都是它；认不出的值按轮换处理。
        expect(SkinChoice.resolve("fri", date: day(2026, 11, 2), calendar: cal) == .fri, "固定流金")
        expect(SkinChoice.resolve("glass", date: day(2026, 11, 4), calendar: cal) == .glass, "固定玻璃")
        expect(SkinChoice.resolve("bogus", date: day(2026, 11, 4), calendar: cal) == .wed, "未知值回到轮换")
        // 七曜每套都有深浅两份配色，玻璃没有（沿用系统）。
        expect(PanelSkin.glass.tones == nil, "玻璃不带配色")
        for skin in PanelSkin.week {
            expect(skin.tones != nil, "\(skin.rawValue) 缺配色")
            expect(!skin.glyph.isEmpty && !skin.weekdayName.isEmpty, "\(skin.rawValue) 缺名字")
        }
        expect(Set(PanelSkin.week.compactMap { $0.tones?.light.accent }.map { "\($0.r),\($0.g),\($0.b)" }).count == 7,
               "七套强调色要互不相同")
        print("skin schedule checks passed")
    }
}
