import Foundation

// 更新安全模块的检查：地址白名单、发布信息解析、版本比较、校验和、shell 转义，
// 以及用真实磁盘映像跑一遍安装脚本（成功替换、遇到被篡改的包时保留旧版）。

private struct Failure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ ok: @autoclosure () throws -> Bool, _ what: String) throws {
    if !(try ok()) { throw Failure(description: what) }
}

private func link(_ text: String) throws -> URL {
    guard let u = URL(string: text) else { throw Failure(description: "测试用的地址写错了：\(text)") }
    return u
}

private let tokeiDMG = "https://github.com/ZhangJiShun/tokei/releases/download"
private let sampleDigest = String(repeating: "a", count: 64)

@main
private enum UpdaterSecurityCheck {
    static func main() throws {
        try workspaceAndInstaller()
        try shellQuoting()
        try versionOrdering()
        try urlAllowList()
        try releaseParsing()
        try digests()
        print("Updater security checks passed")
    }

    // MARK: 地址白名单

    private static func urlAllowList() throws {
        try check(UpdateSecurity.isAllowedMetadataURL(
            try link("https://api.github.com/repos/ZhangJiShun/tokei/releases/latest")), "GitHub 接口地址应放行")
        try check(UpdateSecurity.isAllowedDownloadResponseURL(
            try link("https://release-assets.githubusercontent.com/github-production-release-asset/file")),
                  "GitHub 发布文件的跳转域名应放行")

        let refusedDownloads: [(String, String)] = [
            ("https://dl.lanshuagent.com/tokei/Tokei-v1.0.14.dmg", "旧的上游镜像"),
            ("http://github.com/ZhangJiShun/tokei/releases/download/v2.0.0/Tokei.dmg", "明文 HTTP"),
            ("https://github.com.evil.example/Tokei.dmg", "长得像的子域名"),
            ("https://github.com@evil.example/Tokei.dmg", "用账号部分冒充主机"),
            ("https://github.com:444/ZhangJiShun/tokei/Tokei.dmg", "非默认端口"),
        ]
        for (address, reason) in refusedDownloads {
            try check(!UpdateSecurity.isAllowedDownloadSourceURL(try link(address)), "应拒绝：\(reason)")
        }
        try check(!UpdateSecurity.isAllowedMetadataURL(try link("https://dl.lanshuagent.com/tokei/latest.json")),
                  "应拒绝：旧的上游版本信息地址")
    }

    // MARK: 发布信息

    private static func releaseParsing() throws {
        let fromGitHub = UpdateSecurity.validatedRelease(from: [
            "tag_name": "v1.0.14",
            "url": "https://api.github.com/repos/ZhangJiShun/tokei/releases/1",
            "assets": [[
                "name": "Tokei.dmg",
                "browser_download_url": "\(tokeiDMG)/v1.0.14/Tokei.dmg",
                "digest": "sha256:\(sampleDigest.uppercased())",
            ]],
        ])
        guard let release = fromGitHub else { throw Failure(description: "GitHub 格式的发布信息应能解析") }
        try check(release.tag == "v1.0.14", "标签应原样保留")
        try check(release.downloadURL.host == "github.com", "应取安装包资源的地址，而不是接口地址")
        try check(release.sha256 == sampleDigest, "校验和应统一成小写、去掉前缀")

        let flat = UpdateSecurity.validatedRelease(from: [
            "version": "v1.0.14", "download_url": "\(tokeiDMG)/v1.0.14/Tokei.dmg", "sha256": sampleDigest,
        ])
        try check(flat?.sha256 == sampleDigest, "扁平格式（带校验和）应能解析")

        try check(UpdateSecurity.validatedRelease(from: [
            "tag_name": "v1.0.14", "download_url": "\(tokeiDMG)/v1.0.14/Tokei.dmg",
        ]) == nil, "缺校验和必须拒绝")
        try check(UpdateSecurity.validatedRelease(from: [
            "tag_name": "v1.0.14", "download_url": "https://evil.example/Tokei-v1.0.14.dmg", "sha256": sampleDigest,
        ]) == nil, "不在白名单的下载域名必须拒绝")
    }

