import Foundation

// 更新安全模块（TokeiUpdateSecurity，除采集脚本安装器外的全部文件）的检查：
// 版本号、仓库名、地址白名单、发布信息、校验和、shell 转义，
// 以及用真实磁盘映像跑换包脚本（正常替换、签名后被改过的包、替身链接冒充的包）。

private struct Failure: Error, CustomStringConvertible {
    let description: String
}

private func expect(_ ok: @autoclosure () throws -> Bool, _ what: String) throws {
    if !(try ok()) { throw Failure(description: what) }
}

private func url(_ text: String) throws -> URL {
    guard let made = URL(string: text) else { throw Failure(description: "测试地址写错了：\(text)") }
    return made
}

private let repo = "ZhangJiShun/tokei"
private let releases = "https://github.com/ZhangJiShun/tokei/releases/download"
private let hex = String(repeating: "c", count: 64)

/// GitHub「最新发布」接口的一份样例；`asset` 里的字段可以逐个改。
private func latest(tag: String = "v2.0.5", extra: [String: Any] = [:], asset: [String: Any?] = [:]) -> [String: Any] {
    var image: [String: Any] = [
        "name": "Tokei.dmg",
        "state": "uploaded",
        "browser_download_url": "\(releases)/\(tag)/Tokei.dmg",
        "digest": "sha256:\(hex.uppercased())",
    ]
    for (key, value) in asset { image[key] = value }
    var json: [String: Any] = [
        "tag_name": tag,
        "draft": false,
        "prerelease": false,
        "url": "https://api.github.com/repos/ZhangJiShun/tokei/releases/1",
        "assets": [image, ["name": "tokei-collector.pyz", "browser_download_url": "\(releases)/\(tag)/tokei-collector.pyz"]],
    ]
    for (key, value) in extra { json[key] = value }
    return json
}

@main private enum UpdaterSecurityCheck {
    static func main() throws -> Void {
        try versions()
        try repositories()
        try hosts()
        try releaseAssets()
        try releaseInfo()
        try outcomes()
        try digests()
        try quoting()
        try handoff()
        print("Updater security checks passed")
    }

    // MARK: 版本号

    private static func versions() throws {
        for (remote, local, why) in [
            ("v1.0.15", "v1.0.14", "补丁号更大"),
            ("v1.1", "v1.0.99", "段数不同也能比"),
            ("v2.0.0", "v1.0.60.10", "自己的 2.x 盖过沿用下来的旧编号"),
            ("V2.0.1", "2.0.0", "大写 V、没有 v 都认"),
        ] {
            try expect(UpdateSecurity.isNewerVersion(remote, than: local), why)
        }
        for (remote, local, why) in [
            ("v1.0.14", "v1.0.14", "相同版本不算更新"),
            ("v1.0", "v1.0.0", "补 0 后相同不算更新"),
            ("v1.0.13", "v1.0.14", "更旧的不算更新"),
            ("not-a-version", "v1.0.14", "读不懂的远端版本不算更新"),
            ("v9.0.0", "garbage", "读不懂的本机版本也不算更新"),
            ("v+3.0.0", "v2.0.0", "带正号的段不认"),
            ("v-1.0.0", "v-2.0.0", "带负号的段不认"),
            ("v3..0", "v2.0.0", "空段不认"),
            ("v", "v0", "只有前缀不认"),
            ("v３.0.0", "v2.0.0", "全角数字不认"),
        ] {
            try expect(!UpdateSecurity.isNewerVersion(remote, than: local), why)
        }
        try expect(ReleaseVersion(" v2.0.1\n")?.parts == [2, 0, 1], "首尾空白去掉后解析")
        try expect(ReleaseVersion("1.0") == ReleaseVersion("1.0.0"), "补 0 后相等")
    }

    // MARK: 仓库名

