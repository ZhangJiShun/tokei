import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message: message) }
}

@main
struct InfraConcurrencyCheck {
    static func main() throws {
        // 1. CryptoDigest matches canonical SHA-256 hex
        let hash = CryptoDigest.sha256Hex("tokei")
        try expect(hash.count == 64 && hash == hash.lowercased(), "SHA-256 hex must be 64 lowercase chars")
        try expect(hash == CryptoDigest.sha256Hex(Data("tokei".utf8)), "String and Data digest must match")

        // 2. SubprocessRunner: normal execution, launch error safety, and timeout termination
        let echo = SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/echo"),
            arguments: ["hello-tokei"],
            timeout: 5
        )
        try expect(echo.succeeded, "echo must succeed")
        try expect(echo.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) == "hello-tokei", "echo stdout mismatch")

        let missing = SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/nonexistent/tokei-missing-binary"),
            timeout: 5
        )
        try expect(!missing.succeeded && !missing.timedOut && missing.launchError != nil,
                   "missing binary must report launchError without crashing")

        let slow = SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["10"],
            timeout: 0.3,
            gracePeriod: 0.2
        )
        try expect(slow.timedOut && !slow.succeeded, "slow subprocess must time out and terminate")

        // 3. AtomicFileStore writes 0600 atomically & TokeiLog rotates over limit
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokei-infra-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let secretURL = tmpDir.appendingPathComponent("secret.json")
        try AtomicFileStore.writePrivate(Data("{\"ok\":true}".utf8), to: secretURL, syncDirectory: false)
        let attrs = try FileManager.default.attributesOfItem(atPath: secretURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        try expect((perms & 0o777) == 0o600, "AtomicFileStore must write with 0600 permissions, got \(String(perms, radix: 8))")

        let logURL = tmpDir.appendingPathComponent("rot.log")
        for i in 0..<25 {
            TokeiLog.appendRotating(to: logURL, message: "line-\(i)-" + String(repeating: "x", count: 40), now: 1_700_000_000 + i, maxBytes: 400, keepLines: 5)
        }
        let logText = try String(contentsOf: logURL, encoding: .utf8)
        let logLines = logText.split(separator: "\n")
        try expect(logLines.count <= 10, "rotating log must bound line count, got \(logLines.count)")
        try expect(logLines.last?.contains("line-24-") == true, "rotating log must keep latest lines")

        // 4. FSEventWatcher canonicalPath resolves realpath
        let realTmp = FSEventWatcher.canonicalPath(tmpDir.path)
        try expect(!realTmp.isEmpty, "canonicalPath must return non-empty resolved path")
        let varTmp = FSEventWatcher.canonicalPath("/var/tmp")
        let privateVarTmp = FSEventWatcher.canonicalPath("/private/var/tmp")
        try expect(
            varTmp == privateVarTmp && varTmp.hasPrefix("/private/var"),
            "canonicalPath must resolve /var symlink to /private/var, got \(varTmp)"
        )

        print("infra concurrency checks passed")
    }
}
