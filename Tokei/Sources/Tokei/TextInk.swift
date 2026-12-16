import SwiftUI

extension View {
    /// 一句话定字号（随「字体大小」设置缩放）和文字颜色：界面里到处都是「字号 + 一档文字色」的组合，收在这里。
    func ink(_ size: CGFloat, _ color: Color, weight: Font.Weight? = nil) -> some View {
        font(.system(size: Theme.fontSize(size), weight: weight))
            .foregroundStyle(color)
    }
}
