import SwiftUI
import TokeiCore

// 统计 → 用量里的两种排行：模型用量（含账号 Provider 模型）、项目排行。条长都按第一名算。

/// 模型用量 / 账号 Provider 模型：按 token 取前 8。账号级的不写人民币。
struct ModelRanking: View {
    let title: String
    let note: String?
    let models: [ModelCost]
    let showsCNY: Bool

    private static let limit = 8

    var body: some View {
        let leaders = Array(models.sorted { ($0.tokens ?? 0) > ($1.tokens ?? 0) }.prefix(Self.limit))
        let longest = Double(leaders.first?.tokens ?? 1)
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.system(size: Theme.fontSize(13), weight: .bold))
            if let note { Text(note).ink(9, Theme.tTertiary) }
            ForEach(leaders) { model in
                MeterBar(title: Lingo.data(model.name),
                        tokenCount: model.tokens ?? (model.in ?? 0) + (model.out ?? 0),
                        cnyCost: showsCNY ? model.cost_cny : nil,
                        usdCost: model.cost,
                        scaleMax: longest,
                        tint: Theme.toolColor(for: model.tool, fallback: Theme.claude))
            }
        }
    }
}

/// 项目排行：点标题行收起 / 展开（记在偏好里，和项目页的「隐藏项目名」是同一个开关）；
/// 收起后只留一行「已隐藏 N 个项目」。
struct ProjectRanking: View {
    let projects: [WrappedProject]
    @AppStorage(AppPreferences.hideProjects.name) private var hidden = AppPreferences.hideProjects.defaultValue

    var body: some View {
        let longest = Double(projects.first?.tokens ?? 1)
        VStack(alignment: .leading, spacing: 0) {
            Button { Disclosure.set($hidden, !hidden) } label: { header }
                .buttonStyle(.plain)
            DisclosureReveal(open: hidden) {
                Text(L("已隐藏 %@ 个项目", projects.count))
                    .font(.system(size: Theme.fontSize(10)))
                    .foregroundStyle(Theme.tTertiary)
                    .padding(.top, 9)
            }
            DisclosureReveal(open: !hidden) {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(projects) { project in
                        MeterBar(title: project.name, tokenCount: project.tokens, cnyCost: project.cost_cny,
                                usdCost: project.cost, scaleMax: longest, tint: Theme.claude)
                    }
                }
                .padding(.top, 9)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 5) {
            Text(L("项目排行"))
                .font(.system(size: Theme.fontSize(13), weight: .bold))
                .foregroundStyle(Theme.tPrimary)
            Image(systemName: hidden ? "eye.slash.fill" : "eye")
                .font(.system(size: Theme.fontSize(9)))
                .foregroundStyle(Theme.tTertiary)
            Spacer()
            DisclosureChevron(open: !hidden, size: 9)
        }
        .contentShape(Rectangle())
    }
}
