import SwiftUI

// 设置页的「目录 + 子页」结构（2026-11-16 功能整合，效果图 pg-set / pg-s1…s7）。
// 这里只放不依赖 PanelView 私有状态的小部件：子页枚举、目录行、返回条、皮肤选择、表格里的勾选框。
// 每个设置项的绑定、默认值和副作用都没有变，只是换了位置，具体页面在 PanelView.swift 末尾的 extension 里组装。

/// 设置目录的 6 个子页（2026-11-26 效果图「设置与入口梳理」v2）：分「显示 / 数据来源 / 数据」三组，
/// 版本与更新、登录启动、退出放在目录底部的「系统」卡里。
enum SettingsPage: String, CaseIterable, Identifiable {
    case appearance, menubar, aiTools, privacy, sync, data
    var id: String { rawValue }

    /// 目录里的分组：组名 + 组里的子页。
    static let groups: [(title: String, pages: [SettingsPage])] = [
        (L("显示"), [.appearance, .menubar]),
        (L("数据来源"), [.aiTools, .privacy]),
        (L("数据"), [.sync, .data]),
    ]

    /// 离屏截图 `--settings-page` 认的旧名字：改版前的子页映射到现在装着它内容的那页。
    static func named(_ name: String) -> SettingsPage? {
        if let page = SettingsPage(rawValue: name) { return page }
        return ["general": .appearance, "reminders": .menubar, "tools": .aiTools,
                "backup": .data, "maintenance": .data][name]
    }

    var title: String {
        switch self {
        case .appearance: return L("外观与皮肤")
        case .menubar: return L("菜单栏与提醒")
        case .aiTools: return L("AI 工具")
        case .privacy: return L("隐私与网络")
        case .sync: return L("多设备同步")
        case .data: return L("数据与维护")
        }
    }

    var icon: String {
        switch self {
        case .appearance: return "paintpalette.fill"
        case .menubar: return "menubar.rectangle"
        case .aiTools: return "square.grid.2x2.fill"
        case .privacy: return "lock.shield.fill"
        case .sync: return "arrow.triangle.2.circlepath"
        case .data: return "externaldrive.fill"
        }
    }

    /// 目录里图标方块的底色，和系统设置一样一行一个颜色。
    var tint: Color {
        switch self {
        case .appearance: return Color.pink
        case .menubar: return Color.indigo
        case .aiTools: return Color.blue
        case .privacy: return Color(nsColor: .systemTeal)
        case .sync: return Color.teal
        case .data: return Color.green
        }
    }
}

/// 目录里的一行：彩色方块图标 + 名称 + 一句摘要 + ›（有红点时标出来）。
struct SettingsDirectoryRow: View {
    var page: SettingsPage
    var summary: String
    /// 摘要后面接的一段橙色提醒（如「2 个没配置」）；nil 不显示。
    var warning: String? = nil
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                // 和各设置分组标题前的小图标方块同尺寸同圆角（22 / 6）。
                Image(systemName: page.icon)
                    .font(.system(size: Theme.fontSize(11), weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(page.tint))
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(page.title)
                        .font(.system(size: Theme.fontSize(12.5), weight: .semibold))
                        .foregroundStyle(Theme.tPrimary)
                    (Text(summary).foregroundColor(Theme.tTertiary)
                        + Text(warning.map { " · " + $0 } ?? "").foregroundColor(Theme.warnOrange))
                        .font(.system(size: Theme.fontSize(10)))
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.right")
                    .font(.system(size: Theme.fontSize(9.5), weight: .semibold))
                    .foregroundStyle(Theme.tTertiary)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 2)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(hover ? Theme.controlFill.opacity(0.6) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// 子页顶部：左上「‹ 设置」返回，下面是页名。
struct SettingsBackHeader: View {
    var title: String
    var onBack: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: onBack) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: Theme.fontSize(11), weight: .semibold))
                    Text(L("设置"))
                        .font(.system(size: Theme.fontSize(12), weight: .medium))
                }
                .foregroundStyle(Theme.tSecondary)
                .padding(.vertical, 3)
                .padding(.trailing, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Text(title)
                .font(.system(size: Theme.fontSize(20), weight: .bold))
                .foregroundStyle(Theme.tPrimary)
                .lineLimit(1)
        }
        .padding(.horizontal, 4)
    }
}

/// 窗口表里的勾选框；`enabled == false` 时变淡且点不动（对应的总开关没打开）。
struct TableCheck: View {
    @Binding var isOn: Bool
    var tint: Color
    var enabled: Bool = true

    var body: some View {
        Button { isOn.toggle() } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isOn ? tint : Color.clear)
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(isOn ? tint : Theme.tTertiary.opacity(0.6), lineWidth: 1)
                if isOn {
                    Image(systemName: "checkmark")
                        .font(.system(size: Theme.fontSize(9), weight: .bold))
                        .foregroundStyle(Theme.badgeInk)
                }
            }
            .frame(width: 18, height: 18)
            .frame(width: 34, height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }
}

