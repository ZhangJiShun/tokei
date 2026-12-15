import Foundation

/// 上游动态周报的摘要：`scripts/upstream_watch.py` 每周一写到 `~/.tokei/upstream-watch/`
/// （`latest.md`、`reports/*.md`、`state.json`）。只读本机文件，不联网；没有报告时为 nil，设置里就不显示这一块
/// ——所以只有 Jason 自己的电脑上有，朋友的 App 不会出现。
struct UpstreamWatchReport: Equatable {
    let dir: URL
    /// 最新报告的日期（yyyy-MM-dd，取自报告标题）。
    let reportDate: String
    /// 报告里建议「跟」的条数。
    let followCount: Int
    /// 最近一次检查的日期；比报告日期晚，说明之后查过、上游没有新提交。
    let checkedDate: String?
    let reportCount: Int

    var latestURL: URL { dir.appendingPathComponent("latest.md") }
    var checkedLater: Bool { (checkedDate ?? "") > reportDate }

    static func load(dir: URL = TokeiPaths.upstreamWatchDir()) -> UpstreamWatchReport? {
        guard let text = try? String(contentsOf: dir.appendingPathComponent("latest.md"), encoding: .utf8) else {
            return nil
        }
        let lines = text.components(separatedBy: "\n")
        let date = lines.first.flatMap { line in
            line.range(of: #"\d{4}-\d{2}-\d{2}"#, options: .regularExpression).map { String(line[$0]) }
        } ?? ""
        // 报告格式见定时任务：每条写「建议：跟 / 不跟 / 无需处理」，只数「跟」。
        let follow = lines.filter { $0.range(of: #"建议：跟[（( ]"#, options: .regularExpression) != nil }.count
        var checked: String?
        if let data = try? Data(contentsOf: dir.appendingPathComponent("state.json")),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            checked = object["checked_at"] as? String
        }
        let reports = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("reports").path)) ?? []
        return UpstreamWatchReport(dir: dir, reportDate: date, followCount: follow, checkedDate: checked,
                                   reportCount: max(1, reports.filter { $0.hasSuffix(".md") }.count))
    }

    /// 状态标签的文字和是否醒目（有待跟进时用橙色）。
    var status: (text: String, highlighted: Bool) {
        if followCount > 0 { return (L("%@ 条待跟进", followCount), true) }
        return (checkedLater ? L("无新提交") : L("无需跟进"), false)
    }

    /// 2026-12-15 → 12月15日
    static func shortDate(_ iso: String) -> String {
        let parts = iso.split(separator: "-")
        guard parts.count == 3, let month = Int(parts[1]), let day = Int(parts[2]) else { return iso }
        return L("%@月%@日", month, day)
    }
}
