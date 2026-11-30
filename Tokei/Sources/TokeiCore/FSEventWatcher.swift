import CoreServices
import Foundation

/// Deep module wrapping CoreServices `FSEventStreamRef` lifecycle and `realpath(3)` resolution.
/// Always stops, invalidates, and releases its stream in `deinit`, preventing dangling C callback pointers.
public final class FSEventWatcher {
    public typealias Handler = (_ paths: [String], _ flags: [FSEventStreamEventFlags]) -> Void

    private var stream: FSEventStreamRef?
    private var handler: Handler?

    public init() {}

    public var isRunning: Bool { stream != nil }

    deinit {
        stop()
    }

    /// Resolves symlinks and `/var` -> `/private/var` aliases to match FSEvents delivered paths.
    public static func canonicalPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    @discardableResult
    public func start(
        paths: [String],
        latency: CFTimeInterval = 0.5,
        noDefer: Bool = false,
        queue: DispatchQueue,
        handler: @escaping Handler
    ) -> Bool {
        stop()
        guard !paths.isEmpty else { return false }
        self.handler = handler

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FSEventWatcher>.fromOpaque(info).takeUnretainedValue()
            let rawPaths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
            let limited = min(count, rawPaths.count)
            let pathsSlice = Array(rawPaths.prefix(limited))
            let flagsSlice = (0..<limited).map { eventFlags[$0] }
            watcher.handler?(pathsSlice, flagsSlice)
        }

        var flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
        if noDefer {
            flags |= UInt32(kFSEventStreamCreateFlagNoDefer)
        }

        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            flags
        ) else {
            self.handler = nil
            return false
        }

        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            self.handler = nil
            return false
        }
        stream = created
        return true
    }

    public func stop() {
        guard let stream else {
            handler = nil
            return
        }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
        handler = nil
    }
}
