import Darwin
import Foundation
import CryptoKit

// 辅助程序管理器的检查。不带参数：跑「升级旧版、首次安装、兼容版本不重复替换」的主流程；
// 带一个场景名：只跑那一个「已授权的旧版助手遇到各种情况」的场景（管理器会在进程里缓存解析结果，
// 所以每个场景单独起一个进程）。

private struct CheckFailed: Error { let reason: String }
private func demand(_ ok: @autoclosure () throws -> Bool, _ reason: String) throws {
    if !(try ok()) { throw CheckFailed(reason: reason) }
}

/// 这几个场景里，旧助手不安全，后台不能再用它，必须等用户手动授权升级。
private let unsafeScenarios: Set<String> = ["blocked-v2", "unrecognized-v2", "unsafe-modern-v2", "protocol4-modern"]

private enum Env {
    static let names = ["TOKEI_GROK_BOT_BUNDLED_HELPER", "TOKEI_GROK_BOT_PERSISTENT_HELPER", "TOKEI_GROK_BOT_AUTH_MARKER"]
    static func point(bundled: URL, installed: URL, marker: URL) {
        setenv(names[0], bundled.path, 1)
        setenv(names[1], installed.path, 1)
        setenv(names[2], marker.path, 1)
    }
    static func clear() { names.forEach { unsetenv($0) } }
}

/// 写一个假的辅助程序脚本：回答版本号；被要求验证授权时写下标记文件（用来发现有没有人偷偷碰授权）。
private func makeHelper(at url: URL, tag: String,
                        version: Int = GrokBotHelperManager.requiredProtocolVersion,
                        withLegacySymbol: Bool = true) throws {
    let body = """
    #!/bin/sh
    # \(tag)
    if [ "$1" = "--grok-bot-helper-version" ]; then
      echo \(version)
      exit 0
    fi
    if [ "$1" = "--grok-bot-verify" ]; then
      printf 'ok\\n' > "$TOKEI_GROK_BOT_AUTH_MARKER"
      exit 0
    fi
    exit 2
    """
    var bytes = Data(body.utf8)
    if withLegacySymbol { bytes.append(Data("\n# _SecKeychainSetUserInteractionAllowed\0\n".utf8)) }
    try bytes.write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
}

private func makeParent(of url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
}

@main struct GrokBotHelperManagerCheck {
    static func main() throws -> Void {
        if let scenario = Array(CommandLine.arguments.dropFirst()).first {
            try runScenario(scenario)
        } else {
            try runMainFlow()
        }
        print("grok bot helper manager checks passed")
    }

    // MARK: 主流程