    private static func repositories() throws {
        let fallback = "fallback/repo"
        try expect(UpdateSecurity.repository("Someone/my-fork_2.x", fallback: fallback) == "Someone/my-fork_2.x", "合格的仓库名原样用")
        for bad in [nil, "", "justone", "a/b/c", "../x", "a/..", "a b/c", "a/b?c", "ａ/b", "a/b\n", "/b", "a/"] {
            try expect(UpdateSecurity.repository(bad, fallback: fallback) == fallback, "不合格的仓库名退回默认：\(String(describing: bad))")
        }
        try expect(UpdateSecurity.latestReleaseAPI(repo: repo)
                   == (try url("https://api.github.com/repos/ZhangJiShun/tokei/releases/latest")), "接口地址指向本仓库的最新正式发布")
    }

    // MARK: 地址白名单

    private static func hosts() throws {
        try expect(UpdateSecurity.isAllowedMetadataURL(try url("https://api.github.com/repos/ZhangJiShun/tokei/releases/latest")),
                   "GitHub 接口地址放行")
        try expect(UpdateSecurity.isAllowedMetadataURL(try url("https://API.GitHub.com/repositories/1/releases/latest")),
                   "主机名不分大小写")
        try expect(UpdateSecurity.isAllowedDownloadResponseURL(
            try url("https://release-assets.githubusercontent.com/github-production-release-asset/file")), "GitHub 发布文件域名放行")
        try expect(!UpdateSecurity.isAllowedDownloadSourceURL(
            try url("https://release-assets.githubusercontent.com/github-production-release-asset/file")), "下载不能直接从跳转域名开始")
        for (address, reason) in [
            ("https://dl.lanshuagent.com/tokei/Tokei-v1.0.14.dmg", "旧的上游镜像"),
            ("http://github.com/ZhangJiShun/tokei/releases/download/v2.0.0/Tokei.dmg", "明文 HTTP"),
            ("https://github.com.evil.example/Tokei.dmg", "长得像的子域名"),
            ("https://github.com@evil.example/Tokei.dmg", "用账号部分冒充主机"),
            ("https://user:pass@github.com/ZhangJiShun/tokei/Tokei.dmg", "带账号密码"),
            ("https://github.com:444/ZhangJiShun/tokei/Tokei.dmg", "非默认端口"),
            ("https://github.com/ZhangJiShun/tokei/Tokei.dmg#x", "带片段"),
        ] {
            try expect(!UpdateSecurity.isAllowedDownloadSourceURL(try url(address)), "应拒绝：\(reason)")
            try expect(!UpdateSecurity.isAllowedDownloadResponseURL(try url(address)), "跳转也应拒绝：\(reason)")
        }
        try expect(!UpdateSecurity.isAllowedMetadataURL(try url("https://dl.lanshuagent.com/tokei/latest.json")), "应拒绝：旧的上游版本信息地址")
        try expect(!UpdateSecurity.isAllowedMetadataURL(try url("https://github.com/ZhangJiShun/tokei/releases/latest")),
                   "版本信息只认接口域名")
    }

    private static func releaseAssets() throws {
        let good = try url("\(releases)/v2.0.5/Tokei.dmg")
        try expect(UpdateSecurity.isReleaseAsset(good, repo: repo), "本仓库发布页下的 dmg 放行")
        try expect(UpdateSecurity.isReleaseAsset(good, repo: repo, tag: "v2.0.5"), "标签对得上放行")
        try expect(UpdateSecurity.isReleaseAsset(good, repo: "zhangjishun/TOKEI"), "仓库名不分大小写")
        try expect(UpdateSecurity.isReleaseAsset(try url("https://github.com:443/ZhangJiShun/tokei/releases/download/v2.0.5/Tokei.dmg"),
                                                 repo: repo), "写明默认端口 443 照样放行")
        for (address, reason) in [
            ("https://github.com/someone-else/tokei/releases/download/v2.0.5/Tokei.dmg", "别人的仓库"),
            ("https://github.com/cclank/tokei/releases/download/v2.0.5/Tokei.dmg", "上游仓库"),
            ("https://github.com/ZhangJiShun/tokei/releases/download/v2.0.5/Tokei.zip", "不是 dmg"),
            ("https://github.com/ZhangJiShun/tokei/releases/download/v2.0.5/x/Tokei.dmg", "多一层路径"),
            ("https://github.com/ZhangJiShun/tokei/raw/main/Tokei.dmg", "不在发布页下"),
            ("https://github.com/ZhangJiShun/tokei/releases/download/v2.0.5/Tokei.dmg?x=1", "带查询串"),
            ("https://github.com/ZhangJiShun/tokei/releases/download/../../evil/Tokei.dmg", "路径里有 .."),
            ("http://github.com/ZhangJiShun/tokei/releases/download/v2.0.5/Tokei.dmg", "明文 HTTP"),
            ("https://github.com/ZhangJiShun/tokei/releases/download/v2.0.5/a%2F..%2Fb.dmg", "百分号编码藏斜杠"),
            ("https://github.com/ZhangJiShun/tokei/releases/download/v2.0.5/Tokei%2Edmg", "百分号编码的文件名"),
            ("https://github.com/ZhangJiShun/tokei/releases/download/v2.0.5/Tokei.dmg?", "空查询串"),
            ("https://github.com./ZhangJiShun/tokei/releases/download/v2.0.5/Tokei.dmg", "主机名结尾带点"),
        ] {
            try expect(!UpdateSecurity.isReleaseAsset(try url(address), repo: repo), "安装包地址应拒绝：\(reason)")
        }
        try expect(!UpdateSecurity.isReleaseAsset(good, repo: repo, tag: "v2.0.6"), "标签对不上应拒绝")
    }