    // MARK: 版本

    private static func versionOrdering() throws {
        let newer: [(String, String, String)] = [
            ("v1.0.15", "v1.0.14", "补丁号更大"),
            ("v1.1", "v1.0.99", "次版本号更大（段数不同也能比）"),
            ("v2.0.0", "v1.0.60.10", "自己的 2.x 版本要盖过上游沿用下来的旧编号"),
        ]
        for (remote, local, why) in newer {
            try check(UpdateSecurity.isNewerVersion(remote, than: local), why)
        }
        try check(!UpdateSecurity.isNewerVersion("v1.0.14", than: "v1.0.14"), "相同版本不算更新")
        try check(!UpdateSecurity.isNewerVersion("not-a-version", than: "v1.0.14"), "无法解析的版本号不算更新")

        let low = UpdateRelease(tag: "v1.0.15", downloadURL: try link("\(tokeiDMG)/v1.0.15/Tokei.dmg"),
                                sha256: sampleDigest)
        let high = UpdateRelease(tag: "v1.1.0", downloadURL: try link("\(tokeiDMG)/v1.1.0/Tokei.dmg"),
                                 sha256: sampleDigest)
        try check(UpdateSecurity.newestRelease(in: [low, high], newerThan: "v1.0.14") == high, "多个来源里应选最新的")
        try check(UpdateSecurity.newestRelease(in: [low], newerThan: "v2.0.0") == nil, "比本机旧的发布应忽略")
    }

    // MARK: 校验和

    private static func digests() throws {
        try check(UpdateSecurity.normalizedSHA256("sha256:not-a-digest") == nil, "格式不对的校验和应拒绝")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tokei-digest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("abc".utf8).write(to: file)
        try check(try UpdateSecurity.sha256(of: file)
                  == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "文件 SHA-256 应与标准值一致")
    }

    // MARK: shell 转义

    private static func shellQuoting() throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("tokei-quote-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let nasty = "/tmp/a'b $(/usr/bin/touch \(marker.path)) `echo injected` $HOME\nnext"

        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-c", "printf '%s' \(ShellEscaping.singleQuoted(nasty))"]
        let pipe = Pipe()
        shell.standardOutput = pipe
        shell.standardError = FileHandle.nullDevice
        try shell.run()
        let echoed = pipe.fileHandleForReading.readDataToEndOfFile()
        shell.waitUntilExit()

        try check(shell.terminationStatus == 0, "转义后的值应能被 shell 解析")
        try check(String(data: echoed, encoding: .utf8) == nasty, "转义后的值应原样回显")
        try check(!FileManager.default.fileExists(atPath: marker.path), "转义后的值里的命令替换不应被执行")
    }

    // MARK: 安装脚本（真实磁盘映像）

