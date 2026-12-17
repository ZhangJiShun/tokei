import AppKit
import SwiftUI

// 菜单栏上「空闲时显示什么」的数据层：哪些额度窗口、显示几个、取哪个。
// 怎么画见 MenuBarIdle.swift；「正在用某个工具」的图标环见 MenuBarDynamic.swift。

/// 菜单栏各工具标准配色（单一来源来自 ToolRegistry）。
enum MenuBarPalette {
    static let claudeColor = Theme.toolNSColor(for: "claude")
    static let codexColor = Theme.toolNSColor(for: "codex")
    static let grokColor = Theme.toolNSColor(for: "grok")
    static let kimicodeColor = Theme.toolNSColor(for: "kimicode")
    static let antigravityColor = Theme.toolNSColor(for: "antigravity")
}

enum MenuBarDensity: String, CaseIterable, Identifiable {
    case full
    case lowest
    case icon

    static let defaultsKey = "menuBarDensity"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .full: return L("双额度")
        case .lowest: return L("单额度")
        case .icon: return L("仅图标")
        }
    }

    static var current: MenuBarDensity {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey) else { return .full }
        return MenuBarDensity(rawValue: raw) ?? .full
    }
}

/// 菜单栏额度来源（与面板「显示卡片」独立；只控制状态栏显示哪些剩余额度）。
/// 每一项都是一个具体窗口，`allCases` 的顺序即状态栏的显示优先级。
enum MenuBarQuotaSource: String, CaseIterable, Identifiable {
    case claude5h
    case claudeWeek
    case claudeFable
    case codex5h
    case codexWeek
    case kimi5h
    case kimiSubscription
    case grok
    case antigravityGemini5h
    case antigravityGeminiWeek
    case antigravityClaudeGPT5h
    case antigravityClaudeGPTWeek
    case antigravityArgonWeek

    var id: String { rawValue }

    var label: String {
        switch self {
        case .claude5h: return "Claude 5h"
        case .claudeWeek: return L("Claude 周")
        case .claudeFable: return "Claude Fable"
        case .codex5h: return "Codex 5h"
        case .codexWeek: return L("Codex 周")
        case .kimi5h: return "Kimi 5h"
        case .kimiSubscription: return L("Kimi 订阅")
        case .grok: return "Grok"
        case .antigravityGemini5h: return "Antigravity 5h"
        case .antigravityGeminiWeek: return L("Antigravity 周")
        case .antigravityClaudeGPT5h: return "Antigravity Claude/GPT 5h"
        case .antigravityClaudeGPTWeek: return "Antigravity \(L("Claude/GPT 周"))"
        case .antigravityArgonWeek: return "Antigravity \(L("Gemini 4 Argon 周"))"
        }
    }

    /// `claude5h` 与 `codexWeek` 复用已发布的 key：它们存的本来就是这两个窗口，改名会丢掉老用户的开关。
    var defaultsKey: String {
        switch self {
        case .claude5h: return "menuBarQuotaClaude"
        case .claudeWeek: return "menuBarQuotaClaudeWeek"
        case .claudeFable: return "menuBarQuotaClaudeFable"
        case .codex5h: return "menuBarQuotaCodex5h"
        case .codexWeek: return "menuBarQuotaCodex"
        case .kimi5h: return "menuBarQuotaKimi5h"
        case .kimiSubscription: return "menuBarQuotaKimiSubscription"
        case .grok: return "menuBarQuotaGrok"
        case .antigravityGemini5h: return "menuBarQuotaAntigravityGemini5h"
        case .antigravityGeminiWeek: return "menuBarQuotaAntigravityGeminiWeek"
        case .antigravityClaudeGPT5h: return "menuBarQuotaAntigravityClaudeGPT5h"
        case .antigravityClaudeGPTWeek: return "menuBarQuotaAntigravityClaudeGPTWeek"
        case .antigravityArgonWeek: return "menuBarQuotaAntigravityArgonWeek"
        }
    }