    // MARK: 发布信息

    private static func releaseInfo() throws {
        guard let release = UpdateSecurity.validatedRelease(from: latest(), repo: repo) else {
            throw Failure(description: "GitHub 接口原样的发布信息应能解析")
        }
        try expect(release.tag == "v2.0.5", "标签原样保留")
        try expect(release.downloadURL == (try url("\(releases)/v2.0.5/Tokei.dmg")), "取 dmg 资源的地址，不取接口地址或别的资源")
        try expect(release.sha256 == hex, "校验和统一成小写、去掉前缀")

        let refused: [([String: Any], String)] = [
            (["version": "v2.0.5", "download_url": "\(releases)/v2.0.5/Tokei.dmg", "sha256": hex], "不认非 GitHub 接口的扁平格式"),
            (latest(asset: ["digest": nil]), "缺校验和"),
            (latest(asset: ["digest": hex]), "校验和没有 sha256: 前缀"),
            (latest(asset: ["digest": "sha512:\(hex)"]), "别的算法"),
            (latest(asset: ["digest": "sha256:\(hex.dropLast())"]), "校验和位数不对"),
            (latest(asset: ["browser_download_url": "https://evil.example/v2.0.5/Tokei.dmg"]), "不在白名单的下载域名"),
            (latest(asset: ["browser_download_url": "https://github.com/someone-else/tokei/releases/download/v2.0.5/Tokei.dmg"]), "别人仓库的安装包"),
            (latest(asset: ["browser_download_url": "\(releases)/v1.0.0/Tokei.dmg"]), "安装包挂在别的标签下"),
            (latest(asset: ["state": "starter"]), "还没上传完的资源"),
            (latest(asset: ["state": nil]), "没写上传状态的资源"),
            (latest(extra: ["draft": true]), "草稿"),
            (latest(extra: ["prerelease": true]), "预发布"),
            (latest(extra: ["assets": [] as [[String: Any]]]), "没有安装包"),
            (latest(extra: ["tag_name": "  "]), "空标签"),
        ]
        for (json, reason) in refused {
            try expect(UpdateSecurity.validatedRelease(from: json, repo: repo) == nil, "发布信息应拒绝：\(reason)")
        }
        var twoImages = latest()
        let images = (twoImages["assets"] as? [[String: Any]] ?? []).filter { ($0["name"] as? String) == "Tokei.dmg" }
        twoImages["assets"] = images + [["name": "Tokei-arm64.dmg", "state": "uploaded",
                                         "browser_download_url": "\(releases)/v2.0.5/Tokei-arm64.dmg",
                                         "digest": "sha256:\(hex)"]]
        try expect(UpdateSecurity.validatedRelease(from: twoImages, repo: repo) == nil, "多个 dmg 不知道装哪个，应拒绝")
    }

