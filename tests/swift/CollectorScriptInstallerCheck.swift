import Foundation

private struct Mismatch: Error, CustomStringConvertible {
    let description: String
}

private func require(_ ok: Bool, _ label: String) throws {
    guard ok else { throw Mismatch(description: label) }
}

/// 一个临时沙盒：resources 放随 App 打包的采集脚本，用户目录放已装的版本。
private struct Sandbox {
    let root: URL
    let resources: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokei-collector-installer-\(UUID().uuidString)")
        resources = root.appendingPathComponent("resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    func bundle(_ script: String) throws {
        try script.write(to: resources.appendingPathComponent("usage.30s.py"),
                         atomically: true, encoding: .utf8)
    }

    /// 新建一个用户目录，装入给定脚本和版本记录。
    func userDir(_ name: String, script: String, release: String) throws -> URL {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try script.write(to: dir.appendingPathComponent("usage.30s.py"), atomically: true, encoding: .utf8)
        try release.write(to: dir.appendingPathComponent("script.version"), atomically: true, encoding: .utf8)
        return dir
    }

    func sync(_ dir: URL, release: String = "v1.0.38") {
        CollectorScriptInstaller.sync(resourceDir: resources.path, userDir: dir, bundledRelease: release)
    }
}

private func installedScript(_ dir: URL) throws -> String {
    try String(contentsOf: dir.appendingPathComponent("usage.30s.py"), encoding: .utf8)
}

@main
struct CollectorScriptInstallerCheck {
    static func main() throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        let bundled = "# TOKEI_COLLECTOR_REVISION=1\nprint('new parser')\n"
        try box.bundle(bundled)

        try replacesLegacy(box, bundled: bundled)
        try keepsNewerRevision(box)
        try keepsHeaderOnlyFiles(box)
        print("Collector script installer checks passed")
    }

    /// 没有版本号头的老脚本，即便记录的 App 版本很高也要换成随包的新脚本。
    private static func replacesLegacy(_ box: Sandbox, bundled: String) throws {
        let dir = try box.userDir("legacy", script: "print('legacy parser')\n", release: "v1.0.213")
        box.sync(dir)
        try require(try installedScript(dir) == bundled, "老脚本应被替换")
        let recorded = try String(contentsOf: dir.appendingPathComponent("script.version"), encoding: .utf8)
        try require(recorded == "v1.0.38", "版本记录要跟着新脚本走")
    }

    /// 用户目录里的脚本修订号更高时不能降级；版本号头被 4096 字节截断在汉字中间也要能读。
    private static func keepsNewerRevision(_ box: Sandbox) throws {
        let header = "# TOKEI_COLLECTOR_REVISION=2\n# "
        let padding = String(repeating: "x", count: 4095 - header.utf8.count)
        let newer = header + padding + "中文\nprint('future parser')\n"
        let dir = try box.userDir("newer", script: newer, release: "v1.0.39")
        box.sync(dir)
        try require(try installedScript(dir) == newer, "更新的脚本不能被降级")
    }

    /// 只有头部、没有换行或是 CRLF 结尾的文件，修订号也要读得出来。
    private static func keepsHeaderOnlyFiles(_ box: Sandbox) throws {
        for text in ["# TOKEI_COLLECTOR_REVISION=2", "# TOKEI_COLLECTOR_REVISION=2\r\n"] {
            let dir = try box.userDir("header-only", script: text, release: "v1.0.39")
            box.sync(dir)
            try require(try installedScript(dir) == text, "仅头部/CRLF 的修订号应可读")
            try FileManager.default.removeItem(at: dir)
        }
    }
}