    /// 只有历史上就默认开的两项保持默认开，其余新增窗口默认关，避免抢占状态栏。
    var defaultEnabled: Bool {
        switch self {
        case .claude5h, .codexWeek: return true
        case .claudeWeek, .claudeFable, .codex5h, .kimi5h, .kimiSubscription, .grok,
             .antigravityGemini5h, .antigravityGeminiWeek,
             .antigravityClaudeGPT5h, .antigravityClaudeGPTWeek, .antigravityArgonWeek:
            return false
        }
    }

    var isEnabled: Bool {
        let ud = UserDefaults.standard
        if ud.object(forKey: defaultsKey) == nil { return defaultEnabled }
        return ud.bool(forKey: defaultsKey)
    }

    /// 同一家的窗口同色；Fable 与 Claude 周同为周窗口，靠颜色分开，沿用卡片上的橙色。
    var nsColor: NSColor {
        switch self {
        case .claude5h, .claudeWeek: return MenuBarPalette.claudeColor
        case .claudeFable: return .systemOrange
        case .codex5h, .codexWeek: return MenuBarPalette.codexColor
        case .kimi5h, .kimiSubscription: return MenuBarPalette.kimicodeColor
        case .grok: return MenuBarPalette.grokColor
        case .antigravityGemini5h, .antigravityGeminiWeek, .antigravityClaudeGPT5h,
             .antigravityClaudeGPTWeek, .antigravityArgonWeek: return MenuBarPalette.antigravityColor
        }
    }

    /// 这个窗口属于哪个工具（环里画哪个工具的图标）。
    var tool: ActivityTool {
        switch self {
        case .claude5h, .claudeWeek, .claudeFable: return .claude
        case .codex5h, .codexWeek: return .codex
        case .kimi5h, .kimiSubscription: return .kimicode
        case .grok: return .grok
        case .antigravityGemini5h, .antigravityGeminiWeek, .antigravityClaudeGPT5h,
             .antigravityClaudeGPTWeek, .antigravityArgonWeek: return .antigravity
        }
    }

    /// 同一个工具有两个窗口同时显示时，环旁边的小字（区分是哪个窗口）。
    var windowTag: String? {
        switch self {
        case .claude5h, .codex5h, .kimi5h, .antigravityGemini5h: return "5h"
        case .claudeWeek, .codexWeek, .antigravityGeminiWeek: return L("周")
        case .antigravityClaudeGPT5h: return "C/G 5h"
        case .antigravityClaudeGPTWeek: return L("C/G 周")
        case .antigravityArgonWeek: return "Argon"
        case .claudeFable: return "Fable"
        case .kimiSubscription: return L("订阅")
        case .grok: return nil
        }
    }

    /// 对应额度表盘（`QuotaDialBuilder`）里的窗口 id。
    var windowID: String {
        switch self {
        case .claude5h, .codex5h, .kimi5h: return "5h"
        case .claudeWeek, .codexWeek: return "week"
        case .claudeFable: return "fable"
        case .kimiSubscription: return "sub"
        case .grok: return "cycle"
        case .antigravityGemini5h: return "antigravity-gemini-5h"
        case .antigravityGeminiWeek: return "antigravity-gemini-weekly"
        case .antigravityClaudeGPT5h: return "antigravity-3p-5h"
        case .antigravityClaudeGPTWeek: return "antigravity-3p-weekly"
        case .antigravityArgonWeek: return "antigravity-gemini-argon-weekly"
        }
    }

    /// 分组表里工具名下面那一行的窗口名（工具名已经在上一行）。
    var windowLabel: String {
        switch self {
        case .claude5h, .codex5h, .kimi5h: return "5h"
        case .claudeWeek, .codexWeek: return L("周")
        case .claudeFable: return "Fable"
        case .kimiSubscription: return L("订阅")
        case .grok: return L("本周期")
        case .antigravityGemini5h: return "Gemini 5h"
        case .antigravityGeminiWeek: return L("Gemini 周")
        case .antigravityClaudeGPT5h: return "Claude/GPT 5h"
        case .antigravityClaudeGPTWeek: return L("Claude/GPT 周")
        case .antigravityArgonWeek: return L("Gemini 4 Argon 周")
        }
    }

