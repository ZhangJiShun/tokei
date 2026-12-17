import Darwin
import Foundation
import CryptoKit

/// Grok Bot 的钥匙串读取放在一个独立的小程序里（TokeiGrokBotHelper），这里负责找到它、确认它可信、必要时装上。
internal enum GrokBotHelperManager {
    /// 当前协议版本。5：所有 macOS 的后台读取都禁止进程交互，已有的授权照旧有效。
    static let requiredProtocolVersion: Int = 5
    /// 已装的辅助程序不低于这个版本就继续用来采集。换新版会让钥匙串重新弹授权框，
    /// 所以不能因为 App 升级就停掉用户授权过的旧版，只在用户主动（重新）授权时换。
    static let minimumProtocolVersion: Int = 1
    /// 1.0.48 官方通用版缺少老系统上的进程级交互保护，按整文件摘要精确认出，其他已授权的助手不受牵连。
    static let unsafeLegacyHelperDigests = Set<String>([
        "1525a5c064142306f108097b68fa2b78" + "5d7215f127e8c6c44fdb55994fc3cc9e",
    ])

    private static let helperName = "TokeiGrokBotHelper"

    /// 解析结果的缓存。进程内只解析一次（临时失败除外），所有读写都在 `stateLock` 里。
    private struct ResolutionState {
        var url: URL?
        var settled = false
        var blocked = false
        /// 已装辅助程序的协议版本；界面据此提示重新授权，主线程上不会为此起进程。
        var installedVersion: Int?
    }
    private static let stateLock = NSLock()
    private static var resolution = ResolutionState()

    private static func withState<T>(_ body: (inout ResolutionState) -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body(&resolution)
    }

    // MARK: - 解析

    internal static func resolvedHelperURL(
        macOSMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
        blockedHelperDigests: Set<String> = GrokBotHelperManager.unsafeLegacyHelperDigests
    ) -> Optional<URL> {
        withState { state in
            if state.settled { return state.url }
            let candidate = installedHelperURL
            let probe = probeVersion(candidate, requireCurrentUserOwner: true)
            state.installedVersion = probe.version
            state.settled = !probe.transientFailure
            guard let version = probe.version, version >= minimumProtocolVersion else {
                // 随 App 打包的那份钥匙串身份不同：只有用户明确授权才装，启动时不去探测。
                state.url = nil
                return nil
            }
            let unsafe = isUnsafe(candidate, version: version, macOSMajorVersion: macOSMajorVersion,
                                  blockedDigests: blockedHelperDigests)
            state.blocked = unsafe
            state.url = unsafe ? nil : candidate
            return state.url
        }
    }

    /// 旧协议（<3）看整文件摘要和是否带了抑制交互的符号；3、4 只在 macOS 26 之前抑制交互；5 起一律安全。
    private static func isUnsafe(_ url: URL, version: Int, macOSMajorVersion: Int,
                                 blockedDigests: Set<String>) -> Bool {
        if version >= 3 { return macOSMajorVersion >= 26 && version < 5 }
        guard let bytes = try? Data(contentsOf: url) else { return true }
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return blockedDigests.contains(digest) || !bytes.carriesKeychainSuppressionSymbol
    }

    /// 命令行 `--grok-bot-resolve-helper`：把解析结果以 JSON 打到标准输出，给外部脚本用。
    internal static func runIfRequested() -> Bool {
        guard Swift.CommandLine.arguments.contains("--grok-bot-resolve-helper") else { return false }
        let helperPath = resolvedHelperURL()?.path
        let blocked = helperPath == nil || isBackgroundAccessBlocked
        let report: [String: Any] = ["helper": helperPath as Any? ?? NSNull(), "blocked": blocked]
        if let json = try? JSONSerialization.data(withJSONObject: report) {
            FileHandle.standardOutput.write(json)
        }
        return true
    }

    static var isBackgroundAccessBlocked: Bool { withState { $0.blocked } }

    /// 已装的辅助程序能用但不是最新：提示用户重新授权一次换成新版。
    internal static var needsReauthorization: Bool {
        withState { $0.blocked || ($0.installedVersion.map { $0 < 2 } ?? false) }
    }

    // MARK: - 安装

