import Foundation
import AppKit
import Combine
import UserNotifications

// 订阅到期提醒的接入层：把各家账号统一成「订阅清单」，再交给提醒中心（铃铛弹层）、账号卡和系统通知共用。
// 新接一个工具：在 `SubscriptionCatalog.baseEntries` 里加一行，把它的账号（和官方读得到的到期日）报上来即可；
// 读不到到期日的自动走「手填」，提醒、卡片虚线条、总表、通知都不用再改。

// MARK: - 账号卡是否出现（账号页和订阅清单共用同一套判断）

enum AccountVisibility {
    /// 有任何可显示的东西才出 Codex 卡（没装 Codex 的人不用看到一张空卡）。
    static func codex(_ c: CodexStat) -> Bool {
        c.p5 != nil || c.pw != nil || c.account != nil || c.plan != nil || c.auth_expired == true
    }
    /// 读到过额度、或有账号信息才出 Antigravity 卡。
    static func antigravity(_ q: ProviderQuotaStat) -> Bool { q.available || q.account != nil || q.plan != nil }
    static func grokBot(_ q: ProviderQuotaStat, queryEnabled: Bool) -> Bool { q.available || queryEnabled }
    static func grok(_ g: GrokStat, liveEnabled: Bool) -> Bool { g.pct != nil || liveEnabled }
}

// MARK: - 订阅清单

enum SubscriptionCatalog {
    static let claudeTool = "claude"

    /// 账号页上每张账号卡报一份（Claude 每个账号一份）；只带官方读到的到期日，手填的由 `merged` 合进来。
    /// 账号卡自己也用下面同一组 `xxxEntry` 拿自己那一份，卡片和铃铛里的总表永远一致。
    static func baseEntries(_ usage: Usage, defaults: UserDefaults = .standard) -> [SubscriptionEntry] {
        var list: [SubscriptionEntry] = []
        let claude = usage.claude
        for a in (claude.accounts ?? []).sorted(by: { $0.number < $1.number }) {
            list.append(claudeEntry(a))
        }
        // 桌面版只登录过一个账号、没拆分时：有到期日才列出（没有组织号，改不了日期）。
        if claude.accounts == nil, let until = claude.subscription_until, until > 0 {
            list.append(SubscriptionEntry(
                id: "claude", tool: claudeTool, toolName: "Claude", until: until,
                source: SubscriptionDateSource(rawValue: claude.subscription_source ?? "") ?? .official,
                cycle: .from(billingInterval: claude.billing_interval),
                quotaFresh: (claude.q5 != nil && claude.q5_stale != true) || (claude.q7 != nil && claude.q7_stale != true)))
        }
        if AccountVisibility.codex(usage.codex) { list.append(codexEntry(usage.codex)) }
        if AccountVisibility.antigravity(usage.antigravity) { list.append(antigravityEntry(usage.antigravity)) }
        let bot = usage.grokBot.quota
        if AccountVisibility.grokBot(bot, queryEnabled: defaults.bool(forKey: "grokBotQuotaEnabled")) {
            list.append(grokBotEntry(bot))
        }
        if AccountVisibility.grok(usage.grok, liveEnabled: defaults.bool(forKey: "grokLiveQuotaEnabled")) {
            list.append(grokEntry(usage.grok))
        }
        return list
    }

    static func claudeEntry(_ a: ClaudeAccountStat) -> SubscriptionEntry {
        SubscriptionEntry(
            id: "claude:\(a.org.lowercased())", tool: claudeTool, toolName: "Claude",
            account: a.email ?? L("账号 %@", "\(a.number)"), plan: a.plan?.uppercased(),
            until: a.subscription_until.flatMap { $0 > 0 ? $0 : nil },
            source: SubscriptionDateSource(rawValue: a.subscription_source ?? "") ?? .official,
            cycle: .from(billingInterval: a.billing_interval),
            quotaFresh: (a.q5 != nil && a.q5_stale != true) || (a.q7 != nil && a.q7_stale != true))
    }

    static func codexEntry(_ codex: CodexStat) -> SubscriptionEntry {
        let email = codex.account?.email
        return SubscriptionEntry(
            id: "codex:\(email?.lowercased() ?? "")", tool: "codex", toolName: "Codex",
            account: email, plan: codex.plan?.uppercased(),
            until: codex.account?.subscription_until.flatMap { $0 > 0 ? $0 : nil }, source: .official,
            quotaFresh: (codex.p5 != nil && codex.p5_stale != true) || (codex.pw != nil && codex.pw_stale != true))
    }

