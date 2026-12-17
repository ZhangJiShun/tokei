import Foundation

/// 界面语言（已收敛为纯中文版本，保留极简兼容壳以承接上游同步）。
///
/// 历史的多语种 `.lproj` 词表已移除，所有中文原文直接透传，仅保留安全的 `%@` / `%N$@` / `%%` 格式化。
enum AppLanguage: String, CaseIterable, Identifiable {
    case zh

    var id: String { rawValue }
    static let current: AppLanguage = .zh
}

enum L10n {
    /// 保留给测试与离屏截图入口的无害兼容属性（始终以中文输出）。
    static var forcedLanguage: AppLanguage? = .zh

    static let isChinese = true

    static func lookup(_ key: String) -> String { key }

    /// 只解析 `%@`（按顺序）、`%1$@`（按位置）与 `%%`（字面百分号），避免 `%d`/`%@` 错配崩溃。
    static func format(_ template: String, _ args: [Any]) -> String {
        let values = args.map { "\($0)" }
        let chars = Array(template)
        var output = ""
        var nextValue = 0
        var i = 0

        /// 从 `start`（紧跟在 % 后面）起，读「数字$@」，返回数字和这段占的字符数；不是这个写法返回 nil。
        func positional(from start: Int) -> (position: Int, length: Int)? {
            guard let dollar = chars[start...].firstIndex(of: "$"),
                  let position = Int(String(chars[start..<dollar])),
                  dollar + 1 < chars.count, chars[dollar + 1] == "@" else { return nil }
            return (position, dollar + 2 - start)
        }

        while i < chars.count {
            guard chars[i] == "%" else {
                output.append(chars[i])
                i += 1
                continue
            }
            let following: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if following == "%" {
                output.append("%")
                i += 2
            } else if following == "@" {
                if nextValue < values.count { output += values[nextValue] }
                nextValue += 1
                i += 2
            } else if let slot = positional(from: i + 1) {
                if values.indices.contains(slot.position - 1) { output += values[slot.position - 1] }
                i += 1 + slot.length
            } else {
                output.append("%")
                i += 1
            }
        }
        return output
    }

    static func data(_ text: String) -> String { text }

    static func dataLines(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    static let syncErrorPrefix = "Tokei sync error: "

    static func syncOutput(_ output: String) -> String {
        output.split(whereSeparator: \.isNewline)
            .map(String.init)
            .joined(separator: "\n")
    }
}

/// 界面文案：纯中文透传。
func L(_ key: String) -> String { key }

/// 带参数的界面文案：`L("额度来源 %@ · %@", source, updated)`。
func L(_ key: String, _ args: Any...) -> String {
    L10n.format(key, args)
}