    private static func outcomes() throws {
        let release = UpdateRelease(tag: "v2.0.5", downloadURL: try url("\(releases)/v2.0.5/Tokei.dmg"), sha256: hex)
        try expect(UpdateSecurity.evaluate(latest: latest(), currentVersion: "v2.0.0", repo: repo) == .newer(release), "有新版本")
        try expect(UpdateSecurity.evaluate(latest: latest(), currentVersion: "v2.0.5", repo: repo) == .upToDate, "同版本是最新")
        try expect(UpdateSecurity.evaluate(latest: latest(), currentVersion: "v3.0.0", repo: repo) == .upToDate, "比本机旧的发布忽略")
        try expect(UpdateSecurity.evaluate(latest: latest(tag: "oops"), currentVersion: "v2.0.0", repo: repo) == .upToDate,
                   "读不懂的标签不算更新")
        try expect(UpdateSecurity.evaluate(latest: latest(asset: ["digest": nil]), currentVersion: "v2.0.0", repo: repo)
                   == .incomplete(tag: "v2.0.5"), "新版本缺校验和：报不完整，不给装")
        try expect(UpdateSecurity.evaluate(latest: ["message": "Not Found"], currentVersion: "v2.0.0", repo: repo) == nil,
                   "没有标签的返回当作没读到")
    }

    // MARK: 校验和

    private static func digests() throws {
        try expect(UpdateSecurity.assetDigest(" SHA256:\(hex.uppercased()) ") == hex, "大小写、首尾空白都容忍")
        for bad in [nil, "", "sha256:", "sha256:not-a-digest", hex, "sha256:\(hex)0", "sha256:" + String(repeating: "g", count: 64),
                    "sha256:" + String(repeating: "1\u{301}", count: 64)] {
            try expect(UpdateSecurity.assetDigest(bad) == nil, "格式不对的校验和应拒绝：\(String(describing: bad))")
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tokei-digest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("abc".utf8).write(to: file)
        try expect(try UpdateSecurity.sha256(of: file) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                   "文件 SHA-256 与标准值一致")
        try Data(count: (1 << 20) + 7).write(to: file)
        try expect(try UpdateSecurity.sha256(of: file).count == 64, "跨块的大文件也能算")
    }

    // MARK: shell 转义

    private static func quoting() throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("tokei-quote-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: marker.path) }
        let samples = [
            "/tmp/a'b $(/usr/bin/touch \(marker.path)) `echo injected` $HOME\nnext",
            // 单引号后面跟组合符号：在 Swift 里和引号算同一个字符，转义时不能漏掉。
            "x'\u{301}; /usr/bin/touch \(marker.path); echo '",
            "",
            "''''",
        ]
        // 唤醒、同步几处用 sh -c，项目页用 zsh：三种 shell 都要原样回显、不执行。
        for shellPath in ["/bin/zsh", "/bin/sh", "/bin/bash"] {
        for value in samples {
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: shellPath)
            shell.arguments = ["-c", "printf '%s' \(ShellEscaping.singleQuoted(value))"]
            let pipe = Pipe()
            shell.standardOutput = pipe
            shell.standardError = FileHandle.nullDevice
            try shell.run()
            let echoed = pipe.fileHandleForReading.readDataToEndOfFile()
            shell.waitUntilExit()
            try expect(shell.terminationStatus == 0, "转义后能被 shell 解析：\(value.debugDescription)")
            try expect(echoed == Data(value.utf8), "转义后原样回显：\(value.debugDescription)")
            try expect(!FileManager.default.fileExists(atPath: marker.path), "值里的命令不被执行：\(shellPath) \(value.debugDescription)")
        }
        }
    }

    // MARK: 换包（真实磁盘映像）

