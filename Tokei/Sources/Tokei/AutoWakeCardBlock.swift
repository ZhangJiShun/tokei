import SwiftUI

/// 账号页 Claude 卡片里的「自动唤醒」一块：总开关、每个账号一行（状态 + 开关）、上次唤醒、登录入口。
struct AutoWakeCardBlock: View {
    @ObservedObject private var manager = AutoWakeManager.shared
    @AppStorage(AutoWakeManager.enabledKey) private var enabled = true
    @AppStorage(AutoWakeManager.accountEnabledKey(1)) private var account1 = true
    @AppStorage(AutoWakeManager.accountEnabledKey(2)) private var account2 = true

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: Theme.fontSize(11), weight: .semibold))
                    .foregroundStyle(Color.teal)
                Text(L("自动唤醒"))
                    .font(.system(size: Theme.fontSize(12.5), weight: .semibold))
                    .tip(L("窗口结束后等 2 分钟，你没开新会话，就自动发一条最短的消息把新窗口点着，一直循环。只用本机的 Claude 命令行，每次约 800 token。"))
                Spacer(minLength: 4)
                Toggle("", isOn: $enabled).toggleStyle(PanelSwitchStyle()).labelsHidden()
            }
            if !manager.claudeFound {
                note(L("没有找到 claude 命令行程序，请先安装 Claude Code。"), color: Theme.warnOrange)
            }
            ForEach(AutoWakeManager.slots, id: \.self) { slot in accountRow(slot) }
            if let log = lastWakeLine() { note(log) }
        }
        .opacity(enabled ? 1 : 0.55)
    }

    private func binding(_ slot: Int) -> Binding<Bool> { slot == 1 ? $account1 : $account2 }

    private func note(_ text: String, color: Color = Theme.tTertiary) -> some View {
        Text(text)
            .font(.system(size: Theme.fontSize(10)))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 徽标数字跟账号页一致（设置里可对调编号）：按组织 ID 查，查不到才用目录序号。
    private func displayNumber(_ slot: Int) -> Int {
        guard let org = manager.state(slot).orgId,
              let number = ClaudeAccounts.load().accounts[org]?.number else { return slot }
        return number
    }

    private func accountRow(_ slot: Int) -> some View {
        let state = manager.state(slot)
        let loggedIn = manager.isLoggedInDir(slot)
        let line = statusLine(state, loggedIn: loggedIn)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                AccountBadge(number: displayNumber(slot), tint: loggedIn ? Theme.claude : Theme.tTertiary, size: 16)
                Circle().fill(line.color).frame(width: 6, height: 6)
                Text(line.text)
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.tSecondary)
                    .lineLimit(2)
                    .tip(state.email ?? "")
                Spacer(minLength: 4)
                if loggedIn {
                    Button(manager.busy.contains(slot) ? L("检查中…") : L("立即测试")) { manager.testNow(slot) }
                        .buttonStyle(.plain)
                        .font(.system(size: Theme.fontSize(10), weight: .medium))
                        .foregroundStyle(Theme.tSecondary)
                        .disabled(manager.busy.contains(slot))
                }
                Toggle("", isOn: binding(slot))
                    .toggleStyle(PanelSwitchStyle())
                    .labelsHidden()
                    .scaleEffect(0.85)
                    .disabled(!loggedIn)
            }
            if !loggedIn {
                note(L("这个账号还没在命令行登录过。点「登录」会打开终端，在 Tokei 自己的独立目录里登录，不影响客户端和其它账号。授权页用的是浏览器里登录的账号，要换号请用无痕窗口。"),
                     color: Theme.warnOrange)
                Button(L("登录账号 %@…", "\(displayNumber(slot))")) { manager.openLoginTerminal(slot) }
                    .buttonStyle(.plain)
                    .font(.system(size: Theme.fontSize(10.5), weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(Capsule().fill(Color.accentColor))
            }
        }
    }

    private func statusLine(_ state: AutoWakeAccountState, loggedIn: Bool) -> (color: Color, text: String) {
        guard loggedIn else { return (Theme.warnOrange, L("需要在命令行登录一次")) }
        switch state.status {
        case .active:
            return (Theme.okGreen, L("窗口进行中 · %@ 重置", resetText(state.lastKnownReset)))
        case .idle:
            return (Theme.tSecondary, L("窗口空闲 · 即将唤醒"))
        case .needsLogin:
            return (Theme.warnOrange, L("需要在命令行登录一次"))
        case .error:
            return (Theme.warnRed, L("读取失败，稍后自动重试"))
        case .limited:
            // 窗口已知还在进行中就照常显示（旧版本存下来的「限流」状态也一样处理）。
            if let reset = state.lastKnownReset, reset > Int(Date().timeIntervalSince1970) {
                return (Theme.okGreen, L("窗口进行中 · %@ 重置", resetText(reset)))
            }
            return (Theme.tSecondary, L("额度接口暂时限流，稍后自动重试"))
        case .unknown:
            return (Theme.tTertiary, L("检查中…"))
        }
    }

    /// 今天的只写时间，别的日子带日期。
    private func resetText(_ epoch: Int?) -> String {
        guard let epoch else { return "?" }
        let date = Date(timeIntervalSince1970: TimeInterval(epoch))
        if Calendar.current.isDateInToday(date) {
            let f = DateFormatter()
            f.dateFormat = "HH:mm"
            return f.string(from: date)
        }
        return Fmt.reset(epoch)
    }

    private func lastWakeLine() -> String? {
        let candidates = AutoWakeManager.slots.compactMap { slot -> (Int, AutoWakeAccountState)? in
            let state = manager.state(slot)
            return state.lastWakeAt == nil ? nil : (slot, state)
        }
        guard let (slot, state) = candidates.max(by: { ($0.1.lastWakeAt ?? 0) < ($1.1.lastWakeAt ?? 0) }),
              let at = state.lastWakeAt else { return nil }
        let who = "\(displayNumber(slot))"
        if state.lastWakeOK == true {
            return L("上次唤醒 %@ · 账号 %@ · 新窗口已确认，%@ 重置", Fmt.reset(at), who, resetText(state.lastWakeReset))
        }
        return L("上次唤醒 %@ · 账号 %@ · 没有确认到新窗口（连续失败 %@ 次），会自动重试",
                 Fmt.reset(at), who, "\(state.failCount)")
    }
}