    private static func workspaceAndInstaller() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tokei-installer-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        let first = try UpdateInstaller.createWorkspace(in: root)
        let second = try UpdateInstaller.createWorkspace(in: root)
        try check(first.rootURL != second.rootURL, "每次更新的工作目录应唯一")
        let mode = (try fm.attributesOfItem(atPath: first.rootURL.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
        try check(mode & 0o777 == 0o700, "工作目录只能当前用户访问")
        try check(!UpdateInstaller.script.contains("/tmp/tokei_"), "安装脚本不能用共享的固定路径")
        try fm.removeItem(at: second.rootURL)

        // 合法的新版 → 替换成功，工作目录和备份都清掉。
        let installed = root.appendingPathComponent("Installed Tokei.app", isDirectory: true)
        try fm.createDirectory(at: installed, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: installed.appendingPathComponent("version.txt"))
        try makeImage(of: "new", volume: "TokeiTest", under: root.appendingPathComponent("dmg-good"),
                      to: first.dmgURL, tamper: false)
        let okStatus = try runScript(in: first, replacing: installed)
        try check(okStatus == 0, "合法的新版应安装成功")
        try check(try version(of: installed) == "new", "新版应被拷进去")
        try check(!fm.fileExists(atPath: first.rootURL.path), "安装后应清掉工作目录")
        try check(!fm.fileExists(atPath: first.backupURL(for: installed).path), "成功后应删掉备份")

        // 签名后被改过的包 → 拒绝，已装版本原样保留。
        let bad = try UpdateInstaller.createWorkspace(in: root)
        try makeImage(of: "tampered", volume: "TokeiInvalidTest", under: root.appendingPathComponent("dmg-bad"),
                      to: bad.dmgURL, tamper: true)
        let badStatus = try runScript(in: bad, replacing: installed)
        try check(badStatus != 0, "被篡改的包必须被拒绝")
        try check(try version(of: installed) == "new", "拒绝更新后，已装版本应保持不变")
    }

    private static func version(of app: URL) throws -> String {
        try String(contentsOf: app.appendingPathComponent("Contents/Resources/version.txt"), encoding: .utf8)
    }

    private static func runScript(in space: UpdateWorkspace, replacing app: URL) throws -> Int32 {
        try UpdateInstaller.script.write(to: space.scriptURL, atomically: true, encoding: .utf8)
        return try run("/bin/bash", [space.scriptURL.path, space.dmgURL.path, space.mountURL.path,
                                     app.path, space.rootURL.path, space.backupURL(for: app).path])
    }

    /// 在 folder 下造一个签好名的 Tokei.app，打成只读磁盘映像；tamper 为真时签名之后再改一个文件。
    private static func makeImage(of version: String, volume: String, under folder: URL,
                                  to image: URL, tamper: Bool) throws {
        let app = folder.appendingPathComponent("Tokei.app", isDirectory: true)
        try buildSignedApp(at: app, version: version)
        if tamper {
            try Data("modified after signing".utf8).write(
                to: app.appendingPathComponent("Contents/Resources/version.txt"))
        }
        let made = try run("/usr/bin/hdiutil", ["create", "-volname", volume, "-srcfolder", folder.path,
                                                "-ov", "-format", "UDZO", image.path])
        try check(made == 0, "测试用磁盘映像应能创建：\(volume)")
    }

    private static func buildSignedApp(at app: URL, version: String) throws {
        let fm = FileManager.default
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)

        let source = app.deletingLastPathComponent().appendingPathComponent("tokei-test-main-\(UUID().uuidString).c")
        defer { try? fm.removeItem(at: source) }
        try Data("#include <unistd.h>\nint main(void) { sleep(2); return 0; }\n".utf8).write(to: source)
        let binary = macOS.appendingPathComponent("Tokei")
        try check(try run("/usr/bin/xcrun", ["clang", source.path, "-o", binary.path]) == 0, "测试用可执行文件应能编译")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try Data(version.utf8).write(to: resources.appendingPathComponent("version.txt"))

        let info: [String: Any] = [
            "CFBundleName": "Tokei", "CFBundleIdentifier": "com.tokei.app", "CFBundleExecutable": "Tokei",
            "CFBundlePackageType": "APPL", "CFBundleVersion": "1.0.0", "CFBundleShortVersionString": "1.0.0",
            "LSUIElement": true,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))

        let signer = Process()
        signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signer.arguments = ["--force", "--deep", "--sign", "-", app.path]
        let errors = Pipe()
        signer.standardOutput = FileHandle.nullDevice
        signer.standardError = errors
        try signer.run()
        signer.waitUntilExit()
        let message = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        try check(signer.terminationStatus == 0, "测试用 App 应能做临时签名：\(message)")
    }

    private static func run(_ tool: String, _ arguments: [String]) throws -> Int32 {
        let label = URL(fileURLWithPath: tool).lastPathComponent + " " + (arguments.first ?? "")
        let began = Date()
        FileHandle.standardError.write(Data("[updater integration] start \(label)\n".utf8))
        let task = Process()
        task.executableURL = URL(fileURLWithPath: tool)
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        let took = String(format: "%.2f", Date().timeIntervalSince(began))
        FileHandle.standardError.write(Data(
            "[updater integration] finished \(label): status \(task.terminationStatus), \(took)s\n".utf8))
        return task.terminationStatus
    }
}