    internal static func installIfNeeded() -> URL? {
        let target = installedHelperURL
        func accept() -> URL {
            remember(target)
            return target
        }
        if isCurrentVersion(target, requireCurrentUserOwner: true) { return accept() }
        let source = bundledHelperURLs.first { isCurrentVersion($0, requireCurrentUserOwner: false) }
        guard let source, copyAtomically(from: source, to: target),
              isCurrentVersion(target, requireCurrentUserOwner: true) else { return nil }
        return accept()
    }

    /// 先复制成同目录的临时文件（只有自己能读写执行），再用 rename 一步换上，不会留下半个文件。
    private static func copyAtomically(from source: URL, to destination: URL) -> Bool {
        let fm = FileManager.default
        let folder = destination.deletingLastPathComponent()
        let scratch = folder.appendingPathComponent(".\(helperName).\(UUID().uuidString)")
        let ownerOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        func stage() throws {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: ownerOnly)
            try fm.setAttributes(ownerOnly, ofItemAtPath: folder.path)
            try fm.copyItem(at: source, to: scratch)
            try fm.setAttributes(ownerOnly, ofItemAtPath: scratch.path)
        }
        do { try stage() } catch {
            try? fm.removeItem(at: scratch)
            return false
        }
        if rename(scratch.path, destination.path) == 0 { return true }
        try? fm.removeItem(at: scratch)
        return false
    }

    /// 装好（或确认已是新版）后：缓存成可用，并记下版本。
    private static func remember(_ url: URL) {
        withState { state in
            state.url = url
            state.settled = true
            state.blocked = false
            state.installedVersion = requiredProtocolVersion
        }
    }

    // MARK: - 位置

    private static func overridePath(_ variable: String) -> URL? {
        let raw = ProcessInfo.processInfo.environment[variable] ?? ""
        if raw.isEmpty { return nil }
        return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
    }

    private static var installedHelperURL: URL {
        overridePath("TOKEI_GROK_BOT_PERSISTENT_HELPER") ?? TokeiPaths.grokBotHelperURL
    }

    private static var bundledHelperURLs: Array<URL> {
        if let forced = overridePath("TOKEI_GROK_BOT_BUNDLED_HELPER") { return [forced] }
        var found = [Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(helperName)")]
        if let binary = Bundle.main.executableURL {
            found.append(binary.deletingLastPathComponent().appendingPathComponent(helperName))
        }
        return found
    }

    // MARK: - 探测

    private static func isCurrentVersion(_ url: URL, requireCurrentUserOwner: Bool) -> Bool {
        probeVersion(url, requireCurrentUserOwner: requireCurrentUserOwner).version == requiredProtocolVersion
    }

    /// 文件本身可信（普通文件、别人写不了、属主对、能执行）才去问它的协议版本。
    private static func probeVersion(_ url: URL, requireCurrentUserOwner: Bool)
        -> (version: Int?, transientFailure: Bool) {
        var meta = stat()
        let trusted = lstat(url.path, &meta) == 0
            && (meta.st_mode & S_IFMT) == S_IFREG
            && (meta.st_mode & (S_IWGRP | S_IWOTH)) == 0
            && (!requireCurrentUserOwner || meta.st_uid == geteuid())
            && access(url.path, X_OK) == 0
        return trusted ? askProtocolVersion(of: url) : (nil, false)
    }

    private static func askProtocolVersion(of url: URL) -> (version: Int?, transientFailure: Bool) {
        let run = SubprocessRunner.run(executableURL: url, arguments: ["--grok-bot-helper-version"], timeout: 5)
        if run.launchError != nil || run.timedOut { return (nil, true) }
        guard run.exitCode == 0, run.stdout.count <= 32,
              let text = String(data: run.stdout, encoding: .utf8) else { return (nil, false) }
        return (Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), false)
    }
}

fileprivate extension Data {
    /// 协议 1、2 还不会自报能力，它们的专用桥只有一条钥匙串读取路径：
    /// 没引入这个符号的构建没法压住旧版授权弹窗。重新签名的、或单架构的 1.0.48 助手
    /// 整文件摘要和官方通用版不同，靠这一条也能认出来。
    private static let suppressionSymbol = Data("_SecKeychainSetUserInteractionAllowed\0".utf8)

    var carriesKeychainSuppressionSymbol: Bool {
        self.range(of: Self.suppressionSymbol) != nil
    }
}