    var themeColor: Color {
        switch self {
        case .claude5h, .claudeWeek: return Theme.claude
        case .claudeFable: return .orange
        case .codex5h, .codexWeek: return Theme.codex
        case .kimi5h, .kimiSubscription: return Theme.kimicode
        case .grok: return Theme.grok
        case .antigravityGemini5h, .antigravityGeminiWeek, .antigravityClaudeGPT5h,
             .antigravityClaudeGPTWeek, .antigravityArgonWeek: return Theme.gemini
        }
    }

    /// 该窗口在 usage.json 里的已用百分比与过期标记；value 为 nil 表示这个账号没有这个窗口。
    func reading(in usage: UsageSnapshot) -> (value: Double?, stale: Bool?) {
        switch self {
        case .claude5h: return (usage.claudeStat.fiveHourPct, usage.claudeStat.fiveHourStale)
        case .claudeWeek: return (usage.claudeStat.weekPct, usage.claudeStat.weekStale)
        case .claudeFable: return (usage.claudeStat.fableWeekPct, usage.claudeStat.fableWeekStale)
        case .codex5h: return (usage.codexStat.fiveHourPercent, usage.codexStat.fiveHourIsStale)
        case .codexWeek: return (usage.codexStat.weekPercent, usage.codexStat.weekIsStale)
        case .kimi5h: return (usage.kimicodeStat.fiveHourPercent, usage.kimicodeStat.fiveHourIsStale)
        case .kimiSubscription: return (usage.kimicodeStat.weekPercent, usage.kimicodeStat.weekIsStale)
        case .grok: return (usage.grokStat.usedPctNow, usage.grokStat.staleFlag)
        case .antigravityGemini5h, .antigravityGeminiWeek, .antigravityClaudeGPT5h,
             .antigravityClaudeGPTWeek, .antigravityArgonWeek:
            guard usage.antigravityStat.isAvailable,
                  let w = usage.antigravityStat.quotaWindows.first(where: { $0.id == windowID }),
                  w.usageKnown, let used = w.usedShare else { return (nil, nil) }
            return (used, usage.antigravityStat.windowIsStale(w))
        }
    }

    /// 该窗口的重置时刻（unix 秒）。
    func reset(in usage: UsageSnapshot) -> Int? {
        switch self {
        case .claude5h: return usage.claudeStat.fiveHourResetAt
        case .claudeWeek: return usage.claudeStat.weekResetAt
        case .claudeFable: return usage.claudeStat.fableWeekResetAt
        case .codex5h: return usage.codexStat.fiveHourResetTime
        case .codexWeek: return usage.codexStat.weekResetTime
        case .kimi5h: return usage.kimicodeStat.fiveHourResetTime
        case .kimiSubscription: return usage.kimicodeStat.weekResetTime
        case .grok: return usage.grokStat.resetEpoch
        case .antigravityGemini5h, .antigravityGeminiWeek, .antigravityClaudeGPT5h,
             .antigravityClaudeGPTWeek, .antigravityArgonWeek:
            return usage.antigravityStat.quotaWindows.first(where: { $0.id == windowID })?.resetEpoch
        }
    }

    /// 历史开关照旧保留，但本地账号不再下发独立的 Argon 窗口时不在设置里展示它。
    static func settingsSources(in usage: UsageSnapshot?) -> [Self] {
        let quota = usage?.antigravityStat
        let hasArgon = quota?.isAvailable == true && quota?.quotaWindows.contains {
            $0.id == antigravityArgonWeek.windowID
        } == true
        return allCases.filter { $0 != .antigravityArgonWeek || hasArgon }
    }