    private static func handoff() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tokei-installer-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        let first = try UpdateInstaller.createWorkspace(in: root)
        let second = try UpdateInstaller.createWorkspace(in: root)
        try expect(first.rootURL != second.rootURL, "每次更新的工作目录唯一")
        let mode = (try fm.attributesOfItem(atPath: first.rootURL.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
        try expect(mode & 0o777 == 0o700, "工作目录只有当前用户能进")
        try expect(!UpdateInstaller.script.contains("/tmp/"), "换包脚本不用共享的固定路径")
        try fm.removeItem(at: second.rootURL)

        let installed = root.appendingPathComponent("Installed Tokei.app", isDirectory: true)
        let args = first.scriptArguments(replacing: installed)
        try expect(args == [first.scriptURL.path, first.dmgURL.path, first.mountURL.path, installed.path,
                            first.rootURL.path, root.appendingPathComponent("Installed Tokei.app.tokei-backup-\(first.identifier)").path],
                   "脚本参数顺序：脚本、安装包、挂载点、App、工作目录、备份（备份在 App 旁边、带编号）")

        // 合法的新版：替换成功，工作目录和备份都清掉。
        try fm.createDirectory(at: installed, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: installed.appendingPathComponent("version.txt"))
        try makeImage(volume: "TokeiTest", under: root.appendingPathComponent("dmg-good"), to: first.dmgURL) { folder in
            try buildSignedApp(at: folder.appendingPathComponent("Tokei.app"), version: "new")
        }
        let good = try runScript(in: first, replacing: installed)
        try expect(good.status == 0, "合法的新版安装成功")
        try expect(good.opened == [installed.path], "装完打开的是装好的新版，只打开一次")
        try expect(try version(of: installed) == "new", "新版拷了进去")
        try expect(!fm.fileExists(atPath: first.rootURL.path), "装完清掉工作目录")
        try expect(!fm.fileExists(atPath: first.backupURL(for: installed).path), "成功后删掉备份")

        // 签名之后被改过的包：拒绝，已装版本原样保留，工作目录清掉。
        let tampered = try UpdateInstaller.createWorkspace(in: root)
        try makeImage(volume: "TokeiTamperTest", under: root.appendingPathComponent("dmg-tampered"), to: tampered.dmgURL) { folder in
            let app = folder.appendingPathComponent("Tokei.app")
            try buildSignedApp(at: app, version: "tampered")
            try Data("modified after signing".utf8).write(to: app.appendingPathComponent("Contents/Resources/version.txt"))
        }
        let refused = try runScript(in: tampered, replacing: installed)
        try expect(refused.status != 0, "被篡改的包必须拒绝")
        try expect(refused.opened == [installed.path], "拒绝后把原来那个版本重新打开")
        try expect(try version(of: installed) == "new", "拒绝后已装版本不变")
        try expect(!fm.fileExists(atPath: tampered.rootURL.path), "拒绝后也清掉工作目录")

        // 映像里的 Tokei.app 是替身链接，指向磁盘上别处一个签名完好的 App：必须拒绝。
        // 不拒绝的话链接本身会被拷成「已装的 App」，以后打开的是映像作者指定的任意位置。
        let elsewhere = root.appendingPathComponent("elsewhere/Real.app", isDirectory: true)
        try buildSignedApp(at: elsewhere, version: "linked")
        let disguised = try UpdateInstaller.createWorkspace(in: root)
        try makeImage(volume: "TokeiLinkTest", under: root.appendingPathComponent("dmg-link"), to: disguised.dmgURL) { folder in
            try fm.createSymbolicLink(atPath: folder.appendingPathComponent("Tokei.app").path, withDestinationPath: elsewhere.path)
        }
        try expect(try runScript(in: disguised, replacing: installed).status != 0, "替身链接冒充的包必须拒绝")
        try expect(try version(of: installed) == "new", "拒绝后已装版本不变")
        var isFolder: ObjCBool = false
        let link = try? fm.destinationOfSymbolicLink(atPath: installed.path)
        try expect(link == nil && fm.fileExists(atPath: installed.path, isDirectory: &isFolder) && isFolder.boolValue,
                   "已装的仍是真目录，不是链接")

        try lockedBackup(root: root)
        try renameMigration(root: root)
    }

    /// 过渡迁移：旧位置 `Tokei.app` 安装含 `TokenGlass.app` 的磁盘映像时，应原地换成 `TokenGlass.app`；
    /// 若新包校验失败，不能留下半装的 `TokenGlass.app`，必须完整还原并重启旧 `Tokei.app`。
    private static func renameMigration(root: URL) throws {
        let fm = FileManager.default
        let dir = root.appendingPathComponent("rename-migration", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let legacyApp = dir.appendingPathComponent("Tokei.app", isDirectory: true)
        let migratedApp = dir.appendingPathComponent("TokenGlass.app", isDirectory: true)
        try fm.createDirectory(at: legacyApp, withIntermediateDirectories: true)
        try Data("legacy".utf8).write(to: legacyApp.appendingPathComponent("version.txt"))

        let bad = try UpdateInstaller.createWorkspace(in: root)
        try makeImage(volume: "TokenGlassBadTest", under: root.appendingPathComponent("dmg-rename-bad"), to: bad.dmgURL) { folder in
            let app = folder.appendingPathComponent("TokenGlass.app")
            try buildSignedApp(at: app, version: "bad-new", bundleName: "TokenGlass", executable: "TokenGlass")
            try Data("tampered".utf8).write(to: app.appendingPathComponent("Contents/Resources/version.txt"))
        }
        let badResult = try runScript(in: bad, replacing: legacyApp)
        try expect(badResult.status != 0, "改名升级时被篡改的 TokenGlass.app 必须拒绝")
        try expect(badResult.opened == [legacyApp.path], "拒绝后重新打开原 Tokei.app")
        try expect(!fm.fileExists(atPath: migratedApp.path), "拒绝后不应残留 TokenGlass.app")
        try expect(try String(contentsOf: legacyApp.appendingPathComponent("version.txt"), encoding: .utf8) == "legacy",
                   "拒绝后原 Tokei.app 完整保留")

        let good = try UpdateInstaller.createWorkspace(in: root)
        try makeImage(volume: "TokenGlassGoodTest", under: root.appendingPathComponent("dmg-rename-good"), to: good.dmgURL) { folder in
            try buildSignedApp(at: folder.appendingPathComponent("TokenGlass.app"),
                               version: "2.1.0", bundleName: "TokenGlass", executable: "TokenGlass")
        }
        let goodResult = try runScript(in: good, replacing: legacyApp)
        try expect(goodResult.status == 0, "Tokei.app 平滑升级到 TokenGlass.app 成功")
        try expect(goodResult.opened == [migratedApp.path], "升级后打开的是新路径 TokenGlass.app")
        try expect(!fm.fileExists(atPath: legacyApp.path), "升级后旧 Tokei.app 已移除")
        try expect(try version(of: migratedApp) == "2.1.0", "新 TokenGlass.app 内容已拷入")
        try expect(!fm.fileExists(atPath: good.rootURL.path), "升级后清掉工作目录")
        try expect(!fm.fileExists(atPath: good.backupURL(for: legacyApp).path), "升级后删掉旧版备份")
    }

    /// 新版已经打开、只剩删备份时删不掉（备份里有锁定的文件）：新版必须留着，不能因此回滚成删了一半的旧版。
    private static func lockedBackup(root: URL) throws {
        let fm = FileManager.default
        let installed = root.appendingPathComponent("Locked Tokei.app", isDirectory: true)
        try fm.createDirectory(at: installed, withIntermediateDirectories: true)
        let pinned = installed.appendingPathComponent("pinned.txt")
        try Data("old".utf8).write(to: pinned)
        try expect(try run("/usr/bin/chflags", ["uchg", pinned.path]) == 0, "测试用锁定文件能设上")
        let space = try UpdateInstaller.createWorkspace(in: root)
        defer { _ = try? run("/usr/bin/chflags", ["-R", "nouchg", root.path]) }
        try makeImage(volume: "TokeiLockTest", under: root.appendingPathComponent("dmg-lock"), to: space.dmgURL) { folder in
            try buildSignedApp(at: folder.appendingPathComponent("Tokei.app"), version: "fresh")
        }
        let locked = try runScript(in: space, replacing: installed)
        try expect(locked.status == 0, "删不掉备份不算安装失败")
        try expect(locked.opened == [installed.path], "删不掉备份时只打开一次新版，不再回头打开旧版")
        try expect(try version(of: installed) == "fresh", "删不掉备份时新版仍在原处")
    }

    private static func version(of app: URL) throws -> String {
        try String(contentsOf: app.appendingPathComponent("Contents/Resources/version.txt"), encoding: .utf8)
    }

    /// 测试用假 App 的包名。不能用正式的 com.tokei.app：系统会按包名把「打开」解析到 /Applications 里的正式版。
    private static let testBundleID = "com.tokei.app.updater-test"

    /// 跑换包脚本的测试副本：包名换成测试专用的，「打开 App」换成只记一笔的替身，测试绝不拉起任何 App。
    /// 返回退出码和脚本想打开的 App 路径（按顺序）。
    private static func runScript(in workspace: UpdateWorkspace, replacing app: URL) throws -> (status: Int32, opened: [String]) {
        let fm = FileManager.default
        try UpdateInstaller.writeScript(into: workspace)
        let mode = (try fm.attributesOfItem(atPath: workspace.scriptURL.path)[.posixPermissions] as? NSNumber)?.intValue
        try expect(mode.map { $0 & 0o777 } == 0o700, "换包脚本只有当前用户能读写执行")

        let helpers = workspace.rootURL.deletingLastPathComponent()
            .appendingPathComponent("open-stub-\(workspace.identifier)", isDirectory: true)
        try fm.createDirectory(at: helpers, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: helpers) }
        let log = helpers.appendingPathComponent("opened.log")
        let stub = helpers.appendingPathComponent("open")
        try Data("#!/bin/bash\n[ \"$1\" = -n ] || exit 9\nprintf '%s\\n' \"$2\" >> \(ShellEscaping.singleQuoted(log.path))\n".utf8)
            .write(to: stub)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)

        let original = UpdateInstaller.script
        try expect(original.components(separatedBy: "/usr/bin/open -n ").count - 1 == 2, "换包脚本里打开 App 的地方是两处")
        try expect(original.components(separatedBy: "\"com.tokei.app\"").count - 1 == 1, "换包脚本只在一处核对包名")
        let testCopy = original
            .replacingOccurrences(of: "/usr/bin/open -n ", with: ShellEscaping.singleQuoted(stub.path) + " -n ")
            .replacingOccurrences(of: "\"com.tokei.app\"", with: "\"\(testBundleID)\"")
        try expect(!testCopy.contains("/usr/bin/open"), "测试副本里不再有真的打开命令")
        try fm.removeItem(at: workspace.scriptURL)
        try Data(testCopy.utf8).write(to: workspace.scriptURL)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: workspace.scriptURL.path)

