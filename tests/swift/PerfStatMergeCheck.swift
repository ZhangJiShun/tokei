import Foundation

private struct Mismatch: Error, CustomStringConvertible {
    let description: String
}

private func require(_ ok: Bool, _ label: String) throws {
    guard ok else { throw Mismatch(description: label) }
}

private func stat(_ json: String) throws -> PerfStat {
    try JSONDecoder().decode(PerfStat.self, from: Data(json.utf8))
}

@main
struct PerfStatMergeCheck {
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

    private static func twoDevices(local: PerfStat, peer: PerfStat) throws {
        guard let m = PerfStat.merged(local, peer) else { throw Mismatch(description: "合并结果为空") }
        // 速度 = 总 token / 总耗时：2000 / 50 = 40，不是两个平均值再平均。
        try require(m.tps == 40.0, "速度重算")
        try require(m.th == ["40": 2, "70": 1], "直方图逐桶相加")
        // 中位数在第 40 桶：桶下沿 0.05 * 1.05^39，上沿 1.05^40，取 3/4 处。
        let lo = 0.05 * pow(1.05, 39), hi = 0.05 * pow(1.05, 40)
        let expected = ((lo + (hi - lo) * 0.75) * 100).rounded() / 100
        try require(m.ttft == expected, "中位数按合并后的直方图重算")
        try require(m.n == 5 && m.tn == 3, "请求数与样本数相加")
        try require(m.models?.count == 2, "两边的模型都保留")
        try require(m.en == 1 && m.models?["GPT-6.1 Sol"]?.en == 1, "含首字等待的请求数保留")
    }

    private static func oneSideMissing(local: PerfStat, peer: PerfStat) throws {
        try require(PerfStat.merged(nil, peer) == peer, "本机无数据用对方的")
        try require(PerfStat.merged(local, nil) == local, "对方无数据用本机的")
    }

    private static func estimatedFlag(peer: PerfStat) throws {
        let guessed = PerfStat(tps: 100, ttft: nil, n: 2, o: 300, g: 3,
                               models: ["Grok 4.7": PerfModelStat(tps: 100, ttft: nil, n: 2, estimated: 2)],
                               estimated: 2)
        let m = PerfStat.merged(guessed, peer)
        try require(m?.estimated == 2, "整体估算标记")
        try require(m?.model(named: "Grok 4.7")?.estimated == 2, "模型估算标记")
        try require(Fmt.tps(guessed.tps, estimated: true) == "≈ 100 tok/s", "估算速度带近似号")
    }

    private static func evenSampleMedian() throws {
        let a = PerfStat(tps: 100, ttft: 1, n: 1, o: 100, g: 1, tn: 1, th: ["62": 1])
        let b = PerfStat(tps: 100, ttft: 9, n: 1, o: 100, g: 1, tn: 1, th: ["107": 1])
        let m = PerfStat.merged(a, b)
        // 两个样本时中位数取中间两项的中点，1 秒与 9 秒应接近 5 秒。
        try require(abs((m?.ttft ?? 0) - 5) < 0.15, "偶数样本中位数")
        try require(m?.tps == 100, "输出速度不受影响")
    }

    private static func modelLevel() throws {
        let noTotals = PerfModelStat(tps: 50, ttft: nil, n: 1)
            .merged(with: PerfModelStat(tps: 100, ttft: 2, n: 3))
        try require(noTotals.tps == 87.5, "无累加值时按请求数加权")
        try require(noTotals.ttft == 2 && noTotals.tn == 3, "只有一边有 TTFT 时用那一边")

        let list = PerfStat(tps: 1, ttft: nil, n: 1, models: [
            "GLM 5.3 Flash": PerfModelStat(tps: 50, ttft: nil, n: 1),
            "GPT-5.6 Sol": PerfModelStat(tps: 30, ttft: nil, n: 1),
        ])
        try require(list.model(named: "Glm 5.3 Flash")?.tps == 50, "大小写不同也能对上")
        try require(list.model(named: "GLM-5.3 Flash")?.tps == 50, "标点不同也能对上")
        try require(list.model(named: "GPT-5.6 Luna") == nil, "不同模型不误配")

        // 两边落在同一个桶：逐桶相加，而不是只取一边。
        let x = PerfStat(tps: 100, ttft: 1, n: 2, o: 100, g: 1, tn: 2, th: ["40": 2])
        let y = PerfStat(tps: 100, ttft: 1, n: 1, o: 100, g: 1, tn: 1, th: ["40": 1])
        let same = PerfStat.merged(x, y)
        try require(same?.th == ["40": 3] && same?.tn == 3, "同桶直方图相加")
    }
}