/// 皮肤选择（外观与皮肤子页）：三张大卡（每日轮换 / 玻璃 / 液态玻璃）+ 下面七天各一套的小色块。
/// 绑定的就是原来 `SkinMenu` 的那个 `skinChoice`，存的值也一样。
struct SkinPicker: View {
    @Binding var selection: String
    var today: PanelSkin
    @Environment(\.colorScheme) private var scheme

    private var current: String { SkinChoice.overrideForShot ?? selection }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                bigCard(id: SkinChoice.rotate, title: L("每日轮换"), note: L("七曜 · 按星期换"), preview: rotatePreview)
                bigCard(id: PanelSkin.glass.rawValue, title: L("玻璃"), note: L("原版"), preview: glassPreview)
                bigCard(id: PanelSkin.liquid.rawValue, title: PanelSkin.liquid.name, note: L("macOS 26 起"), preview: liquidPreview)
            }
            Text(L("固定用某一天的"))
                .font(.system(size: Theme.fontSize(10.5), weight: .medium))
                .foregroundStyle(Theme.tSecondary)
            HStack(spacing: 5) {
                ForEach(PanelSkin.week) { skin in daySwatch(skin) }
            }
            detailNote
        }
        .padding(.vertical, 6)
    }

    private func accent(_ skin: PanelSkin) -> Color {
        skin.tone(dark: scheme == .dark)?.accent.color() ?? Theme.accent
    }

    private var rotatePreview: some View {
        let tone = today.tone(dark: scheme == .dark)
        return LinearGradient(colors: [tone?.base.color() ?? .gray, tone?.baseBottom.color() ?? .gray],
                              startPoint: .top, endPoint: .bottom)
            .overlay(alignment: .bottom) {
                Capsule().fill(accent(today)).frame(width: 14, height: 3).padding(.bottom, 4)
            }
    }

    private var glassPreview: some View {
        LinearGradient(colors: [Color.gray.opacity(0.35), Color.gray.opacity(0.12)], startPoint: .top, endPoint: .bottom)
    }

    private var liquidPreview: some View {
        LinearGradient(colors: [Color.purple.opacity(0.35), Color.blue.opacity(0.28), Color.pink.opacity(0.25)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private func bigCard<P: View>(id: String, title: String, note: String, preview: P) -> some View {
        let on = current == id || (id == SkinChoice.rotate && PanelSkin(rawValue: current) == nil)
        return Button { selection = id } label: {
            VStack(alignment: .leading, spacing: 6) {
                preview
                    .frame(height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                Text(title)
                    .font(.system(size: Theme.fontSize(11.5), weight: .semibold))
                    .foregroundStyle(Theme.tPrimary)
                    .lineLimit(1)
                Text(note)
                    .font(.system(size: Theme.fontSize(9)))
                    .foregroundStyle(Theme.tTertiary)
                    .lineLimit(1)
            }
            .padding(7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.controlFill.opacity(0.5)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(on ? Theme.accent : Color.clear, lineWidth: 1.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func daySwatch(_ skin: PanelSkin) -> some View {
        let on = current == skin.rawValue
        let tone = skin.tone(dark: scheme == .dark)
        return Button { selection = skin.rawValue } label: {
            VStack(spacing: 3) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(LinearGradient(colors: [tone?.base.color() ?? .gray, tone?.baseBottom.color() ?? .gray],
                                         startPoint: .top, endPoint: .bottom))
                    .overlay(alignment: .bottom) {
                        Capsule().fill(accent(skin)).frame(width: 14, height: 3).padding(.bottom, 4)
                    }
                    .frame(height: 30)
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(on ? Theme.accent : Theme.separator, lineWidth: on ? 1.5 : 0.5))
                Text(skin.name)
                    .font(.system(size: Theme.fontSize(9.5), weight: on ? .semibold : .regular))
                    .foregroundStyle(on ? Theme.tPrimary : Theme.tSecondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
                Text(skin.weekdayName)
                    .font(.system(size: Theme.fontSize(8.5)))
                    .foregroundStyle(Theme.tTertiary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 「今天 · 周几 用哪套」那条说明（原来 `settingsSkinDetailRow` 的内容，逻辑不变）。
    @ViewBuilder
    private var detailNote: some View {
        if current == SkinChoice.rotate || PanelSkin(rawValue: current) == nil {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L("今天 · %1$@%2$@", today.weekdayName, today.name))
                        .font(.system(size: Theme.fontSize(11.5), weight: .semibold))
                        .foregroundStyle(Theme.tPrimary)
                    Text(L("每天 0 点自动换下一套"))
                        .font(.system(size: Theme.fontSize(10)))
                        .foregroundStyle(Theme.tTertiary)
                }
                Spacer(minLength: 8)
                SkinWeekStrip(today: today)
            }
        } else if let fixed = PanelSkin(rawValue: current), fixed != .glass {
            Text(L("固定使用这一套，不再每天轮换。"))
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.tSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
