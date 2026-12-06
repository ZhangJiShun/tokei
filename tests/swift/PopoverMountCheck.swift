import Foundation

struct PopoverMount {
    private(set) var mounted = false
    private(set) var generation = 0
    private(set) var isOpen = false

    func token(for open: Bool) -> Int { generation + (isOpen == open ? 0 : 1) }

    mutating func change(_ open: Bool) {
        guard open != isOpen else { return }
        isOpen = open
        generation += 1
        if open { mounted = true }
    }

    func shouldFinish(_ token: Int, open: Bool) -> Bool { mounted && !open && token == generation }

    mutating func finish(_ token: Int, open: Bool) {
        if shouldFinish(token, open: open) { mounted = false }
    }
}

@main
struct PopoverMountCheck {
    static func main() {
        var state = PopoverMount()
        precondition(!state.mounted)
        state.change(true)
        precondition(state.mounted)
        state.change(false)
        let firstClose = state.generation
        precondition(state.mounted)
        state.change(true)
        state.finish(firstClose, open: true)
        precondition(state.mounted)
        state.change(false)
        let secondClose = state.generation
        state.finish(firstClose, open: false)
        precondition(state.mounted)
        state.finish(secondClose, open: false)
        precondition(!state.mounted)
        print("popover mount checks passed")
    }
}
