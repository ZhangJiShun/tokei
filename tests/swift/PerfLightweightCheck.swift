import AppKit
import Foundation

private enum PerfCheckError: Error {
    case failed(String)
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw PerfCheckError.failed(message) }
}

@main
struct PerfLightweightCheck {
    static func main() throws {
        let fm = FileManager.default
        let dir = NSTemporaryDirectory() + "tokei-perf-check-\(UUID().uuidString)"
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: dir) }

        // 1. POSIX listDirectory filters dot entries & lists real files
        let walPath = dir + "/session.db-wal"
        fm.createFile(atPath: walPath, contents: Data(repeating: 1, count: 64))
        fm.createFile(atPath: dir + "/other.txt", contents: Data("x".utf8))
        let listed = Set(ActivityWatcher.listDirectory(dir))
        try check(!listed.contains(".") && !listed.contains(".."), "listDirectory must skip dot entries")
        try check(listed.contains("session.db-wal") && listed.contains("other.txt"),
                  "listDirectory must return directory entries")

        // 2. ActivityWatcher.pollTools detects WAL growth via listDirectory
        var filter = WALWriteFilter()
        let roots = [ActivityLogLocations.Root(path: dir, tool: .antigravity)]
        let initial = ActivityWatcher.pollTools(roots: roots, filter: &filter, primed: false, stampOf: ActivityWatcher.fileStamp)
        try check(initial.isEmpty, "initial baseline poll should report no writes")
        try Data(repeating: 2, count: 256).write(to: URL(fileURLWithPath: walPath))
        let grown = ActivityWatcher.pollTools(roots: roots, filter: &filter, primed: true, stampOf: ActivityWatcher.fileStamp)
        try check(grown == [.antigravity], "WAL growth must trigger antigravity activity")

        // 3. ToolIcons rasterized bitmaps never retain 1024px representations
        let huge = NSImage(size: NSSize(width: 1024, height: 1024))
        let bigRep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 1024,
            pixelsHigh: 1024,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        huge.addRepresentation(bigRep)
        let small = ToolIcons.rasterizedPreviewForTest(huge)
        let maxPx = small.representations.map(\.pixelsWide).max() ?? 0
        try check(maxPx > 0 && maxPx <= 128, "ToolIcons output must rasterize down to <= 128px, got \(maxPx)")

        print("perf lightweight swift checks passed")
    }
}