        let status = try run("/bin/bash", workspace.scriptArguments(replacing: app))
        let opened = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        return (status, opened)
    }

    /// 在 folder 里摆好内容，打成只读压缩磁盘映像。
    private static func makeImage(volume: String, under folder: URL, to image: URL, fill: (URL) throws -> Void) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try fill(folder)
        let made = try run("/usr/bin/hdiutil", ["create", "-volname", volume, "-srcfolder", folder.path,
                                                "-ov", "-format", "UDZO", image.path])
        try expect(made == 0, "测试用磁盘映像能创建：\(volume)")
    }

    private static func buildSignedApp(at app: URL, version: String,
                                       bundleName: String = "Tokei", executable: String = "Tokei") throws {
        let fm = FileManager.default
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)

        let source = app.deletingLastPathComponent().appendingPathComponent("tokei-test-main-\(UUID().uuidString).c")
        defer { try? fm.removeItem(at: source) }
        try Data("#include <unistd.h>\nint main(void) { sleep(2); return 0; }\n".utf8).write(to: source)
        let binary = macOS.appendingPathComponent(executable)
        try expect(try run("/usr/bin/xcrun", ["clang", source.path, "-o", binary.path]) == 0, "测试用可执行文件能编译")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try Data(version.utf8).write(to: resources.appendingPathComponent("version.txt"))

        let info: [String: Any] = [
            "CFBundleName": bundleName, "CFBundleIdentifier": testBundleID, "CFBundleExecutable": executable,
            "CFBundlePackageType": "APPL", "CFBundleVersion": "1.0.0", "CFBundleShortVersionString": "1.0.0",
            "LSUIElement": true,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try expect(try run("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", app.path]) == 0, "测试用 App 能做临时签名")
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
