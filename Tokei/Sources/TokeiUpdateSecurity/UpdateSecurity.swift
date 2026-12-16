import CryptoKit
import Foundation

/// 通过校验、可以下载安装的一个发布版本。
public struct UpdateRelease: Equatable, Sendable {
    public let tag: String
    public let downloadURL: URL
    public let sha256: String

    public init(tag: String, downloadURL: URL, sha256: String) {
        self.tag = tag
        self.downloadURL = downloadURL
        self.sha256 = sha256
    }
}

/// 一次更新专用的临时目录和里面的固定文件位置（每次唯一，只有当前用户能进）。
public struct UpdateWorkspace: Equatable, Sendable {
    public let identifier: String
    public let rootURL: URL
    public let dmgURL: URL
    public let mountURL: URL
    public let scriptURL: URL

    /// 旧版 App 在替换期间的备份位置：和 App 同目录，名字带本次更新的编号。
    public func backupURL(for appURL: URL) -> URL {
        let folder = appURL.deletingLastPathComponent()
        return folder.appendingPathComponent("\(appURL.lastPathComponent).tokei-backup-\(identifier)")
    }
}

public enum UpdateInstaller {
    public static func createWorkspace(
        in baseDirectory: URL = FileManager.default.temporaryDirectory,
        fileManager: FileManager = .default
    ) throws -> UpdateWorkspace {
        let identifier = UUID().uuidString.lowercased()
        let root = baseDirectory.appendingPathComponent("tokei-update-\(identifier)", isDirectory: true)
        // 不允许中间目录：同名目录已存在就报错，免得被别人预先放好的目录劫持。
        try fileManager.createDirectory(at: root, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        return UpdateWorkspace(
            identifier: identifier,
            rootURL: root,
            dmgURL: root.appendingPathComponent("Tokei.dmg"),
            mountURL: root.appendingPathComponent("mount", isDirectory: true),
            scriptURL: root.appendingPathComponent("install.sh")
        )
    }

    /// 本 App 退出后由它接手换包。参数依次是：安装包、挂载点、App 路径、工作目录、备份路径。
    /// 顺序：挂载 → 校验新包 → 旧包挪成备份 → 拷入新包 → 再校验 → 卸载 → 启动 → 删备份。
    /// 任何一步失败都把旧包放回原处、清理现场、再把旧版打开。
    public static let script = """
    #!/bin/bash
    set -u

    [ "$#" -eq 5 ] || exit 2
    DMG_PATH="$1"
    MOUNT_DIR="$2"
    APP_PATH="$3"
    WORK_DIR="$4"
    BACKUP_PATH="$5"
    MOUNTED=0
    OLD_MOVED=0

    # 校验一个 App：包名、可执行文件名都对得上，可执行文件存在且可执行，并且签名完整。
    validate_app() {
        local app="$1"
        local info="$app/Contents/Info.plist"
        local id exe
        [ -f "$info" ] || return 1
        id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info" 2>/dev/null) || return 1
        [ "$id" = "com.tokei.app" ] || return 1
        exe=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$info" 2>/dev/null) || return 1
        [ "$exe" = "Tokei" ] || return 1
        [ -f "$app/Contents/MacOS/$exe" ] && [ -x "$app/Contents/MacOS/$exe" ] || return 1
        /usr/bin/codesign --verify --deep --strict "$app" >/dev/null 2>&1
    }

    unmount_image() {
        [ "$MOUNTED" -eq 1 ] || return 0
        /usr/bin/hdiutil detach "$MOUNT_DIR" -quiet >/dev/null 2>&1 || true
        MOUNTED=0
    }

    clean_up() {
        unmount_image
        /bin/rm -rf "$WORK_DIR"
    }

    put_old_app_back() {
        [ "$OLD_MOVED" -eq 1 ] || return 0
        /bin/rm -rf "$APP_PATH"
        /bin/mv "$BACKUP_PATH" "$APP_PATH" >/dev/null 2>&1 || true
        OLD_MOVED=0
    }

    abort() {
        put_old_app_back
        clean_up
        /usr/bin/open -n "$APP_PATH" >/dev/null 2>&1 || true
        exit 1
    }
    trap abort HUP INT TERM

    /bin/sleep 1
    [ -f "$DMG_PATH" ] && [ -d "$APP_PATH" ] || abort
    /bin/mkdir -p "$MOUNT_DIR" || abort
    /usr/bin/hdiutil attach "$DMG_PATH" -nobrowse -quiet -readonly -mountpoint "$MOUNT_DIR" || abort
    MOUNTED=1
    validate_app "$MOUNT_DIR/Tokei.app" || abort

    if [ -e "$BACKUP_PATH" ]; then /bin/rm -rf "$BACKUP_PATH" || abort; fi
    /bin/mv "$APP_PATH" "$BACKUP_PATH" || abort
    OLD_MOVED=1
    /bin/cp -R "$MOUNT_DIR/Tokei.app" "$APP_PATH" || abort
    /usr/bin/xattr -cr "$APP_PATH" >/dev/null 2>&1 || true
    validate_app "$APP_PATH" || abort

    if ! /usr/bin/hdiutil detach "$MOUNT_DIR" -quiet >/dev/null 2>&1; then
        /bin/sleep 1
        /usr/bin/hdiutil detach "$MOUNT_DIR" -quiet -force >/dev/null 2>&1 || abort
    fi
    MOUNTED=0

    /usr/bin/open -n "$APP_PATH" >/dev/null 2>&1 || abort
    /bin/rm -rf "$BACKUP_PATH" || abort
    OLD_MOVED=0
    clean_up
    exit 0
    """
}

public enum ShellEscaping {
    /// 整个值放进单引号；值里自带的单引号写成 '\'' 。拼进 shell 命令时不会被当成语法执行。
    public static func singleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}

public enum UpdateSecurity {
    // 版本信息只从 GitHub 接口取；安装包只能来自 github.com，下载时允许跳到它的发布文件域名。
    private static let metadataHosts: Set<String> = ["api.github.com"]
    private static let downloadSourceHosts: Set<String> = ["github.com"]
    private static let downloadRedirectHosts: Set<String> = ["release-assets.githubusercontent.com"]

