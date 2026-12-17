import Foundation

struct DailyCost: Codable, Identifiable {
    var date: String
    var claude: Double
    var codex: Double
    var codex_reserve: Double? = nil
    var grok: Double?
    var pi: Double = 0
    var prime_agent: Double?
    var workbuddy: Double?
    var workbuddy_ai: Double?
    var codebuddy: Double?
    var deepseek_harness: Double?
    var qwencode: Double?
    var cny_by_tool: [String: Double]? = nil
    var cost_cny: Double? = nil
    var total: Double
    var c_in: Int = 0
    var c_out: Int = 0
    var c_cr: Int = 0
    var c_cw: Int = 0
    var x_in: Int = 0
    var x_out: Int = 0
    var x_cached: Int = 0
    var x_reason: Int = 0
    var xr_in: Int? = nil
    var xr_out: Int? = nil
    var xr_cached: Int? = nil
    var xr_reason: Int? = nil
    var p_in: Int = 0
    var p_out: Int = 0
    var p_cr: Int = 0
    var p_cw: Int = 0
    var p_reason: Int = 0
    var pa_in: Int = 0
    var pa_out: Int = 0
    var pa_cr: Int = 0
    var pa_cw: Int = 0
    var pa_reason: Int = 0
    var w_in: Int?
    var w_out: Int?
    var w_cr: Int?
    var w_cw: Int?
    var wa_in: Int?
    var wa_out: Int?
    var wa_cr: Int?
    var wa_cw: Int?
    var cb_in: Int?
    var cb_out: Int?
    var cb_cr: Int?
    var cb_cw: Int?
    var cb_credits: Double?
    var d_in: Int?
    var d_out: Int?
    var d_cr: Int?
    var d_cw: Int?
    var d_reason: Int?
    var q_in: Int?
    var q_out: Int?
    var q_cr: Int?
    var q_reason: Int?
    var g_in: Int?
    var g_out: Int?
    var g_cr: Int?
    var g_cw: Int?
    var g_reason: Int?
    var tokens: Int = 0
    var id: String { date }
}

struct ModelCost: Codable, Identifiable {
    var name: String
    var cost_cny: Double? = nil
    var cost: Double
    var tool: String
    var `in`: Int?
    var out: Int?
    var cr: Int?
    var cw: Int?
    var reason: Int?
    var tokens: Int?
    var cost_per_k: Double = 0
    var out_ratio: Double = 0
    var id: String { name }

    init(name: String, cost: Double, tool: String, input: Int? = nil, out: Int? = nil,
         cr: Int? = nil, cw: Int? = nil, reason: Int? = nil, tokens: Int? = nil,
         cost_per_k: Double = 0, out_ratio: Double = 0, cost_cny: Double? = nil) {
        self.name = name
        self.cost = cost
        self.cost_cny = cost_cny
        self.tool = tool
        self.in = input
        self.out = out
        self.cr = cr
        self.cw = cw
        self.reason = reason
        self.tokens = tokens
        self.cost_per_k = cost_per_k
        self.out_ratio = out_ratio
    }
}

struct DashboardData: Codable {
    var daily: [DailyCost]
    var models: [ModelCost]
    var provider_models: [ModelCost]? = nil
}

struct DashboardPayload: Codable {
    var daily: [DailyCost]
    var models: [ModelCost]
    var provider_models: [ModelCost]? = nil
    var wrapped: WrappedData
}

struct WrappedAchievement: Codable, Identifiable {
    var icon: String; var title: String; var desc: String
    var tint: String = "coral"
    /// 带「亿」的描述另附原始数和模板：数字一律由 Fmt.compactCount 重写（和回顾大数字同一个四舍五入），见 displayDesc。
    var tokens: Int? = nil
    var tokens_template: String? = nil
    var id: String { title }

    var displayDesc: String {
        // 采集器自己拼的是「217 亿 token」（取整、带空格），回顾大数字是「217.4亿」：
        // 有原始数和模板时，各语言都用 Fmt.compactCount 重写，保证两处数字一致。
        if let tokens, let template = tokens_template {
            return L(template, Fmt.compactCount(tokens))
        }
        // 老缓存里没有原始数时退回采集器的句子，至少去掉数字和单位之间的空格。
        return Lingo.data(desc).replacingOccurrences(
            of: "(\\d) (亿|万)", with: "$1$2", options: .regularExpression) // l10n-ignore
    }
}

struct WrappedProject: Codable, Identifiable {
    var name: String; var tokens: Int; var cost: Double
    var cost_cny: Double? = nil
    var id: String { name }
}

struct WrappedBusiest: Codable { var date = ""; var tokens = 0 }
struct WrappedModel: Codable { var name = "-"; var tokens = 0 }
struct WrappedPeakDay: Codable { var date: String; var tokens: Int; var projects: [String]? }

struct WrappedData: Codable {
    var total_tokens = 0
    var cost_cny: Double? = nil
    var total_cost: Double = 0
    var active_days = 0
    var streak_max = 0
    var streak_cur = 0
    var busiest = WrappedBusiest()
    var peak_days: [WrappedPeakDay]?          // 可选:老 JSON 缺字段时为 nil
    var day_projects: [String: [String]]?     // 日期→当日项目(合并视图回填用)
    var top_model = WrappedModel()
    var hours: [Int] = []
    var weekday: [Int] = []
    var projects: [WrappedProject] = []
    var max_projs_day = 0
    var night_share: Double = 0
    var first_day = ""
    var achievements: [WrappedAchievement] = []
    var period: String = "all"
}

enum WrappedPeriod: String, CaseIterable {
    case day = "1d", week = "7d", month = "30d", year = "365d", all = "all"
    var label: String {
        switch self {
        case .day: return L("今日")
        case .week: return L("本周")
        case .month: return L("本月")
        case .year: return L("今年")
        case .all: return L("全部")
        }
    }
}

