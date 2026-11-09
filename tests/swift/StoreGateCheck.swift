import AppKit
import Combine
import SwiftUI

final class FakeStore: ObservableObject {
    @Published var value = 0
}

var bodyCount = 0

struct ProbeView: View {
    @ObservedObject var gate: StoreGate
    let store: FakeStore
    var body: some View {
        bodyCount += 1
        return Text("v\(store.value)").frame(width: 80, height: 20)
    }
}

func spin() {
    RunLoop.main.run(until: Date().addingTimeInterval(0.15))
}

@main
struct StoreGateCheck {
    static func main() {
        _ = NSApplication.shared
        let store = FakeStore()
        let gate = StoreGate(source: store.objectWillChange)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 80, height: 20),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: ProbeView(gate: gate, store: store))
        window.orderFront(nil)
        spin()
        let initial = bodyCount
        precondition(initial >= 1, "初次渲染应算过 body")

        // 开着：变化会重算
        store.value += 1
        spin()
        precondition(bodyCount > initial, "闸门开着时应重算 body")

        // 关上（面板收起）：连续 20 次变化，body 不重算
        gate.setOpen(false)
        let closed = bodyCount
        for _ in 0..<20 { store.value += 1 }
        spin()
        precondition(bodyCount == closed, "闸门关着时不应重算 body，实际多算了 \(bodyCount - closed) 次")

        // 重新打开：补发一次，视图读到最新值
        gate.setOpen(true)
        spin()
        precondition(bodyCount == closed + 1, "重新打开应补算恰好一次，实际 \(bodyCount - closed) 次")

        // 关着期间没有变化：打开不会多算
        gate.setOpen(false)
        let quiet = bodyCount
        gate.setOpen(true)
        spin()
        precondition(bodyCount == quiet, "没有积压变化时打开不应重算")
        print("store gate checks passed")
    }
}
