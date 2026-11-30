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
        var result = ""
        var next = 0
        var index = template.startIndex
        while index < template.endIndex {
            let character = template[index]
            guard character == "%" else {
                result.append(character)
                index = template.index(after: index)
                continue
            }
            let rest = template[template.index(after: index)...]
            if rest.hasPrefix("%") {
                result.append("%")
                index = template.index(index, offsetBy: 2)
            } else if rest.hasPrefix("@") {
                result += next < values.count ? values[next] : ""
                next += 1
                index = template.index(index, offsetBy: 2)
            } else if let dollar = rest.firstIndex(of: "$"),
                      let position = Int(rest[rest.startIndex..<dollar]),
                      rest[rest.index(after: dollar)...].hasPrefix("@") {
                result += (1...values.count).contains(position) ? values[position - 1] : ""
                index = template.index(dollar, offsetBy: 2)
            } else {
                result.append(character)
                index = template.index(after: index)
            }
        }
        return result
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
