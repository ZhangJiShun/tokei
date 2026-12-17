import Foundation

/// 界面语言：现在只有中文，保留这个类型是因为离屏截图入口和 Model 里的日期格式还在读它。
/// 旧的多语种词表已经移除，文案原样透传，只保留 `%@` / `%N$@` / `%%` 的格式化。
enum AppLanguage: String, CaseIterable {
    case zh

    static let current: AppLanguage = .zh
}

extension AppLanguage: Identifiable {
    var id: String { self.rawValue }
}

enum Lingo {
    /// 测试与离屏截图入口会设置它；输出始终是中文。
    static var forcedLanguage: AppLanguage? = .zh

    static let isChinese = true

    static func lookup(_ key: String) -> String { key }

    /// 只认三种占位：`%@`（按出现顺序取参数）、`%N$@`（按位置取）、`%%`（一个百分号）。
    /// 别的 `%` 原样保留，参数不够就当空串，所以文案和参数错配也不会崩。
    static func format(_ pattern: String, _ arguments: [Any]) -> String {
        let texts = arguments.map { String(describing: $0) }
        let scalars = Array(pattern)
        var result = ""
        var sequential = 0
        var cursor = scalars.startIndex

        /// `%` 后面如果是「数字$@」，返回数字和整个占位符的字符数。
        func numberedPlaceholder(at percent: Int) -> (number: Int, width: Int)? {
            let digitsStart = percent + 1
            guard digitsStart < scalars.count,
                  let marker = scalars[digitsStart...].firstIndex(of: "$"),
                  marker + 1 < scalars.count, scalars[marker + 1] == "@",
                  let number = Int(String(scalars[digitsStart..<marker])) else { return nil }
            return (number, marker + 2 - percent)
        }

        while cursor < scalars.count {
            let current = scalars[cursor]
            if current != "%" {
                result.append(current)
                cursor += 1
                continue
            }
            let next: Character? = cursor + 1 < scalars.count ? scalars[cursor + 1] : nil
            switch next {
            case "%":
                result.append("%")
                cursor += 2
            case "@":
                if sequential < texts.count { result += texts[sequential] }
                sequential += 1
                cursor += 2
            default:
                if let numbered = numberedPlaceholder(at: cursor) {
                    let index = numbered.number - 1
                    if index >= 0, index < texts.count { result += texts[index] }
                    cursor += numbered.width
                } else {
                    result.append("%")
                    cursor += 1
                }
            }
        }
        return result
    }

    static func data(_ text: String) -> String { text }

    /// 价格更新报告：去掉每行首尾空白和空行。
    static func dataLines(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static let syncErrorPrefix = "Tokei sync error: "

    /// 同步脚本的输出：换行统一成 \n，其余原样。
    static func syncOutput(_ output: String) -> String {
        let rows = output.split(whereSeparator: \.isNewline).map(String.init)
        return rows.joined(separator: "\n")
    }
}

/// 界面文案：纯中文，原样返回。
func L(_ key: String) -> String { key }

/// 带参数的界面文案，如 `L("额度来源 %@ · %@", source, updated)`。
func L(_ key: String, _ values: Any...) -> String {
    Lingo.format(key, values)
}
