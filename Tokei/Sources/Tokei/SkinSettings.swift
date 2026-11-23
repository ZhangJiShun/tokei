import SwiftUI
import AppKit

// 设置「通用 › 界面」里的皮肤控件：「今天」一周色块。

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