    static func antigravityEntry(_ q: ProviderQuotaStat) -> SubscriptionEntry {
        // 只有一个账号的工具按工具记：账号名晚一点才读到时，手填的日期不会丢。
        SubscriptionEntry(id: "antigravity", tool: "antigravity",
                          toolName: "Antigravity", account: q.account, plan: q.plan)
    }

    static func grokBotEntry(_ q: ProviderQuotaStat) -> SubscriptionEntry {
        SubscriptionEntry(id: "grok-bot", tool: "grok-bot",
                          toolName: "Grok Bot", account: q.account, plan: q.plan)
    }

    static func grokEntry(_ g: GrokStat) -> SubscriptionEntry {
        SubscriptionEntry(id: "grok", tool: "grok", toolName: "Grok", plan: g.plan)
    }

    /// Claude 账号的组织号（`claude:<org>`）；不是 Claude 账号返回 nil。
    static func claudeOrg(_ entry: SubscriptionEntry) -> String? {
        guard entry.tool == claudeTool, entry.id.hasPrefix("claude:") else { return nil }
        return String(entry.id.dropFirst("claude:".count))
    }

    /// 账号页里这张卡的滚动锚点（「看账号」跳过去用）。
    static func cardScrollID(tool: String) -> String { "account-card-\(tool)" }
}

// MARK: - 本机状态：手填日期、已续费、发过的通知

final class SubscriptionReminderStore: ObservableObject {
    static let shared = SubscriptionReminderStore()
    static let defaultsKey = "subscriptionReminderState"

    @Published private(set) var state: SubscriptionReminderState
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode(SubscriptionReminderState.self, from: data) {
            state = saved
        } else {
            state = SubscriptionReminderState()
        }
    }

    /// 完整清单：官方的 + 手填的。
    func entries(_ usage: Usage?) -> [SubscriptionEntry] {
        guard let usage else { return [] }
        return state.merged(SubscriptionCatalog.baseEntries(usage))
    }

    func due(_ usage: Usage?, now: Int = Int(Date().timeIntervalSince1970)) -> [SubscriptionEntry] {
        SubscriptionReminderPolicy.due(entries(usage), acknowledged: state.acknowledged, now: now)
    }

    func entry(_ id: String, in usage: Usage?) -> SubscriptionEntry? { entries(usage).first { $0.id == id } }

    func setManual(id: String, until: Int?, cycle: SubscriptionCycle) {
        mutate { s in
            s.manual[id] = ManualSubscription(until: until, cycle: cycle, hidden: false)
        }
    }

    func hideEmptyStrip(id: String) {
        mutate { s in
            var m = s.manual[id] ?? ManualSubscription()
            m.hidden = true
            s.manual[id] = m
        }
    }

    /// 「已续费」：手填的顺延一个周期；官方的先收起这个到期日，读到新日期自然恢复。
    /// Claude 手填的日期存在账号管理里，返回 true 表示改了那边，调用方要让面板重读一次。
    @discardableResult
    func markRenewed(_ entry: SubscriptionEntry, now: Int = Int(Date().timeIntervalSince1970)) -> Bool {
        guard let until = entry.until else { return false }
        guard entry.source == .manual else {
            mutate { $0.acknowledged[entry.id] = until }
            return false
        }
        let next = SubscriptionReminderPolicy.renewed(until: until, cycle: entry.cycle, now: now)
        if entry.tool == SubscriptionCatalog.claudeTool {
            // Claude 手填的日期在账号管理里；桌面版没拆分账号时（id 就是 claude）改唯一的那个。
            let org = SubscriptionCatalog.claudeOrg(entry)
            return ClaudeAccounts.mutate { registry in
                let key: String?
                if let org {
                    key = registry.accounts[org] != nil ? org : registry.accounts.keys.first { $0.lowercased() == org }
                } else {
                    key = registry.accounts.count == 1 ? registry.accounts.keys.first : nil
                }
                guard let key, var account = registry.accounts[key] else { return false }
                account.manualSubscriptionUntil = next
                registry.accounts[key] = account
                return true
            }
        }
        setManual(id: entry.id, until: next, cycle: entry.cycle)
        return false
    }

    /// 记下发过通知的到期日；只留最近 200 条。
    func markNotified(_ key: String) {
        mutate { s in
            guard !s.notified.contains(key) else { return }
            s.notified = Array((s.notified + [key]).suffix(200))
        }
    }

    private func mutate(_ body: (inout SubscriptionReminderState) -> Void) {
        var next = state
        body(&next)
        guard next != state else { return }
        state = next
        if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}

// MARK: - 系统通知：进入 5 天提醒期时发一次

