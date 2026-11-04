import SwiftUI
import AppKit

// 面板皮肤：「玻璃」原版 + 七曜（周一到周日各一套，月火水木金土日）。
// 皮肤只换两样东西：一套配色（底色、文字灰度、强调色、分隔线、轨道）和面板背景动效（SkinBackdrop.swift）。
// 表盘、卡片、字体、圆角、控件的写法不变；工具色、告急橙红也不受皮肤影响。

/// 0…255 的 sRGB 三元组。背景画布（Canvas）直接拿它配透明度，配色 token 也由它生成。
struct SkinRGB: Equatable {
    var r: Double, g: Double, b: Double
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    func color(_ opacity: Double = 1) -> Color {
        Color(.sRGB, red: r / 255, green: g / 255, blue: b / 255, opacity: opacity)
    }
    var nsColor: NSColor { NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: 1) }
}

/// 一套皮肤在浅色或深色外观下的三个基色：面板底、文字墨色、强调色。
struct SkinTone: Equatable {
    var base: SkinRGB
    var ink: SkinRGB
    var accent: SkinRGB
}

enum PanelSkin: String, CaseIterable, Identifiable {
    case glass, mon, tue, wed, thu, fri, sat, sun
    var id: String { rawValue }

    /// 周一到周日，按这个顺序轮换。
    static let week: [PanelSkin] = [.mon, .tue, .wed, .thu, .fri, .sat, .sun]

    var name: String {
        switch self {
        case .glass: return L("玻璃（原版）")
        case .mon: return L("月白")
        case .tue: return L("炉火")
        case .wed: return L("潮汐")
        case .thu: return L("林荫")
        case .fri: return L("流金")
        case .sat: return L("沙丘")
        case .sun: return L("朝阳")
        }
    }

    /// 对应的星期几（玻璃没有）。
    var weekdayName: String {
        switch self {
        case .glass: return ""
        case .mon: return L("周一")
        case .tue: return L("周二")
        case .wed: return L("周三")
        case .thu: return L("周四")
        case .fri: return L("周五")
        case .sat: return L("周六")
        case .sun: return L("周日")
        }
    }

    /// 一周色块上的单字：中文、日文用七曜（月火水木金土日），韩文用对应的谚文，英法用星期首字母。
    var glyph: String {
        guard let i = PanelSkin.week.firstIndex(of: self) else { return "" }
        switch AppLanguage.current {
        case .ko: return ["월", "화", "수", "목", "금", "토", "일"][i]
        case .en, .system: return ["M", "T", "W", "T", "F", "S", "S"][i]
        case .fr: return ["L", "M", "M", "J", "V", "S", "D"][i]
        case .zh, .ja: return ["月", "火", "水", "木", "金", "土", "日"][i] // l10n-ignore
        }
    }

    /// 浅色 / 深色两套基色；玻璃返回 nil（沿用系统毛玻璃和系统强调色）。
    var tones: (light: SkinTone, dark: SkinTone)? {
        func t(_ base: SkinRGB, _ ink: SkinRGB, _ accent: SkinRGB) -> SkinTone { SkinTone(base: base, ink: ink, accent: accent) }
        switch self {
        case .glass: return nil
        case .mon: return (t(.init(236, 239, 248), .init(24, 30, 58), .init(92, 118, 196)),
                           t(.init(14, 17, 32), .init(226, 232, 255), .init(150, 172, 235)))
        case .tue: return (t(.init(250, 238, 230), .init(60, 24, 12), .init(226, 86, 40)),
                           t(.init(26, 12, 9), .init(255, 232, 220), .init(255, 122, 72)))
        case .wed: return (t(.init(229, 243, 245), .init(10, 44, 54), .init(18, 150, 170)),
                           t(.init(6, 20, 28), .init(220, 246, 250), .init(70, 205, 220)))
        case .thu: return (t(.init(234, 242, 232), .init(22, 44, 26), .init(58, 150, 76)),
                           t(.init(10, 20, 13), .init(226, 244, 228), .init(112, 200, 124)))
        case .fri: return (t(.init(245, 240, 228), .init(50, 38, 16), .init(176, 128, 40)),
                           t(.init(16, 14, 10), .init(250, 240, 215), .init(222, 182, 102)))
        case .sat: return (t(.init(246, 236, 224), .init(58, 36, 20), .init(190, 104, 58)),
                           t(.init(24, 16, 11), .init(250, 234, 218), .init(232, 150, 100)))
        case .sun: return (t(.init(252, 243, 226), .init(64, 40, 8), .init(232, 150, 20)),
                           t(.init(28, 16, 18), .init(255, 238, 214), .init(255, 178, 72)))
        }
    }

    func tone(dark: Bool) -> SkinTone? {
        guard let tones else { return nil }
        return dark ? tones.dark : tones.light
    }
}

/// 设置里的「皮肤」：每日轮换（默认），或固定某一套（含玻璃）。存的是字符串：`rotate` 或皮肤的 rawValue。
enum SkinChoice {
    static let defaultsKey = "panelSkin"
    static let rotate = "rotate"
    /// 离屏截图（`--skin wed`）时临时指定，不碰用户设置。
    static var overrideForShot: String?

    static var stored: String {
        overrideForShot ?? UserDefaults.standard.string(forKey: defaultsKey) ?? rotate
    }

    /// 某一天该用哪套：轮换时按本机日期的星期几（周一 = 月白 … 周日 = 朝阳）。
    static func resolve(_ choice: String, date: Date, calendar: Calendar = .current) -> PanelSkin {
        if choice != rotate, let fixed = PanelSkin(rawValue: choice) { return fixed }
        return weekSkin(for: date, calendar: calendar)
    }

    static func weekSkin(for date: Date, calendar: Calendar = .current) -> PanelSkin {
        // Calendar 的 weekday：1 = 周日，2 = 周一 … 7 = 周六。
        let weekday = calendar.component(.weekday, from: date)
        return PanelSkin.week[(weekday + 5) % 7]
    }
}

/// 当前生效的皮肤。`Theme` 的配色 token 每次取值都读它；由 `Store.skin` 写入（主线程）。
enum SkinRuntime {
    static var current: PanelSkin = .glass
}
