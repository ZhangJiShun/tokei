import Foundation

// 更新安全模块的入口命名空间。本文件只放「版本号怎么比」，自成一体：
// 采集脚本安装器（CollectorScriptInstaller）单独和它一起编译测试。
// 地址、发布信息、校验和见 UpdateTrust.swift；换包脚本见 UpdateHandoff.swift。

/// 一个发布版本号：`v2.0.1` 或 `2.0.1`，每段只能是十进制数字。
public struct ReleaseVersion: Comparable, Sendable {
    public let parts: [Int]

    /// 去掉首尾空白和一个可选的 v / V 前缀后，按点切开；任何一段为空、含数字以外的字符（包括正负号）都算无效。
    public init?(_ text: String) {
        var body = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if let head = body.first, head == "v" || head == "V" { body = body.dropFirst() }
        var numbers: [Int] = []
        for piece in body.split(separator: ".", omittingEmptySubsequences: false) {
            guard !piece.isEmpty, piece.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                  let number = Int(piece) else { return nil }
            numbers.append(number)
        }
        guard !numbers.isEmpty else { return nil }
        parts = numbers
    }

    /// 段数不同时短的一方补 0 再逐段比：1.1 > 1.0.99，2.0.0 > 1.0.60.10，1.0 == 1.0.0。
    public static func < (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
        let width = max(lhs.parts.count, rhs.parts.count)
        for index in 0..<width {
            let left = index < lhs.parts.count ? lhs.parts[index] : 0
            let right = index < rhs.parts.count ? rhs.parts[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    public static func == (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
        !(lhs < rhs) && !(rhs < lhs)
    }
}

public enum UpdateSecurity: Swift.Sendable {
    /// 远端版本是否比本机新。两边有任何一个读不懂，就当没有更新。
    public static func isNewerVersion(_ candidate: String, than installed: String) -> Bool {
        guard let theirs = ReleaseVersion(candidate), let ours = ReleaseVersion(installed) else { return false }
        return theirs > ours
    }
}