    /// 状态栏真会画出来那一刻：账号有这个窗口就有。读数过期也照常占位（和卡片一样保留
    /// 最后一次读数），不再整项消失——应用退出一晚、工具久没用，读数自然会过期。
    /// 设置页的提示语和预览必须用同一个判断，否则会描述一个状态栏没画的组合。
    func isRenderable(in usage: UsageSnapshot) -> Bool {
        reading(in: usage).value != nil
    }

    /// 勾选中的窗口，按 `allCases` 顺序排好。模型里存的是已用百分比，这里换成剩余。
    /// 过期的读数照常显示（变淡）；窗口已经重置的不拿上一个窗口的数冒充，写「—」。
    static func metrics(in usage: UsageSnapshot) -> [MenuBarMetric] {
        allCases.compactMap { source in
            let reading = source.reading(in: usage)
            guard source.isEnabled, let used = reading.value else { return nil }
            let stale = reading.stale == true
            let reset = source.reset(in: usage)
            let resetPassed = reset.map { $0 <= Int(Date().timeIntervalSince1970) } ?? false
            if resetPassed || SubscriptionQuotaPresentation.hasResetSinceReading(
                stale: stale, reset: reset) {
                return MenuBarMetric(kind: .quota(source), value: "—", remaining: nil, stale: true)
            }
            let remaining = MenuBarPercent.clamped(100 - used)
            return MenuBarMetric(kind: .quota(source),
                                 value: MenuBarPercent.text(remaining),
                                 remaining: remaining, stale: stale)
        }
    }
}

/// 菜单栏上的剩余百分比：先限幅到 0...100，再四舍五入成整数文字。
/// 读数偶尔会略超 100%（如 100.4），不限幅会出现「-0」或负数；各处文字都走这里，取整口径一致。
enum MenuBarPercent {
    static func clamped(_ remaining: Double) -> Double { min(100, max(0, remaining)) }
    static func int(_ remaining: Double) -> Int { Int(clamped(remaining).rounded()) }
    static func text(_ remaining: Double) -> String { String(int(remaining)) }
}

enum MenuBarMetricKind: Equatable {
    case quota(MenuBarQuotaSource)
    case total

    var displayName: String {
        switch self {
        case .quota(let source): return source.label
        case .total: return L("今日")
        }
    }

    var nsColor: NSColor {
        switch self {
        case .quota(let source): return source.nsColor
        case .total: return .labelColor
        }
    }

    var themeColor: Color {
        switch self {
        case .quota(let source): return source.themeColor
        case .total: return Theme.tSecondary
        }
    }
}

struct MenuBarMetric {
    var kind: MenuBarMetricKind
    var value: String
    var remaining: Double? = nil
    /// 过期读数：数字照常写，颜色变淡。窗口已重置时 value 为「—」、remaining 为 nil。
    var stale = false
}


/// 从勾选且数据新鲜的窗口里，按信息量挑出菜单栏要显示的那几个。
enum MenuBarMetricSelection {
    /// 剩得最少的那个额度；没有额度读数时取第一项（比如只剩「今日总量」）。
    static func focused(in metrics: [MenuBarMetric]) -> MenuBarMetric? {
        let quotas = metrics.filter { $0.remaining != nil }
        // 单额度挑剩得最少的：先在新鲜读数里挑，别让一个过期的旧数字把它挤掉
        let fresh = quotas.filter { !$0.stale }
        if let lowest = (fresh.isEmpty ? quotas : fresh).min(by: { ($0.remaining ?? 0) < ($1.remaining ?? 0) }) {
            return lowest
        }
        return metrics.first
    }

    static func forDisplay(_ metrics: [MenuBarMetric], density: MenuBarDensity) -> [MenuBarMetric] {
        switch density {
        case .full:
            return Array(metrics.prefix(2))
        case .lowest, .icon:
            return focused(in: metrics).map { [$0] } ?? Array(metrics.prefix(1))
        }
    }
}

