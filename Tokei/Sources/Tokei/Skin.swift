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

/// 一套皮肤在浅色或深色外观下的基色：面板底（顶部 → 底部的竖向渐变）、文字墨色、强调色。
struct SkinTone: Equatable {
    var base: SkinRGB
    var baseBottom: SkinRGB
    var ink: SkinRGB
    var accent: SkinRGB
}

enum PanelSkin: String, CaseIterable, Identifiable {
    case glass, mon, tue, wed, thu, fri, sat, sun, liquid
    var id: String { rawValue }

    /// 周一到周日，按这个顺序轮换。
    static let week: [PanelSkin] = [.mon, .tue, .wed, .thu, .fri, .sat, .sun]

    var name: String {
        switch self {
        case .glass: return L("玻璃（原版）")
        case .liquid: return L("液态玻璃")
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
        case .glass, .liquid: return ""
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
    /// 深色（2026-11-05 v6 定稿）：7 套同一把尺子——OKLCH 里顶部亮度 0.44 / 底部 0.29、饱和度相同，只换色相，
    /// 顶到底色相轻微偏移；强调色统一亮度 0.84 的柔和色；正文中性。浅色底同色调的淡渐变。
    var tones: (light: SkinTone, dark: SkinTone)? {
        func t(_ top: SkinRGB, _ bottom: SkinRGB, _ ink: SkinRGB, _ accent: SkinRGB) -> SkinTone {
            SkinTone(base: top, baseBottom: bottom, ink: ink, accent: accent)
        }
        let ink = SkinRGB(236, 236, 238) // 深色正文统一中性浅灰白，不染主题色
        switch self {
        case .glass, .liquid: return nil
        case .mon: return (t(.init(226, 232, 250), .init(240, 242, 250), .init(24, 30, 58), .init(92, 118, 196)),
                           t(.init(68, 82, 113), .init(38, 41, 64), ink, .init(177, 202, 255)))
        case .tue: return (t(.init(252, 232, 220), .init(250, 240, 234), .init(60, 24, 12), .init(226, 86, 40)),
                           t(.init(109, 72, 58), .init(62, 35, 31), ink, .init(251, 185, 159)))
        case .wed: return (t(.init(214, 240, 245), .init(232, 246, 248), .init(10, 44, 54), .init(18, 150, 170)),
                           t(.init(42, 91, 100), .init(17, 48, 59), ink, .init(134, 218, 235)))
        case .thu: return (t(.init(226, 240, 222), .init(238, 245, 236), .init(22, 44, 26), .init(58, 150, 76)),
                           t(.init(52, 92, 74), .init(16, 50, 42), ink, .init(150, 221, 188)))
        case .fri: return (t(.init(248, 238, 215), .init(248, 243, 232), .init(50, 38, 16), .init(176, 128, 40)),
                           t(.init(99, 79, 46), .init(58, 39, 20), ink, .init(232, 197, 139)))
        case .sat: return (t(.init(250, 230, 210), .init(248, 240, 230), .init(58, 36, 20), .init(190, 104, 58)),
                           t(.init(106, 75, 52), .init(61, 36, 27), ink, .init(246, 189, 149)))
        case .sun: return (t(.init(255, 232, 210), .init(252, 244, 232), .init(64, 40, 8), .init(232, 150, 20)),
                           t(.init(110, 70, 71), .init(56, 35, 52), ink, .init(253, 181, 182)))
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
