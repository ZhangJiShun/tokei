import SwiftUI

/// 「账号」页：按工具聚合，一个工具一张卡（Codex / Claude / Grok / Grok Bot）；会话同步放在 Claude 卡里所选账号下面。
struct AccountsPageView: View {
    let store: Store
    /// 观察面板闸门而不是 Store：面板收起时不随后台刷新重算（见 StoreGate）。
    @ObservedObject private var gate: StoreGate
    /// 跳到设置「AI 工具」里某一行（参数是那一行的 key，如 "ai-grok"）。
    var onOpenSettings: (String) -> Void

    init(store: Store, onOpenSettings: @escaping (String) -> Void = { _ in }) {
        self.store = store
        self._gate = ObservedObject(wrappedValue: store.gate)
        self.onOpenSettings = onOpenSettings
    }
    @ObservedObject private var sync = AccountSync.shared
    @AppStorage("grokLiveQuotaEnabled") private var grokLiveQuotaEnabled = false
    @AppStorage("grokBotQuotaEnabled") private var grokBotQuotaEnabled = false

    var body: some View {
        let usage = store.usage
        VStack(alignment: .leading, spacing: Theme.cardSpacing + 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(L("账号额度")).font(.system(size: Theme.fontSize(14), weight: .semibold))
                Spacer()
                Text(L("读自本机缓存 · 剩余额度"))
                    .font(.system(size: Theme.fontSize(10.5))).foregroundStyle(Theme.tTertiary)
            }
            .padding(.horizontal, 4)
            .staggerIn(0)

            if let claude = usage?.claudeStat {
                ClaudeAccountsCard(claude: claude, sync: sync, onChange: { store.refresh() }).staggerIn(1)
                    .id(SubscriptionCatalog.cardScrollID(tool: "claude"))
            }
            if let codex = usage?.codexStat, CodexAccountCard.hasContent(codex) {
                CodexAccountCard(codex: codex).staggerIn(2)
                    .id(SubscriptionCatalog.cardScrollID(tool: "codex"))
            }
            if let agy = usage?.antigravityStat, AntigravityAccountCard.isVisible(agy) {
                AntigravityAccountCard(quota: agy).staggerIn(3)
                    .id(SubscriptionCatalog.cardScrollID(tool: "antigravity"))
            }
            if let bot = usage?.grokBotStat.quotaSnapshot,
               GrokBotAccountCard.isVisible(bot, queryEnabled: grokBotQuotaEnabled) {
                GrokBotAccountCard(quota: bot, queryEnabled: grokBotQuotaEnabled).staggerIn(4)
                    .id(SubscriptionCatalog.cardScrollID(tool: "grok-bot"))
            }
            if let grok = usage?.grokStat, GrokAccountCard.isVisible(grok, liveEnabled: grokLiveQuotaEnabled) {
                GrokAccountCard(grok: grok, liveEnabled: grokLiveQuotaEnabled,
                                onOpenSettings: { onOpenSettings("ai-grok") }).staggerIn(5)
                    .id(SubscriptionCatalog.cardScrollID(tool: "grok"))
            }
        }
        // 每次真正切到账号页再读一遍会话同步状态（常驻页切回来不会再有 onAppear，预搭着的时候也不读）。
        .onPageShown { sync.refresh() }
    }
}

