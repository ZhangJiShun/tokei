import AppKit
import SwiftUI

// 菜单栏上「空闲时显示什么」的数据层：哪些额度窗口、显示几个、取哪个。
// 怎么画见 MenuBarIdle.swift；「正在用某个工具」的图标环见 MenuBarDynamic.swift。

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
        }
    }

    /// 只有历史上就默认开的两项保持默认开，其余新增窗口默认关，避免抢占状态栏。
    var defaultEnabled: Bool {
        switch self {
        case .claude5h, .codexWeek: return true
        case .claudeWeek, .claudeFable, .codex5h, .kimi5h, .kimiSubscription, .grok: return false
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
        case .claude5h, .claudeWeek: return AppDelegate.claudeColor
        case .claudeFable: return .systemOrange
        case .codex5h, .codexWeek: return AppDelegate.codexColor
        case .kimi5h, .kimiSubscription: return AppDelegate.kimicodeColor
        case .grok: return AppDelegate.grokColor
        }
    }

    /// 这个窗口属于哪个工具（环里画哪个工具的图标）。
    var tool: ActivityTool {
        switch self {
        case .claude5h, .claudeWeek, .claudeFable: return .claude
        case .codex5h, .codexWeek: return .codex
        case .kimi5h, .kimiSubscription: return .kimicode
        case .grok: return .grok
        }
    }

    /// 同一个工具有两个窗口同时显示时，环旁边的小字（区分是哪个窗口）。
    var windowTag: String? {
        switch self {
        case .claude5h, .codex5h, .kimi5h: return "5h"
        case .claudeWeek, .codexWeek: return L("周")
        case .claudeFable: return "Fable"
        case .kimiSubscription: return L("订阅")
        case .grok: return nil
        }
    }

    var themeColor: Color {
        switch self {
        case .claude5h, .claudeWeek: return Theme.claude
        case .claudeFable: return .orange
        case .codex5h, .codexWeek: return Theme.codex
        case .kimi5h, .kimiSubscription: return Theme.kimicode
        case .grok: return Theme.grok
        }
    }

    /// 该窗口在 usage.json 里的已用百分比与过期标记；value 为 nil 表示这个账号没有这个窗口。
    func reading(in usage: Usage) -> (value: Double?, stale: Bool?) {
        switch self {
        case .claude5h: return (usage.claude.q5, usage.claude.q5_stale)
        case .claudeWeek: return (usage.claude.q7, usage.claude.q7_stale)
        case .claudeFable: return (usage.claude.qf, usage.claude.qf_stale)
        case .codex5h: return (usage.codex.p5, usage.codex.p5_stale)
        case .codexWeek: return (usage.codex.pw, usage.codex.pw_stale)
        case .kimi5h: return (usage.kimicode.p5, usage.kimicode.p5_stale)
        case .kimiSubscription: return (usage.kimicode.pw, usage.kimicode.pw_stale)
        case .grok: return (usage.grok.pct, usage.grok.stale)
        }
    }

    /// 现在能不能真在状态栏上写出一个数字：账号有这个窗口，读数也没过期。
    /// 设置页的提示语和预览必须用同一个判断，否则会描述一个状态栏没画的组合。
    func isRenderable(in usage: Usage) -> Bool {
        let reading = reading(in: usage)
        return reading.value != nil && reading.stale != true
    }

    /// 勾选中且数据新鲜的窗口，按 `allCases` 顺序排好。模型里存的是已用百分比，这里换成剩余。
    static func metrics(in usage: Usage) -> [MenuBarMetric] {
        allCases.compactMap { source in
            guard source.isEnabled, source.isRenderable(in: usage),
                  let used = source.reading(in: usage).value else { return nil }
            let remaining = 100 - used
            return MenuBarMetric(kind: .quota(source),
                                 value: String(format: "%.0f", remaining),
                                 remaining: remaining)
        }
    }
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
        case .total: return .secondaryLabelColor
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
}


/// 从勾选且数据新鲜的窗口里，按信息量挑出菜单栏要显示的那几个。
enum MenuBarMetricSelection {
    /// 剩得最少的那个额度；没有额度读数时取第一项（比如只剩「今日总量」）。
    static func focused(in metrics: [MenuBarMetric]) -> MenuBarMetric? {
        let quotas = metrics.filter { $0.remaining != nil }
        if !quotas.isEmpty {
            return quotas.min { ($0.remaining ?? 0) < ($1.remaining ?? 0) }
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
        var remaining: Double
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

    /// 标上的小圆点（只在 `.mark` 时用；环自己用颜色表达告急）。
    enum Dot: Equatable { case none, awake, warning, critical }

    var content: Content
    /// 保持唤醒已开启：环上画一个绿点。
    var awake: Bool
    var dot: Dot

    static func make(metrics: [MenuBarMetric], density: MenuBarDensity,
                     keepAwake: Bool, hasUsage: Bool) -> MenuBarIdlePlan {
        guard hasUsage else {
            return MenuBarIdlePlan(content: .mark(text: "…"), awake: keepAwake, dot: keepAwake ? .awake : .none)
        }
        let quotas = metrics.filter { $0.remaining != nil }
        let worst = quotas.compactMap(\.remaining).min()
        let warning: Dot = (worst ?? 100) <= 15 ? .critical : ((worst ?? 100) <= 30 ? .warning : .none)
        let dot: Dot = warning != .none ? warning : (keepAwake ? .awake : .none)

        if density == .icon {
            return MenuBarIdlePlan(content: .mark(text: nil), awake: keepAwake, dot: dot)
        }
        let shown = MenuBarMetricSelection.forDisplay(metrics, density: density)
        let rings: [Ring] = shown.compactMap { metric in
            guard case .quota(let source) = metric.kind, let remaining = metric.remaining else { return nil }
            return Ring(source: source, remaining: remaining, value: metric.value, tag: nil)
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
    var image: NSImage?
    var title: NSAttributedString
}
