import Foundation

private struct Mismatch: Error, CustomStringConvertible {
    let description: String
}

private func require(_ ok: Bool, _ label: String) throws {
    guard ok else { throw Mismatch(description: label) }
}

private func stat(_ json: String) throws -> SpeedReading {
    try JSONDecoder().decode(SpeedReading.self, from: Data(json.utf8))
}

@main
enum PerfStatMergeCheckRun {
    static func main() throws {
        let local = try stat("""
        {"tps":100.0,"ttft":0.33,"n":4,"o":1000,"g":10.0,"tn":2,"th":{"40":2},
         "models":{"Opus 5.5":{"tps":100.0,"ttft":0.33,"n":4,"o":1000,"g":10.0,"tn":2,"th":{"40":2}}}}
        """)
        let peer = try stat("""
        {"tps":25.0,"ttft":1.4,"n":1,"o":1000,"g":40.0,"tn":1,"th":{"70":1},"en":1,
         "models":{"GPT-6.1 Sol":{"tps":25.0,"ttft":1.4,"n":1,"o":1000,"g":40.0,"tn":1,"th":{"70":1},"en":1}}}
        """)

        try twoDevices(local: local, peer: peer)
        try oneSideMissing(local: local, peer: peer)
        try estimatedFlag(peer: peer)
        try evenSampleMedian()
        try modelLevel()
        print("perf stat merge checks passed")
    }

    private static func twoDevices(local: SpeedReading, peer: SpeedReading) throws {
        guard let m = SpeedReading.merged(local, peer) else { throw Mismatch(description: "合并结果为空") }
        // 速度 = 总 token / 总耗时：2000 / 50 = 40，不是两个平均值再平均。
        try require(m.outputSpeed == 40.0, "速度重算")
        try require(m.ttftHistogram == ["40": 2, "70": 1], "直方图逐桶相加")
        // 中位数在第 40 桶：桶下沿 0.05 * 1.05^39，上沿 1.05^40，取 3/4 处。
        let lo = 0.05 * pow(1.05, 39), hi = 0.05 * pow(1.05, 40)
        let expected = ((lo + (hi - lo) * 0.75) * 100).rounded() / 100
        try require(m.firstTokenLatency == expected, "中位数按合并后的直方图重算")
        try require(m.timedRequests == 5 && m.ttftSampleCount == 3, "请求数与样本数相加")
        try require(m.byModel?.count == 2, "两边的模型都保留")
        try require(m.waitIncludedCount == 1 && m.byModel?["GPT-6.1 Sol"]?.waitIncludedCount == 1, "含首字等待的请求数保留")
    }

    private static func oneSideMissing(local: SpeedReading, peer: SpeedReading) throws {
        try require(SpeedReading.merged(nil, peer) == peer, "本机无数据用对方的")
        try require(SpeedReading.merged(local, nil) == local, "对方无数据用本机的")
    }

    private static func estimatedFlag(peer: SpeedReading) throws {
        let guessed = SpeedReading(outputSpeed: 100, firstTokenLatency: nil, timedRequests: 2, outputTokenSum: 300, generationSeconds: 3,
                               byModel: ["Grok 4.7": ModelSpeedReading(outputSpeed: 100, firstTokenLatency: nil, timedRequests: 2, estimatedSampleCount: 2)],
                               estimatedSampleCount: 2)
        let m = SpeedReading.merged(guessed, peer)
        try require(m?.estimatedSampleCount == 2, "整体估算标记")
        try require(m?.model(named: "Grok 4.7")?.estimatedSampleCount == 2, "模型估算标记")
        try require(Fmt.speedText(guessed.outputSpeed, estimated: true) == "≈ 100 tok/s", "估算速度带近似号")
    }

    private static func evenSampleMedian() throws {
        let a = SpeedReading(outputSpeed: 100, firstTokenLatency: 1, timedRequests: 1, outputTokenSum: 100, generationSeconds: 1, ttftSampleCount: 1, ttftHistogram: ["62": 1])
        let b = SpeedReading(outputSpeed: 100, firstTokenLatency: 9, timedRequests: 1, outputTokenSum: 100, generationSeconds: 1, ttftSampleCount: 1, ttftHistogram: ["107": 1])
        let m = SpeedReading.merged(a, b)
        // 两个样本时中位数取中间两项的中点，1 秒与 9 秒应接近 5 秒。
        try require(abs((m?.firstTokenLatency ?? 0) - 5) < 0.15, "偶数样本中位数")
        try require(m?.outputSpeed == 100, "输出速度不受影响")
    }

    private static func modelLevel() throws {
        let noTotals = ModelSpeedReading(outputSpeed: 50, firstTokenLatency: nil, timedRequests: 1)
            .merged(with: ModelSpeedReading(outputSpeed: 100, firstTokenLatency: 2, timedRequests: 3))
        try require(noTotals.outputSpeed == 87.5, "无累加值时按请求数加权")
        try require(noTotals.firstTokenLatency == 2 && noTotals.ttftSampleCount == 3, "只有一边有 TTFT 时用那一边")

        let list = SpeedReading(outputSpeed: 1, firstTokenLatency: nil, timedRequests: 1, byModel: [
            "GLM 5.3 Flash": ModelSpeedReading(outputSpeed: 50, firstTokenLatency: nil, timedRequests: 1),
            "GPT-5.6 Sol": ModelSpeedReading(outputSpeed: 30, firstTokenLatency: nil, timedRequests: 1),
        ])
        try require(list.model(named: "Glm 5.3 Flash")?.outputSpeed == 50, "大小写不同也能对上")
        try require(list.model(named: "GLM-5.3 Flash")?.outputSpeed == 50, "标点不同也能对上")
        try require(list.model(named: "GPT-5.6 Luna") == nil, "不同模型不误配")

        // 两边落在同一个桶：逐桶相加，而不是只取一边。
        let x = SpeedReading(outputSpeed: 100, firstTokenLatency: 1, timedRequests: 2, outputTokenSum: 100, generationSeconds: 1, ttftSampleCount: 2, ttftHistogram: ["40": 2])
        let y = SpeedReading(outputSpeed: 100, firstTokenLatency: 1, timedRequests: 1, outputTokenSum: 100, generationSeconds: 1, ttftSampleCount: 1, ttftHistogram: ["40": 1])
        let same = SpeedReading.merged(x, y)
        try require(same?.ttftHistogram == ["40": 3] && same?.ttftSampleCount == 3, "同桶直方图相加")
    }
}