enum SubscriptionReminderNotifier {
    static let userInfoKey = QuotaAlertCoordinator.subscriptionToolKey
    /// 每次读到新数据时调用（主线程）。同一账号同一个到期日只发一次。
    static func observe(_ usage: Usage, store: SubscriptionReminderStore = .shared) {
        guard !RenderMode.offscreen, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let now = Int(Date().timeIntervalSince1970)
        let fresh = store.due(usage, now: now).filter {
            !store.state.notified.contains(SubscriptionReminderPolicy.notificationKey($0))
        }
        guard !fresh.isEmpty else { return }
        // 先记下再发：授权弹窗没点完之前下一轮刷新又来，也不会重复发。
        fresh.forEach { store.markNotified(SubscriptionReminderPolicy.notificationKey($0)) }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            for e in fresh {
                let content = UNMutableNotificationContent()
                content.title = SubscriptionReminderText.title(e, now: now)
                content.body = SubscriptionReminderText.detail(e)
                content.sound = .default
                // 点通知：打开面板跳到这张账号卡（QuotaAlertCoordinator 是通知中心的代理，由它转交）。
                content.userInfo = [userInfoKey: e.tool]
                let id = "tokei-subscription-" + LedgerBackupService.digest(Data(SubscriptionReminderPolicy.notificationKey(e).utf8))
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
            }
        }
    }
}

// MARK: - 文案（弹层、通知共用）

enum SubscriptionReminderText {
    static func title(_ e: SubscriptionEntry, now: Int) -> String {
        switch e.state(now: now) {
        case .expiringSoon(let days): return L("%@ 订阅 %@ 天后到期", e.toolName, "\(days)")
        case .expired: return L("%@ 订阅已过期", e.toolName)
        default: return L("%@ 订阅", e.toolName)
        }
    }

    /// 账号 · 套餐，换行，到期日（手填的注明周期）。
    static func detail(_ e: SubscriptionEntry) -> String {
        let who = [e.account, e.plan].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        var lines: [String] = who.isEmpty ? [] : [who]
        if let until = e.until {
            var line = L("到期 %@", day(until))
            if e.source == .manual { line += e.cycle == .year ? L("（手填 · 按年）") : L("（手填 · 按月）") }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    static func day(_ epoch: Int) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(epoch)))
    }
}

// MARK: - 手填到期日的小窗（Claude 以外的工具；Claude 用账号管理里原来那个）

enum SubscriptionDateEditor {
    static func present(for entry: SubscriptionEntry, store: SubscriptionReminderStore = .shared) {
        let alert = NSAlert()
        alert.messageText = L("%@ · 订阅到期日", entry.toolName)
        let who = [entry.account, entry.plan].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        alert.informativeText = (who.isEmpty ? "" : who + "\n")
            + L("官方读不到到期日，这里记一下；剩 %@ 天时铃铛和系统通知会提醒你。只存在本机。", "\(SubscriptionReminderPolicy.leadDays)")
        alert.addButton(withTitle: L("保存"))
        alert.addButton(withTitle: L("取消"))
        let hasDate = entry.until != nil
        if hasDate { alert.addButton(withTitle: L("清除")) }

        let width: CGFloat = 260
        let box = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 62))
        let dateLabel = NSTextField(labelWithString: L("到期日"))
        dateLabel.frame = NSRect(x: 0, y: 36, width: 64, height: 20)
        let picker = NSDatePicker(frame: NSRect(x: 70, y: 34, width: width - 70, height: 24))
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = .yearMonthDay
        picker.timeZone = .current
        picker.dateValue = entry.until.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            ?? Calendar.current.date(byAdding: .month, value: 1, to: Date()) ?? Date()
        let cycleLabel = NSTextField(labelWithString: L("续费周期"))
        cycleLabel.frame = NSRect(x: 0, y: 4, width: 64, height: 20)
        let cycle = NSSegmentedControl(labels: [L("按月"), L("按年")], trackingMode: .selectOne, target: nil, action: nil)
        cycle.frame = NSRect(x: 70, y: 0, width: 120, height: 24)
        cycle.selectedSegment = entry.cycle == .year ? 1 : 0
        [dateLabel, picker, cycleLabel, cycle].forEach(box.addSubview)
        alert.accessoryView = box

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            store.setManual(id: entry.id, until: ClaudeSubscriptionLogic.endOfDayEpoch(for: picker.dateValue),
                            cycle: cycle.selectedSegment == 1 ? .year : .month)
        case .alertThirdButtonReturn where hasDate:
            store.setManual(id: entry.id, until: nil, cycle: entry.cycle)
        default:
            break
        }
    }
}