    // MARK: 解析发布信息

    public static func releaseTag(from json: [String: Any]) -> String? {
        guard let value = (json["tag_name"] ?? json["version"]) as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 只认纯数字、用点分隔的版本（可带前缀 v）。解析不了的一律不算更新。
    public static func isNewerVersion(_ remote: String, than local: String) -> Bool {
        guard let theirs = numericParts(of: remote), let ours = numericParts(of: local) else { return false }
        let width = max(theirs.count, ours.count)
        func padded(_ list: [Int]) -> [Int] { list + Array(repeating: 0, count: width - list.count) }
        // 缺的段按 0 补齐后从左到右逐段比；元组的字典序比较正好是这个规则。
        for (a, b) in zip(padded(theirs), padded(ours)) where a != b { return a > b }
        return false
    }

    public static func newestRelease(in releases: [UpdateRelease], newerThan localVersion: String) -> UpdateRelease? {
        releases
            .filter { isNewerVersion($0.tag, than: localVersion) }
            .reduce(nil) { best, candidate in
                guard let best else { return candidate }
                return isNewerVersion(candidate.tag, than: best.tag) ? candidate : best
            }
    }

    /// 从接口返回里挑出安装包：必须有标签、地址在白名单内且是 .dmg、带合法的 SHA-256。缺一不可。
    public static func validatedRelease(from json: [String: Any]) -> UpdateRelease? {
        guard let tag = releaseTag(from: json) else { return nil }

        var link: String?
        var checksum: String?
        if let assets = json["assets"] as? [[String: Any]], let dmg = assets.first(where: isDMGAsset) {
            link = dmg["browser_download_url"] as? String
            checksum = (dmg["digest"] ?? dmg["sha256"]) as? String
        } else {
            link = (json["download_url"] ?? json["url"]) as? String
            checksum = (json["sha256"] ?? json["digest"]) as? String
        }

        guard let link, let url = URL(string: link),
              isAllowedDownloadSourceURL(url),
              url.pathExtension.lowercased() == "dmg",
              let digest = normalizedSHA256(checksum) else { return nil }
        return UpdateRelease(tag: tag, downloadURL: url, sha256: digest)
    }

    // MARK: 地址白名单

    public static func isAllowedMetadataURL(_ url: URL) -> Bool {
        isPlainHTTPS(url, onlyFrom: metadataHosts)
    }

    public static func isAllowedDownloadSourceURL(_ url: URL) -> Bool {
        isPlainHTTPS(url, onlyFrom: downloadSourceHosts)
    }

    public static func isAllowedDownloadResponseURL(_ url: URL) -> Bool {
        isPlainHTTPS(url, onlyFrom: downloadSourceHosts.union(downloadRedirectHosts))
    }

    // MARK: 校验和

    /// 接受带不带 `sha256:` 前缀、大小写不限的 64 位十六进制，统一成小写；其余一律 nil。
    public static func normalizedSHA256(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("sha256:") { text.removeFirst("sha256:".count) }
        let isHex: (UInt8) -> Bool = { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
        return text.utf8.count == 64 && text.utf8.allSatisfy(isHex) ? text : nil
    }

    /// 分块读文件算 SHA-256，安装包再大也不会整个读进内存。
    public static func sha256(of fileURL: URL) throws -> String {
        let reader = try FileHandle(forReadingFrom: fileURL)
        defer { try? reader.close() }
        var hash = SHA256()
        while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: 内部

    /// 文件名以 .dmg 结尾，或没有文件名时下载地址的扩展名是 dmg。
    private static func isDMGAsset(_ asset: [String: Any]) -> Bool {
        if let name = asset["name"] as? String, name.lowercased().hasSuffix(".dmg") { return true }
        guard let link = asset["browser_download_url"] as? String, let url = URL(string: link) else { return false }
        return url.pathExtension.lowercased() == "dmg"
    }

    private static func numericParts(of raw: String) -> [Int]? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("v") { text.removeFirst() }
        let pieces = text.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = pieces.compactMap { Int($0) }
        return !pieces.isEmpty && numbers.count == pieces.count ? numbers : nil
    }

    /// https、主机在名单里、没有账号密码和片段、端口只能是默认的 443。
    private static func isPlainHTTPS(_ url: URL, onlyFrom hosts: Set<String>) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https",
              let host = parts.host?.lowercased(), hosts.contains(host) else { return false }
        return parts.user == nil && parts.password == nil && parts.fragment == nil
            && (parts.port == nil || parts.port == 443)
    }
}
