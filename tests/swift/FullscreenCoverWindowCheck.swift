import AppKit

@main
struct FullscreenCoverWindowCheck {
    static func main() {
        let first = FullscreenCoverWindow.ScreenGeometry(id: 1, frame: CGRect(x: 0, y: 0, width: 1000, height: 800))
        let second = FullscreenCoverWindow.ScreenGeometry(id: 2, frame: CGRect(x: 1000, y: 100, width: 1200, height: 900))
        let size = CGSize(width: 240, height: 48)
        let moved = FullscreenCoverWindow.layout(screens: [first, second], preferred: 2, fallback: 1, size: size)
        precondition(moved?.id == 2 && moved?.rect == CGRect(x: 1480, y: 226, width: 240, height: 48))
        let removed = FullscreenCoverWindow.layout(screens: [first], preferred: 2, fallback: 1, size: size)
        precondition(removed?.id == 1 && removed?.rect == CGRect(x: 380, y: 376, width: 240, height: 48))
        print("screen layout checks passed")
    }
}
