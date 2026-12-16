import Foundation

public enum ShellEscaping {
    /// 给 shell 用的单引号字面量：单引号里什么都不展开，值里自带的单引号断开后用 `\'` 补上再接着引。
    /// 拼进 `sh -c` / `zsh -c` 的命令里只会被当成一个普通参数。
    /// 按 Unicode 标量逐个处理，不按「字符」：单引号后面跟组合符号时在 Swift 里算同一个字符，按字符比会漏掉它。
    public static func singleQuoted(_ value: String) -> String {
        var quoted = "'"
        for scalar in value.unicodeScalars {
            if scalar == "'" {
                quoted += #"'\''"#
            } else {
                quoted.unicodeScalars.append(scalar)
            }
        }
        return quoted + "'"
    }
}
