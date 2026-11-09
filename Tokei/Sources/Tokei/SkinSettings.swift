import SwiftUI
import AppKit

// 设置「通用 › 界面」里的皮肤控件：「皮肤」下拉（系统原生菜单）和「今天」一周色块。

/// 「皮肤」下拉：每日轮换 / 玻璃（原版）/ 固定使用某一套。外观和 `ChoiceMenu`（语言）一样。
struct SkinMenu: View {
    @Binding var selection: String

    private var currentLabel: String {
        let choice = SkinChoice.overrideForShot ?? selection
        if choice == SkinChoice.rotate { return L("每日轮换（七曜）") }
        guard let skin = PanelSkin(rawValue: choice) else { return L("每日轮换（七曜）") }
        return skin == .glass || skin == .liquid ? skin.name : "\(skin.name) · \(skin.weekdayName)"
    }

    var body: some View {
        Menu {
            item(SkinChoice.rotate, L("每日轮换（七曜）"), swatch: nil)
            Divider()
            item(PanelSkin.glass.rawValue, PanelSkin.glass.name, swatch: nil)
            item(PanelSkin.liquid.rawValue, PanelSkin.liquid.name, swatch: nil)
            Divider()
            Section(L("固定使用")) {
                ForEach(PanelSkin.week) { skin in
                    item(skin.rawValue, "\(skin.name)    \(skin.weekdayName)", swatch: skin)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(currentLabel)
                    .font(.system(size: Theme.fontSize(11.5)))
                    .foregroundStyle(Theme.tPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: Theme.fontSize(8.5), weight: .semibold))
                    .foregroundStyle(Theme.tSecondary)
            }
            .padding(.horizontal, 10)
            .frame(minWidth: 112, minHeight: 26)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.controlFill))
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    @ViewBuilder
    private func item(_ id: String, _ title: String, swatch: PanelSkin?) -> some View {
        Button {
            selection = id
        } label: {
            if id == selection {
                Label(title, systemImage: "checkmark")
            } else if let swatch {
                Label { Text(title) } icon: { Image(nsImage: Self.swatchImage(swatch)) }
            } else {
                Text(title)
            }
        }
    }

    /// 菜单项前的小色块：当天皮肤的强调色，跟着菜单的深浅外观画。
    static func swatchImage(_ skin: PanelSkin) -> NSImage {
        NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            let dark = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            (skin.tone(dark: dark)?.accent.nsColor ?? .controlAccentColor).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3).fill()
            return true
        }
    }
}

/// 一周 7 个色块（月火水木金土日），今天那块放大并描边。只做展示，不能点。
struct SkinWeekStrip: View {
    var today: PanelSkin
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 3) {
            ForEach(PanelSkin.week) { skin in
                let isToday = skin == today
                let accent = skin.tone(dark: scheme == .dark)?.accent.color() ?? Theme.accent
                Text(skin.glyph)
                    .font(.system(size: Theme.fontSize(isToday ? 10.5 : 9.5), weight: .bold))
                    .foregroundStyle(Theme.badgeInk)
                    .frame(width: isToday ? 21 : 18, height: isToday ? 21 : 18)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(accent.opacity(isToday ? 1 : 0.55)))
                    .overlay {
                        if isToday {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(accent, lineWidth: 1.5)
                                .padding(-3)
                        }
                    }
                    .padding(.horizontal, isToday ? 3 : 0)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("今天 · %1$@%2$@", today.weekdayName, today.name))
    }
}
