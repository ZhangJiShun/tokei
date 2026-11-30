import Darwin
import Foundation

public enum AtomicFileStoreError: Error {
    case unavailable
}

/// Deep module for private (`0o600`), crash-safe atomic file writes (`O_CREAT|O_EXCL|O_NOFOLLOW`
/// + `fsync` + `rename` + optional parent directory `fsync`).
public enum AtomicFileStore {
    public static func ensurePrivateDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    public static func writePrivate(
        _ data: Data,
        to url: URL,
        createParentDirectory: Bool = true,
        syncDirectory: Bool = true
    ) throws {
        let directory = url.deletingLastPathComponent()
        if createParentDirectory {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
        let temporary = directory.appendingPathComponent(".tokei-" + UUID().uuidString)
        let fd = Darwin.open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw AtomicFileStoreError.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: data)
        guard fsync(fd) == 0 else { throw AtomicFileStoreError.unavailable }
        guard rename(temporary.path, url.path) == 0 else { throw AtomicFileStoreError.unavailable }
        if syncDirectory {
            let folder = Darwin.open(directory.path, O_RDONLY)
            if folder >= 0 {
                defer { close(folder) }
                guard fsync(folder) == 0 else { throw AtomicFileStoreError.unavailable }
            }
        }
    }

    public static func writePrivateJSON<T: Encodable>(
        _ value: T,
        to url: URL,
        outputFormatting: JSONEncoder.OutputFormatting = [],
        syncDirectory: Bool = false
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = outputFormatting
        let data = try encoder.encode(value)
        try writePrivate(data, to: url, syncDirectory: syncDirectory)
    }
}

/// Unified lightweight logging helper: stderr diagnostics + rotating private log files.
public enum TokeiLog {
    private static let lock = NSLock()
    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    public static func error(_ category: String, _ message: String) {
        fputs("Tokei \(category): \(message)\n", stderr)
    }

    public static func timestamp(_ epoch: Int?) -> String {
        guard let epoch, epoch > 0 else { return "-" }
        lock.lock()
        defer { lock.unlock() }
        return timestampFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(epoch)))
    }

    /// Appends a single timestamped line to a private (`0o600`) log file, rotating atomically
    /// to the last `keepLines` lines whenever size exceeds `maxBytes`.
    public static func appendRotating(
        to url: URL,
        message: String,
        now: Int = Int(Date().timeIntervalSince1970),
        maxBytes: UInt64 = 200_000,
        keepLines: Int = 400
    ) {
        let line = "\(timestamp(now)) \(message)\n"
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            let size = handle.offsetInFile
            try? handle.close()
            if size > maxBytes, let text = try? String(contentsOf: url, encoding: .utf8) {
                let kept = text.split(separator: "\n", omittingEmptySubsequences: true)
                    .suffix(keepLines)
                    .joined(separator: "\n") + "\n"
                try? AtomicFileStore.writePrivate(Data(kept.utf8), to: url, syncDirectory: false)
            }
        } else {
            try? AtomicFileStore.writePrivate(Data(line.utf8), to: url, syncDirectory: false)
        }
    }
}
