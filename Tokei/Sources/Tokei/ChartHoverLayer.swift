import Charts
import SwiftUI

/// 图表悬停层（全面板的 Swift Charts 共用，放在 `.chartOverlay { proxy in ChartHoverLayer(...) }` 里）。
///
/// 为什么要它：在滚动区里，`GeometryReader` 每滚一帧都会重跑一次（它的位置变了）。以前把悬停层、气泡都写在
/// `GeometryReader` 里面，滚动时整块跟着重建，还会带着图表一起重算（2026-12-04 采样：滚动额度页时每帧都在这里）。
/// 这里 `GeometryReader` 只量出绘图区、报给外面，值没变就不往下传；悬停层和气泡放在它外面，滚动时不动。
struct ChartHoverLayer<Bubble: View>: View {
    let proxy: ChartProxy
    /// 指针在悬停层里的位置（离开时是 nil）和绘图区。
    var onHover: (CGPoint?, CGRect) -> Void
    /// 气泡：在悬停层的坐标里摆（左上角为原点），参数是绘图区。
    @ViewBuilder var bubble: (CGRect) -> Bubble
    @State private var plot: CGRect = .zero

    var body: some View {
        ZStack(alignment: .topLeading) {
            GeometryReader { geometry in
                Color.clear.preference(key: ChartPlotAreaKey.self, value: geometry[proxy.plotAreaFrame])
            }
            Rectangle()
                .fill(.clear)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location): onHover(location, plot)
                    case .ended: onHover(nil, plot)
                    }
                }
            bubble(plot)
        }
        .onPreferenceChange(ChartPlotAreaKey.self) { plot = $0 }
    }
}

private struct ChartPlotAreaKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}
