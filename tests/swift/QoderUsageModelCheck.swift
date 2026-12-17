import Foundation

private struct Mismatch: Error, CustomStringConvertible {
    let description: String
}

private func require(_ ok: Bool, _ label: String) throws {
    guard ok else { throw Mismatch(description: label) }
}

private func parse<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(json.utf8))
}

@main
struct QoderUsageModelCheck {
    static func main() throws {
        Lingo.forcedLanguage = AppLanguage.zh

        // 命令行版：四类 token 都有，est 字段不参与总数。
        let cli = try parse(QoderSpan.self, """
        {"in":115,"out":35,"cr":60,"cw":15,"credits":5.2,"usage_calls":3,
         "usage_available":true,"sessions":1,"calls":4,"sub_agents":1,
         "turns":2,"tools":6,"est":99}
        """)
        try require(cli.inputTokens == 115 && cli.outputTokens == 35, "CLI 输入输出")
        try require(cli.cacheReadTokens == 60 && cli.cacheWriteTokens == 15, "CLI 缓存读写")
        try require(cli.totalTokens == 115 + 35 + 60 + 15, "CLI 总数")
        try require(cli.hasUsageDetail && cli.usageCallCount == 3, "CLI 精确用量标记")
        try require(abs(cli.creditPoints - 5.2) < 1e-6, "CLI 积分")

        // QoderWork：只有输入输出，不继承命令行版的缓存与积分。
        let work = try parse(QoderSpan.self, #"{"in":19,"out":11,"sessions":2,"calls":3}"#)
        try require(work.totalTokens == 30, "QoderWork 总数")
        try require(work.cacheReadTokens == 0 && work.cacheWriteTokens == 0, "QoderWork 无缓存")
        try require(work.creditPoints == 0, "QoderWork 无积分")

        // 桌面端：自己的字段名（cached），三项相加。
        let ide = try parse(QoderIdeSpan.self, #"{"in":90,"cached":10,"out":5,"calls":1}"#)
        try require([ide.inputTokens, ide.cachedTokens, ide.outputTokens].reduce(0, +) == 105, "桌面端合计")

        print("qoder usage model checks passed")
    }
}
