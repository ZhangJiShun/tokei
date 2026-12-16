import CryptoKit
import Foundation

// 更新时信什么、不信什么：查版本只连 GitHub 接口；安装包只认 github.com 上「自己仓库发布页」下面的 .dmg，
// 下载途中只许跳到 GitHub 的发布文件域名；发布信息必须带 GitHub 给的 SHA-256，下载完逐字节核对。

/// 通过全部校验、可以下载安装的一个发布。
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

/// 读完一次「最新发布」接口的结论。
public enum UpdateCheckOutcome: Equatable, Sendable {
    /// 有比本机新的版本，安装包地址、校验和都齐全可信。
    case newer(UpdateRelease)
    /// 发布信息可读，但没有比本机新的。
    case upToDate
    /// 有更新的版本号，可安装包缺了、地址不可信或没有合格的校验和：不能装。
    case incomplete(tag: String)
}

extension UpdateSecurity {
    private static let metadataHost = "api.github.com"
    private static let assetHost = "github.com"
    private static let assetRedirectHosts: Set<String> = ["release-assets.githubusercontent.com"]

    // MARK: 仓库

    /// `owner/name`，两段都只许字母、数字和 `_ . -`，也不许是 `.` 或 `..`。不合格或没给就用 `fallback`。
    public static func repository(_ raw: String?, fallback: String) -> String {
        guard let raw else { return fallback }
        let halves = raw.split(separator: "/", omittingEmptySubsequences: false)
        let isNameByte: (UInt8) -> Bool = { byte in
            (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
                || byte == 0x5F || byte == 0x2E || byte == 0x2D   // _ . -
        }
        let valid = halves.count == 2 && halves.allSatisfy { half in
            !half.isEmpty && half != "." && half != ".." && half.utf8.allSatisfy(isNameByte)
        }
        return valid ? raw : fallback
    }

    /// 某个仓库「最新正式发布」的接口地址。
    public static func latestReleaseAPI(repo: String) -> URL? {
        URL(string: "https://\(metadataHost)/repos/\(repo)/releases/latest")
    }

    // MARK: 地址

    /// 版本信息（含接口自己的跳转）只能来自 api.github.com。
    public static func isAllowedMetadataURL(_ url: URL) -> Bool {
        isBareHTTPS(url, host: { $0 == metadataHost })
    }

    /// 开始下载的地址只能在 github.com。
    public static func isAllowedDownloadSourceURL(_ url: URL) -> Bool {
        isBareHTTPS(url, host: { $0 == assetHost })
    }

    /// 下载途中的跳转和最终落地：github.com 或 GitHub 发布文件域名。
    public static func isAllowedDownloadResponseURL(_ url: URL) -> Bool {
        isBareHTTPS(url, host: { $0 == assetHost || assetRedirectHosts.contains($0) })
    }

    /// 是不是 `https://github.com/<repo>/releases/download/<标签>/<文件>.dmg`；给了 `tag` 时标签那一段也要对上。
    /// 仓库名按 GitHub 的规矩不分大小写，其余逐字比对；不许带查询串和百分号编码。
    public static func isReleaseAsset(_ url: URL, repo: String, tag: String? = nil) -> Bool {
        // 路径里不许有百分号编码：解码后才比对的话，`a%2F..%2Fb.dmg` 这类写法能藏住斜杠和 `..`。
        guard isAllowedDownloadSourceURL(url), url.query == nil,
              let encodedPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              !encodedPath.contains("%") else { return false }
        let segments = url.pathComponents
        let owner = repo.split(separator: "/").map { $0.lowercased() }
        guard segments.count == 7, segments[0] == "/", owner.count == 2,
              segments[1].lowercased() == owner[0], segments[2].lowercased() == owner[1],
              segments[3] == "releases", segments[4] == "download",
              !segments[5].isEmpty, segments[6].lowercased().hasSuffix(".dmg") else { return false }
        return tag.map { $0 == segments[5] } ?? true
    }

    // MARK: 发布信息

    /// 读一次「最新发布」接口的返回。连 `tag_name` 都没有时返回 nil（当作没读到）。
    public static func evaluate(latest json: [String: Any], currentVersion: String, repo: String) -> UpdateCheckOutcome? {
        guard let tag = releaseTag(from: json) else { return nil }
        guard isNewerVersion(tag, than: currentVersion) else { return .upToDate }
        if let release = validatedRelease(from: json, repo: repo) { return .newer(release) }
        return .incomplete(tag: tag)
    }

    /// GitHub 发布的标签（`tag_name`），去掉首尾空白；空的算没有。
    public static func releaseTag(from json: [String: Any]) -> String? {
        guard let raw = json["tag_name"] as? String else { return nil }
        let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return tag.isEmpty ? nil : tag
    }

    /// 只认 GitHub 接口的原样格式：正式发布（不是草稿、不是预发布），恰好一个上传完成的 .dmg，
    /// 地址是本仓库这个标签下的发布文件，并带 `sha256:` 开头的校验和。缺一不可。
    public static func validatedRelease(from json: [String: Any], repo: String) -> UpdateRelease? {
        guard let tag = releaseTag(from: json),
              json["draft"] as? Bool != true, json["prerelease"] as? Bool != true,
              let assets = json["assets"] as? [[String: Any]] else { return nil }
        let images = assets.filter { ($0["name"] as? String)?.lowercased().hasSuffix(".dmg") == true }
        guard images.count == 1, let image = images.first,
              image["state"] as? String == "uploaded",
              let link = image["browser_download_url"] as? String, let url = URL(string: link),
              isReleaseAsset(url, repo: repo, tag: tag),
              let digest = assetDigest(image["digest"] as? String) else { return nil }
        return UpdateRelease(tag: tag, downloadURL: url, sha256: digest)
    }

    // MARK: 校验和

    /// GitHub 资源的 `digest` 字段：必须是 `sha256:` 加 64 位十六进制（大小写不限），统一成小写的 64 位；其余一律 nil。
    public static func assetDigest(_ raw: String?) -> String? {
        let prefix = "sha256:"
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              text.hasPrefix(prefix) else { return nil }
        // 按字节查：只许 ASCII 的 0-9、a-f，组合符号之类一律不算。
        let hex = Array(text.utf8.dropFirst(prefix.utf8.count))
        let isHexDigit: (UInt8) -> Bool = { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
        return hex.count == 64 && hex.allSatisfy(isHexDigit) ? String(decoding: hex, as: UTF8.self) : nil
    }

    /// 文件的 SHA-256（小写十六进制），按 1 MB 一块读，安装包再大也不整个进内存。
    public static func sha256(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var digest = SHA256()
        while true {
            guard let block = try handle.read(upToCount: 1 << 20), !block.isEmpty else { break }
            digest.update(data: block)
        }
        return digest.finalize().reduce(into: "") { text, byte in
            text += String(byte, radix: 16).leftPadded(to: 2)
        }
    }

    // MARK: 内部

    /// 只许 https、默认端口，不许带账号密码和 # 片段，主机名（不分大小写）要过 `host` 这一关。
    private static func isBareHTTPS(_ url: URL, host allowed: (String) -> Bool) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https",
              let host = parts.host?.lowercased(), allowed(host),
              parts.user == nil, parts.password == nil, parts.fragment == nil else { return false }
        return parts.port == nil || parts.port == 443
    }
}

private extension String {
    func leftPadded(to width: Int) -> String {
        count >= width ? self : String(repeating: "0", count: width - count) + self
    }
}