    private static func runMainFlow() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tokei-grok-helper-\(UUID().uuidString)")
        func teardown() {
            Env.clear()
            try? FileManager.default.removeItem(atPath: root.path)
        }
        defer { teardown() }
        try FileManager.default.createDirectory(atPath: root.path, withIntermediateDirectories: true)
        // 先跑升级旧版这一段：管理器会在进程里缓存解析结果。
        try upgradeOlderHelper(in: root.appendingPathComponent("legacy"))
        try freshInstallAndReuse(in: root)
    }

    /// 已授权的旧版助手继续用来采集并提示重新授权；用户点「授权」时才换成新版。
    private static func upgradeOlderHelper(in dir: URL) throws {
        let bundled = dir.appendingPathComponent("BundledHelper")
        let installed = dir.appendingPathComponent("installed/TokeiGrokBotHelper")
        let marker = dir.appendingPathComponent("authorization-marker")
        try makeParent(of: installed)
        try makeHelper(at: bundled, tag: "new")
        try makeHelper(at: installed, tag: "old", version: GrokBotHelperManager.minimumProtocolVersion)
        try Data("ok\n".utf8).write(to: marker)   // 已有的授权标记必须保留，解析时不能再碰钥匙串
        Env.point(bundled: bundled, installed: installed, marker: marker)

        try demand(GrokBotHelperManager.resolvedHelperURL() == installed, "已授权的旧版助手在 App 升级后仍应继续采集")
        try demand(GrokBotHelperManager.needsReauthorization, "旧版助手应提示重新授权")
        try demand(GrokBotHelperManager.installIfNeeded() == installed, "授权时应原地升级助手")
        try demand(try String(contentsOf: installed, encoding: .utf8).contains("# new"), "授权后旧助手应换成随 App 打包的新版")
        try demand(!GrokBotHelperManager.needsReauthorization, "升级后不该再提示")
    }

    /// 首次安装到固定位置；之后 App 升级带来新的打包版，也不替换已兼容、已授权的那份。
    private static func freshInstallAndReuse(in root: URL) throws {
        let bundled = root.appendingPathComponent("BundledHelper")
        let installed = root.appendingPathComponent("installed/TokeiGrokBotHelper")
        let marker = root.appendingPathComponent("authorization-marker")
        try makeHelper(at: bundled, tag: "original")
        try makeParent(of: installed)
        // 固定位置原来是个指向打包版的符号链接：安装要把它换成真实文件。
        try FileManager.default.createSymbolicLink(atPath: installed.path, withDestinationPath: bundled.path)
        Env.point(bundled: bundled, installed: installed, marker: marker)

        try demand(GrokBotHelperManager.installIfNeeded() == installed, "助手应装到固定位置")
        let firstBytes = try Data(contentsOf: installed)
        try demand(firstBytes == (try Data(contentsOf: bundled)), "装好的助手应与打包版一致")
        let mode = (try FileManager.default.attributesOfItem(atPath: installed.path)[.posixPermissions] as? NSNumber)?.intValue
        try demand(mode == 0o700, "装好的助手应只有自己能访问")
        try demand(!FileManager.default.fileExists(atPath: marker.path), "安装可执行文件不能顺带触发后台授权")

        try makeHelper(at: bundled, tag: "replacement")
        try demand(GrokBotHelperManager.installIfNeeded() == installed, "已有的兼容助手应直接复用")
        try demand(try Data(contentsOf: installed) == firstBytes, "App 升级不能替换已授权的兼容助手")
        try demand(GrokBotHelperManager.resolvedHelperURL() == installed, "采集应优先用固定位置的助手")
    }

    // MARK: 单个场景

    private static func runScenario(_ name: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tokei-helper-authorization-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root.path) }
        let installed = root.appendingPathComponent("installed").appendingPathComponent("TokeiGrokBotHelper")
        let bundled = root.appendingPathComponent("bundled").appendingPathComponent("TokeiGrokBotHelper")
        let marker = root.appendingPathComponent("authorized", isDirectory: false)
        try makeParent(of: installed)
        try makeParent(of: bundled)

        let oldVersion = name.hasPrefix("protocol4") ? 4 : name.hasPrefix("protocol5") ? 5 : 2
        let hasSymbol = !["unrecognized-v2", "unsafe-modern-v2"].contains(name)
        try makeHelper(at: installed, tag: "preserved-old", version: oldVersion, withLegacySymbol: hasSymbol)
        try makeHelper(at: bundled, tag: "fixed-current")
        let oldBytes = try Data(contentsOf: installed)
        let consent = Data("existing-authorization\n".utf8)
        try consent.write(to: marker)
        Env.point(bundled: bundled, installed: installed, marker: marker)

        let oldDigest = SHA256.hash(data: oldBytes).map { String(format: "%02x", $0) }.joined()
        let denyList: Set<String> = name == "blocked-v2" ? [oldDigest] : []
        let systemMajor = name.contains("modern") ? 27 : 15
        if name == "missing-helper" {
            try FileManager.default.removeItem(atPath: installed.path)
        } else if name == "invalid-helper" {
            try FileManager.default.setAttributes([FileAttributeKey.posixPermissions: 0o777], ofItemAtPath: installed.path)
        }

        let resolved = GrokBotHelperManager.resolvedHelperURL(macOSMajorVersion: systemMajor, blockedHelperDigests: denyList)

        if name == "missing-helper" || name == "invalid-helper" {
            try demand(resolved == nil, "找不到或不可信的助手，绝不能退回使用 App 包里的那份")
            try demand(try Data(contentsOf: marker) == consent, "助手缺失不能抹掉用户之前的授权")
            return
        }
        try demand(try Data(contentsOf: installed) == oldBytes, "解析助手时不能改动可信助手的内容")
        try demand(try Data(contentsOf: marker) == consent, "已有的授权必须保留")

        if unsafeScenarios.contains(name) {
            try demand(resolved == nil, "已知不安全的助手不能在后台运行")
            try demand(GrokBotHelperManager.isBackgroundAccessBlocked, "此时必须封住采集器的后备路径")
            try demand(GrokBotHelperManager.needsReauthorization, "手动升级的入口要看得见")
            try demand(GrokBotHelperManager.installIfNeeded() == installed, "用户明确授权后应装上修复版助手")
            try demand(try Data(contentsOf: installed) == (try Data(contentsOf: bundled)), "手动升级应使用修复版可执行文件")
            try demand(try Data(contentsOf: marker) == consent, "安装不能悄悄覆盖授权")
            try demand(!GrokBotHelperManager.isBackgroundAccessBlocked, "手动升级后应解除封锁")
            try demand(!GrokBotHelperManager.needsReauthorization, "升级后应不再提示")
        } else {
            try demand(resolved == installed, "安全的已授权助手应继续工作")
            try demand(!GrokBotHelperManager.isBackgroundAccessBlocked, "安全的旧助手不能被封")
            try demand(!GrokBotHelperManager.needsReauthorization, "正常升级不需要重新授权")
        }

        try FileManager.default.removeItem(atPath: marker.path)
        for _ in 1...3 { let _ = GrokBotHelperManager.resolvedHelperURL() }
        try demand(!FileManager.default.fileExists(atPath: marker.path), "后台刷新绝不能去探测授权")
    }
}
