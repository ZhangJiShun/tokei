import CryptoKit
import Darwin
import Foundation

/// Single Source of Truth for SHA-256 hex digest formatting across Tokei.
public enum CryptoDigest {
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }
}

/// Outcome of a bounded subprocess execution.
public struct SubprocessResult {
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: Data
    public var timedOut: Bool
    public var launchError: String?
    public var elapsed: TimeInterval

    public init(
        exitCode: Int32,
        stdout: Data,
        stderr: Data,
        timedOut: Bool,
        launchError: String?,
        elapsed: TimeInterval
    ) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.launchError = launchError
        self.elapsed = elapsed
    }

    public var succeeded: Bool { launchError == nil && !timedOut && exitCode == 0 }
    public var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

/// Deep module for safe, deadlock-free subprocess execution with bounded timeouts
/// and SIGTERM -> SIGKILL escalation. Never calls `waitUntilExit()` after a failed `run()`.
public enum SubprocessRunner {
    public static func run(
        executableURL: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        currentDirectoryURL: URL? = nil,
        timeout: TimeInterval = 30,
        mergeStderr: Bool = false,
        discardOutput: Bool = false,
        useUptimeClock: Bool = false,
        gracePeriod: TimeInterval = 2
    ) -> SubprocessResult {
        let startedAt = Date()
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let currentDirectoryURL { process.currentDirectoryURL = currentDirectoryURL }
        process.standardInput = FileHandle.nullDevice

        let outPipe: Pipe? = discardOutput ? nil : Pipe()
        let errPipe: Pipe? = (discardOutput || mergeStderr) ? nil : Pipe()
        if discardOutput {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        } else {
            process.standardOutput = outPipe
            process.standardError = mergeStderr ? outPipe : errPipe
        }

        let exited = DispatchSemaphore(value: 0)
        if !useUptimeClock {
            process.terminationHandler = { _ in exited.signal() }
        }

        do {
            try process.run()
        } catch {
            return SubprocessResult(
                exitCode: -1,
                stdout: Data(),
                stderr: Data(),
                timedOut: false,
                launchError: error.localizedDescription,
                elapsed: Date().timeIntervalSince(startedAt)
            )
        }

        var stdoutData = Data()
        var stderrData = Data()
        let readers = DispatchGroup()
        if let outPipe {
            readers.enter()
            DispatchQueue.global(qos: .utility).async {
                stdoutData = outPipe.fileHandleForReading.readDataToEndOfFile()
                readers.leave()
            }
        }
        if let errPipe {
            readers.enter()
            DispatchQueue.global(qos: .utility).async {
                stderrData = errPipe.fileHandleForReading.readDataToEndOfFile()
                readers.leave()
            }
        }

        var timedOut = false
        if useUptimeClock {
            let deadline = ProcessInfo.processInfo.systemUptime + max(0.1, timeout)
            while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.1)
            }
            if process.isRunning {
                timedOut = true
                terminateWithEscalation(process, gracePeriod: gracePeriod, useUptimeClock: true, exited: nil)
            }
        } else {
            if exited.wait(timeout: .now() + max(0.1, timeout)) == .timedOut {
                timedOut = true
                terminateWithEscalation(process, gracePeriod: gracePeriod, useUptimeClock: false, exited: exited)
            }
        }

        if !timedOut {
            process.waitUntilExit()
        }
        let drainTimedOut = readers.wait(timeout: .now() + 5) == .timedOut
        if drainTimedOut {
            timedOut = true
        }

        return SubprocessResult(
            exitCode: timedOut ? -1 : process.terminationStatus,
            stdout: stdoutData,
            stderr: stderrData,
            timedOut: timedOut,
            launchError: nil,
            elapsed: Date().timeIntervalSince(startedAt)
        )
    }

    private static func terminateWithEscalation(
        _ process: Process,
        gracePeriod: TimeInterval,
        useUptimeClock: Bool,
        exited: DispatchSemaphore?
    ) {
        if process.isRunning {
            process.terminate()
        }
        if useUptimeClock {
            let killDeadline = ProcessInfo.processInfo.systemUptime + max(0.2, gracePeriod)
            while process.isRunning, ProcessInfo.processInfo.systemUptime < killDeadline {
                Thread.sleep(forTimeInterval: 0.1)
            }
        } else if let exited {
            _ = exited.wait(timeout: .now() + max(0.2, gracePeriod))
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            if let exited {
                _ = exited.wait(timeout: .now() + 1)
            }
        }
    }
}