/// 空闲时菜单栏要画什么：纯数据，不画图，方便单独测试。画法见 MenuBarIdle.swift。
struct MenuBarIdlePlan: Equatable {
    struct Ring: Equatable {
        var source: MenuBarQuotaSource
        /// nil = 窗口已经重置、还没有新读数（环画成淡的整圈，数字写「—」）。
        var remaining: Double?
        /// 过期读数：数字照常写，整个环和数字变淡。
        var stale: Bool
        var value: String
        /// 同一个工具显示了两个窗口时才有：「5h」「周」…
        var tag: String?
    }

    enum Content: Equatable {
        /// 一到两个图标环，每个环后面跟剩余百分比。
        case rings([Ring])
        /// 只有 Tokei 的标；`text` 是标后面的字（今日总量、「…」）。
        case mark(text: String?)
    }

    /// 标上的小圆点（只在 `.mark` 时用）。菜单栏一律单色，额度告急不再变色（颜色只留给悬停面板）。
    enum Dot: Equatable { case none, awake }

    var content: Content
    /// 保持唤醒已开启：环上画一个绿点。
    var awake: Bool
    var dot: Dot

    static func make(metrics: [MenuBarMetric], density: MenuBarDensity,
                     keepAwake: Bool, hasUsage: Bool) -> MenuBarIdlePlan {
        guard hasUsage else {
            return MenuBarIdlePlan(content: .mark(text: "…"), awake: keepAwake, dot: keepAwake ? .awake : .none)
        }
        let dot: Dot = keepAwake ? .awake : .none

        if density == .icon {
            return MenuBarIdlePlan(content: .mark(text: nil), awake: keepAwake, dot: dot)
        }
        let shown = MenuBarMetricSelection.forDisplay(metrics, density: density)
        let rings: [Ring] = shown.compactMap { metric in
            guard case .quota(let source) = metric.kind else { return nil }
            return Ring(source: source, remaining: metric.remaining, stale: metric.stale,
                        value: metric.value, tag: nil)
        }
        if rings.isEmpty {
            // 没有额度可显示：还有今日总量就写它，否则只留标。
            let text = shown.first.map(\.value)
            return MenuBarIdlePlan(content: .mark(text: text), awake: keepAwake, dot: dot)
        }
        var tagged = rings
        if rings.count == 2, rings[0].source.tool == rings[1].source.tool {
            tagged = rings.map { var r = $0; r.tag = r.source.windowTag; return r }
        }
        return MenuBarIdlePlan(content: .rings(tagged), awake: keepAwake, dot: .none)
    }
}

struct MenuBarPresentation {
    /// 一组「图标 + 文字」。在用时一组；空闲时每个额度来源一组。
    struct Segment {
        var image: NSImage?
        var title: NSAttributedString
        /// 图标 + 文字下方的一条细条，长度 = 剩余额度。没有额度的工具、「仅图标」时为 nil。
        var bar: Bar?
    }

    struct Bar: Equatable {
        /// 0…1；nil = 窗口已重置、还没有新读数（只画轨道，不画填充，免得像「回满」）。
        var fraction: Double?
        /// 填充的透明度：过期读数变淡。
        var alpha: CGFloat = 1
    }

    var segments: [Segment]
    /// 内容指纹：所有决定画面的输入拼成的字符串。和上一次相同就不必重设图标和标题（重设会让状态项重新排版）。
    /// 空串 = 不参与去重。
    var signature: String = ""
    /// 布局种类（在用 / 空闲几个环 / 只有标）。同一种布局内宽度只增不减，避免 100%→99% 时菜单栏图标左右抖。
    var layout: String = ""
    /// 整格只有跟随菜单栏的墨色（没有橙、红、绿）：交给系统当模板图画，和系统图标同一套渲染。
    var monochrome = false

    /// 文字版（读屏、离屏样本打印）。
    var text: String { segments.map(\.title.string).filter { !$0.isEmpty }.joined(separator: " ") }
}
