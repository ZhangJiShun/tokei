import Combine
import Foundation

/// 面板的「隐藏闸门」。
///
/// 面板收起后窗口只是 `orderOut`，里面那棵 SwiftUI 视图树还活着、还订阅着 `Store`：
/// 后台每次刷新都会让整棵树重新算 body、重新布局、重新绘制，而没人看得见。
/// 面板改为观察这个闸门而不是直接观察 `Store`：闸门关着时把上游的变化吞下并记一笔，
/// 重新打开的那一刻补发一次，视图树读到的就是最新数据。
final class StoreGate: ObservableObject {
    private var subscription: AnyCancellable?
    private var pending = false
    /// 闸门开着（面板可见，或根本不需要门控，如离屏截图）才转发。默认开。
    private(set) var isOpen = true

    init<P: Publisher>(source: P) where P.Failure == Never {
        subscription = source.sink { [weak self] _ in
            guard let self else { return }
            if self.isOpen { self.objectWillChange.send() } else { self.pending = true }
        }
    }

    /// 开 / 关闸门。重新打开时若隐藏期间有过变化，立刻补发一次。
    func setOpen(_ open: Bool) {
        guard open != isOpen else { return }
        isOpen = open
        if open, pending {
            pending = false
            objectWillChange.send()
        }
    }
}
